import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import JanusCapabilityIdentity
import JanusHostCore
import JanusPolicy
import JanusProtocol
import JanusTransport
import ScreenCaptureKit
import UniformTypeIdentifiers

/// Read-only `capture` provider using warm `SCShareableContent` + `SCScreenshotManager`
/// and anonymous `SCM_RIGHTS` FD handoff. Never uses legacy CoreGraphics capture APIs.
public final class CaptureCapabilityProvider: CapabilityProvider, @unchecked Sendable {
    public let descriptor = CapabilityDescriptor(
        name: JanusOperation.capture,
        requiredService: "ScreenCapture",
        readOnly: true,
        maxDeadlineMs: JanusProtocolConstants.maxDeadlineMs
    )

    public static let displayCacheTTL: TimeInterval = 5.0

    private let lock = NSLock()
    private var cachedContent: SCShareableContent?
    private var cachedAt: Date = .distantPast
    private let tracker: LaunchGenerationTracker
    private let accessProbe: @Sendable () -> Bool
    private let expiryProbe: @Sendable () -> TCCState

    public init(
        tracker: LaunchGenerationTracker = LaunchGenerationTracker(),
        accessProbe: @escaping @Sendable () -> Bool = CaptureCapabilityProvider.isScreenCaptureGranted,
        expiryProbe: @escaping @Sendable () -> TCCState = { .granted }
    ) {
        self.tracker = tracker
        self.accessProbe = accessProbe
        self.expiryProbe = expiryProbe
    }

    /// Promptless Screen Recording preflight check.
    public static func isScreenCaptureGranted() -> Bool {
        CGPreflightScreenCaptureAccess()
    }

    /// Interactive Screen Recording prompt — call ONLY from a human-clicked Settings UI button!
    @discardableResult
    public static func requestScreenCapturePrompt() -> Bool {
        CGRequestScreenCaptureAccess()
    }

    public func preflight() -> CapabilityPreflight {
        guard accessProbe() else {
            return CapabilityPreflight(state: .required, service: "ScreenCapture", detailCode: "sck_not_granted")
        }
        let expiryState = expiryProbe()
        switch expiryState {
        case .granted:
            return CapabilityPreflight(state: .granted, service: "ScreenCapture")
        case .expiring:
            return CapabilityPreflight(state: .expiring, service: "ScreenCapture", detailCode: "sck_approval_expiring")
        case .pickerStalled:
            return CapabilityPreflight(state: .pickerStalled, service: "ScreenCapture", detailCode: "sck_picker_stalled")
        case .required:
            return CapabilityPreflight(state: .required, service: "ScreenCapture", detailCode: "sck_not_granted")
        case .unknown:
            return CapabilityPreflight(state: .unknown, service: "ScreenCapture", detailCode: "sck_state_unknown")
        }
    }

    public func execute(
        request: JanusRequest,
        target: AllowlistTarget,
        deadline: DispatchTime
    ) throws -> CapabilityExecutionResult {
        guard accessProbe() else {
            throw CapabilityError(code: .permissionRequired, service: "ScreenCapture", detailCode: "sck_not_granted")
        }
        let process = try TargetProcessResolver.resolve(
            target: target,
            expectedGenerationToken: request.params?["expectedGeneration"],
            tracker: tracker
        )

        let now = DispatchTime.now()
        guard now < deadline else {
            throw CapabilityError(code: .pickerStalled, service: "ScreenCapture", detailCode: "capture_deadline", isHangFailure: true)
        }

        let box = CaptureResultBox()
        let semaphore = DispatchSemaphore(value: 0)
        let targetPID = process.pid
        let titleAllowlist = target.windowTitleAllowlist

        Task.detached { [weak self] in
            defer { semaphore.signal() }
            guard let self else {
                box.set(.failure(CapabilityError(code: .internalError, service: "ScreenCapture", detailCode: "provider_deallocated")))
                return
            }
            do {
                let content = try await self.loadShareableContent()
                let matchingWindows = content.windows.filter { win in
                    guard let owner = win.owningApplication, owner.processID == targetPID else { return false }
                    if let allowlist = titleAllowlist, !allowlist.isEmpty {
                        return allowlist.contains(win.title ?? "")
                    }
                    return win.isOnScreen && win.frame.width > 10 && win.frame.height > 10
                }
                guard !matchingWindows.isEmpty else {
                    box.set(.failure(CapabilityError(
                        code: .targetUnavailable,
                        service: "ScreenCapture",
                        detailCode: "no_capturable_window"
                    )))
                    return
                }
                guard matchingWindows.count == 1 else {
                    box.set(.failure(CapabilityError(
                        code: .policyDenied,
                        service: "ScreenCapture",
                        detailCode: "ambiguous_capturable_window"
                    )))
                    return
                }

                let window = matchingWindows[0]
                let filter = SCContentFilter(desktopIndependentWindow: window)
                let config = SCStreamConfiguration()
                config.width = max(1, Int(window.frame.width.rounded()))
                config.height = max(1, Int(window.frame.height.rounded()))
                config.showsCursor = false

                let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
                guard let pngData = Self.encodePNG(image) else {
                    box.set(.failure(CapabilityError(code: .internalError, service: "ScreenCapture", detailCode: "png_encode_failed")))
                    return
                }
                let sha = SHA256.hash(data: pngData).map { String(format: "%02x", $0) }.joined()
                let fd = try SocketFDTransfer.createAnonymousFD(with: pngData)
                let payload = CaptureResult(
                    targetId: target.id,
                    mimeType: "image/png",
                    width: image.width,
                    height: image.height,
                    byteCount: pngData.count,
                    hasFD: true,
                    sha256: sha
                )
                box.set(.success(CapabilityExecutionResult(payload: .capture(payload), attachedFD: fd)))
            } catch let capErr as CapabilityError {
                box.set(.failure(capErr))
            } catch {
                self.invalidateCache()
                box.set(.failure(Self.mapCaptureError(error)))
            }
        }

        guard semaphore.wait(timeout: deadline) == .success else {
            box.markTimedOutAndCloseLateFD()
            throw CapabilityError(
                code: .pickerStalled,
                service: "ScreenCapture",
                detailCode: "sck_capture_timeout",
                isHangFailure: true
            )
        }
        return try box.takeResult().get()
    }

    private func loadShareableContent() async throws -> SCShareableContent {
        let cached: SCShareableContent? = lock.withLock {
            if let cachedContent, Date().timeIntervalSince(cachedAt) < Self.displayCacheTTL {
                return cachedContent
            }
            return nil
        }
        if let cached {
            return cached
        }
        let fresh = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        lock.withLock {
            cachedContent = fresh
            cachedAt = Date()
        }
        return fresh
    }

    private func invalidateCache() {
        lock.withLock {
            cachedContent = nil
            cachedAt = .distantPast
        }
    }

    private static func encodePNG(_ image: CGImage) -> Data? {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(dest, image, nil)
        guard CGImageDestinationFinalize(dest) else {
            return nil
        }
        return data as Data
    }

    /// Maps immediate `ScreenCaptureKit` errors to non-hang structured errors.
    /// Only deadline/semaphore timeout paths record `isHangFailure: true` so stale
    /// cached windows or stream errors never falsely trip the circuit breaker.
    internal static func mapCaptureError(_ error: Error) -> CapabilityError {
        let nsError = error as NSError
        // SCStreamErrorDomain -3801 == userDeclined
        if nsError.domain == SCStreamErrorDomain && nsError.code == -3801 {
            return CapabilityError(
                code: .permissionRequired,
                service: "ScreenCapture",
                detailCode: "sck_user_declined"
            )
        }
        return CapabilityError(
            code: .targetUnavailable,
            service: "ScreenCapture",
            detailCode: "sck_error_\(nsError.code)",
            isHangFailure: false
        )
    }
}

private final class CaptureResultBox: @unchecked Sendable {
    private let lock = NSLock()
    private var result: Result<CapabilityExecutionResult, CapabilityError>?
    private var timedOut = false

    func set(_ value: Result<CapabilityExecutionResult, CapabilityError>) {
        var fdToClose: Int32?
        lock.withLock {
            if timedOut {
                if case .success(let execResult) = value, let fd = execResult.attachedFD, fd >= 0 {
                    fdToClose = fd
                }
            } else {
                result = value
            }
        }
        if let fdToClose {
            close(fdToClose)
        }
    }

    func markTimedOutAndCloseLateFD() {
        var fdToClose: Int32?
        lock.withLock {
            timedOut = true
            if case .success(let execResult) = result, let fd = execResult.attachedFD, fd >= 0 {
                fdToClose = fd
            }
            result = nil
        }
        if let fdToClose {
            close(fdToClose)
        }
    }

    func takeResult() -> Result<CapabilityExecutionResult, CapabilityError> {
        lock.withLock {
            result ?? .failure(CapabilityError(code: .internalError, service: "ScreenCapture", detailCode: "missing_capture_result"))
        }
    }
}

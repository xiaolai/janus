import CoreGraphics
import Foundation
import JanusCapabilityIdentity
import JanusHostCore
import JanusPolicy
import JanusProtocol

/// Allowlist-scoped read-only `windows.list` provider returning window IDs, titles, bounds, and on-screen flags.
/// Requires `ScreenCapture` TCC because macOS restricts cross-app window titles without Screen Recording permission.
public final class WindowsListCapabilityProvider: CapabilityProvider {
    public typealias WindowFetcher = @Sendable (
        _ target: AllowlistTarget,
        _ deadline: DispatchTime
    ) throws -> WindowsListResult

    public let descriptor = CapabilityDescriptor(
        name: JanusOperation.windowsList,
        requiredService: "ScreenCapture",
        readOnly: true,
        maxDeadlineMs: JanusProtocolConstants.maxDeadlineMs
    )

    private let tracker: LaunchGenerationTracker
    private let accessProbe: @Sendable () -> Bool
    private let windowFetcher: WindowFetcher?

    public init(
        tracker: LaunchGenerationTracker = LaunchGenerationTracker(),
        accessProbe: @escaping @Sendable () -> Bool = { CGPreflightScreenCaptureAccess() },
        windowFetcher: WindowFetcher? = nil
    ) {
        self.tracker = tracker
        self.accessProbe = accessProbe
        self.windowFetcher = windowFetcher
    }

    public func preflight() -> CapabilityPreflight {
        if accessProbe() {
            return CapabilityPreflight(state: .granted, service: "ScreenCapture")
        }
        return CapabilityPreflight(state: .required, service: "ScreenCapture", detailCode: "sck_not_granted")
    }

    public func execute(
        request: JanusRequest,
        target: AllowlistTarget,
        deadline: DispatchTime
    ) throws -> CapabilityExecutionResult {
        guard accessProbe() else {
            throw CapabilityError(code: .permissionRequired, service: "ScreenCapture", detailCode: "sck_not_granted")
        }
        if DispatchTime.now() >= deadline {
            throw CapabilityError(code: .deadlineExceeded, service: "ScreenCapture", detailCode: "windows_list_deadline", isHangFailure: true)
        }
        if let windowFetcher {
            let result = try windowFetcher(target, deadline)
            return CapabilityExecutionResult(payload: .windowsList(result))
        }

        let process = try TargetProcessResolver.resolve(
            target: target,
            expectedGenerationToken: request.params?["expectedGeneration"],
            tracker: tracker
        )
        guard let rawList = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return CapabilityExecutionResult(payload: .windowsList(WindowsListResult(
                targetId: target.id,
                pid: process.pid,
                launchGeneration: process.launchGeneration,
                windows: []
            )))
        }

        let titleAllowlist = target.windowTitleAllowlist.flatMap { $0.isEmpty ? nil : Set($0) }
        var entries: [WindowListEntry] = []
        for entry in rawList {
            if DispatchTime.now() >= deadline {
                throw CapabilityError(code: .deadlineExceeded, service: "ScreenCapture", detailCode: "windows_list_deadline", isHangFailure: true)
            }
            guard let ownerPID = entry[kCGWindowOwnerPID as String] as? NSNumber,
                  ownerPID.int32Value == process.pid else {
                continue
            }
            let layer = (entry[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 0
            guard layer == 0 else {
                continue
            }
            let title = (entry[kCGWindowName as String] as? String) ?? ""
            if let titleAllowlist, !titleAllowlist.contains(title) {
                continue
            }
            let windowID = (entry[kCGWindowNumber as String] as? NSNumber)?.uint32Value ?? 0
            let isOnScreen = (entry[kCGWindowIsOnscreen as String] as? NSNumber)?.boolValue ?? false
            var bounds = AXBounds(x: 0, y: 0, width: 0, height: 0)
            if let boundsDict = entry[kCGWindowBounds as String] as? [String: Any],
               let rect = CGRect(dictionaryRepresentation: boundsDict as CFDictionary) {
                bounds = AXBounds(
                    x: Int(rect.origin.x.rounded()),
                    y: Int(rect.origin.y.rounded()),
                    width: Int(rect.size.width.rounded()),
                    height: Int(rect.size.height.rounded())
                )
            }
            entries.append(WindowListEntry(
                windowId: windowID,
                title: title,
                bounds: bounds,
                isOnScreen: isOnScreen
            ))
        }

        entries.sort { $0.windowId < $1.windowId }
        return CapabilityExecutionResult(payload: .windowsList(WindowsListResult(
            targetId: target.id,
            pid: process.pid,
            launchGeneration: process.launchGeneration,
            windows: entries
        )))
    }
}

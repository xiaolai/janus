import AppKit
import ApplicationServices
import CoreGraphics
import CryptoKit
import Darwin
import Foundation
import JanusCapabilityAX
import JanusCapabilityCapture
import JanusCapabilityIdentity
import JanusHostCore
import JanusPolicy
import JanusProtocol

public struct VMGuestAXTreeOutput: Sendable, Equatable {
    public let pid: Int32
    public let tree: AXTreeNode

    public init(pid: Int32, tree: AXTreeNode) {
        self.pid = pid
        self.tree = tree
    }
}

public struct VMGuestCaptureOutput: Sendable, Equatable {
    public let pngData: Data
    public let width: Int
    public let height: Int

    public init(pngData: Data, width: Int, height: Int) {
        self.pngData = pngData
        self.width = width
        self.height = height
    }
}

public struct VMGuestError: Error, Sendable, Equatable {
    public let code: Int
    public let message: String
    public let errorCode: String

    public init(code: Int = -32002, message: String, errorCode: String = "GUEST_ERROR") {
        self.code = code
        self.message = message
        self.errorCode = errorCode
    }
}

/// Protocol-injectable backend allowing 100% headless unit testing of Protocol v3 dispatch.
public protocol VMGuestBackend: Sendable {
    func cachedAppCount() -> Int
    func isAXTrusted() -> Bool
    func hasPostEventAccess() -> Bool
    func displaySize() -> (width: Int, height: Int)
    func identity(
        bundleId: String,
        expectedPID: Int32?,
        expectedBinaryPath: String?,
        expectedSHA256: String?
    ) -> [String: Any]
    func axTree(
        bundleId: String,
        maxDepth: Int,
        maxNodes: Int
    ) -> Result<VMGuestAXTreeOutput, VMGuestError>
    func capture(bundleId: String?) -> Result<VMGuestCaptureOutput, VMGuestError>
}

/// Production macOS guest backend wired directly to Janus capability providers.
public final class LiveVMGuestBackend: VMGuestBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var observedBundles: Set<String> = []
    private let tracker: LaunchGenerationTracker
    private let axProvider: AXTreeCapabilityProvider
    private let captureProvider: CaptureCapabilityProvider

    public init(tracker: LaunchGenerationTracker = LaunchGenerationTracker()) {
        self.tracker = tracker
        self.axProvider = AXTreeCapabilityProvider(
            tracker: tracker,
            trustProbe: AXHelpers.isAccessibilityTrusted,
            maxDepthLimit: VMGuestDispatcher.maxMaxDepth,
            maxNodesLimit: VMGuestDispatcher.defaultMaxNodes
        )
        self.captureProvider = CaptureCapabilityProvider(
            tracker: tracker,
            accessProbe: CaptureCapabilityProvider.isScreenCaptureGranted
        )
    }

    public func cachedAppCount() -> Int {
        lock.withLock { observedBundles.count }
    }

    public func isAXTrusted() -> Bool {
        AXHelpers.isAccessibilityTrusted()
    }

    public func hasPostEventAccess() -> Bool {
        CGPreflightPostEventAccess()
    }

    public func displaySize() -> (width: Int, height: Int) {
        let bounds = CGDisplayBounds(CGMainDisplayID())
        return (width: Int(bounds.width), height: Int(bounds.height))
    }

    public func identity(
        bundleId: String,
        expectedPID: Int32?,
        expectedBinaryPath: String?,
        expectedSHA256: String?
    ) -> [String: Any] {
        let target = AllowlistTarget(
            id: bundleId,
            bundleIdentifier: bundleId,
            expectedSHA256: expectedSHA256,
            allowedOperations: [JanusOperation.axTree, JanusOperation.capture]
        )
        do {
            let proc = try TargetProcessResolver.resolve(target: target, tracker: tracker)
            recordObserved(bundleId)
            let isFrontmost = NSRunningApplication(processIdentifier: proc.pid)?.isActive ?? false
            var response: [String: Any] = [
                "ok": true,
                "protocolVersion": VMGuestDispatcher.protocolVersion,
                "bundleIdentifier": proc.bundleIdentifier,
                "pid": proc.pid,
                "launchGeneration": proc.launchGeneration,
                "executablePath": proc.executablePath,
                "binarySHA256": proc.binarySHA256,
                "isFrontmost": isFrontmost,
                "hasActiveSheet": false,
                "matchingPIDs": [proc.pid],
            ]
            if let expectedPID {
                let matched = proc.pid == expectedPID
                response["expectedPidMatched"] = matched
                if !matched {
                    response["ok"] = false
                    response["errorCode"] = JanusErrorCode.targetUnavailable.rawValue
                    response["detail"] = "expected_pid_mismatch"
                }
            }
            if let expectedBinaryPath, !expectedBinaryPath.isEmpty {
                let matched = URL(fileURLWithPath: proc.executablePath).standardizedFileURL.path
                    == URL(fileURLWithPath: expectedBinaryPath).standardizedFileURL.path
                response["expectedBinaryPathMatched"] = matched
                if !matched && (response["ok"] as? Bool) == true {
                    response["ok"] = false
                    response["errorCode"] = JanusErrorCode.targetUnavailable.rawValue
                    response["detail"] = "expected_binary_path_mismatch"
                }
            }
            if let expectedSHA256, !expectedSHA256.isEmpty {
                let matched = proc.binarySHA256.lowercased() == expectedSHA256.lowercased()
                response["expectedSha256Matched"] = matched
            }
            return response
        } catch let capErr as CapabilityError {
            return Self.identityFailure(
                bundleIdentifier: bundleId,
                errorCode: capErr.error.code.rawValue,
                detail: capErr.error.detailCode ?? "resolve_failed"
            )
        } catch {
            return Self.identityFailure(
                bundleIdentifier: bundleId,
                errorCode: JanusErrorCode.internalError.rawValue,
                detail: "identity_exception"
            )
        }
    }

    private static func identityFailure(
        bundleIdentifier: String,
        errorCode: String,
        detail: String
    ) -> [String: Any] {
        [
            "ok": false,
            "errorCode": errorCode,
            "detail": detail,
            "protocolVersion": VMGuestDispatcher.protocolVersion,
            "bundleIdentifier": bundleIdentifier,
            "pid": Int32(0),
            "launchGeneration": "",
            "executablePath": "",
            "binarySHA256": "",
            "isFrontmost": false,
            "hasActiveSheet": false,
            "matchingPIDs": [Int32](),
        ]
    }

    public func axTree(
        bundleId: String,
        maxDepth: Int,
        maxNodes: Int
    ) -> Result<VMGuestAXTreeOutput, VMGuestError> {
        let target = AllowlistTarget(
            id: bundleId,
            bundleIdentifier: bundleId,
            allowedOperations: [JanusOperation.axTree]
        )
        do {
            let proc = try TargetProcessResolver.resolve(target: target, tracker: tracker)
            recordObserved(bundleId)
            let req = JanusRequest(
                operation: JanusOperation.axTree,
                params: [
                    "target": bundleId,
                    "maxDepth": String(maxDepth),
                    "maxNodes": String(maxNodes),
                    "expectedGeneration": proc.launchGeneration,
                ]
            )
            let deadline = DispatchTime.now() + .milliseconds(JanusProtocolConstants.maxDeadlineMs)
            let result = try axProvider.execute(request: req, target: target, deadline: deadline)
            if case .axTree(let root) = result.payload {
                return .success(VMGuestAXTreeOutput(pid: proc.pid, tree: root))
            }
            return .failure(VMGuestError(message: "Unexpected payload from AXTreeCapabilityProvider."))
        } catch let capErr as CapabilityError {
            if capErr.error.code == .permissionRequired {
                return .failure(VMGuestError(
                    code: -32004,
                    message: "Accessibility permission not granted in guest.",
                    errorCode: "HELPER_UNAVAILABLE"
                ))
            }
            return .failure(VMGuestError(
                code: -32002,
                message: "\(capErr.error.code.rawValue): \(capErr.error.detailCode ?? "ax_tree_failed")",
                errorCode: "GUEST_ERROR"
            ))
        } catch {
            return .failure(VMGuestError(message: "Failed reading AX tree."))
        }
    }

    public func capture(bundleId: String?) -> Result<VMGuestCaptureOutput, VMGuestError> {
        guard let bundleId, !bundleId.isEmpty else {
            return .failure(VMGuestError(
                code: -32602,
                message: "capture requires bundleId.",
                errorCode: "INVALID_REQUEST"
            ))
        }
        let target = AllowlistTarget(
            id: bundleId,
            bundleIdentifier: bundleId,
            allowedOperations: [JanusOperation.capture]
        )
        do {
            let req = JanusRequest(
                operation: JanusOperation.capture,
                params: ["target": bundleId]
            )
            let deadline = DispatchTime.now() + .milliseconds(JanusProtocolConstants.maxDeadlineMs)
            let result = try captureProvider.execute(request: req, target: target, deadline: deadline)
            guard case .capture(let meta) = result.payload, let fd = result.attachedFD, fd >= 0 else {
                if let fd = result.attachedFD, fd >= 0 {
                    close(fd)
                }
                return .failure(VMGuestError(message: "Capture returned missing PNG payload."))
            }
            guard let png = readAllAndCloseFD(fd, maxBytes: VMGuestDispatcher.maxFrameBytes) else {
                return .failure(VMGuestError(message: "Failed reading captured PNG bytes."))
            }
            recordObserved(bundleId)
            return .success(VMGuestCaptureOutput(pngData: png, width: meta.width, height: meta.height))
        } catch let capErr as CapabilityError {
            if capErr.error.code == .permissionRequired {
                return .failure(VMGuestError(
                    code: -32004,
                    message: "Screen Recording permission not granted in guest.",
                    errorCode: "HELPER_UNAVAILABLE"
                ))
            }
            return .failure(VMGuestError(
                code: -32002,
                message: "\(capErr.error.code.rawValue): \(capErr.error.detailCode ?? "capture_failed")",
                errorCode: "GUEST_ERROR"
            ))
        } catch {
            return .failure(VMGuestError(message: "ScreenCaptureKit capture failed."))
        }
    }

    private func recordObserved(_ bundleId: String) {
        lock.withLock {
            _ = observedBundles.insert(bundleId)
        }
    }

    private func readAllAndCloseFD(_ fd: Int32, maxBytes: Int) -> Data? {
        defer { close(fd) }
        _ = lseek(fd, 0, SEEK_SET)
        var data = Data()
        var chunk = [UInt8](repeating: 0, count: 65_536)
        while true {
            let n = read(fd, &chunk, chunk.count)
            if n == 0 { break }
            if n < 0 {
                if errno == EINTR { continue }
                return nil
            }
            if data.count + n > maxBytes {
                return nil
            }
            data.append(contentsOf: chunk.prefix(n))
        }
        return data
    }
}

/// Line-delimited JSON-RPC 2.0 dispatcher conforming to Protocol v3.
public final class VMGuestDispatcher: @unchecked Sendable {
    public static let protocolVersion = 3
    public static let serveProtocol = "json-rpc-2.0"
    public static let agentName = "janus-vm-guest"
    public static let maxFrameBytes = 16 * 1024 * 1024
    public static let minMaxDepth = 1
    public static let defaultMaxDepth = 8
    public static let maxMaxDepth = 16
    public static let defaultMaxNodes = 128
    public static let capabilities = ["ping", "health", "capture", "ax-tree", "identity", "shutdown"]

    private let backend: any VMGuestBackend
    private let defaultBundle: String?
    private let startedAt: String
    private let lock = NSLock()
    private var requestsServed: UInt64 = 0

    public init(
        backend: any VMGuestBackend = LiveVMGuestBackend(),
        defaultBundle: String? = nil,
        startedAt: String = ISO8601DateFormatter().string(from: Date())
    ) {
        self.backend = backend
        self.defaultBundle = defaultBundle
        self.startedAt = startedAt
    }

    public func dispatch(line: Data) -> (response: Data, shouldStop: Bool) {
        if line.count > Self.maxFrameBytes {
            return (
                Self.jsonRPCError(
                    id: NSNull(),
                    code: -32600,
                    message: "Request exceeds \(Self.maxFrameBytes) bytes.",
                    errorCode: "PROTOCOL_ERROR"
                ),
                false
            )
        }
        guard let obj = (try? JSONSerialization.jsonObject(with: line, options: [])) as? [String: Any] else {
            return (
                Self.jsonRPCError(
                    id: NSNull(),
                    code: -32700,
                    message: "Parse error: invalid JSON.",
                    errorCode: "PROTOCOL_ERROR"
                ),
                false
            )
        }
        let reqId = obj["id"] ?? NSNull()
        guard let method = obj["method"] as? String, !method.isEmpty else {
            return (
                Self.jsonRPCError(
                    id: reqId,
                    code: -32600,
                    message: "Invalid Request: missing method.",
                    errorCode: "PROTOCOL_ERROR"
                ),
                false
            )
        }
        let params: [String: Any]
        if let rawParams = obj["params"] {
            guard let dict = rawParams as? [String: Any] else {
                return (
                    Self.jsonRPCError(
                        id: reqId,
                        code: -32602,
                        message: "Invalid params: expected JSON object.",
                        errorCode: "INVALID_REQUEST"
                    ),
                    false
                )
            }
            params = dict
        } else {
            params = [:]
        }

        let served = incrementServed()

        switch method {
        case "ping":
            return (
                Self.jsonRPCResult(id: reqId, result: [
                    "ok": true,
                    "pong": true,
                    "protocolVersion": Self.protocolVersion,
                    "serveProtocol": Self.serveProtocol,
                    "requestsServed": served,
                    "cachedApps": backend.cachedAppCount(),
                    "axTrusted": backend.isAXTrusted(),
                    "postEventAccess": backend.hasPostEventAccess(),
                ]),
                false
            )

        case "health":
            let size = backend.displaySize()
            return (
                Self.jsonRPCResult(id: reqId, result: [
                    "ok": true,
                    "agent": Self.agentName,
                    "protocolVersion": Self.protocolVersion,
                    "serveProtocol": Self.serveProtocol,
                    "startedAt": startedAt,
                    "requestsServed": served,
                    "cachedApps": backend.cachedAppCount(),
                    "axTrusted": backend.isAXTrusted(),
                    "postEventAccess": backend.hasPostEventAccess(),
                    "displayWidth": size.width,
                    "displayHeight": size.height,
                    "capabilities": Self.capabilities,
                ]),
                false
            )

        case "identity":
            guard let bid = Self.stringParam(params, "bundleId") ?? defaultBundle, !bid.isEmpty else {
                return (
                    Self.jsonRPCError(
                        id: reqId,
                        code: -32602,
                        message: "identity requires bundleId.",
                        errorCode: "INVALID_REQUEST"
                    ),
                    false
                )
            }
            let expectedPID: Int32?
            if let rawPID = params["expectedPid"] {
                guard let parsed = Self.strictInt(rawPID), let pid32 = Int32(exactly: parsed) else {
                    return (
                        Self.jsonRPCError(
                            id: reqId,
                            code: -32602,
                            message: "Invalid expectedPid parameter.",
                            errorCode: "INVALID_REQUEST"
                        ),
                        false
                    )
                }
                expectedPID = pid32
            } else {
                expectedPID = nil
            }
            let report = backend.identity(
                bundleId: bid,
                expectedPID: expectedPID,
                expectedBinaryPath: Self.stringParam(params, "expectedBinaryPath"),
                expectedSHA256: Self.stringParam(params, "expectedSha256")
            )
            return (Self.jsonRPCResult(id: reqId, result: report), false)

        case "ax-tree":
            guard backend.isAXTrusted() else {
                return (
                    Self.jsonRPCError(
                        id: reqId,
                        code: -32004,
                        message: "Accessibility permission not granted in guest.",
                        errorCode: "HELPER_UNAVAILABLE"
                    ),
                    false
                )
            }
            guard let bid = Self.stringParam(params, "bundleId") ?? defaultBundle, !bid.isEmpty else {
                return (
                    Self.jsonRPCError(
                        id: reqId,
                        code: -32602,
                        message: "ax-tree requires bundleId.",
                        errorCode: "INVALID_REQUEST"
                    ),
                    false
                )
            }
            let maxDepth: Int
            if let rawDepth = params["maxDepth"] {
                guard let parsed = Self.strictInt(rawDepth) else {
                    return (
                        Self.jsonRPCError(
                            id: reqId,
                            code: -32602,
                            message: "Invalid maxDepth parameter.",
                            errorCode: "INVALID_REQUEST"
                        ),
                        false
                    )
                }
                maxDepth = max(Self.minMaxDepth, min(Self.maxMaxDepth, parsed))
            } else {
                maxDepth = Self.defaultMaxDepth
            }
            let maxNodes: Int
            if let rawNodes = params["maxNodes"] {
                guard let parsed = Self.strictInt(rawNodes) else {
                    return (
                        Self.jsonRPCError(
                            id: reqId,
                            code: -32602,
                            message: "Invalid maxNodes parameter.",
                            errorCode: "INVALID_REQUEST"
                        ),
                        false
                    )
                }
                maxNodes = max(1, min(Self.defaultMaxNodes, parsed))
            } else {
                maxNodes = Self.defaultMaxNodes
            }
            switch backend.axTree(bundleId: bid, maxDepth: maxDepth, maxNodes: maxNodes) {
            case .success(let output):
                let treeObj = Self.protocolV3AXNodeObject(from: output.tree)
                return (
                    Self.jsonRPCResult(id: reqId, result: [
                        "ok": true,
                        "pid": output.pid,
                        "tree": treeObj,
                    ]),
                    false
                )
            case .failure(let err):
                return (
                    Self.jsonRPCError(id: reqId, code: err.code, message: err.message, errorCode: err.errorCode),
                    false
                )
            }

        case "capture":
            let bid = Self.stringParam(params, "bundleId") ?? defaultBundle
            switch backend.capture(bundleId: bid) {
            case .success(let shot):
                let digest = SHA256.hash(data: shot.pngData).map { String(format: "%02x", $0) }.joined()
                if let outPath = Self.stringParam(params, "output"), !outPath.isEmpty, outPath != "-" {
                    do {
                        try shot.pngData.write(to: URL(fileURLWithPath: outPath), options: .atomic)
                        return (
                            Self.jsonRPCResult(id: reqId, result: [
                                "ok": true,
                                "outputPath": outPath,
                                "width": shot.width,
                                "height": shot.height,
                                "bytes": shot.pngData.count,
                                "sha256": digest,
                            ]),
                            false
                        )
                    } catch {
                        return (
                            Self.jsonRPCError(
                                id: reqId,
                                code: -32002,
                                message: "Failed writing capture PNG.",
                                errorCode: "GUEST_ERROR"
                            ),
                            false
                        )
                    }
                }
                return (
                    Self.jsonRPCResult(id: reqId, result: [
                        "ok": true,
                        "format": "png",
                        "width": shot.width,
                        "height": shot.height,
                        "bytes": shot.pngData.count,
                        "sha256": digest,
                        "base64": shot.pngData.base64EncodedString(),
                    ]),
                    false
                )
            case .failure(let err):
                return (
                    Self.jsonRPCError(id: reqId, code: err.code, message: err.message, errorCode: err.errorCode),
                    false
                )
            }

        case "shutdown":
            return (
                Self.jsonRPCResult(id: reqId, result: [
                    "ok": true,
                    "shuttingDown": true,
                ]),
                true
            )

        default:
            return (
                Self.jsonRPCError(
                    id: reqId,
                    code: -32601,
                    message: "Unknown method '\(method)'.",
                    errorCode: "PROTOCOL_ERROR"
                ),
                false
            )
        }
    }

    private func incrementServed() -> UInt64 {
        lock.withLock {
            requestsServed += 1
            return requestsServed
        }
    }

    public static func protocolV3AXNodeObject(from node: AXTreeNode) -> [String: Any] {
        var obj: [String: Any] = [
            "automationId": node.identifier,
            "name": node.title,
            "controlType": node.role,
            "bounds": [
                "x": node.bounds.x,
                "y": node.bounds.y,
                "width": node.bounds.width,
                "height": node.bounds.height,
            ],
            "isEnabled": node.isEnabled,
            "hasKeyboardFocus": node.hasKeyboardFocus,
            "children": node.children.map(protocolV3AXNodeObject(from:)),
        ]
        if let toggleState = node.toggleState {
            obj["toggleState"] = toggleState
        }
        return obj
    }

    public static func jsonRPCResult(id: Any, result: [String: Any]) -> Data {
        let payload: [String: Any] = ["jsonrpc": "2.0", "id": id, "result": result]
        return (try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]))
            ?? Data("{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":{\"code\":-32603,\"message\":\"encode failed\"}}".utf8)
    }

    public static func jsonRPCError(id: Any, code: Int, message: String, errorCode: String? = nil) -> Data {
        var err: [String: Any] = ["code": code, "message": message]
        if let errorCode {
            err["errorCode"] = errorCode
        }
        let payload: [String: Any] = ["jsonrpc": "2.0", "id": id, "error": err]
        return (try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]))
            ?? Data("{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":{\"code\":-32603,\"message\":\"encode failed\"}}".utf8)
    }

    private static func stringParam(_ params: [String: Any], _ key: String) -> String? {
        if let s = params[key] as? String { return s }
        if let n = params[key] as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() {
            return n.stringValue
        }
        return nil
    }

    private static func strictInt(_ raw: Any) -> Int? {
        if raw is Bool { return nil }
        if let n = raw as? NSNumber {
            if CFGetTypeID(n) == CFBooleanGetTypeID() { return nil }
            if CFNumberIsFloatType(n) { return nil }
            return n.intValue
        }
        if let i = raw as? Int { return i }
        if let s = raw as? String {
            guard !s.isEmpty else { return nil }
            let bytes = Array(s.utf8)
            let start = (bytes[0] == UInt8(ascii: "-")) ? 1 : 0
            guard start < bytes.count else { return nil }
            for idx in start..<bytes.count {
                let b = bytes[idx]
                guard b >= UInt8(ascii: "0") && b <= UInt8(ascii: "9") else {
                    return nil
                }
            }
            return Int(s)
        }
        return nil
    }
}

import ApplicationServices
import Foundation
import JanusCapabilityIdentity
import JanusHostCore
import JanusPolicy
import JanusProtocol

/// Read-only `test_window.title` provider using promptless AX trust checks,
/// strict `IdentityFence` resolution, bounded messaging timeouts, and unambiguous window checks.
public final class WindowTitleCapabilityProvider: CapabilityProvider {
    public let descriptor = CapabilityDescriptor(
        name: JanusOperation.testWindowTitle,
        requiredService: "Accessibility",
        readOnly: true,
        maxDeadlineMs: JanusProtocolConstants.maxDeadlineMs
    )

    private let tracker: LaunchGenerationTracker
    private let trustProbe: @Sendable () -> Bool

    public init(
        tracker: LaunchGenerationTracker = LaunchGenerationTracker(),
        trustProbe: @escaping @Sendable () -> Bool = AXHelpers.isAccessibilityTrusted
    ) {
        self.tracker = tracker
        self.trustProbe = trustProbe
    }

    public func preflight() -> CapabilityPreflight {
        if trustProbe() {
            return CapabilityPreflight(state: .granted, service: "Accessibility")
        }
        return CapabilityPreflight(state: .required, service: "Accessibility", detailCode: "ax_not_trusted")
    }

    public func execute(
        request: JanusRequest,
        target: AllowlistTarget,
        deadline: DispatchTime
    ) throws -> CapabilityExecutionResult {
        guard trustProbe() else {
            throw CapabilityError(code: .permissionRequired, service: "Accessibility", detailCode: "ax_not_trusted")
        }
        let expectedGen = request.params?["expectedGeneration"]
        let process = try TargetProcessResolver.resolve(
            target: target,
            expectedGenerationToken: expectedGen,
            tracker: tracker
        )
        let appEl = AXUIElementCreateApplication(process.pid)
        let resolved = try AXHelpers.resolveSingleWindow(
            appElement: appEl,
            titleAllowlist: target.windowTitleAllowlist
        )
        let sheet = try AXHelpers.inspectActiveSheet(in: resolved.window, deadline: deadline)
        let result = WindowTitleResult(
            targetId: target.id,
            pid: process.pid,
            launchGeneration: process.launchGeneration,
            title: resolved.title,
            hasActiveSheet: sheet.hasSheet
        )
        return CapabilityExecutionResult(payload: .windowTitle(result))
    }
}

/// Bounded read-only `ax.tree` provider (`maxDepth <= maxDepthLimit`, `maxNodes <= maxNodesLimit`).
public final class AXTreeCapabilityProvider: CapabilityProvider {
    public typealias TreeNodeFetcher = @Sendable (
        _ request: JanusRequest,
        _ target: AllowlistTarget,
        _ maxDepth: Int,
        _ maxNodes: Int,
        _ deadline: DispatchTime
    ) throws -> AXTreeNode

    public let descriptor = CapabilityDescriptor(
        name: JanusOperation.axTree,
        requiredService: "Accessibility",
        readOnly: true,
        maxDeadlineMs: JanusProtocolConstants.maxDeadlineMs
    )

    private let tracker: LaunchGenerationTracker
    private let trustProbe: @Sendable () -> Bool
    private let maxDepthLimit: Int
    private let maxNodesLimit: Int
    private let nodeFetcher: TreeNodeFetcher?

    public init(
        tracker: LaunchGenerationTracker = LaunchGenerationTracker(),
        trustProbe: @escaping @Sendable () -> Bool = AXHelpers.isAccessibilityTrusted,
        maxDepthLimit: Int = AXHelpers.maxTreeDepth,
        maxNodesLimit: Int = AXHelpers.maxTreeNodes,
        nodeFetcher: TreeNodeFetcher? = nil
    ) {
        self.tracker = tracker
        self.trustProbe = trustProbe
        self.maxDepthLimit = max(1, maxDepthLimit)
        self.maxNodesLimit = max(1, maxNodesLimit)
        self.nodeFetcher = nodeFetcher
    }

    public func preflight() -> CapabilityPreflight {
        if trustProbe() {
            return CapabilityPreflight(state: .granted, service: "Accessibility")
        }
        return CapabilityPreflight(state: .required, service: "Accessibility", detailCode: "ax_not_trusted")
    }

    public func execute(
        request: JanusRequest,
        target: AllowlistTarget,
        deadline: DispatchTime
    ) throws -> CapabilityExecutionResult {
        guard trustProbe() else {
            throw CapabilityError(code: .permissionRequired, service: "Accessibility", detailCode: "ax_not_trusted")
        }
        let bounds = try Self.parseBounds(
            params: request.params,
            maxDepthLimit: maxDepthLimit,
            maxNodesLimit: maxNodesLimit
        )
        if let nodeFetcher {
            let root = try nodeFetcher(request, target, bounds.maxDepth, bounds.maxNodes, deadline)
            return CapabilityExecutionResult(payload: .axTree(root))
        }

        var remainingNodes = bounds.maxNodes
        let expectedGen = request.params?["expectedGeneration"]
        let process = try TargetProcessResolver.resolve(
            target: target,
            expectedGenerationToken: expectedGen,
            tracker: tracker
        )
        let appEl = AXUIElementCreateApplication(process.pid)
        let resolved = try AXHelpers.resolveSingleWindow(
            appElement: appEl,
            titleAllowlist: target.windowTitleAllowlist
        )
        let root = try AXHelpers.dumpAXNode(
            resolved.window,
            depth: 1,
            maxDepth: bounds.maxDepth,
            remainingNodes: &remainingNodes,
            deadline: deadline,
            refPath: "0"
        )
        return CapabilityExecutionResult(payload: .axTree(root))
    }

    internal static func parseBounds(
        params: [String: String]?,
        maxDepthLimit: Int,
        maxNodesLimit: Int
    ) throws -> (maxDepth: Int, maxNodes: Int) {
        let clampedDepthLimit = max(1, maxDepthLimit)
        let clampedNodesLimit = max(1, maxNodesLimit)

        let depth: Int
        if let rawDepth = params?["maxDepth"] {
            guard let parsed = parseStrictDecimalInt(rawDepth) else {
                throw CapabilityError(
                    code: .invalidRequest,
                    service: "Accessibility",
                    detailCode: "invalid_max_depth"
                )
            }
            depth = max(1, min(parsed, clampedDepthLimit))
        } else {
            depth = clampedDepthLimit
        }

        let nodes: Int
        if let rawNodes = params?["maxNodes"] {
            guard let parsed = parseStrictDecimalInt(rawNodes) else {
                throw CapabilityError(
                    code: .invalidRequest,
                    service: "Accessibility",
                    detailCode: "invalid_max_nodes"
                )
            }
            nodes = max(1, min(parsed, clampedNodesLimit))
        } else {
            nodes = clampedNodesLimit
        }

        return (maxDepth: depth, maxNodes: nodes)
    }

    private static func parseStrictDecimalInt(_ raw: String) -> Int? {
        guard !raw.isEmpty else { return nil }
        let bytes = Array(raw.utf8)
        let start = (bytes[0] == UInt8(ascii: "-")) ? 1 : 0
        guard start < bytes.count else { return nil }
        for idx in start..<bytes.count {
            let b = bytes[idx]
            guard b >= UInt8(ascii: "0") && b <= UInt8(ascii: "9") else {
                return nil
            }
        }
        return Int(raw)
    }
}

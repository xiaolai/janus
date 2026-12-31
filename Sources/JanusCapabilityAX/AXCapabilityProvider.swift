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
        let sheet = AXHelpers.inspectActiveSheet(in: resolved.window)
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

/// Bounded read-only `ax.tree` provider (`maxDepth <= 8`, `maxNodes <= 128`).
public final class AXTreeCapabilityProvider: CapabilityProvider {
    public let descriptor = CapabilityDescriptor(
        name: JanusOperation.axTree,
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
        let requestedDepth = request.params?["maxDepth"].flatMap(Int.init) ?? AXHelpers.maxTreeDepth
        let requestedNodes = request.params?["maxNodes"].flatMap(Int.init) ?? AXHelpers.maxTreeNodes
        let maxDepth = max(1, min(requestedDepth, AXHelpers.maxTreeDepth))
        var remainingNodes = max(1, min(requestedNodes, AXHelpers.maxTreeNodes))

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
            maxDepth: maxDepth,
            remainingNodes: &remainingNodes,
            deadline: deadline
        )
        return CapabilityExecutionResult(payload: .axTree(root))
    }
}

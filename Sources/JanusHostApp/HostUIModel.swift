import AppKit
import CoreGraphics
import Foundation
import JanusCapabilityAX
import JanusCapabilityCapture
import JanusHostCore
import JanusPolicy
import JanusProtocol
import Observation
import ServiceManagement

enum JanusOperationDisplay {
    struct Choice: Identifiable {
        let id: String
        let title: String
        let defaultEnabled: Bool
    }

    static let allOperations: [Choice] = [
        Choice(id: JanusOperation.testWindowTitle, title: "Window Title", defaultEnabled: true),
        Choice(id: JanusOperation.axTree, title: "Accessibility Tree", defaultEnabled: true),
        Choice(id: JanusOperation.windowsList, title: "Windows List", defaultEnabled: true),
        Choice(id: JanusOperation.capture, title: "Screen Capture", defaultEnabled: true),
        Choice(id: JanusOperation.appleEventsQuery, title: "Apple Events Query", defaultEnabled: false),
        Choice(id: JanusOperation.workspaceRead, title: "Workspace Read", defaultEnabled: false),
        Choice(id: JanusOperation.workspaceWrite, title: "Workspace Write", defaultEnabled: false),
        Choice(id: JanusOperation.workspaceList, title: "Workspace List", defaultEnabled: false),
        Choice(id: JanusOperation.workspaceStat, title: "Workspace Stat", defaultEnabled: false),
        Choice(id: JanusOperation.inputSend, title: "Synthetic Input", defaultEnabled: false),
    ]

    private static let titlesByID: [String: String] = Dictionary(
        uniqueKeysWithValues: allOperations.map { ($0.id, $0.title) }
    )

    static func title(for wireOperation: String) -> String {
        if let mapped = titlesByID[wireOperation] {
            return mapped
        }
        return wireOperation
            .replacingOccurrences(of: ".", with: " ")
            .replacingOccurrences(of: "_", with: " ")
            .capitalized
    }
}

@MainActor
@Observable
final class HostUIModel {
    struct FeedbackMessage: Equatable {
        let text: String
        let isError: Bool
    }

    @ObservationIgnored let runtime: JanusHostRuntime?
    @ObservationIgnored let startupError: String?
    @ObservationIgnored let allowlistPath: String
    @ObservationIgnored let socketPath: String
    @ObservationIgnored let auditLogPath: String

    private(set) var health: HealthReport?
    private(set) var allowlistStatus: AllowlistFileStore.FileStatus
    private(set) var agentReport: AgentServiceManager.StatusReport
    private(set) var axGranted: Bool
    private(set) var sckGranted: Bool
    private(set) var postEventGranted: Bool
    var policyFeedback: FeedbackMessage?
    var agentFeedback: FeedbackMessage?

    init(runtime: JanusHostRuntime?, startupError: String?, options: DaemonOptions) {
        self.runtime = runtime
        self.startupError = startupError
        self.allowlistPath = options.allowlistPath
        self.socketPath = options.socketPath
        self.auditLogPath = options.auditLogPath
        self.health = runtime?.buildHealthReport()
        self.allowlistStatus = AllowlistFileStore.inspect(at: options.allowlistPath)
        self.agentReport = AgentServiceManager.statusReport()
        self.axGranted = AXHelpers.isAccessibilityTrusted()
        self.sckGranted = CaptureCapabilityProvider.isScreenCaptureGranted()
        self.postEventGranted = CGPreflightPostEventAccess()
    }

    var activeTargets: [AllowlistTarget] {
        if let runtime {
            return runtime.allowlist.targets
        }
        return allowlistStatus.config?.targets ?? []
    }

    var activePolicyVersion: String {
        if let runtime {
            return runtime.allowlist.policyVersion
        }
        return allowlistStatus.config?.policyVersion ?? "—"
    }

    var menuBarStatusText: String {
        if let startupError {
            return "Error: \(startupError)"
        }
        guard let health else {
            return "Initializing…"
        }
        let targetCount = health.targetIds.count
        let noun = targetCount == 1 ? "target" : "targets"
        if health.status == "degraded" || !health.openBreakers.isEmpty {
            return "Degraded · \(targetCount) \(noun)"
        }
        return "Running · \(targetCount) \(noun)"
    }

    var launchAgentDisplayStatus: String {
        Self.humanizeAgentStatus(agentReport.status)
    }

    static func humanizeAgentStatus(_ raw: String) -> String {
        switch raw {
        case "enabled":
            return "Enabled"
        case "requires_approval":
            return "Requires Approval"
        case "not_registered":
            return "Not Registered"
        case "not_found":
            return "Not Found"
        case "unsupported":
            return "Unsupported"
        default:
            return raw.replacingOccurrences(of: "_", with: " ").capitalized
        }
    }

    func refresh() {
        health = runtime?.buildHealthReport()

        let nextAllowlist = AllowlistFileStore.inspect(at: allowlistPath)
        if allowlistStatus != nextAllowlist {
            allowlistStatus = nextAllowlist
        }

        let nextAgent = AgentServiceManager.statusReport()
        if agentReport != nextAgent {
            agentReport = nextAgent
        }

        let nextAX = AXHelpers.isAccessibilityTrusted()
        if axGranted != nextAX {
            axGranted = nextAX
        }

        let nextSCK = CaptureCapabilityProvider.isScreenCaptureGranted()
        if sckGranted != nextSCK {
            sckGranted = nextSCK
        }

        let nextPostEvent = CGPreflightPostEventAccess()
        if postEventGranted != nextPostEvent {
            postEventGranted = nextPostEvent
        }
    }

    func reloadPolicy() {
        do {
            if let runtime {
                try runtime.reloadAllowlist(from: allowlistPath)
                let count = runtime.allowlist.targets.count
                let noun = count == 1 ? "target" : "targets"
                policyFeedback = FeedbackMessage(
                    text: "Policy reloaded (\(count) \(noun)).",
                    isError: false
                )
            } else {
                let loaded = try AllowlistLoader.load(from: allowlistPath)
                let count = loaded.targets.count
                let noun = count == 1 ? "target" : "targets"
                policyFeedback = FeedbackMessage(
                    text: "Validated allowlist (\(count) \(noun)).",
                    isError: false
                )
            }
        } catch {
            policyFeedback = FeedbackMessage(
                text: AllowlistFileStore.describeError(error),
                isError: true
            )
        }
        refresh()
    }

    func createStarterAllowlist() {
        do {
            _ = try AllowlistFileStore.writeStarterAllowlist(to: allowlistPath)
            try runtime?.reloadAllowlist(from: allowlistPath)
            policyFeedback = FeedbackMessage(
                text: "Created 0600 starter allowlist and reloaded policy.",
                isError: false
            )
        } catch {
            policyFeedback = FeedbackMessage(
                text: AllowlistFileStore.describeError(error),
                isError: true
            )
        }
        refresh()
    }

    func addTarget(_ target: AllowlistTarget) throws {
        let updated = try AllowlistFileStore.addTarget(target, to: allowlistPath)
        try runtime?.reloadAllowlist(from: allowlistPath)
        let count = updated.targets.count
        let noun = count == 1 ? "target" : "targets"
        policyFeedback = FeedbackMessage(
            text: "Added target \"\(target.id)\" (\(count) \(noun) active).",
            isError: false
        )
        refresh()
    }

    func revealAllowlistInFinder() {
        let fileManager = FileManager.default
        let fileURL = URL(fileURLWithPath: allowlistPath)
        if fileManager.fileExists(atPath: allowlistPath) {
            NSWorkspace.shared.activateFileViewerSelecting([fileURL])
            return
        }
        let parentURL = fileURL.deletingLastPathComponent()
        if fileManager.fileExists(atPath: parentURL.path) {
            NSWorkspace.shared.activateFileViewerSelecting([parentURL])
            policyFeedback = FeedbackMessage(
                text: "Allowlist file does not exist yet; opened parent folder.",
                isError: false
            )
            return
        }
        policyFeedback = FeedbackMessage(
            text: "Allowlist path does not exist yet. Create a starter allowlist first.",
            isError: true
        )
    }

    func registerAgent() {
        let outcome = AgentServiceManager.register()
        agentReport = outcome.report
        if outcome.ok {
            agentFeedback = FeedbackMessage(
                text: "LaunchAgent status: \(Self.humanizeAgentStatus(outcome.report.status)).",
                isError: false
            )
        } else {
            agentFeedback = FeedbackMessage(
                text: outcome.report.error ?? "Failed to register LaunchAgent.",
                isError: true
            )
        }
    }

    func unregisterAgent() {
        let outcome = AgentServiceManager.unregister()
        agentReport = outcome.report
        if outcome.ok {
            agentFeedback = FeedbackMessage(
                text: "LaunchAgent unregistered.",
                isError: false
            )
        } else {
            agentFeedback = FeedbackMessage(
                text: outcome.report.error ?? "Failed to unregister LaunchAgent.",
                isError: true
            )
        }
    }

    func openSystemSettings(anchor: String) {
        let rawURL = "x-apple.systempreferences:com.apple.preference.security?\(anchor)"
        if let url = URL(string: rawURL) {
            NSWorkspace.shared.open(url)
        }
    }

    func openLoginItemsSettings() {
        if #available(macOS 13.0, *) {
            SMAppService.openSystemSettingsLoginItems()
        }
    }
}

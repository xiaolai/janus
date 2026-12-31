import Combine
import Foundation
import JanusHostCore
import JanusPolicy
import JanusProtocol
import SwiftUI

struct SettingsView: View {
    @ObservedObject var uiModel: HostUIModel
    @ObservedObject var updaterController: JanusUpdaterController
    let initialShowAddTarget: Bool

    @State private var showingAddTargetSheet = false
    @State private var appliedInitialSheet = false

    private let refreshTimer = Timer.publish(
        every: JanusHostTokens.refreshIntervalSeconds,
        on: .main,
        in: .common
    ).autoconnect()

    init(
        uiModel: HostUIModel,
        updaterController: JanusUpdaterController,
        initialShowAddTarget: Bool = false
    ) {
        self.uiModel = uiModel
        self.updaterController = updaterController
        self.initialShowAddTarget = initialShowAddTarget
    }

    var body: some View {
        Form {
            hostStatusSection
            allowlistSection
            permissionsSection
            backgroundServiceSection
            updatesSection
            capabilitiesSection
        }
        .formStyle(.grouped)
        .frame(
            minWidth: JanusHostTokens.windowMinWidth,
            minHeight: JanusHostTokens.windowMinHeight
        )
        .onAppear {
            uiModel.refresh()
            if initialShowAddTarget && !appliedInitialSheet {
                appliedInitialSheet = true
                showingAddTargetSheet = true
            }
        }
        .onReceive(refreshTimer) { _ in
            uiModel.refresh()
        }
        .sheet(isPresented: $showingAddTargetSheet) {
            AddTargetSheet(uiModel: uiModel)
                .frame(
                    minWidth: JanusHostTokens.sheetMinWidth,
                    idealWidth: JanusHostTokens.sheetIdealWidth,
                    minHeight: JanusHostTokens.sheetMinHeight,
                    idealHeight: JanusHostTokens.sheetIdealHeight
                )
        }
    }

    // MARK: - Sections

    private var hostStatusSection: some View {
        Section("Host Status") {
            if let startupError = uiModel.startupError {
                LabeledContent("State") {
                    statusPill("Startup Error", color: .red)
                }
                Text(startupError)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
            } else if let health = uiModel.health {
                LabeledContent("Status") {
                    statusPill(
                        health.status == "ok" ? "Running" : "Degraded",
                        color: health.status == "ok" ? .green : .orange
                    )
                }
                LabeledContent("Host Version") {
                    Text(health.hostVersion)
                        .monospacedDigit()
                }
                LabeledContent("Policy Version") {
                    Text(health.policyVersion)
                        .font(.callout.monospaced())
                }
                LabeledContent("Uptime") {
                    Text("\(health.uptimeMs) ms")
                        .monospacedDigit()
                }
                LabeledContent("Open Breakers") {
                    Text(health.openBreakers.isEmpty ? "None" : health.openBreakers.joined(separator: ", "))
                        .foregroundStyle(health.openBreakers.isEmpty ? Color.secondary : Color.orange)
                }
                if let readiness = health.readiness {
                    LabeledContent("Session State", value: humanizeSessionState(readiness.sessionState))
                }
            } else {
                LabeledContent("Status", value: "Initializing")
            }

            HStack {
                Spacer()
                Button("Refresh Status") {
                    uiModel.refresh()
                }
            }
        }
    }

    private var allowlistSection: some View {
        Section("Allowlist & Policy") {
            LabeledContent("Allowlist Path") {
                Text(uiModel.allowlistPath)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.trailing)
                    .textSelection(.enabled)
            }

            LabeledContent("Policy Version") {
                Text(uiModel.activePolicyVersion)
                    .font(.callout.monospaced())
            }

            LabeledContent("Configured Targets") {
                Text("\(uiModel.activeTargets.count)")
                    .monospacedDigit()
            }

            LabeledContent("File Mode") {
                allowlistModeBadge
            }

            if let loadError = uiModel.allowlistStatus.loadError {
                Label(loadError, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            VStack(alignment: .leading, spacing: JanusHostTokens.spacingMD) {
                HStack(spacing: JanusHostTokens.spacingMD) {
                    Button("Create Starter Allowlist (0600)") {
                        uiModel.createStarterAllowlist()
                    }
                    .disabled(uiModel.allowlistStatus.exists)

                    Button("Add Target…") {
                        showingAddTargetSheet = true
                    }
                    .buttonStyle(.borderedProminent)
                }

                HStack(spacing: JanusHostTokens.spacingMD) {
                    Button("Reload Policy") {
                        uiModel.reloadPolicy()
                    }

                    Button("Reveal in Finder") {
                        uiModel.revealAllowlistInFinder()
                    }
                }
            }
            .padding(.vertical, JanusHostTokens.spacingXS)

            if let feedback = uiModel.policyFeedback {
                feedbackBanner(feedback)
            }

            if uiModel.activeTargets.isEmpty {
                VStack(alignment: .leading, spacing: JanusHostTokens.spacingXS) {
                    Text("No allowlisted targets configured (fail-closed).")
                        .font(.callout.weight(.medium))
                    Text("Create a 0600 starter allowlist or add a target app to authorize scoped capabilities.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, JanusHostTokens.spacingXS)
            } else {
                ForEach(uiModel.activeTargets, id: \.id) { target in
                    targetRow(target)
                }
            }
        }
    }

    private var permissionsSection: some View {
        Section("System Permissions") {
            permissionRow(
                title: "Accessibility",
                subtitle: "Required for window title inspection and AX tree reads.",
                badgeText: uiModel.axGranted ? "Granted" : "Required",
                badgeColor: uiModel.axGranted ? .green : .orange,
                anchor: "Privacy_Accessibility"
            )

            permissionRow(
                title: "Screen Recording",
                subtitle: "Quit & relaunch after granting",
                badgeText: uiModel.sckGranted ? "Granted" : "Required",
                badgeColor: uiModel.sckGranted ? .green : .orange,
                anchor: "Privacy_ScreenCapture"
            )

            permissionRow(
                title: "Automation (per-target)",
                subtitle: "Checked per target bundle on Apple Events queries.",
                badgeText: automationBadgeText,
                badgeColor: .secondary,
                anchor: "Privacy_Automation"
            )

            permissionRow(
                title: "PostEvent / Input Monitoring",
                subtitle: "VM-only gate (requires hypervisor or --enable-synthetic-input).",
                badgeText: postEventBadgeText,
                badgeColor: uiModel.postEventGranted ? .green : .secondary,
                anchor: "Privacy_ListenEvent"
            )
        }
    }

    private var backgroundServiceSection: some View {
        Section("Background Service (SMAppService)") {
            LabeledContent("LaunchAgent Status") {
                statusPill(uiModel.launchAgentDisplayStatus, color: agentStatusColor)
            }

            HStack(spacing: JanusHostTokens.spacingMD) {
                Button("Register") {
                    uiModel.registerAgent()
                }
                Button("Unregister") {
                    uiModel.unregisterAgent()
                }
                Spacer()
                Button("Open Login Items Settings") {
                    uiModel.openLoginItemsSettings()
                }
            }
            .padding(.vertical, JanusHostTokens.spacingXS)

            if let feedback = uiModel.agentFeedback {
                feedbackBanner(feedback)
            }
        }
    }

    private var updatesSection: some View {
        Section("Updates") {
            LabeledContent("Version") {
                Text(JanusVersion.current)
                    .monospacedDigit()
            }

            Toggle(
                "Automatically check for updates",
                isOn: Binding(
                    get: { updaterController.automaticallyChecksForUpdates },
                    set: { updaterController.setAutomaticallyChecksForUpdates($0) }
                )
            )
            .disabled(!updaterController.isUpdaterActive)

            if updaterController.isLaunchdManaged {
                Text("Running under launchd — automatic Sparkle checks are paused to avoid SMAppService conflicts.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if !updaterController.isUpdaterActive {
                Text("Automatic updates are active only inside a packaged JanusHost.app bundle.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Button("Check for Updates…") {
                updaterController.checkForUpdates()
            }
            .disabled(!updaterController.canCheckForUpdates)
        }
    }

    @ViewBuilder
    private var capabilitiesSection: some View {
        if let capabilities = uiModel.health?.readiness?.capabilities, !capabilities.isEmpty {
            Section("Capabilities") {
                ForEach(capabilities, id: \.name) { cap in
                    LabeledContent(cap.name) {
                        Text(humanizeCapabilityStatus(cap.status))
                            .foregroundStyle(capabilityColor(cap.status))
                    }
                }
            }
        }
    }

    // MARK: - Helpers

    private var allowlistModeBadge: some View {
        let status = uiModel.allowlistStatus
        if !status.exists {
            return statusPill("Not Created", color: .secondary)
        }
        if status.isSymlink {
            return statusPill("Symlink Forbidden", color: .red)
        }
        let label = status.modeString ?? "Unknown"
        return statusPill(label, color: status.isModeValid ? .green : .red)
    }

    private var automationBadgeText: String {
        let raw = uiModel.health?.readiness?.permissions["AppleEvents"] ?? "per_target"
        return raw == "per_target" ? "per-target" : humanizeCapabilityStatus(raw)
    }

    private var postEventBadgeText: String {
        if uiModel.postEventGranted {
            return "Granted"
        }
        return "Required"
    }

    private var agentStatusColor: Color {
        switch uiModel.agentReport.status {
        case "enabled":
            return .green
        case "requires_approval":
            return .orange
        case "not_registered", "not_found":
            return .secondary
        default:
            return .red
        }
    }

    private func targetRow(_ target: AllowlistTarget) -> some View {
        VStack(alignment: .leading, spacing: JanusHostTokens.spacingXS) {
            HStack {
                Text(target.id)
                    .font(.headline)
                Spacer()
                if target.allowSyntheticInput == true {
                    statusPill("Synthetic Input", color: .orange)
                }
            }

            Text(target.bundleIdentifier)
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)

            Text("Ops: \(target.allowedOperations.joined(separator: ", "))")
                .font(.caption2)
                .foregroundStyle(.secondary)

            if let roots = target.workspaceRoots, !roots.isEmpty {
                Text("Roots: \(roots.joined(separator: ", "))")
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, JanusHostTokens.spacingXS)
    }

    private func permissionRow(
        title: String,
        subtitle: String,
        badgeText: String,
        badgeColor: Color,
        anchor: String
    ) -> some View {
        HStack(alignment: .center, spacing: JanusHostTokens.spacingLG) {
            VStack(alignment: .leading, spacing: JanusHostTokens.spacingXS) {
                HStack(spacing: JanusHostTokens.spacingMD) {
                    Text(title)
                        .font(.body)
                    statusPill(badgeText, color: badgeColor)
                }
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            Button("Open System Settings…") {
                uiModel.openSystemSettings(anchor: anchor)
            }
        }
        .padding(.vertical, JanusHostTokens.spacingXS)
    }

    private func statusPill(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.caption.weight(.medium))
            .foregroundStyle(color)
            .padding(.horizontal, JanusHostTokens.badgePaddingHorizontal)
            .padding(.vertical, JanusHostTokens.badgePaddingVertical)
            .background(
                color.opacity(JanusHostTokens.badgeBackgroundOpacity),
                in: RoundedRectangle(cornerRadius: JanusHostTokens.badgeCornerRadius)
            )
    }

    private func feedbackBanner(_ feedback: HostUIModel.FeedbackMessage) -> some View {
        let color: Color = feedback.isError ? .red : .green
        let icon = feedback.isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill"
        return HStack(spacing: JanusHostTokens.spacingMD) {
            Label(feedback.text, systemImage: icon)
                .font(.caption)
                .foregroundStyle(color)
            Spacer(minLength: 0)
        }
        .padding(JanusHostTokens.bannerPadding)
        .background(
            color.opacity(JanusHostTokens.bannerBackgroundOpacity),
            in: RoundedRectangle(cornerRadius: JanusHostTokens.bannerCornerRadius)
        )
    }

    private func humanizeSessionState(_ raw: String) -> String {
        switch raw {
        case "unlocked_aqua":
            return "Unlocked Aqua"
        case "locked_aqua":
            return "Locked Aqua"
        case "gui_absent":
            return "GUI Absent"
        default:
            return raw.replacingOccurrences(of: "_", with: " ").capitalized
        }
    }

    private func humanizeCapabilityStatus(_ raw: String) -> String {
        switch raw {
        case "ready":
            return "Ready"
        case "permission_required":
            return "Permission Required"
        case "per_target":
            return "Per-target"
        case "degraded":
            return "Degraded"
        case "unavailable":
            return "Unavailable"
        case "expiring":
            return "Expiring"
        default:
            return raw.replacingOccurrences(of: "_", with: " ").capitalized
        }
    }

    private func capabilityColor(_ raw: String) -> Color {
        switch raw {
        case "ready":
            return .green
        case "degraded", "expiring":
            return .orange
        case "permission_required", "unavailable":
            return .secondary
        default:
            return .secondary
        }
    }
}

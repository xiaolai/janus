import Foundation
import JanusHostCore
import JanusPolicy
import JanusProtocol
import SwiftUI

private enum HostWorkspaceSheet: Identifiable {
    case addTarget
    case totpEnroll(HostUIModel.StagedTOTPEnrollment)

    var id: String {
        switch self {
        case .addTarget:
            return "addTarget"
        case .totpEnroll:
            return "totpEnroll"
        }
    }

    var minWidth: CGFloat {
        switch self {
        case .addTarget: JanusHostTokens.sheetMinWidth
        case .totpEnroll: JanusHostTokens.totpSheetMinWidth
        }
    }

    var idealWidth: CGFloat {
        switch self {
        case .addTarget: JanusHostTokens.sheetIdealWidth
        case .totpEnroll: JanusHostTokens.totpSheetIdealWidth
        }
    }

    var minHeight: CGFloat {
        switch self {
        case .addTarget: JanusHostTokens.sheetMinHeight
        case .totpEnroll: JanusHostTokens.totpSheetMinHeight
        }
    }

    var idealHeight: CGFloat {
        switch self {
        case .addTarget: JanusHostTokens.sheetIdealHeight
        case .totpEnroll: JanusHostTokens.totpSheetIdealHeight
        }
    }
}

struct HostWorkspaceView: View {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let uiModel: HostUIModel
    let updaterController: JanusUpdaterController
    let initialSection: JanusSidebarSection
    let initialShowAddTarget: Bool
    let initialShowTOTPEnroll: Bool

    @State private var selectedSection: JanusSidebarSection?
    @State private var activeSheet: HostWorkspaceSheet?
    @State private var appliedInitialState = false

    init(
        uiModel: HostUIModel,
        updaterController: JanusUpdaterController,
        initialSection: JanusSidebarSection = .overview,
        initialShowAddTarget: Bool = false,
        initialShowTOTPEnroll: Bool = false
    ) {
        self.uiModel = uiModel
        self.updaterController = updaterController
        self.initialSection = initialSection
        self.initialShowAddTarget = initialShowAddTarget
        self.initialShowTOTPEnroll = initialShowTOTPEnroll
        _selectedSection = State(initialValue: initialSection)
    }

    private var activeSection: JanusSidebarSection {
        selectedSection ?? .overview
    }

    var body: some View {
        NavigationSplitView {
            List(JanusSidebarSection.allCases, selection: $selectedSection) { section in
                Label(section.title, systemImage: section.systemImage)
                    .tag(section)
            }
            .navigationSplitViewColumnWidth(
                min: JanusHostTokens.sidebarMinWidth,
                ideal: JanusHostTokens.sidebarIdealWidth,
                max: JanusHostTokens.sidebarMaxWidth
            )
        } detail: {
            detailForm(for: activeSection)
                .navigationTitle(activeSection.title)
                .toolbar {
                    ToolbarItem(placement: .primaryAction) {
                        Button {
                            uiModel.refresh()
                            if activeSection == .tccCleaner {
                                uiModel.refreshTCCScan()
                            }
                        } label: {
                            Label("Refresh Status", systemImage: "arrow.clockwise")
                        }
                        .keyboardShortcut("r", modifiers: .command)
                        .accessibilityLabel("Refresh Status")
                    }

                    ToolbarItem(placement: .primaryAction) {
                        Button {
                            uiModel.reloadPolicy()
                        } label: {
                            Label("Reload Policy", systemImage: "arrow.triangle.2.circlepath")
                        }
                        .keyboardShortcut("r", modifiers: [.command, .shift])
                        .accessibilityLabel("Reload Policy")
                    }

                    ToolbarSpacer(.fixed, placement: .primaryAction)

                    ToolbarItem(placement: .primaryAction) {
                        addTargetButton(label: {
                            Label("Add Target…", systemImage: "plus")
                        })
                        .keyboardShortcut("n", modifiers: .command)
                        .accessibilityLabel("Add Target")
                    }
                }
        }
        .background(
            LiveRefreshTicker(
                uiModel: uiModel,
                isPaused: activeSheet != nil
            )
        )
        .frame(
            minWidth: JanusHostTokens.windowMinWidth,
            minHeight: JanusHostTokens.windowMinHeight
        )
        .onAppear {
            uiModel.refresh()
            if !appliedInitialState {
                appliedInitialState = true
                selectedSection = initialSection
                if initialSection == .tccCleaner {
                    uiModel.scanTCCIfNeeded()
                }
                if initialShowAddTarget {
                    presentAddTargetSheet()
                } else if initialShowTOTPEnroll {
                    presentTOTPEnrollSheet()
                }
            }
        }
        .onChange(of: selectedSection) { _, newSection in
            if newSection == .tccCleaner {
                uiModel.scanTCCIfNeeded()
            } else if newSection == .stepUpAuth {
                uiModel.refresh()
            }
        }
        .sheet(item: $activeSheet) { sheet in
            Group {
                switch sheet {
                case .addTarget:
                    AddTargetSheet(uiModel: uiModel)
                case .totpEnroll(let staged):
                    TOTPEnrollmentSheet(
                        uiModel: uiModel,
                        enrollment: staged
                    ) {
                        activeSheet = nil
                    }
                }
            }
            .frame(
                minWidth: sheet.minWidth,
                idealWidth: sheet.idealWidth,
                minHeight: sheet.minHeight,
                idealHeight: sheet.idealHeight
            )
        }
    }

    @ViewBuilder
    private func addTargetButton<LabelContent: View>(
        @ViewBuilder label: () -> LabelContent
    ) -> some View {
        if reduceTransparency {
            Button(action: presentAddTargetSheet, label: label)
                .buttonStyle(.borderedProminent)
        } else {
            Button(action: presentAddTargetSheet, label: label)
                .buttonStyle(.glassProminent)
        }
    }

    private func presentAddTargetSheet() {
        if reduceMotion {
            activeSheet = .addTarget
        } else {
            withAnimation(.snappy(duration: JanusHostTokens.motionDurationFast)) {
                activeSheet = .addTarget
            }
        }
    }

    private func presentTOTPEnrollSheet() {
        let staged = uiModel.prepareTOTPEnrollment()
        if reduceMotion {
            activeSheet = .totpEnroll(staged)
        } else {
            withAnimation(.snappy(duration: JanusHostTokens.motionDurationFast)) {
                activeSheet = .totpEnroll(staged)
            }
        }
    }

    @ViewBuilder
    private func detailForm(for section: JanusSidebarSection) -> some View {
        switch section {
        case .overview:
            Form {
                hostStatusSection
                capabilitiesSection
            }
            .formStyle(.grouped)
        case .allowlist:
            Form {
                allowlistConfigSection
                configuredTargetsSection
            }
            .formStyle(.grouped)
        case .permissions:
            Form {
                PermissionsSectionContent(uiModel: uiModel)
            }
            .formStyle(.grouped)
        case .tccCleaner:
            Form {
                TCCCleanerSectionContent(uiModel: uiModel) { targetSection in
                    selectedSection = targetSection
                }
            }
            .formStyle(.grouped)
        case .stepUpAuth:
            Form {
                StepUpAuthSectionContent(
                    uiModel: uiModel,
                    onRequestEnroll: presentTOTPEnrollSheet
                )
            }
            .formStyle(.grouped)
        case .service:
            Form {
                backgroundServiceSection
                UpdatesSectionContent(updaterController: updaterController)
            }
            .formStyle(.grouped)
        }
    }

    // MARK: - Overview Sections

    private var hostStatusSection: some View {
        Section("Host Status") {
            if let startupError = uiModel.startupError {
                LabeledContent("State") {
                    JanusStatusPill(text: "Startup Error", color: .red)
                }
                Text(startupError)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
            } else if let health = uiModel.health {
                LabeledContent("Status") {
                    JanusStatusPill(
                        text: health.status == "ok" ? "Running" : "Degraded",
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
                    LabeledContent("Session State", value: JanusCopyHelpers.humanizeSessionState(readiness.sessionState))
                }
                LabeledContent("Step-Up TOTP") {
                    JanusStatusPill(
                        text: health.totpEnrolled ? "Enrolled" : "Not Enrolled",
                        color: health.totpEnrolled ? .green : .secondary
                    )
                }
                LabeledContent("Elevation Leases") {
                    Text("\(health.activeElevationLeases) active")
                        .monospacedDigit()
                        .foregroundStyle(health.activeElevationLeases > 0 ? Color.orange : Color.secondary)
                }
            } else {
                LabeledContent("Status", value: "Initializing")
            }
        }
    }

    @ViewBuilder
    private var capabilitiesSection: some View {
        if let capabilities = uiModel.health?.readiness?.capabilities, !capabilities.isEmpty {
            Section("Capabilities") {
                ForEach(capabilities, id: \.name) { cap in
                    let display = capabilityDisplay(for: cap)
                    LabeledContent {
                        Text(display.text)
                            .foregroundStyle(display.color)
                    } label: {
                        HStack(alignment: .firstTextBaseline, spacing: JanusHostTokens.spacingMD) {
                            Text(JanusOperationDisplay.title(for: cap.name))
                            Text(cap.name)
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
    }

    private func capabilityDisplay(for cap: CapabilityStatus) -> (text: String, color: Color) {
        if cap.name == JanusOperation.tccReset && cap.status == "ready" {
            if uiModel.elevationStatus.lockedOut {
                return ("Locked Out", .red)
            }
            if uiModel.activeElevationLeaseCount > 0 {
                return ("Lease Active", .green)
            }
            if uiModel.elevationStatus.totpEnrolled {
                return ("Step-Up Ready", .green)
            }
            return ("Step-Up Required", .secondary)
        }
        return (
            JanusCopyHelpers.humanizeCapabilityStatus(cap.status),
            JanusCopyHelpers.capabilityColor(cap.status)
        )
    }

    // MARK: - Allowlist Sections

    private var allowlistConfigSection: some View {
        Section("Allowlist & Policy") {
            LabeledContent("Allowlist Path") {
                HStack(spacing: JanusHostTokens.spacingMD) {
                    Text(uiModel.allowlistPath)
                        .font(.callout.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                        .help(uiModel.allowlistPath)

                    Button("Reveal") {
                        uiModel.revealAllowlistInFinder()
                    }
                    .controlSize(.small)
                }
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
                JanusAllowlistModeBadge(status: uiModel.allowlistStatus)
            }

            if let loadError = uiModel.allowlistStatus.loadError {
                Label(loadError, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            HStack(spacing: JanusHostTokens.spacingMD) {
                if !uiModel.allowlistStatus.exists {
                    Button("Create Starter Allowlist (0600)") {
                        uiModel.createStarterAllowlist()
                    }
                }

                Button("Reload Policy") {
                    uiModel.reloadPolicy()
                }
            }
            .padding(.vertical, JanusHostTokens.spacingXS)

            if let feedback = uiModel.policyFeedback {
                JanusFeedbackRow(feedback: feedback)
            }
        }
    }

    private var configuredTargetsSection: some View {
        Section("Configured Targets") {
            if uiModel.activeTargets.isEmpty {
                ContentUnavailableView {
                    Label("No Allowlisted Targets", systemImage: "shield.slash")
                } description: {
                    Text("Janus runs fail-closed until you create a 0600 starter allowlist or add an authorized target app.")
                } actions: {
                    addTargetButton {
                        Text("Add Target…")
                    }
                }
                .padding(.vertical, JanusHostTokens.spacingMD)
            } else {
                ForEach(uiModel.activeTargets, id: \.id) { target in
                    targetRow(target)
                }
            }
        }
    }

    private func targetRow(_ target: AllowlistTarget) -> some View {
        VStack(alignment: .leading, spacing: JanusHostTokens.spacingXS) {
            HStack {
                Text(target.id)
                    .font(.headline)
                Spacer()
                if target.allowSyntheticInput == true {
                    JanusStatusPill(text: "Synthetic Input", color: .orange)
                }
            }

            Text(target.bundleIdentifier)
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)

            Text("Operations: \(target.allowedOperations.map(JanusOperationDisplay.title(for:)).joined(separator: ", "))")
                .font(.caption)
                .foregroundStyle(.secondary)

            if let roots = target.workspaceRoots, !roots.isEmpty {
                Text("Roots: \(roots.joined(separator: ", "))")
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, JanusHostTokens.spacingXS)
        .accessibilityElement(children: .combine)
    }

    // MARK: - Service Section

    private var backgroundServiceSection: some View {
        Section("Background Service (SMAppService)") {
            LabeledContent("LaunchAgent Status") {
                JanusStatusPill(
                    text: uiModel.launchAgentDisplayStatus,
                    color: JanusCopyHelpers.agentStatusColor(for: uiModel.agentReport.status)
                )
            }

            ViewThatFits(in: .horizontal) {
                HStack(spacing: JanusHostTokens.spacingMD) {
                    Button("Register") {
                        uiModel.registerAgent()
                    }
                    Button("Unregister") {
                        uiModel.unregisterAgent()
                    }
                    Spacer(minLength: 0)
                    Button("Open Login Items Settings") {
                        uiModel.openLoginItemsSettings()
                    }
                }
                VStack(alignment: .leading, spacing: JanusHostTokens.spacingMD) {
                    Button("Register") {
                        uiModel.registerAgent()
                    }
                    Button("Unregister") {
                        uiModel.unregisterAgent()
                    }
                    Button("Open Login Items Settings") {
                        uiModel.openLoginItemsSettings()
                    }
                }
            }
            .padding(.vertical, JanusHostTokens.spacingXS)

            if let feedback = uiModel.agentFeedback {
                JanusFeedbackRow(feedback: feedback)
            }
        }
    }
}

// MARK: - Compact Tabbed Settings Scene

struct SettingsView: View {
    let uiModel: HostUIModel
    let updaterController: JanusUpdaterController

    var body: some View {
        TabView {
            Tab("General", systemImage: "gearshape") {
                Form {
                    Section("Host & Policy") {
                        LabeledContent("Host Status") {
                            Text(uiModel.menuBarStatusText)
                                .foregroundStyle(uiModel.startupError == nil ? Color.primary : Color.red)
                        }
                        LabeledContent("Policy Version") {
                            Text(uiModel.activePolicyVersion)
                                .font(.callout.monospaced())
                        }
                        LabeledContent("LaunchAgent") {
                            JanusStatusPill(
                                text: uiModel.launchAgentDisplayStatus,
                                color: JanusCopyHelpers.agentStatusColor(for: uiModel.agentReport.status)
                            )
                        }
                        LabeledContent("Allowlist Path") {
                            Text(uiModel.allowlistPath)
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .textSelection(.enabled)
                                .help(uiModel.allowlistPath)
                        }
                    }
                }
                .formStyle(.grouped)
            }

            Tab("Permissions", systemImage: "hand.raised") {
                Form {
                    PermissionsSectionContent(uiModel: uiModel)
                }
                .formStyle(.grouped)
            }

            Tab("Updates", systemImage: "arrow.triangle.2.circlepath") {
                Form {
                    UpdatesSectionContent(updaterController: updaterController)
                }
                .formStyle(.grouped)
            }
        }
        .frame(
            width: JanusHostTokens.settingsCompactWidth,
            height: JanusHostTokens.settingsCompactHeight
        )
        .onAppear {
            uiModel.refresh()
        }
    }
}

// MARK: - Isolated 2s Leaf Refresh Ticker

private struct LiveRefreshTicker: View {
    let uiModel: HostUIModel
    let isPaused: Bool

    var body: some View {
        TimelineView(.periodic(from: .now, by: JanusHostTokens.refreshIntervalSeconds)) { context in
            Color.clear
                .allowsHitTesting(false)
                .accessibilityHidden(true)
                .onChange(of: context.date) { _, _ in
                    guard !isPaused else { return }
                    uiModel.refresh()
                }
        }
    }
}

// MARK: - Shared Sections & Components

private struct PermissionsSectionContent: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.openURL) private var openURL
    let uiModel: HostUIModel

    private var automationBadgeText: String {
        let raw = uiModel.health?.readiness?.permissions["AppleEvents"] ?? "per_target"
        return raw == "per_target" ? "Per-Target" : JanusCopyHelpers.humanizeCapabilityStatus(raw)
    }

    private var postEventBadgeText: String {
        uiModel.postEventGranted ? "Granted" : "Required"
    }

    var body: some View {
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
                subtitle: "Quit and relaunch after granting.",
                badgeText: uiModel.sckGranted ? "Granted" : "Required",
                badgeColor: uiModel.sckGranted ? .green : .orange,
                anchor: "Privacy_ScreenCapture"
            )

            permissionRow(
                title: "Automation (Per-Target)",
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

            permissionRow(
                title: "Full Disk Access (Optional)",
                subtitle: "Optional read-only scan of user and system TCC databases (SIP-safe).",
                badgeText: uiModel.fdaGranted ? "Granted" : "Not Granted",
                badgeColor: uiModel.fdaGranted ? .green : .secondary,
                anchor: "Privacy_AllFiles"
            )
        }
    }

    @ViewBuilder
    private func permissionRow(
        title: String,
        subtitle: String,
        badgeText: String,
        badgeColor: Color,
        anchor: String
    ) -> some View {
        if dynamicTypeSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: JanusHostTokens.spacingMD) {
                permissionLabel(title: title, subtitle: subtitle, badgeText: badgeText, badgeColor: badgeColor)
                openSettingsButton(anchor: anchor)
            }
            .padding(.vertical, JanusHostTokens.spacingXS)
        } else {
            HStack(alignment: .center, spacing: JanusHostTokens.spacingLG) {
                permissionLabel(title: title, subtitle: subtitle, badgeText: badgeText, badgeColor: badgeColor)
                    .frame(maxWidth: .infinity, alignment: .leading)
                openSettingsButton(anchor: anchor)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .padding(.vertical, JanusHostTokens.spacingXS)
        }
    }

    private func openSettingsButton(anchor: String) -> some View {
        Button("Open System Settings…") {
            if let url = HostUIModel.systemSettingsURL(anchor: anchor) {
                openURL(url)
            }
        }
    }

    private func permissionLabel(
        title: String,
        subtitle: String,
        badgeText: String,
        badgeColor: Color
    ) -> some View {
        VStack(alignment: .leading, spacing: JanusHostTokens.spacingXS) {
            HStack(spacing: JanusHostTokens.spacingMD) {
                Text(title)
                    .font(.body)
                JanusStatusPill(text: badgeText, color: badgeColor)
            }
            Text(subtitle)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }
}

private struct UpdatesSectionContent: View {
    let updaterController: JanusUpdaterController

    var body: some View {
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
}

private struct JanusAllowlistModeBadge: View {
    let status: AllowlistFileStore.FileStatus

    var body: some View {
        if !status.exists {
            JanusStatusPill(text: "Not Created", color: .secondary)
        } else if status.isSymlink {
            JanusStatusPill(text: "Symlink Forbidden", color: .red)
        } else {
            let label = status.modeString ?? "Unknown"
            JanusStatusPill(text: label, color: status.isModeValid ? .green : .red)
        }
    }
}

struct JanusStatusPill: View {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    let text: String
    let color: Color

    var body: some View {
        Text(text)
            .font(.caption.weight(.medium))
            .foregroundStyle(color)
            .padding(.horizontal, JanusHostTokens.badgePaddingHorizontal)
            .padding(.vertical, JanusHostTokens.badgePaddingVertical)
            .background(
                color.opacity(
                    reduceTransparency
                        ? JanusHostTokens.badgeReduceTransparencyOpacity
                        : JanusHostTokens.badgeBackgroundOpacity
                ),
                in: Capsule()
            )
            .overlay {
                if reduceTransparency {
                    Capsule()
                        .strokeBorder(color.opacity(JanusHostTokens.badgeStrokeOpacity), lineWidth: 1)
                }
            }
    }
}

struct JanusFeedbackRow: View {
    let feedback: HostUIModel.FeedbackMessage

    var body: some View {
        let color: Color = feedback.isError ? .red : .green
        let icon = feedback.isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill"
        Label(feedback.text, systemImage: icon)
            .font(.callout)
            .foregroundStyle(color)
    }
}

private enum JanusCopyHelpers {
    static func humanizeSessionState(_ raw: String) -> String {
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

    static func humanizeCapabilityStatus(_ raw: String) -> String {
        switch raw {
        case "ready":
            return "Ready"
        case "permission_required":
            return "Permission Required"
        case "per_target":
            return "Per-Target"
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

    static func capabilityColor(_ raw: String) -> Color {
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

    static func agentStatusColor(for status: String) -> Color {
        switch status {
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
}

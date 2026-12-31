import Foundation
import JanusCapabilityTCC
import JanusHostCore
import JanusProtocol
import SwiftUI

enum TCCEntryFilter: String, CaseIterable, Identifiable {
    case all
    case orphan
    case signatureDrift
    case adhocEphemeral
    case active

    var id: String { rawValue }

    var title: String {
        switch self {
        case .all:
            return "All"
        case .orphan:
            return "Orphans"
        case .signatureDrift:
            return "Signature Drift"
        case .adhocEphemeral:
            return "Ad-hoc Ephemeral"
        case .active:
            return "Active"
        }
    }

    func matches(_ classification: String) -> Bool {
        switch self {
        case .all:
            return true
        case .orphan:
            return classification == "orphan"
        case .signatureDrift:
            return classification == "signature_drift"
        case .adhocEphemeral:
            return classification == "adhoc_ephemeral"
        case .active:
            return classification == "active"
        }
    }
}

private struct TCCEntryRowItem: Identifiable {
    let id: String
    let entry: TCCEntry
}

struct TCCCleanerSectionContent: View {
    @Environment(\.openURL) private var openURL
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    let uiModel: HostUIModel
    let onSelectSection: (JanusSidebarSection) -> Void

    @State private var selectedFilter: TCCEntryFilter = .all
    @State private var pendingResetEntry: TCCEntry?
    @State private var showingResetConfirmation = false
    @State private var itemAwaitingTOTP: TCCEntryRowItem?

    var body: some View {
        if !uiModel.canScanTCC {
            fdaRequiredSection
        } else {
            summarySection
            entriesSection
        }
    }

    private var fdaRequiredSection: some View {
        Section {
            ContentUnavailableView {
                Label("Full Disk Access Optional", systemImage: "lock.doc")
            } description: {
                Text("Grant optional Full Disk Access to scan user and system TCC databases for orphaned entries, signature drift, and ad-hoc permissions. SIP-safe · Read-only scan.")
            } actions: {
                openPrivacyAllFilesButton
            }
            .padding(.vertical, JanusHostTokens.spacingLG)
        }
    }

    @ViewBuilder
    private var openPrivacyAllFilesButton: some View {
        if reduceTransparency {
            Button("Open Full Disk Access Settings…") {
                if let url = HostUIModel.systemSettingsURL(anchor: "Privacy_AllFiles") {
                    openURL(url)
                }
            }
            .buttonStyle(.borderedProminent)
        } else {
            Button("Open Full Disk Access Settings…") {
                if let url = HostUIModel.systemSettingsURL(anchor: "Privacy_AllFiles") {
                    openURL(url)
                }
            }
            .buttonStyle(.glassProminent)
        }
    }

    private var summarySection: some View {
        Section("TCC Database Scan") {
            LabeledContent("Scan Mode") {
                HStack(spacing: JanusHostTokens.spacingMD) {
                    Text("SIP-safe · Read-only scan")
                        .foregroundStyle(.secondary)
                    if uiModel.isTCCFixtureMode {
                        JanusStatusPill(text: "Fixture Mode", color: .indigo)
                    }
                }
            }

            if let result = uiModel.tccInspectResult {
                LabeledContent("Databases Read") {
                    Text(result.databasesRead.isEmpty ? "None" : result.databasesRead.map(\.capitalized).joined(separator: ", "))
                        .foregroundStyle(.secondary)
                }

                if !result.skippedDatabases.isEmpty {
                    LabeledContent("Skipped Databases") {
                        Text(result.skippedDatabases.joined(separator: ", "))
                            .font(.caption.monospaced())
                            .foregroundStyle(.orange)
                    }
                }

                LabeledContent("Total Entries") {
                    Text("\(result.totalEntries)")
                        .monospacedDigit()
                }

                LabeledContent("Orphans") {
                    Text("\(result.counts["orphan"] ?? 0)")
                        .monospacedDigit()
                        .foregroundStyle((result.counts["orphan"] ?? 0) > 0 ? Color.red : Color.secondary)
                }

                LabeledContent("Signature Drift") {
                    Text("\(result.counts["signature_drift"] ?? 0)")
                        .monospacedDigit()
                        .foregroundStyle((result.counts["signature_drift"] ?? 0) > 0 ? Color.orange : Color.secondary)
                }

                LabeledContent("Ad-hoc Ephemeral") {
                    Text("\(result.counts["adhoc_ephemeral"] ?? 0)")
                        .monospacedDigit()
                        .foregroundStyle((result.counts["adhoc_ephemeral"] ?? 0) > 0 ? Color.indigo : Color.secondary)
                }

                LabeledContent("Active") {
                    Text("\(result.counts["active"] ?? 0)")
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
            }

            Picker("Filter", selection: $selectedFilter) {
                ForEach(TCCEntryFilter.allCases) { filter in
                    Text(filter.title).tag(filter)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(.vertical, JanusHostTokens.spacingXS)

            if let feedback = uiModel.tccFeedback {
                JanusFeedbackRow(feedback: feedback)
            }
        }
        .confirmationDialog(
            "Reset TCC Permission?",
            isPresented: $showingResetConfirmation,
            presenting: pendingResetEntry
        ) { entry in
            resetConfirmationActions(for: entry)
        } message: { entry in
            resetConfirmationMessage(for: entry)
        }
    }

    private var entriesSection: some View {
        Section("TCC Entries") {
            let items = filteredEntryItems
            if uiModel.isScanningTCC && uiModel.tccInspectResult == nil {
                HStack(spacing: JanusHostTokens.spacingMD) {
                    ProgressView()
                    Text("Scanning TCC databases…")
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, JanusHostTokens.spacingSM)
            } else if items.isEmpty {
                if let result = uiModel.tccInspectResult,
                   result.databasesRead.isEmpty && !result.skippedDatabases.isEmpty {
                    ContentUnavailableView {
                        Label("Unable to Read TCC Database", systemImage: "exclamationmark.triangle")
                    } description: {
                        Text("Could not open any TCC database (\(result.skippedDatabases.joined(separator: ", "))).")
                    }
                    .padding(.vertical, JanusHostTokens.spacingMD)
                } else {
                    ContentUnavailableView {
                        Label("No Matching Entries", systemImage: "checkmark.shield")
                    } description: {
                        Text(
                            selectedFilter == .all
                                ? "No TCC access entries were found in the scanned databases."
                                : "No entries match the \(selectedFilter.title) filter."
                        )
                    }
                    .padding(.vertical, JanusHostTokens.spacingMD)
                }
            } else {
                ForEach(items) { item in
                    entryRow(item.entry)
                }
            }
        }
        .sheet(item: $itemAwaitingTOTP) { item in
            StepUpTOTPResetSheet(uiModel: uiModel, entry: item.entry)
                .frame(
                    minWidth: JanusHostTokens.stepUpVerifySheetMinWidth,
                    idealWidth: JanusHostTokens.stepUpVerifySheetIdealWidth,
                    minHeight: JanusHostTokens.stepUpVerifySheetMinHeight,
                    idealHeight: JanusHostTokens.stepUpVerifySheetIdealHeight
                )
        }
    }

    private var filteredEntryItems: [TCCEntryRowItem] {
        guard let entries = uiModel.tccInspectResult?.entries else {
            return []
        }
        return entries.enumerated().compactMap { idx, entry in
            guard selectedFilter.matches(entry.classification) else {
                return nil
            }
            let key = "\(idx)::\(entry.scope)::\(entry.service)::\(entry.client)"
            return TCCEntryRowItem(id: key, entry: entry)
        }
    }

    @ViewBuilder
    private func entryRow(_ entry: TCCEntry) -> some View {
        if dynamicTypeSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: JanusHostTokens.spacingMD) {
                entryMetadata(entry)
                entryActionButton(entry)
            }
            .padding(.vertical, JanusHostTokens.spacingXS)
        } else {
            HStack(alignment: .center, spacing: JanusHostTokens.spacingLG) {
                entryMetadata(entry)
                    .frame(maxWidth: .infinity, alignment: .leading)
                entryActionButton(entry)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .padding(.vertical, JanusHostTokens.spacingXS)
        }
    }

    private func entryMetadata(_ entry: TCCEntry) -> some View {
        VStack(alignment: .leading, spacing: JanusHostTokens.spacingXS) {
            HStack(spacing: JanusHostTokens.spacingMD) {
                Text(TCCCleanerDisplay.humanizeService(entry.service))
                    .font(.headline)
                JanusStatusPill(
                    text: TCCCleanerDisplay.humanizeClassification(entry.classification),
                    color: TCCCleanerDisplay.classificationColor(entry.classification)
                )
                JanusStatusPill(
                    text: entry.scope.capitalized,
                    color: .secondary
                )
            }

            Text(entry.client)
                .font(.caption.monospaced())
                .foregroundStyle(.primary)
                .textSelection(.enabled)

            HStack(spacing: JanusHostTokens.spacingMD) {
                Text(entry.service)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                Text(TCCCleanerDisplay.humanizeReason(entry.reason))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private func entryActionButton(_ entry: TCCEntry) -> some View {
        if entry.resetSupported {
            Button("Reset") {
                uiModel.refreshElevationState()
                pendingResetEntry = entry
                showingResetConfirmation = true
            }
            .disabled(uiModel.isResettingTCC)
        } else {
            Button("Open System Settings") {
                let rawURL = entry.settingsPaneURL ?? TCCServiceAllowlist.defaultSettingsPaneURL
                if let url = URL(string: rawURL) {
                    openURL(url)
                }
            }
        }
    }

    @ViewBuilder
    private func resetConfirmationActions(for entry: TCCEntry) -> some View {
        if !uiModel.elevationStatus.totpEnrolled {
            Button("Open Step-Up Auth") {
                onSelectSection(.stepUpAuth)
            }
            Button("Cancel", role: .cancel) {}
        } else if uiModel.elevationStatus.lockedOut {
            Button("OK", role: .cancel) {}
        } else if uiModel.hasActiveTCCResetLease {
            if uiModel.isTCCFixtureMode {
                Button("Verify Preview") {
                    Task {
                        if let err = await uiModel.performTCCReset(entry: entry, totpCode: nil) {
                            uiModel.tccFeedback = HostUIModel.FeedbackMessage(text: err, isError: true)
                        }
                    }
                }
            } else {
                Button("Reset Permission", role: .destructive) {
                    Task {
                        if let err = await uiModel.performTCCReset(entry: entry, totpCode: nil) {
                            uiModel.tccFeedback = HostUIModel.FeedbackMessage(text: err, isError: true)
                        }
                    }
                }
            }
            Button("Cancel", role: .cancel) {}
        } else {
            Button(uiModel.isTCCFixtureMode ? "Verify TOTP & Preview…" : "Verify TOTP & Reset…") {
                itemAwaitingTOTP = TCCEntryRowItem(
                    id: "\(entry.scope)::\(entry.service)::\(entry.client)::\(entry.clientType)",
                    entry: entry
                )
            }
            Button("Cancel", role: .cancel) {}
        }
    }

    private func resetConfirmationMessage(for entry: TCCEntry) -> Text {
        let serviceLabel = TCCCleanerDisplay.humanizeService(entry.service)
        if !uiModel.elevationStatus.totpEnrolled {
            return Text("Step-up TOTP authentication is not enrolled yet. Enroll TOTP in Step-Up Auth before resetting \(serviceLabel) for \(entry.client).")
        }
        if uiModel.elevationStatus.lockedOut {
            return Text("Step-Up Auth is locked out for \(uiModel.elevationStatus.lockoutRemainingSeconds)s after repeated failed attempts.")
        }
        if uiModel.hasActiveTCCResetLease {
            if uiModel.isTCCFixtureMode {
                return Text("Fixture mode is a read-only preview. Verify step-up authorization for \(serviceLabel) (\(entry.client)) using your active elevation lease without modifying your host TCC database.")
            }
            return Text("Reset \(serviceLabel) for \(entry.client) using your active elevation lease? This runs single-target /usr/bin/tccutil reset.")
        }
        if uiModel.isTCCFixtureMode {
            return Text("Fixture mode is a read-only preview. Verifying step-up authorization for \(serviceLabel) (\(entry.client)) requires an active elevation lease or a 6-digit TOTP verification code.")
        }
        return Text("Resetting \(serviceLabel) for \(entry.client) requires an active elevation lease or a 6-digit TOTP verification code.")
    }
}

private struct StepUpTOTPResetSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    let uiModel: HostUIModel
    let entry: TCCEntry

    @State private var totpCode: String = ""
    @State private var errorMessage: String?
    @State private var isSubmitting = false

    private var trimmedCode: String {
        totpCode.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(uiModel.isTCCFixtureMode ? "Authorize Fixture Preview" : "Authorize Single-Target TCC Reset")
                .font(.headline)
                .padding(.horizontal, JanusHostTokens.spacingXXL)
                .padding(.top, JanusHostTokens.spacingXL)
                .padding(.bottom, JanusHostTokens.spacingSM)

            Form {
                Section("Target") {
                    LabeledContent("Service", value: TCCCleanerDisplay.humanizeService(entry.service))
                    LabeledContent("Bundle ID") {
                        Text(entry.client)
                            .font(.callout.monospaced())
                    }
                }

                Section("Step-Up Verification") {
                    TextField("6-digit TOTP code", text: $totpCode, prompt: Text("123456"))
                        .monospacedDigit()
                    Text(
                        uiModel.isTCCFixtureMode
                            ? "Enter a 6-digit code from your authenticator app to verify step-up authorization in fixture preview mode (host TCC.db unchanged)."
                            : "Enter a 6-digit code from your authenticator app to authorize `/usr/bin/tccutil reset` for this single bundle ID."
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                }

                if let errorMessage {
                    Section {
                        Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                            .font(.callout)
                            .foregroundStyle(.red)
                    }
                }
            }
            .formStyle(.grouped)
        }
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
            }
            ToolbarItem(placement: .confirmationAction) {
                confirmButton
            }
        }
        .frame(
            minWidth: JanusHostTokens.stepUpVerifySheetMinWidth,
            idealWidth: JanusHostTokens.stepUpVerifySheetIdealWidth,
            minHeight: JanusHostTokens.stepUpVerifySheetMinHeight,
            idealHeight: JanusHostTokens.stepUpVerifySheetIdealHeight
        )
    }

    @ViewBuilder
    private var confirmButton: some View {
        let label = uiModel.isTCCFixtureMode ? "Verify & Preview" : "Verify & Reset"
        if reduceTransparency {
            Button(label) {
                submitReset()
            }
            .buttonStyle(.borderedProminent)
            .keyboardShortcut(.defaultAction)
            .disabled(isSubmitting || !TOTPEngine.isValidCodeFormat(trimmedCode))
        } else {
            Button(label) {
                submitReset()
            }
            .buttonStyle(.glassProminent)
            .keyboardShortcut(.defaultAction)
            .disabled(isSubmitting || !TOTPEngine.isValidCodeFormat(trimmedCode))
        }
    }

    private func submitReset() {
        isSubmitting = true
        errorMessage = nil
        let submittedCode = trimmedCode
        Task {
            let err = await uiModel.performTCCReset(entry: entry, totpCode: submittedCode)
            isSubmitting = false
            if let err {
                errorMessage = err
            } else {
                dismiss()
            }
        }
    }
}

enum TCCCleanerDisplay {
    static func humanizeService(_ raw: String) -> String {
        if let info = TCCServiceAllowlist.lookup(raw) {
            switch info.tccutilName {
            case "Accessibility":
                return "Accessibility"
            case "ScreenCapture":
                return "Screen Recording"
            case "ListenEvent":
                return "Input Monitoring"
            case "PostEvent":
                return "PostEvent"
            case "AppleEvents":
                return "Automation"
            case "SystemPolicyAllFiles":
                return "Full Disk Access"
            case "SystemPolicyDesktopFolder":
                return "Desktop Folder"
            case "SystemPolicyDocumentsFolder":
                return "Documents Folder"
            case "SystemPolicyDownloadsFolder":
                return "Downloads Folder"
            case "SystemPolicyNetworkVolumes":
                return "Network Volumes"
            case "SystemPolicyRemovableVolumes":
                return "Removable Volumes"
            case "SystemPolicyAppBundles":
                return "App Management"
            case "SystemPolicyDeveloperFiles":
                return "Developer Files"
            case "DeveloperTool":
                return "Developer Tools"
            case "SpeechRecognition":
                return "Speech Recognition"
            case "MediaLibrary":
                return "Media Library"
            case "BluetoothAlways":
                return "Bluetooth"
            case "ContactsFull":
                return "Contacts (Full)"
            case "ContactsLimited":
                return "Contacts (Limited)"
            default:
                return info.tccutilName
            }
        }
        return raw.replacingOccurrences(of: "kTCCService", with: "")
    }

    static func humanizeClassification(_ raw: String) -> String {
        switch raw {
        case "orphan":
            return "Orphan"
        case "signature_drift":
            return "Signature Drift"
        case "adhoc_ephemeral":
            return "Ad-hoc Ephemeral"
        case "active":
            return "Active"
        default:
            return raw.replacingOccurrences(of: "_", with: " ").capitalized
        }
    }

    static func classificationColor(_ raw: String) -> Color {
        switch raw {
        case "orphan":
            return .red
        case "signature_drift":
            return .orange
        case "adhoc_ephemeral":
            return .indigo
        case "active":
            return .green
        default:
            return .secondary
        }
    }

    static func humanizeReason(_ raw: String) -> String {
        switch raw {
        case "bundle_missing":
            return "App bundle not found"
        case "path_missing":
            return "Binary path not found"
        case "adhoc_cdhash_only":
            return "Ad-hoc cdhash signature"
        case "adhoc_cdhash_mismatch":
            return "Ad-hoc cdhash mismatch"
        case "requirement_mismatch":
            return "Code requirement mismatch"
        case "code_object_unavailable":
            return "Code signature unreadable"
        case "ok":
            return "Code requirement valid"
        case "no_csreq":
            return "No stored requirement"
        default:
            return raw.replacingOccurrences(of: "_", with: " ").capitalized
        }
    }
}

import AppKit
import CoreImage
import Foundation
import JanusHostCore
import JanusProtocol
import SwiftUI

struct StepUpAuthSectionContent: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    let uiModel: HostUIModel
    let onRequestEnroll: () -> Void

    @State private var showingReenrollConfirm = false
    @State private var showingUnenrollConfirm = false
    @State private var showingGrantLeaseSheet = false

    var body: some View {
        totpStatusSection
        activeLeasesSection
    }

    private var totpStatusSection: some View {
        Section("TOTP Step-Up Authentication") {
            LabeledContent("Enrollment Status") {
                JanusStatusPill(
                    text: uiModel.elevationStatus.totpEnrolled ? "Enrolled" : "Not Enrolled",
                    color: uiModel.elevationStatus.totpEnrolled ? .green : .secondary
                )
            }

            if uiModel.elevationStatus.lockedOut {
                LabeledContent("Lockout Status") {
                    JanusStatusPill(
                        text: "Locked Out · \(uiModel.elevationStatus.lockoutRemainingSeconds)s",
                        color: .red
                    )
                }
            }

            Text("RFC 6238 SHA-1 TOTP secrets are stored in your login Keychain with binary-restricted ACLs (`com.lixiaolai.janus.totp`). Step-up verification is required for single-target TCC resets.")
                .font(.caption)
                .foregroundStyle(.secondary)

            ViewThatFits(in: .horizontal) {
                HStack(spacing: JanusHostTokens.spacingMD) {
                    enrollmentButtons
                }
                VStack(alignment: .leading, spacing: JanusHostTokens.spacingMD) {
                    enrollmentButtons
                }
            }
            .padding(.vertical, JanusHostTokens.spacingXS)

            if let feedback = uiModel.elevationFeedback {
                JanusFeedbackRow(feedback: feedback)
            }
        }
        .background(
            Color.clear
                .allowsHitTesting(false)
                .accessibilityHidden(true)
                .confirmationDialog(
                    "Remove TOTP Enrollment?",
                    isPresented: $showingUnenrollConfirm
                ) {
                    Button("Remove Enrollment", role: .destructive) {
                        uiModel.unenrollTOTP()
                    }
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text("Removing TOTP enrollment deletes the Keychain secret and immediately revokes all active elevation leases.")
                }
        )
        .confirmationDialog(
            "Replace TOTP Enrollment?",
            isPresented: $showingReenrollConfirm
        ) {
            Button("Continue to Re-enroll…") {
                onRequestEnroll()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Generating and confirming a new TOTP secret will replace the existing Keychain seed and revoke active elevation leases once confirmed.")
        }
    }

    @ViewBuilder
    private var enrollmentButtons: some View {
        if !uiModel.elevationStatus.totpEnrolled {
            primaryEnrollButton
        } else {
            Button("Re-enroll TOTP…") {
                showingReenrollConfirm = true
            }
            Button("Remove Enrollment", role: .destructive) {
                showingUnenrollConfirm = true
            }
            Spacer(minLength: 0)
            Button("Grant Elevation Lease…") {
                showingGrantLeaseSheet = true
            }
            .disabled(uiModel.elevationStatus.lockedOut)
        }
    }

    @ViewBuilder
    private var primaryEnrollButton: some View {
        if reduceTransparency {
            Button("Enroll TOTP…", action: onRequestEnroll)
                .buttonStyle(.borderedProminent)
        } else {
            Button("Enroll TOTP…", action: onRequestEnroll)
                .buttonStyle(.glassProminent)
        }
    }

    private var activeLeasesSection: some View {
        Section("Active Elevation Leases") {
            let leases = uiModel.elevationStatus.activeLeases
            LabeledContent("Active Leases") {
                Text("\(leases.count)")
                    .monospacedDigit()
            }

            if leases.isEmpty {
                ContentUnavailableView {
                    Label("No Active Elevation Leases", systemImage: "lock.shield")
                } description: {
                    Text("Grant a short-lived lease (60–900 seconds) with a 6-digit TOTP code to authorize single-target TCC resets.")
                }
                .padding(.vertical, JanusHostTokens.spacingMD)
            } else {
                ForEach(leases) { lease in
                    leaseRow(lease)
                }

                Button("Revoke All Leases", role: .destructive) {
                    uiModel.revokeAllLeases()
                }
                .padding(.vertical, JanusHostTokens.spacingXS)
            }
        }
        .sheet(isPresented: $showingGrantLeaseSheet) {
            GrantElevationLeaseSheet(uiModel: uiModel)
                .frame(
                    minWidth: JanusHostTokens.stepUpVerifySheetMinWidth,
                    idealWidth: JanusHostTokens.stepUpVerifySheetIdealWidth,
                    minHeight: JanusHostTokens.stepUpVerifySheetMinHeight,
                    idealHeight: JanusHostTokens.stepUpVerifySheetIdealHeight
                )
        }
    }

    @ViewBuilder
    private func leaseRow(_ lease: ElevationLeaseSummary) -> some View {
        if dynamicTypeSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: JanusHostTokens.spacingMD) {
                leaseMetadata(lease)
                Button("Revoke", role: .destructive) {
                    uiModel.revokeLease(id: lease.leaseId)
                }
            }
            .padding(.vertical, JanusHostTokens.spacingXS)
        } else {
            HStack(alignment: .center, spacing: JanusHostTokens.spacingLG) {
                leaseMetadata(lease)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button("Revoke", role: .destructive) {
                    uiModel.revokeLease(id: lease.leaseId)
                }
                .fixedSize(horizontal: true, vertical: false)
            }
            .padding(.vertical, JanusHostTokens.spacingXS)
        }
    }

    private func leaseMetadata(_ lease: ElevationLeaseSummary) -> some View {
        VStack(alignment: .leading, spacing: JanusHostTokens.spacingXS) {
            HStack(spacing: JanusHostTokens.spacingMD) {
                Text(JanusOperationDisplay.title(for: lease.scope))
                    .font(.headline)
                JanusStatusPill(
                    text: "\(lease.remainingSeconds)s remaining",
                    color: .orange
                )
            }

            Text("Scope: \(lease.scope)")
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)

            Text("Expires: \(lease.expiresAt)")
                .font(.caption2.monospaced())
                .foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }
}

struct TOTPEnrollmentSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    let uiModel: HostUIModel
    let enrollment: HostUIModel.StagedTOTPEnrollment
    let onFinish: () -> Void

    @State private var isSecretRevealed = false
    @State private var didCopySecret = false
    @State private var verificationCode = ""
    @State private var errorMessage: String?

    private var trimmedCode: String {
        verificationCode.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Enroll Step-Up TOTP")
                .font(.headline)
                .padding(.horizontal, JanusHostTokens.spacingXXL)
                .padding(.top, JanusHostTokens.spacingXL)
                .padding(.bottom, JanusHostTokens.spacingSM)

            Form {
                Section("Scan QR Code") {
                    HStack {
                        Spacer()
                        qrCodeView
                        Spacer()
                    }
                    .padding(.vertical, JanusHostTokens.spacingXS)

                    Text("Scan this code with your authenticator app (6 digits · 30s · SHA-1).")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Section("Manual Setup Key") {
                    HStack(spacing: JanusHostTokens.spacingLG) {
                        Group {
                            if isSecretRevealed {
                                TextField("Manual Secret", text: .constant(enrollment.secretBase32))
                                    .font(.callout.monospaced())
                                    .textSelection(.enabled)
                            } else {
                                SecureField("Manual Secret", text: .constant(enrollment.secretBase32))
                                    .disabled(true)
                            }
                        }
                        .padding(.trailing, JanusHostTokens.spacingSM)

                        Button {
                            isSecretRevealed.toggle()
                        } label: {
                            Image(systemName: isSecretRevealed ? "eye.slash" : "eye")
                        }
                        .accessibilityLabel(isSecretRevealed ? "Hide Manual Secret" : "Reveal Manual Secret")
                        .help(isSecretRevealed ? "Hide Manual Secret" : "Reveal Manual Secret")

                        Button {
                            copyManualSecret()
                        } label: {
                            Label(didCopySecret ? "Copied" : "Copy", systemImage: didCopySecret ? "checkmark" : "doc.on.doc")
                        }
                        .accessibilityLabel("Copy Manual Secret")
                        .help("Copy Manual Secret")
                    }

                    Label(
                        "Locked in your login Keychain (`com.lixiaolai.janus.totp`) with binary-restricted ACLs so only signed JanusHost can read it.",
                        systemImage: "lock.shield"
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                }

                Section("Verify Enrollment") {
                    TextField("6-digit verification code", text: $verificationCode, prompt: Text("123456"))
                        .monospacedDigit()
                    Text("Confirm one 6-digit code from your authenticator app to save the secret. Cancelling discards this key without modifying your Keychain.")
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
                    onFinish()
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
            }
            ToolbarItem(placement: .confirmationAction) {
                confirmButton
            }
        }
        .frame(
            minWidth: JanusHostTokens.totpSheetMinWidth,
            idealWidth: JanusHostTokens.totpSheetIdealWidth,
            minHeight: JanusHostTokens.totpSheetMinHeight,
            idealHeight: JanusHostTokens.totpSheetIdealHeight
        )
    }

    @ViewBuilder
    private var qrCodeView: some View {
        if let qrImage = Self.renderQRCodeImage(from: enrollment.otpauthURI) {
            Image(nsImage: qrImage)
                .interpolation(.none)
                .resizable()
                .scaledToFit()
                .frame(
                    width: JanusHostTokens.qrCodeDisplaySize,
                    height: JanusHostTokens.qrCodeDisplaySize
                )
                .padding(JanusHostTokens.qrQuietZonePadding)
                .background(Color.white)
                .clipShape(ContainerRelativeShape())
                .accessibilityLabel("TOTP enrollment QR code")
        } else {
            ContentUnavailableView {
                Label("QR Unavailable", systemImage: "qrcode")
            } description: {
                Text("Use the manual setup key below.")
            }
            .frame(
                width: JanusHostTokens.qrCodeDisplaySize,
                height: JanusHostTokens.qrCodeDisplaySize
            )
        }
    }

    @ViewBuilder
    private var confirmButton: some View {
        if reduceTransparency {
            Button("Verify & Enroll") {
                confirmEnrollment()
            }
            .buttonStyle(.borderedProminent)
            .keyboardShortcut(.defaultAction)
            .disabled(!TOTPEngine.isValidCodeFormat(trimmedCode))
        } else {
            Button("Verify & Enroll") {
                confirmEnrollment()
            }
            .buttonStyle(.glassProminent)
            .keyboardShortcut(.defaultAction)
            .disabled(!TOTPEngine.isValidCodeFormat(trimmedCode))
        }
    }

    private func copyManualSecret() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(enrollment.secretBase32, forType: .string)
        didCopySecret = true
    }

    private func confirmEnrollment() {
        if let err = uiModel.confirmTOTPEnrollment(enrollment, verificationCode: trimmedCode) {
            errorMessage = err
            return
        }
        onFinish()
        dismiss()
    }

    private static func renderQRCodeImage(from uri: String) -> NSImage? {
        guard let data = uri.data(using: .utf8),
              let filter = CIFilter(name: "CIQRCodeGenerator") else {
            return nil
        }
        filter.setValue(data, forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")
        guard let outputImage = filter.outputImage else {
            return nil
        }
        let scale = JanusHostTokens.qrCodeRenderScale
        let scaledImage = outputImage.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let context = CIContext()
        guard let cgImage = context.createCGImage(scaledImage, from: scaledImage.extent) else {
            return nil
        }
        return NSImage(
            cgImage: cgImage,
            size: NSSize(width: scaledImage.extent.width, height: scaledImage.extent.height)
        )
    }
}

private struct GrantElevationLeaseSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    let uiModel: HostUIModel

    @State private var durationSeconds: Int = ElevationLeaseStore.defaultDurationSeconds
    @State private var totpCode: String = ""
    @State private var errorMessage: String?

    private var trimmedCode: String {
        totpCode.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Grant Elevation Lease")
                .font(.headline)
                .padding(.horizontal, JanusHostTokens.spacingXXL)
                .padding(.top, JanusHostTokens.spacingXL)
                .padding(.bottom, JanusHostTokens.spacingSM)

            Form {
                Section("Lease Scope & Duration") {
                    LabeledContent("Scope", value: "TCC Reset")
                    Picker("Duration", selection: $durationSeconds) {
                        Text("1 minute (60s)").tag(ElevationLeaseStore.minDurationSeconds)
                        Text("5 minutes (300s)").tag(ElevationLeaseStore.defaultDurationSeconds)
                        Text("15 minutes (900s)").tag(ElevationLeaseStore.maxDurationSeconds)
                    }
                }

                Section("TOTP Verification") {
                    TextField("6-digit code", text: $totpCode, prompt: Text("123456"))
                        .monospacedDigit()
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
        if reduceTransparency {
            Button("Grant Lease") {
                submitGrant()
            }
            .buttonStyle(.borderedProminent)
            .keyboardShortcut(.defaultAction)
            .disabled(!TOTPEngine.isValidCodeFormat(trimmedCode))
        } else {
            Button("Grant Lease") {
                submitGrant()
            }
            .buttonStyle(.glassProminent)
            .keyboardShortcut(.defaultAction)
            .disabled(!TOTPEngine.isValidCodeFormat(trimmedCode))
        }
    }

    private func submitGrant() {
        if let err = uiModel.grantElevationLease(totpCode: trimmedCode, durationSeconds: durationSeconds) {
            errorMessage = err
            return
        }
        dismiss()
    }
}

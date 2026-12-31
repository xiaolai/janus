import Foundation
import JanusPolicy
import JanusProtocol
import SwiftUI

struct AddTargetSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    let uiModel: HostUIModel

    @FocusState private var isTargetIDFocused: Bool
    @State private var targetID: String = ""
    @State private var bundleIdentifier: String = ""
    @State private var selectedOperations: Set<String> = Set(
        JanusOperationDisplay.allOperations.filter(\.defaultEnabled).map(\.id)
    )
    @State private var workspaceRoot: String = ""
    @State private var allowSyntheticInput: Bool = false
    @State private var errorMessage: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Add Allowlist Target")
                .font(.headline)
                .padding(.horizontal, JanusHostTokens.spacingXXL)
                .padding(.top, JanusHostTokens.spacingXL)
                .padding(.bottom, JanusHostTokens.spacingSM)

            Form {
                Section("Target Identity") {
                    TextField("Target ID", text: $targetID, prompt: Text("e.g. test_window"))
                        .focused($isTargetIDFocused)
                    TextField("Bundle ID", text: $bundleIdentifier, prompt: Text("e.g. com.example.App"))
                    Text("Target ID allows letters, digits, '.', '_', and '-' (cannot start with '.' or '-').")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Section("Allowed Operations") {
                    ForEach(JanusOperationDisplay.allOperations) { op in
                        Toggle(isOn: operationBinding(for: op.id)) {
                            VStack(alignment: .leading, spacing: JanusHostTokens.spacingXS) {
                                Text(op.title)
                                Text(op.id)
                                    .font(.caption.monospaced())
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }

                Section("Workspace & Input Fencing") {
                    TextField(
                        "Workspace Root (Optional)",
                        text: $workspaceRoot,
                        prompt: Text("/path/to/workspace")
                    )

                    Toggle("Allow synthetic input", isOn: $allowSyntheticInput)
                    Text("Synthetic input remains additionally gated by hypervisor VM detection or --enable-synthetic-input.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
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
        .onAppear {
            isTargetIDFocused = true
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
            minWidth: JanusHostTokens.sheetMinWidth,
            idealWidth: JanusHostTokens.sheetIdealWidth,
            minHeight: JanusHostTokens.sheetMinHeight,
            idealHeight: JanusHostTokens.sheetIdealHeight
        )
    }

    @ViewBuilder
    private var confirmButton: some View {
        if reduceTransparency {
            Button("Add Target") {
                saveTarget()
            }
            .buttonStyle(.borderedProminent)
            .keyboardShortcut(.defaultAction)
            .disabled(isFormIncomplete)
        } else {
            Button("Add Target") {
                saveTarget()
            }
            .buttonStyle(.glassProminent)
            .keyboardShortcut(.defaultAction)
            .disabled(isFormIncomplete)
        }
    }

    private var isFormIncomplete: Bool {
        targetID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || bundleIdentifier.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || selectedOperations.isEmpty
    }

    private func operationBinding(for opID: String) -> Binding<Bool> {
        Binding(
            get: { selectedOperations.contains(opID) },
            set: { enabled in
                if enabled {
                    selectedOperations.insert(opID)
                } else {
                    selectedOperations.remove(opID)
                }
            }
        )
    }

    private func saveTarget() {
        let trimmedID = targetID.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedBundle = bundleIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedRoot = workspaceRoot.trimmingCharacters(in: .whitespacesAndNewlines)

        guard AllowlistLoader.isSafeToken(trimmedID, maxLength: 64) else {
            errorMessage = "Invalid Target ID. Use 1–64 characters from [A-Za-z0-9._-], not starting with '.' or '-'."
            return
        }
        guard AllowlistLoader.isSafeToken(trimmedBundle, maxLength: 128), trimmedBundle.contains(".") else {
            errorMessage = "Invalid Bundle ID. Expected reverse-DNS identifier such as com.example.App."
            return
        }

        var orderedOps = JanusOperationDisplay.allOperations
            .map(\.id)
            .filter { selectedOperations.contains($0) }
        if allowSyntheticInput && !orderedOps.contains(JanusOperation.inputSend) {
            orderedOps.append(JanusOperation.inputSend)
        }

        let roots: [String]?
        if trimmedRoot.isEmpty {
            roots = nil
        } else {
            guard AllowlistLoader.isAllowedWorkspaceRoot(trimmedRoot) else {
                errorMessage = "Workspace root is rejected by policy (must be an absolute non-system, non-credential path)."
                return
            }
            roots = [trimmedRoot]
        }

        let newTarget = AllowlistTarget(
            id: trimmedID,
            bundleIdentifier: trimmedBundle,
            allowedOperations: orderedOps,
            workspaceRoots: roots,
            allowSyntheticInput: allowSyntheticInput ? true : nil
        )

        do {
            try uiModel.addTarget(newTarget)
            dismiss()
        } catch {
            errorMessage = AllowlistFileStore.describeError(error)
        }
    }
}

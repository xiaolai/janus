import Foundation
import JanusPolicy
import JanusProtocol
import SwiftUI

struct AddTargetSheet: View {
    struct OperationChoice: Identifiable {
        let id: String
        let title: String
        let defaultEnabled: Bool
    }

    static let availableOperations: [OperationChoice] = [
        OperationChoice(id: JanusOperation.testWindowTitle, title: "Window Title", defaultEnabled: true),
        OperationChoice(id: JanusOperation.axTree, title: "Accessibility Tree", defaultEnabled: true),
        OperationChoice(id: JanusOperation.windowsList, title: "Windows List", defaultEnabled: true),
        OperationChoice(id: JanusOperation.capture, title: "Screen Capture", defaultEnabled: true),
        OperationChoice(id: JanusOperation.appleEventsQuery, title: "Apple Events Query", defaultEnabled: false),
        OperationChoice(id: JanusOperation.workspaceRead, title: "Workspace Read", defaultEnabled: false),
        OperationChoice(id: JanusOperation.workspaceWrite, title: "Workspace Write", defaultEnabled: false),
        OperationChoice(id: JanusOperation.workspaceList, title: "Workspace List", defaultEnabled: false),
        OperationChoice(id: JanusOperation.workspaceStat, title: "Workspace Stat", defaultEnabled: false),
        OperationChoice(id: JanusOperation.inputSend, title: "Synthetic Input", defaultEnabled: false),
    ]

    @Environment(\.dismiss) private var dismiss
    @ObservedObject var uiModel: HostUIModel

    @State private var targetID: String = ""
    @State private var bundleIdentifier: String = ""
    @State private var selectedOperations: Set<String> = Set(
        AddTargetSheet.availableOperations.filter(\.defaultEnabled).map(\.id)
    )
    @State private var workspaceRoot: String = ""
    @State private var allowSyntheticInput: Bool = false
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            Form {
                Section("Target Identity") {
                    TextField("Target ID", text: $targetID, prompt: Text("e.g. test_window"))
                        .textFieldStyle(.roundedBorder)
                    TextField("Bundle ID", text: $bundleIdentifier, prompt: Text("e.g. com.example.App"))
                        .textFieldStyle(.roundedBorder)
                    Text("Target ID allows letters, digits, '.', '_', and '-' (cannot start with '.' or '-').")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Section("Allowed Operations") {
                    ForEach(Self.availableOperations) { op in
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
                    .textFieldStyle(.roundedBorder)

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
            .navigationTitle("Add Allowlist Target")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        dismiss()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Add Target") {
                        saveTarget()
                    }
                    .disabled(isFormIncomplete)
                }
            }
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

        var orderedOps = Self.availableOperations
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

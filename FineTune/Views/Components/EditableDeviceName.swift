// FineTune/Views/Components/EditableDeviceName.swift
import SwiftUI

/// Device name that turns into an inline text field while `isEditing` is true.
/// Return or a click outside commits, Escape cancels, and an empty name
/// restores the system name.
struct EditableDeviceName: View {
    let systemName: String
    let nameOverride: String?
    let helpText: String
    @Binding var isEditing: Bool
    /// Receives the new display name, or nil to restore the system name.
    let onRename: (String?) -> Void

    @State private var inputText = ""
    @FocusState private var isFocused: Bool
    @State private var coordinator = ClickOutsideCoordinator()
    @State private var componentFrame: CGRect = .zero

    private var displayName: String { nameOverride ?? systemName }

    var body: some View {
        Group {
            if isEditing {
                TextField(systemName, text: $inputText)
                    .textFieldStyle(.plain)
                    .focused($isFocused)
                    .onSubmit { commit() }
                    .onExitCommand { isEditing = false }
                    .accessibilityLabel("Device name")
                    .help("Leave empty to restore \"\(systemName)\"")
                    .padding(.horizontal, 4)
                    .padding(.vertical, 2)
                    .background {
                        RoundedRectangle(cornerRadius: 4)
                            .fill(DesignTokens.Colors.accentPrimary.opacity(0.12))
                            .overlay {
                                RoundedRectangle(cornerRadius: 4)
                                    .strokeBorder(DesignTokens.Colors.accentPrimary.opacity(0.4), lineWidth: 1)
                            }
                    }
                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame in
                        componentFrame = screenFrame(from: frame)
                        installClickOutside()
                    }
            } else {
                Text(displayName)
                    .lineLimit(1)
                    .help(helpText)
            }
        }
        .font(DesignTokens.Typography.rowName)
        .onChange(of: isEditing) { _, editing in
            if editing {
                startEditing()
            } else {
                coordinator.removeMonitors()
            }
        }
        .onDisappear {
            coordinator.removeMonitors()
            isEditing = false
        }
    }

    /// Name to store for a given input: nil when it is blank or matches the system name.
    static func override(from input: String, systemName: String) -> String? {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty || trimmed == systemName ? nil : trimmed
    }

    private func startEditing() {
        inputText = displayName
        Task { @MainActor in
            isFocused = true
        }
    }

    /// The field only has a frame once laid out, so monitors follow its geometry.
    private func installClickOutside() {
        guard isEditing else { return }
        coordinator.install(excludingFrame: componentFrame, onClickOutside: { commit() })
    }

    private func commit() {
        guard isEditing else { return }
        onRename(Self.override(from: inputText, systemName: systemName))
        isEditing = false
    }
}

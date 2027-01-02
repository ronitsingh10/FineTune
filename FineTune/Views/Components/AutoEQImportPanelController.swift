// FineTune/Views/Components/AutoEQImportPanelController.swift
import AppKit
import UniformTypeIdentifiers

/// Minimal abstraction over `NSOpenPanel` so panel lifecycle and focus
/// behavior can be tested headlessly without displaying modal UI.
@MainActor
protocol AutoEQOpenPanelPresenting: AnyObject {
    var allowedContentTypes: [UTType] { get set }
    var allowsMultipleSelection: Bool { get set }
    var canChooseDirectories: Bool { get set }
    var message: String! { get set }
    var url: URL? { get }

    func begin(completionHandler handler: @escaping (NSApplication.ModalResponse) -> Void)
    func makeKeyAndOrderFront(_ sender: Any?)
}

extension NSOpenPanel: AutoEQOpenPanelPresenting {}

/// Presents at most one AutoEQ `ParametricEQ.txt` open panel at app scope.
///
/// FineTune runs as an `LSUIElement` menu-bar agent, so opening an
/// `NSOpenPanel` without activating the app can place it behind other windows.
/// Holding the active panel reference outside transient SwiftUI view state
/// ensures repeated clicks across popup close/reopen cycles focus the existing
/// panel instead of stacking duplicate pickers.
@MainActor
final class AutoEQImportPanelController {
    private let panelFactory: @MainActor () -> any AutoEQOpenPanelPresenting
    private let activateApp: @MainActor () -> Void
    private let dismissPopup: @MainActor () -> Void

    private var activePanel: (any AutoEQOpenPanelPresenting)?
    private var activeToken: UUID?
    private var pendingDeviceUID: String?
    private var pendingOnFileSelected: (@MainActor (_ url: URL, _ deviceUID: String) -> Void)?

    var isPanelOpen: Bool { activePanel != nil }
    var activeDeviceUID: String? { pendingDeviceUID }

    init(
        panelFactory: @escaping @MainActor () -> any AutoEQOpenPanelPresenting = { NSOpenPanel() },
        activateApp: @escaping @MainActor () -> Void = { NSApp.activate(ignoringOtherApps: true) },
        dismissPopup: @escaping @MainActor () -> Void = { AutoEQImportPanelController.dismissMenuBarPopup() }
    ) {
        self.panelFactory = panelFactory
        self.activateApp = activateApp
        self.dismissPopup = dismissPopup
    }

    /// Opens the ParametricEQ.txt picker for `deviceUID`, or focuses the already-open
    /// panel and retargets the pending import to `deviceUID`.
    func present(
        for deviceUID: String,
        onFileSelected: @escaping @MainActor (_ url: URL, _ deviceUID: String) -> Void
    ) {
        pendingDeviceUID = deviceUID
        pendingOnFileSelected = onFileSelected
        dismissPopup()
        activateApp()

        if let existingPanel = activePanel {
            existingPanel.makeKeyAndOrderFront(nil)
            return
        }

        let panel = panelFactory()
        panel.allowedContentTypes = [UTType.plainText]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.message = "Select an AutoEQ ParametricEQ.txt file"

        let token = UUID()
        activePanel = panel
        activeToken = token

        panel.begin { [weak self] response in
            guard let self, self.activeToken == token else { return }
            let selectedURL = (response == .OK) ? panel.url : nil
            let targetDeviceUID = self.pendingDeviceUID
            let callback = self.pendingOnFileSelected

            // Clear state before invoking the callback so completion is finalized
            // even if importing fails or triggers a re-entrant present call.
            self.activePanel = nil
            self.activeToken = nil
            self.pendingDeviceUID = nil
            self.pendingOnFileSelected = nil

            guard let selectedURL, let targetDeviceUID, let callback else { return }
            callback(selectedURL, targetDeviceUID)
        }

        // Only order front if `begin` did not already complete synchronously.
        if activeToken == token {
            panel.makeKeyAndOrderFront(nil)
        }
    }

    /// Dismisses the menu-bar popup window (whether directly key or parent of
    /// the key AutoEQ popover panel) so it does not obscure or reclaim key from
    /// the open panel.
    private static func dismissMenuBarPopup() {
        guard let keyWindow = NSApp.keyWindow else { return }
        if let parentWindow = keyWindow.parent,
           String(describing: type(of: parentWindow)).contains("FluidMenuBarExtra") {
            parentWindow.makeKey()
            parentWindow.resignKey()
        } else if String(describing: type(of: keyWindow)).contains("FluidMenuBarExtra") {
            keyWindow.resignKey()
        }
    }
}

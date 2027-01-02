// FineTuneTests/AutoEQImportPanelControllerTests.swift
import AppKit
import Foundation
import SwiftUI
import Testing
import UniformTypeIdentifiers
@testable import FineTune

@Suite("AutoEQImportPanelController")
@MainActor
struct AutoEQImportPanelControllerTests {
    private final class FakeOpenPanel: AutoEQOpenPanelPresenting {
        var allowedContentTypes: [UTType] = []
        var allowsMultipleSelection = true
        var canChooseDirectories = true
        var message: String!
        var url: URL?

        var beginCallCount = 0
        var makeKeyAndOrderFrontCallCount = 0
        var onBegin: ((FakeOpenPanel) -> Void)?
        var onMakeKeyAndOrderFront: (() -> Void)?
        var completion: ((NSApplication.ModalResponse) -> Void)?

        func begin(completionHandler handler: @escaping (NSApplication.ModalResponse) -> Void) {
            beginCallCount += 1
            completion = handler
            onBegin?(self)
        }

        func makeKeyAndOrderFront(_ sender: Any?) {
            makeKeyAndOrderFrontCallCount += 1
            onMakeKeyAndOrderFront?()
        }

        func complete(_ response: NSApplication.ModalResponse, url: URL? = nil) {
            self.url = url
            completion?(response)
        }
    }

    @Test("first present dismisses popup, activates app, configures panel, and orders it front")
    func firstPresentActivatesAndOrdersFront() {
        var events: [String] = []
        var createdPanels: [FakeOpenPanel] = []

        let controller = AutoEQImportPanelController(
            panelFactory: {
                let panel = FakeOpenPanel()
                panel.onBegin = { _ in events.append("begin") }
                panel.onMakeKeyAndOrderFront = { events.append("makeKeyAndOrderFront") }
                createdPanels.append(panel)
                return panel
            },
            activateApp: { events.append("activate") },
            dismissPopup: { events.append("dismiss") }
        )

        controller.present(for: "device-a") { _, _ in }

        #expect(createdPanels.count == 1)
        guard let panel = createdPanels.first else { return }
        #expect(events == ["dismiss", "activate", "begin", "makeKeyAndOrderFront"])
        #expect(panel.allowedContentTypes == [.plainText])
        #expect(panel.allowsMultipleSelection == false)
        #expect(panel.canChooseDirectories == false)
        #expect(panel.message == "Select an AutoEQ ParametricEQ.txt file")
        #expect(panel.beginCallCount == 1)
        #expect(panel.makeKeyAndOrderFrontCallCount == 1)
        #expect(controller.isPanelOpen)
        #expect(controller.activeDeviceUID == "device-a")
    }

    @Test("repeated present across popup cycles focuses existing panel instead of opening another")
    func repeatedPresentReusesExistingPanel() {
        var createdPanels: [FakeOpenPanel] = []
        var activateCount = 0
        var dismissCount = 0

        let controller = AutoEQImportPanelController(
            panelFactory: {
                let panel = FakeOpenPanel()
                createdPanels.append(panel)
                return panel
            },
            activateApp: { activateCount += 1 },
            dismissPopup: { dismissCount += 1 }
        )

        controller.present(for: "device-a") { _, _ in }
        controller.present(for: "device-a") { _, _ in }
        controller.present(for: "device-a") { _, _ in }

        #expect(createdPanels.count == 1)
        #expect(createdPanels.first?.beginCallCount == 1)
        #expect(createdPanels.first?.makeKeyAndOrderFrontCallCount == 3)
        #expect(activateCount == 3)
        #expect(dismissCount == 3)
    }

    @Test("clicking import for another device while open retargets pending device and callback")
    func retargetsPendingDeviceAndCallback() {
        var createdPanels: [FakeOpenPanel] = []
        var callbackAResults: [(URL, String)] = []
        var callbackBResults: [(URL, String)] = []
        let fileURL = URL(fileURLWithPath: "/tmp/Headphones-ParametricEQ.txt")

        let controller = AutoEQImportPanelController(
            panelFactory: {
                let panel = FakeOpenPanel()
                createdPanels.append(panel)
                return panel
            },
            activateApp: {},
            dismissPopup: {}
        )

        controller.present(for: "device-a") { url, deviceUID in
            callbackAResults.append((url, deviceUID))
        }
        controller.present(for: "device-b") { url, deviceUID in
            callbackBResults.append((url, deviceUID))
        }

        #expect(createdPanels.count == 1)
        #expect(controller.activeDeviceUID == "device-b")

        createdPanels.first?.complete(.OK, url: fileURL)

        #expect(callbackAResults.isEmpty)
        #expect(callbackBResults.count == 1)
        #expect(callbackBResults.first?.0 == fileURL)
        #expect(callbackBResults.first?.1 == "device-b")
        #expect(!controller.isPanelOpen)
        #expect(controller.activeDeviceUID == nil)
    }

    @Test("cancel clears active state so a new panel can be opened afterward")
    func cancelClearsStateAndAllowsReopen() {
        var createdPanels: [FakeOpenPanel] = []
        var callbackCount = 0

        let controller = AutoEQImportPanelController(
            panelFactory: {
                let panel = FakeOpenPanel()
                createdPanels.append(panel)
                return panel
            },
            activateApp: {},
            dismissPopup: {}
        )

        controller.present(for: "device-a") { _, _ in callbackCount += 1 }
        createdPanels.first?.complete(.cancel)

        #expect(callbackCount == 0)
        #expect(!controller.isPanelOpen)
        #expect(controller.activeDeviceUID == nil)

        controller.present(for: "device-b") { _, _ in callbackCount += 1 }

        #expect(createdPanels.count == 2)
        #expect(createdPanels.last?.beginCallCount == 1)
        #expect(controller.isPanelOpen)
        #expect(controller.activeDeviceUID == "device-b")
    }

    @Test("abort and OK with nil URL clear active state without invoking callback")
    func abortAndNilURLClearState() {
        var createdPanels: [FakeOpenPanel] = []
        var callbackCount = 0

        let controller = AutoEQImportPanelController(
            panelFactory: {
                let panel = FakeOpenPanel()
                createdPanels.append(panel)
                return panel
            },
            activateApp: {},
            dismissPopup: {}
        )

        controller.present(for: "device-a") { _, _ in callbackCount += 1 }
        createdPanels.first?.complete(.abort)
        #expect(!controller.isPanelOpen)
        #expect(controller.activeDeviceUID == nil)

        controller.present(for: "device-b") { _, _ in callbackCount += 1 }
        createdPanels.last?.complete(.OK, url: nil)
        #expect(!controller.isPanelOpen)
        #expect(controller.activeDeviceUID == nil)
        #expect(callbackCount == 0)
    }

    @Test("state clears before callback runs and stale duplicate completion is ignored")
    func clearsBeforeCallbackAndIgnoresDuplicateCompletion() {
        var createdPanels: [FakeOpenPanel] = []
        var observedOpenDuringCallback: Bool?
        var callbackCount = 0
        let firstURL = URL(fileURLWithPath: "/tmp/First.txt")

        let controller = AutoEQImportPanelController(
            panelFactory: {
                let panel = FakeOpenPanel()
                createdPanels.append(panel)
                return panel
            },
            activateApp: {},
            dismissPopup: {}
        )

        controller.present(for: "device-a") { _, _ in
            observedOpenDuringCallback = controller.isPanelOpen
            callbackCount += 1
        }
        #expect(createdPanels.count == 1)
        guard let firstPanel = createdPanels.first else { return }
        firstPanel.complete(.OK, url: firstURL)

        #expect(observedOpenDuringCallback == false)
        #expect(callbackCount == 1)

        // Start a second panel, then replay the first panel's completion handler.
        controller.present(for: "device-b") { _, _ in callbackCount += 1 }
        firstPanel.complete(.OK, url: firstURL)

        #expect(callbackCount == 1)
        #expect(controller.isPanelOpen)
        #expect(controller.activeDeviceUID == "device-b")
    }

    @Test("synchronous completion does not order front an already-closed panel")
    func synchronousCompletionSkipsOrderFront() {
        var createdPanels: [FakeOpenPanel] = []
        var selected: (URL, String)?
        let fileURL = URL(fileURLWithPath: "/tmp/Sync.txt")

        let controller = AutoEQImportPanelController(
            panelFactory: {
                let panel = FakeOpenPanel()
                panel.onBegin = { $0.complete(.OK, url: fileURL) }
                createdPanels.append(panel)
                return panel
            },
            activateApp: {},
            dismissPopup: {}
        )

        controller.present(for: "device-a") { url, deviceUID in
            selected = (url, deviceUID)
        }

        #expect(createdPanels.count == 1)
        #expect(createdPanels.first?.makeKeyAndOrderFrontCallCount == 0)
        #expect(!controller.isPanelOpen)
        #expect(selected?.0 == fileURL)
        #expect(selected?.1 == "device-a")
    }

    @Test("re-entrant present from completion opens a fresh panel without clearing new state")
    func reentrantPresentFromCompletion() {
        var createdPanels: [FakeOpenPanel] = []
        let fileURL = URL(fileURLWithPath: "/tmp/First.txt")

        let controller = AutoEQImportPanelController(
            panelFactory: {
                let panel = FakeOpenPanel()
                createdPanels.append(panel)
                return panel
            },
            activateApp: {},
            dismissPopup: {}
        )

        controller.present(for: "device-a") { _, _ in
            controller.present(for: "device-b") { _, _ in }
        }
        createdPanels.first?.complete(.OK, url: fileURL)

        #expect(createdPanels.count == 2)
        #expect(controller.isPanelOpen)
        #expect(controller.activeDeviceUID == "device-b")
    }

    @Test("NSOpenPanel conforms to AutoEQOpenPanelPresenting")
    func nsOpenPanelConforms() {
        let panel: any AutoEQOpenPanelPresenting = NSOpenPanel()
        #expect(panel.url == nil)
    }
}

@Suite("PopoverHost — dismiss focus policy")
@MainActor
struct PopoverHostDismissFocusTests {
    @Test("PopoverHost restores parent key only when popover or parent was key")
    func popoverHostShouldRestoreParentKey() {
        let parent = NSWindow()
        let popover = NSWindow()
        let openPanel = NSWindow()

        #expect(PopoverHost<EmptyView>.Coordinator.shouldRestoreParentKey(
            keyWindowBeforeDismiss: popover,
            popoverPanel: popover,
            parentWindow: parent
        ))
        #expect(PopoverHost<EmptyView>.Coordinator.shouldRestoreParentKey(
            keyWindowBeforeDismiss: parent,
            popoverPanel: popover,
            parentWindow: parent
        ))
        #expect(!PopoverHost<EmptyView>.Coordinator.shouldRestoreParentKey(
            keyWindowBeforeDismiss: openPanel,
            popoverPanel: popover,
            parentWindow: parent
        ))
        #expect(!PopoverHost<EmptyView>.Coordinator.shouldRestoreParentKey(
            keyWindowBeforeDismiss: nil,
            popoverPanel: popover,
            parentWindow: parent
        ))
        #expect(!PopoverHost<EmptyView>.Coordinator.shouldRestoreParentKey(
            keyWindowBeforeDismiss: nil,
            popoverPanel: nil,
            parentWindow: parent
        ))
    }
}

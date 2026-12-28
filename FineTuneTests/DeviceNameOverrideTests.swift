// FineTuneTests/DeviceNameOverrideTests.swift
import Foundation
import Testing
@testable import FineTune

@Suite("Device name overrides")
@MainActor
struct DeviceNameOverrideTests {
    private let device = AudioDevice(id: 1, uid: "uid-a", name: "UGREEN-BT505", icon: nil, supportsAutoEQ: false)
    private let other = AudioDevice(id: 2, uid: "uid-b", name: "DL-Dock", icon: nil, supportsAutoEQ: false)

    private func makeManager() -> SettingsManager {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
        return SettingsManager(directory: tempDir)
    }

    @Test("Override replaces the display name only, for that device only")
    func overrideIsDisplayOnly() {
        let manager = makeManager()
        #expect(manager.displayName(for: device) == "UGREEN-BT505")

        manager.setDeviceNameOverride(for: "uid-a", to: "Living Room")

        #expect(manager.displayName(for: device) == "Living Room")
        #expect(device.name == "UGREEN-BT505")
        #expect(manager.displayName(for: other) == "DL-Dock")
    }

    @Test("Names are trimmed; nil and blank names restore the system name", arguments: [nil, "", "  \n"])
    func blankClears(name: String?) {
        let manager = makeManager()
        manager.setDeviceNameOverride(for: "uid-a", to: "  Living Room ")
        #expect(manager.getDeviceNameOverride(for: "uid-a") == "Living Room")

        manager.setDeviceNameOverride(for: "uid-a", to: name)
        #expect(manager.getDeviceNameOverride(for: "uid-a") == nil)
        #expect(manager.displayName(for: device) == "UGREEN-BT505")
    }

    @Test("resetAllSettings clears name overrides")
    func resetClears() {
        let manager = makeManager()
        manager.setDeviceNameOverride(for: "uid-a", to: "Living Room")
        manager.resetAllSettings()
        #expect(manager.deviceNameOverrides.isEmpty)
    }

    @Test("Text field input maps to an override, or nil for blank and unchanged names")
    func inputMapping() {
        #expect(EditableDeviceName.override(from: " Living Room ", systemName: "DL-Dock") == "Living Room")
        #expect(EditableDeviceName.override(from: "DL-Dock", systemName: "DL-Dock") == nil)
        #expect(EditableDeviceName.override(from: "   ", systemName: "DL-Dock") == nil)
    }

    @Test("App row routing subtitle uses the override")
    func routingSubtitle() {
        func subtitle(_ mode: DeviceSelectionMode) -> String? {
            DevicePicker.routingSubtitle(
                devices: [device, other],
                deviceNameOverrides: ["uid-a": "Living Room"],
                selectedDeviceUID: "uid-a",
                selectedDeviceUIDs: ["uid-a"],
                isFollowingDefault: false,
                mode: mode
            )
        }
        #expect(subtitle(.single) == "Living Room")
        #expect(subtitle(.multi) == "Multi · Living Room")
    }
}

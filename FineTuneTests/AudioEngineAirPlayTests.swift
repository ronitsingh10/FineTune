// FineTuneTests/AudioEngineAirPlayTests.swift
//
// Regression tests for AirPlay output selection (issues #188, #334, PR #478):
// AirPlay endpoints appear in CoreAudio HAL with a new ephemeral UID when explicitly
// selected in macOS Control Center. FineTune must preserve macOS's AirPlay selection,
// route followsDefault taps (including retained taps absent from `apps`) to AirPlay,
// avoid arming pendingAutoSwitch, and never persist ephemeral AirPlay UIDs into
// outputDevicePriority.

import Testing
import Foundation
import AppKit
import AudioToolbox
@testable import FineTune

@MainActor
private final class AirPlayTestTap: ProcessTapControlling {
    let app: AudioApp
    var volume: Float = 1.0
    var isMuted: Bool = false
    var currentDeviceVolume: Float = 1.0
    var isDeviceMuted: Bool = false
    var audioLevel: Float = 0.0
    private(set) var currentDeviceUIDs: [String]
    var currentDeviceUID: String? { currentDeviceUIDs.first }
    var tapSourceDeviceUID: String?

    private(set) var switchedTargets: [String] = []

    init(app: AudioApp, deviceUIDs: [String], preferredTapSourceDeviceUID: String?) {
        self.app = app
        self.currentDeviceUIDs = deviceUIDs
        self.tapSourceDeviceUID = preferredTapSourceDeviceUID
    }

    func activate(initial: TapInitialState) throws {}
    func invalidate() {}
    func updateEQSettings(_ settings: EQSettings) {}
    func updateAutoEQProfile(_ profile: AutoEQProfile?) {}
    func setAutoEQPreampEnabled(_ enabled: Bool) {}
    func updateLoudnessCompensation(volume: Float, enabled: Bool) {}
    func updateLoudnessEqualization(_ settings: LoudnessEqualizerSettings) {}

    func switchDevice(to newDeviceUID: String, preferredTapSourceDeviceUID: String?, sourceDeviceDead: Bool) async throws {
        switchedTargets.append(newDeviceUID)
        currentDeviceUIDs = [newDeviceUID]
        tapSourceDeviceUID = preferredTapSourceDeviceUID
    }

    func updateDevices(to newDeviceUIDs: [String], preferredTapSourceDeviceUID: String?, sourceDeviceDead: Bool) async throws {
        currentDeviceUIDs = newDeviceUIDs
        tapSourceDeviceUID = preferredTapSourceDeviceUID
    }

    func hasRecentAudioCallback(within seconds: Double) -> Bool { true }
    func isHealthCheckEligible(minActiveSeconds: Double) -> Bool { true }
    func refreshTapSource(_ preferredDeviceUID: String?) async throws {
        tapSourceDeviceUID = preferredDeviceUID
    }
}

@MainActor
private final class AirPlayTestDeviceMonitor: AudioDeviceProviding {
    var outputDevices: [AudioDevice] = []
    var inputDevices: [AudioDevice] = []
    var onDeviceDisconnected: ((_ uid: String, _ name: String) -> Void)?
    var onDeviceConnected: ((_ uid: String, _ name: String) -> Void)?
    var onInputDeviceDisconnected: ((_ uid: String, _ name: String) -> Void)?
    var onInputDeviceConnected: ((_ uid: String, _ name: String) -> Void)?

    private var byUID: [String: AudioDevice] = [:]
    private var byID: [AudioDeviceID: AudioDevice] = [:]

    func connect(_ device: AudioDevice, notify: Bool = true) {
        outputDevices.removeAll { $0.uid == device.uid }
        outputDevices.append(device)
        byUID[device.uid] = device
        byID[device.id] = device
        if notify {
            onDeviceConnected?(device.uid, device.name)
        }
    }

    func disconnect(_ device: AudioDevice, notify: Bool = true) {
        outputDevices.removeAll { $0.uid == device.uid }
        byUID.removeValue(forKey: device.uid)
        byID.removeValue(forKey: device.id)
        if notify {
            onDeviceDisconnected?(device.uid, device.name)
        }
    }

    func device(for uid: String) -> AudioDevice? { byUID[uid] }
    func inputDevice(for uid: String) -> AudioDevice? { nil }
    func device(for id: AudioDeviceID) -> AudioDevice? { byID[id] }
    func start() {}
    func stop() {}
}

@MainActor
private final class AirPlayTestVolumeMonitor: DeviceVolumeProviding {
    var defaultDeviceID: AudioDeviceID = .unknown
    var defaultDeviceUID: String?
    var defaultInputDeviceUID: String?
    var volumes: [AudioDeviceID: Float] = [:]
    var muteStates: [AudioDeviceID: Bool] = [:]

    var onVolumeChanged: ((AudioDeviceID, Float) -> Void)?
    var onMuteChanged: ((AudioDeviceID, Bool) -> Void)?
    var onDefaultDeviceChanged: ((String) -> Void)?
    var onDefaultInputDeviceChanged: ((String) -> Void)?

    var setDefaultCalls: [AudioDeviceID] = []
    var refreshCount: Int = 0

    private let deviceMonitor: AirPlayTestDeviceMonitor

    init(deviceMonitor: AirPlayTestDeviceMonitor) {
        self.deviceMonitor = deviceMonitor
    }

    func setDefaultDevice(_ deviceID: AudioDeviceID) -> Bool {
        setDefaultCalls.append(deviceID)
        defaultDeviceID = deviceID
        defaultDeviceUID = deviceMonitor.device(for: deviceID)?.uid
        return true
    }

    func setDefaultInputDevice(_ deviceID: AudioDeviceID) -> Bool { true }
    func setVolume(for deviceID: AudioDeviceID, to volume: Float) { volumes[deviceID] = volume }
    func setMute(for deviceID: AudioDeviceID, to muted: Bool) { muteStates[deviceID] = muted }
    func outputVolumeBackend(for deviceID: AudioDeviceID) -> VolumeControlTier { .hardware }
    func outputProcessingGain(for deviceID: AudioDeviceID) -> Float { 1.0 }
    func refreshOutputDeviceStates() { refreshCount += 1 }
    func applyTierOverrideChange(for deviceID: AudioDeviceID) {}
    func start() {}
    func stop() {}
}

@MainActor
private final class AirPlayFixture {
    let scarlett = AudioDevice(id: 117, uid: "Scarlett-4i4", name: "Scarlett 4i4 4th Gen", icon: nil, supportsAutoEQ: false)
    let builtIn = AudioDevice(id: 105, uid: "BuiltInSpeakerDevice", name: "MacBook Pro Speakers", icon: nil, supportsAutoEQ: false)
    let jacuzzi = AudioDevice(id: 17896, uid: "d95766f7-9640-40ad-9ac2-1dc279449a0d-1054479888254875-Audio", name: "Jacuzzi", icon: nil, supportsAutoEQ: false)
    let hdmi = AudioDevice(id: 200, uid: "HDMI-Display", name: "HDMI Display", icon: nil, supportsAutoEQ: false)
    let chrome = AudioApp(id: 55659, processObjectIDs: [], name: "Google Chrome", icon: NSImage(), bundleID: "com.google.Chrome")

    let settings: SettingsManager
    let deviceMonitor: AirPlayTestDeviceMonitor
    let processMonitor: StubProcessMonitor
    let volumeMonitor: AirPlayTestVolumeMonitor
    let engine: AudioEngine
    var createdTaps: [AirPlayTestTap] = []

    init() {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        self.settings = SettingsManager(directory: tempDir)
        var appSettings = settings.appSettings
        appSettings.showDeviceDisconnectAlerts = false
        settings.updateAppSettings(appSettings)
        settings.setDevicePriorityOrder([scarlett.uid, builtIn.uid, hdmi.uid])

        self.deviceMonitor = AirPlayTestDeviceMonitor()
        deviceMonitor.connect(scarlett, notify: false)
        deviceMonitor.connect(builtIn, notify: false)

        self.processMonitor = StubProcessMonitor()
        processMonitor.activeApps = [chrome]

        self.volumeMonitor = AirPlayTestVolumeMonitor(deviceMonitor: deviceMonitor)
        volumeMonitor.defaultDeviceID = scarlett.id
        volumeMonitor.defaultDeviceUID = scarlett.uid

        let transports: [AudioDeviceID: TransportType] = [
            scarlett.id: .usb,
            builtIn.id: .builtIn,
            jacuzzi.id: .airPlay,
            hdmi.id: .hdmi
        ]

        let permission = AudioRecordingPermission()
        permission.status = .authorized

        let tapBox = TapBox()
        self.tapBox = tapBox

        self.engine = AudioEngine(
            permission: permission,
            settingsManager: settings,
            autoEQProfileManager: AutoEQProfileManager(),
            deviceProvider: deviceMonitor,
            processMonitor: processMonitor,
            deviceVolumeMonitor: volumeMonitor,
            tapFactory: { app, deviceUIDs, preferredSource in
                let tap = AirPlayTestTap(app: app, deviceUIDs: deviceUIDs, preferredTapSourceDeviceUID: preferredSource)
                tapBox.taps.append(tap)
                return tap
            },
            isAlive: { _ in true },
            readTransportType: { id in transports[id] ?? .unknown },
            startMonitorsAutomatically: false
        )

        // Establish initial confirmed default = Scarlett, consume its echo, and create Chrome's tap
        engine.setDefaultOutputDevice(scarlett.id)
        volumeMonitor.onDefaultDeviceChanged?(scarlett.uid)
        volumeMonitor.setDefaultCalls.removeAll()
        engine.applyPersistedSettings()
        self.createdTaps = tapBox.taps
    }

    private let tapBox: TapBox
    private final class TapBox {
        var taps: [AirPlayTestTap] = []
    }

    var chromeTap: AirPlayTestTap? { tapBox.taps.last }

    func waitForAsyncRouting() async {
        for _ in 0..<10 {
            await Task.yield()
        }
    }
}

@Suite("AudioEngine AirPlay Selection & Routing")
@MainActor
struct AudioEngineAirPlayTests {

    @Test("Default-changed before device-list refresh preserves AirPlay and routes retained taps")
    func defaultChangedFirstPreservesAirPlay() async {
        let fx = AirPlayFixture()
        let tap = try! #require(fx.chromeTap)
        #expect(tap.currentDeviceUIDs == [fx.scarlett.uid])

        // Simulate macOS selecting Jacuzzi in Control Center:
        // 1. Default output changes to the brand-new ephemeral AirPlay UID before HAL device list refreshes.
        // 2. Chrome temporarily disappears from activeApps during output handoff (retained tap).
        fx.processMonitor.activeApps = []
        fx.volumeMonitor.defaultDeviceID = fx.jacuzzi.id
        fx.volumeMonitor.defaultDeviceUID = fx.jacuzzi.uid
        fx.volumeMonitor.onDefaultDeviceChanged?(fx.jacuzzi.uid)

        // 3. 50ms later, AudioDeviceMonitor refreshes and notifies handleDeviceConnected for Jacuzzi.
        fx.deviceMonitor.connect(fx.jacuzzi, notify: true)
        await fx.waitForAsyncRouting()

        // FineTune must NOT revert system default back to Scarlett.
        #expect(fx.volumeMonitor.setDefaultCalls.isEmpty)
        #expect(fx.volumeMonitor.defaultDeviceUID == fx.jacuzzi.uid)
        // Retained tap must have switched onto Jacuzzi.
        #expect(tap.currentDeviceUIDs == [fx.jacuzzi.uid])
        // Ephemeral AirPlay UID must NOT pollute persisted outputDevicePriority.
        #expect(!fx.settings.devicePriorityOrder.contains(fx.jacuzzi.uid))
    }

    @Test("Device-list refresh before default-changed does not arm pendingAutoSwitch for AirPlay")
    func deviceListFirstAcceptsSubsequentDefaultChange() async {
        let fx = AirPlayFixture()
        let tap = try! #require(fx.chromeTap)

        // 1. AudioDeviceMonitor sees Jacuzzi appear BEFORE macOS updates default output.
        fx.deviceMonitor.connect(fx.jacuzzi, notify: true)

        // 2. Milliseconds later, macOS sets Jacuzzi as the default output.
        fx.volumeMonitor.defaultDeviceID = fx.jacuzzi.id
        fx.volumeMonitor.defaultDeviceUID = fx.jacuzzi.uid
        fx.volumeMonitor.onDefaultDeviceChanged?(fx.jacuzzi.uid)
        await fx.waitForAsyncRouting()

        // Must accept AirPlay instead of treating it as a hardware auto-switch.
        #expect(fx.volumeMonitor.setDefaultCalls.isEmpty)
        #expect(fx.volumeMonitor.defaultDeviceUID == fx.jacuzzi.uid)
        #expect(tap.currentDeviceUIDs == [fx.jacuzzi.uid])
        #expect(!fx.settings.devicePriorityOrder.contains(fx.jacuzzi.uid))
    }

    @Test("AirPlay selection cancels active pendingAutoSwitch from another device")
    func airPlayCancelsPriorPendingAutoSwitch() async {
        let fx = AirPlayFixture()
        let tap = try! #require(fx.chromeTap)

        // Lower-priority HDMI connects, arming pendingAutoSwitch.
        fx.deviceMonitor.connect(fx.hdmi, notify: true)

        // User selects Jacuzzi via Control Center during that grace window.
        fx.volumeMonitor.defaultDeviceID = fx.jacuzzi.id
        fx.volumeMonitor.defaultDeviceUID = fx.jacuzzi.uid
        fx.volumeMonitor.onDefaultDeviceChanged?(fx.jacuzzi.uid)
        fx.deviceMonitor.connect(fx.jacuzzi, notify: true)
        await fx.waitForAsyncRouting()

        #expect(fx.volumeMonitor.setDefaultCalls.isEmpty)
        #expect(fx.volumeMonitor.defaultDeviceUID == fx.jacuzzi.uid)
        #expect(tap.currentDeviceUIDs == [fx.jacuzzi.uid])
    }

    @Test("Disconnecting active AirPlay device restores highest-priority wired output")
    func airPlayDisconnectRestoresScarlett() async {
        let fx = AirPlayFixture()
        let tap = try! #require(fx.chromeTap)

        // Connect and route to Jacuzzi
        fx.volumeMonitor.defaultDeviceID = fx.jacuzzi.id
        fx.volumeMonitor.defaultDeviceUID = fx.jacuzzi.uid
        fx.deviceMonitor.connect(fx.jacuzzi, notify: true)
        await fx.waitForAsyncRouting()
        #expect(tap.currentDeviceUIDs == [fx.jacuzzi.uid])

        // Jacuzzi disconnects while it was system default
        fx.deviceMonitor.disconnect(fx.jacuzzi, notify: true)
        await fx.waitForAsyncRouting()

        #expect(fx.volumeMonitor.defaultDeviceUID == fx.scarlett.uid)
        #expect(tap.currentDeviceUIDs == [fx.scarlett.uid])
    }

    @Test("registerNewDevicesInPriority skips ephemeral AirPlay devices")
    func registerNewDevicesSkipsAirPlay() {
        let fx = AirPlayFixture()
        fx.deviceMonitor.connect(fx.jacuzzi, notify: false)

        fx.engine.registerNewDevicesInPriority()

        #expect(!fx.settings.devicePriorityOrder.contains(fx.jacuzzi.uid))
        #expect(fx.engine.prioritySortedOutputDevices.contains(where: { $0.uid == fx.jacuzzi.uid }))
    }
}

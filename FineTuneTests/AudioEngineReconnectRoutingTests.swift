// FineTuneTests/AudioEngineReconnectRoutingTests.swift
//
// Regression tests for the hot-plug default-output race (issue #375 / PR #314):
// When a highest-priority output device (e.g. USB audio interface) reconnects,
// macOS can auto-switch kAudioHardwarePropertyDefaultOutputDevice before
// AudioDeviceMonitor's 50ms device-list debounce finishes.
// - handleDefaultDeviceChanged defers because deviceMonitor doesn't list the device yet.
// - handleDeviceConnected must still confirm lastConfirmedDefaultUID, seed software
//   volume state, and route followsDefault taps even when deviceUID == currentDefault.
// - routeFollowsDefaultApps must iterate live taps (not `apps`) so apps whose
//   CoreAudio isRunning transiently flickers during USB handoff still get switched.

import Testing
import Foundation
import AppKit
import AudioToolbox
@testable import FineTune

// MARK: - Test Doubles

@MainActor
private final class ReconnectTestTap: ProcessTapControlling {
    struct SwitchCall: Equatable {
        let deviceUID: String
        let preferredTapSourceDeviceUID: String?
        let sourceDeviceDead: Bool
        let volumeAtSwitchStart: Float
    }

    let app: AudioApp
    var volume: Float = 1.0
    var isMuted: Bool = false
    var currentDeviceVolume: Float = 1.0
    var isDeviceMuted: Bool = false
    var audioLevel: Float = 0.0
    private(set) var currentDeviceUIDs: [String]
    var currentDeviceUID: String? { currentDeviceUIDs.first }
    var tapSourceDeviceUID: String?

    private(set) var switchCalls: [SwitchCall] = []
    private(set) var invalidateCount: Int = 0
    var failNextSwitch: Bool = false

    init(app: AudioApp, deviceUIDs: [String], preferredTapSourceDeviceUID: String?) {
        self.app = app
        self.currentDeviceUIDs = deviceUIDs
        self.tapSourceDeviceUID = preferredTapSourceDeviceUID
    }

    func activate(initial: TapInitialState) throws {}

    func invalidate() {
        invalidateCount += 1
    }

    func updateEQSettings(_ settings: EQSettings) {}
    func updateAutoEQProfile(_ profile: AutoEQProfile?) {}
    func setAutoEQPreampEnabled(_ enabled: Bool) {}
    func updateLoudnessCompensation(volume: Float, enabled: Bool) {}
    func updateLoudnessEqualization(_ settings: LoudnessEqualizerSettings) {}

    func switchDevice(to newDeviceUID: String, preferredTapSourceDeviceUID: String?, sourceDeviceDead: Bool) async throws {
        switchCalls.append(
            SwitchCall(
                deviceUID: newDeviceUID,
                preferredTapSourceDeviceUID: preferredTapSourceDeviceUID,
                sourceDeviceDead: sourceDeviceDead,
                volumeAtSwitchStart: volume
            )
        )
        if failNextSwitch {
            failNextSwitch = false
            throw NSError(domain: "ReconnectTestTap", code: -1, userInfo: [NSLocalizedDescriptionKey: "Simulated switch failure"])
        }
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
private final class ReconnectTestDeviceMonitor: AudioDeviceProviding {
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
private final class ReconnectTestVolumeMonitor: DeviceVolumeProviding {
    var defaultDeviceID: AudioDeviceID = .unknown
    var defaultDeviceUID: String?
    var defaultInputDeviceUID: String?
    var volumes: [AudioDeviceID: Float] = [:]
    var muteStates: [AudioDeviceID: Bool] = [:]

    var onVolumeChanged: ((AudioDeviceID, Float) -> Void)?
    var onMuteChanged: ((AudioDeviceID, Bool) -> Void)?
    var onDefaultDeviceChanged: ((String) -> Void)?
    var onDefaultInputDeviceChanged: ((String) -> Void)?

    var tiersByUID: [String: VolumeControlTier] = [:]
    var setDefaultCalls: [AudioDeviceID] = []
    var refreshOutputStatesCount: Int = 0
    var deferDefaultUIDUpdate: Bool = false

    private let deviceMonitor: ReconnectTestDeviceMonitor
    private let settings: SettingsManager
    private let isAlive: (AudioDeviceID) -> Bool

    init(
        deviceMonitor: ReconnectTestDeviceMonitor,
        settings: SettingsManager,
        isAlive: @escaping (AudioDeviceID) -> Bool = { _ in true }
    ) {
        self.deviceMonitor = deviceMonitor
        self.settings = settings
        self.isAlive = isAlive
    }

    func setDefaultDevice(_ deviceID: AudioDeviceID) -> Bool {
        setDefaultCalls.append(deviceID)
        if !deferDefaultUIDUpdate {
            defaultDeviceID = deviceID
            defaultDeviceUID = deviceMonitor.device(for: deviceID)?.uid
        }
        return true
    }

    func setDefaultInputDevice(_ deviceID: AudioDeviceID) -> Bool { true }

    func setVolume(for deviceID: AudioDeviceID, to volume: Float) {
        volumes[deviceID] = volume
        if outputVolumeBackend(for: deviceID) == .software,
           let uid = deviceMonitor.device(for: deviceID)?.uid {
            settings.setSoftwareDeviceVolume(for: uid, to: volume)
        }
        onVolumeChanged?(deviceID, volume)
    }

    func setMute(for deviceID: AudioDeviceID, to muted: Bool) {
        muteStates[deviceID] = muted
        onMuteChanged?(deviceID, muted)
    }

    func outputVolumeBackend(for deviceID: AudioDeviceID) -> VolumeControlTier {
        guard let uid = deviceMonitor.device(for: deviceID)?.uid else { return .software }
        return tiersByUID[uid] ?? .hardware
    }

    func outputProcessingGain(for deviceID: AudioDeviceID) -> Float {
        guard outputVolumeBackend(for: deviceID) == .software else { return 1.0 }
        if muteStates[deviceID] ?? false { return 0.0 }
        return volumes[deviceID] ?? 1.0
    }

    func refreshOutputDeviceStates() {
        refreshOutputStatesCount += 1
        for device in deviceMonitor.outputDevices {
            guard isAlive(device.id) else { continue }
            if outputVolumeBackend(for: device.id) == .software {
                let muted = settings.getSoftwareDeviceMuteState(for: device.uid)
                volumes[device.id] = settings.getSoftwareDeviceVolume(for: device.uid) ?? (muted ? 0 : 1.0)
                muteStates[device.id] = muted
            }
        }
    }

    func applyTierOverrideChange(for deviceID: AudioDeviceID) {}
    func start() {}
    func stop() {}
}

// MARK: - Fixture

@MainActor
private final class ReconnectFixture {
    let builtIn = AudioDevice(id: 105, uid: "BuiltInSpeakerDevice", name: "MacBook Pro Speakers", icon: nil, supportsAutoEQ: false)
    let scarlett = AudioDevice(id: 117, uid: "AppleUSBAudioEngine:Focusrite:Scarlett 4i4 4th Gen:S4P46423A059C8:1,2", name: "Scarlett 4i4 4th Gen", icon: nil, supportsAutoEQ: false)
    let lowerPriority = AudioDevice(id: 200, uid: "ExternalHDMI", name: "HDMI Monitor", icon: nil, supportsAutoEQ: false)

    let chrome = AudioApp(id: 55659, processObjectIDs: [], name: "Google Chrome", icon: NSImage(), bundleID: "com.google.Chrome")

    let settings: SettingsManager
    let deviceMonitor: ReconnectTestDeviceMonitor
    let processMonitor: StubProcessMonitor
    let volumeMonitor: ReconnectTestVolumeMonitor
    let engine: AudioEngine
    var createdTaps: [ReconnectTestTap] = []
    var aliveDeviceIDs: Set<AudioDeviceID> = [105, 117, 200]

    init(scarlettSoftwareGain: Float = 0.0625) {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        self.settings = SettingsManager(directory: tempDir)
        var appSettings = settings.appSettings
        appSettings.showDeviceDisconnectAlerts = false
        settings.updateAppSettings(appSettings)
        settings.setDevicePriorityOrder([scarlett.uid, builtIn.uid, lowerPriority.uid])
        settings.setSoftwareDeviceVolume(for: scarlett.uid, to: scarlettSoftwareGain)

        self.deviceMonitor = ReconnectTestDeviceMonitor()
        deviceMonitor.connect(builtIn, notify: false)

        self.processMonitor = StubProcessMonitor()
        processMonitor.activeApps = [chrome]

        var aliveCheckBox: ((AudioDeviceID) -> Bool)!
        let box = AliveBox(ids: [105, 117, 200])
        aliveCheckBox = { id in box.ids.contains(id) }
        self.aliveBox = box

        self.volumeMonitor = ReconnectTestVolumeMonitor(
            deviceMonitor: deviceMonitor,
            settings: settings,
            isAlive: aliveCheckBox
        )
        volumeMonitor.tiersByUID = [
            builtIn.uid: .hardware,
            scarlett.uid: .software,
            lowerPriority.uid: .hardware
        ]
        volumeMonitor.defaultDeviceID = builtIn.id
        volumeMonitor.defaultDeviceUID = builtIn.uid
        volumeMonitor.volumes[builtIn.id] = 0.25

        let permission = AudioRecordingPermission()
        permission.status = .authorized

        let tapStore = TapStore()
        self.tapStore = tapStore

        self.engine = AudioEngine(
            permission: permission,
            settingsManager: settings,
            autoEQProfileManager: AutoEQProfileManager(),
            deviceProvider: deviceMonitor,
            processMonitor: processMonitor,
            deviceVolumeMonitor: volumeMonitor,
            tapFactory: { app, uids, preferredSource in
                let tap = ReconnectTestTap(app: app, deviceUIDs: uids, preferredTapSourceDeviceUID: preferredSource)
                tapStore.taps.append(tap)
                return tap
            },
            isAlive: aliveCheckBox,
            startMonitorsAutomatically: false
        )

        // Seed lastConfirmedDefaultUID = builtIn and create Chrome's initial tap on builtIn.
        engine.setDefaultOutputDevice(builtIn.id)
        volumeMonitor.setDefaultCalls.removeAll()
        engine.applyPersistedSettings()
    }

    private let tapStore: TapStore
    private let aliveBox: AliveBox

    var latestTap: ReconnectTestTap? { tapStore.taps.last }
    var allTaps: [ReconnectTestTap] { tapStore.taps }

    func setAlive(_ id: AudioDeviceID, _ alive: Bool) {
        if alive {
            aliveBox.ids.insert(id)
        } else {
            aliveBox.ids.remove(id)
        }
    }

    /// Wait briefly for async MainActor tap-switch tasks spawned by AudioEngine.
    func drainMainActorTasks() async {
        for _ in 0..<10 {
            await Task.yield()
        }
    }
}

@MainActor
private final class TapStore {
    var taps: [ReconnectTestTap] = []
}

private final class AliveBox: @unchecked Sendable {
    var ids: Set<AudioDeviceID>
    init(ids: Set<AudioDeviceID>) { self.ids = ids }
}

// MARK: - Tests

@Suite("AudioEngine — hot-plug default-output race & follows-default tap routing")
@MainActor
struct AudioEngineReconnectRoutingTests {

    @Test("Highest-priority USB device reconnecting after macOS auto-switches default still routes followsDefault taps and applies software gain")
    func highestPriorityReconnectRoutesAfterMacOSAutoSwitch() async throws {
        let fix = ReconnectFixture(scarlettSoftwareGain: 0.0625)
        let tap = try #require(fix.latestTap)

        #expect(tap.currentDeviceUID == fix.builtIn.uid)
        #expect(tap.volume == 1.0)
        #expect(fix.engine.isFollowingDefault(for: fix.chrome))

        // Step 1: macOS auto-switches default output to Scarlett BEFORE AudioDeviceMonitor's
        // 50ms debounce adds Scarlett to deviceMonitor.
        fix.volumeMonitor.defaultDeviceID = fix.scarlett.id
        fix.volumeMonitor.defaultDeviceUID = fix.scarlett.uid
        fix.volumeMonitor.onDefaultDeviceChanged?(fix.scarlett.uid)

        // Deferred while Scarlett is still unknown to deviceMonitor.
        #expect(tap.currentDeviceUID == fix.builtIn.uid)

        // Step 2: 50ms later, AudioDeviceMonitor adds Scarlett and fires onDeviceConnected.
        fix.deviceMonitor.connect(fix.scarlett, notify: true)
        await fix.drainMainActorTasks()

        // Must NOT call setDefaultDevice redundantly (macOS already switched),
        // MUST seed Scarlett's software volume synchronously, and MUST switch Chrome's tap.
        #expect(fix.volumeMonitor.setDefaultCalls.isEmpty)
        #expect(fix.volumeMonitor.refreshOutputStatesCount >= 1)
        #expect(fix.engine.getDeviceUID(for: fix.chrome) == fix.scarlett.uid)
        #expect(tap.currentDeviceUID == fix.scarlett.uid)
        #expect(tap.tapSourceDeviceUID == fix.scarlett.uid)

        // Tap was pre-attenuated before crossfade (no 100% burst) and ends at 0.0625 (25% HUD).
        let switchCall = try #require(tap.switchCalls.last)
        #expect(abs(switchCall.volumeAtSwitchStart - 0.0625) < 1e-6)
        #expect(abs(tap.volume - 0.0625) < 1e-6)

        // Subsequent media-key software volume changes now actually affect Chrome's tap.
        fix.volumeMonitor.setVolume(for: fix.scarlett.id, to: 0.25)
        #expect(abs(tap.volume - 0.25) < 1e-6)
    }

    @Test("routeFollowsDefaultApps switches live taps even when an app transiently disappears from activeApps during USB handoff")
    func routesTapDuringTransientActiveAppsFlicker() async throws {
        let fix = ReconnectFixture(scarlettSoftwareGain: 0.0625)
        let tap = try #require(fix.latestTap)
        #expect(tap.currentDeviceUID == fix.builtIn.uid)

        // Simulate Chrome's CoreAudio isRunning flickering to false for ~100ms during handoff
        // (still inside the 30s stale-tap cleanup grace period, so tap is alive).
        fix.processMonitor.activeApps = []

        // macOS auto-switches default, then AudioDeviceMonitor fires connect.
        fix.volumeMonitor.defaultDeviceID = fix.scarlett.id
        fix.volumeMonitor.defaultDeviceUID = fix.scarlett.uid
        fix.volumeMonitor.onDefaultDeviceChanged?(fix.scarlett.uid)
        fix.deviceMonitor.connect(fix.scarlett, notify: true)
        await fix.drainMainActorTasks()

        // Chrome's live tap must STILL have switched to Scarlett despite activeApps being empty.
        #expect(fix.engine.getDeviceUID(for: fix.chrome) == fix.scarlett.uid)
        #expect(tap.currentDeviceUID == fix.scarlett.uid)
        #expect(abs(tap.volume - 0.0625) < 1e-6)
    }

    @Test("Unplug and rapid replug (<30s) keeps followsDefault tap synced and software volume responsive")
    func unplugAndRapidReplugKeepsTapSynced() async throws {
        let fix = ReconnectFixture(scarlettSoftwareGain: 0.0625)
        let tap = try #require(fix.latestTap)

        // Initial plug-in (macOS wins 50ms debounce race).
        fix.volumeMonitor.defaultDeviceID = fix.scarlett.id
        fix.volumeMonitor.defaultDeviceUID = fix.scarlett.uid
        fix.volumeMonitor.onDefaultDeviceChanged?(fix.scarlett.uid)
        fix.deviceMonitor.connect(fix.scarlett, notify: true)
        await fix.drainMainActorTasks()
        #expect(tap.currentDeviceUID == fix.scarlett.uid)

        // Unplug Scarlett: macOS switches back to built-in, then AudioDeviceMonitor disconnects.
        fix.volumeMonitor.defaultDeviceID = fix.builtIn.id
        fix.volumeMonitor.defaultDeviceUID = fix.builtIn.uid
        fix.volumeMonitor.onDefaultDeviceChanged?(fix.builtIn.uid)
        fix.deviceMonitor.disconnect(fix.scarlett, notify: true)
        await fix.drainMainActorTasks()
        #expect(tap.currentDeviceUID == fix.builtIn.uid)
        #expect(tap.volume == 1.0)

        // Replug Scarlett with a brand-new AudioDeviceID (just like macOS USB re-enumeration).
        let repluggedScarlett = AudioDevice(
            id: 145,
            uid: fix.scarlett.uid,
            name: fix.scarlett.name,
            icon: nil,
            supportsAutoEQ: false
        )
        fix.setAlive(repluggedScarlett.id, true)
        fix.volumeMonitor.defaultDeviceID = repluggedScarlett.id
        fix.volumeMonitor.defaultDeviceUID = repluggedScarlett.uid
        fix.volumeMonitor.onDefaultDeviceChanged?(repluggedScarlett.uid)
        fix.deviceMonitor.connect(repluggedScarlett, notify: true)
        await fix.drainMainActorTasks()

        #expect(tap.currentDeviceUID == repluggedScarlett.uid)
        #expect(abs(tap.volume - 0.0625) < 1e-6)

        // Keyboard volume down must immediately reach the tap.
        fix.volumeMonitor.setVolume(for: repluggedScarlett.id, to: 0.015625)
        #expect(abs(tap.volume - 0.015625) < 1e-6)
    }

    @Test("Lower-priority device auto-switched by macOS before 50ms debounce is still overridden back to confirmed default")
    func lowerPriorityAutoSwitchStillRestored() async throws {
        let fix = ReconnectFixture()
        let tap = try #require(fix.latestTap)

        // macOS auto-switches to lower-priority HDMI monitor before deviceMonitor lists it.
        fix.volumeMonitor.defaultDeviceID = fix.lowerPriority.id
        fix.volumeMonitor.defaultDeviceUID = fix.lowerPriority.uid
        fix.volumeMonitor.onDefaultDeviceChanged?(fix.lowerPriority.uid)

        // 50ms later, AudioDeviceMonitor reports HDMI monitor connected.
        fix.deviceMonitor.connect(fix.lowerPriority, notify: true)
        await fix.drainMainActorTasks()

        // Must restore builtIn as default and keep Chrome on builtIn.
        #expect(fix.volumeMonitor.defaultDeviceUID == fix.builtIn.uid)
        #expect(fix.volumeMonitor.setDefaultCalls.contains(fix.builtIn.id))
        #expect(tap.currentDeviceUID == fix.builtIn.uid)
    }

    @Test("Fallback tap recreation routes to target device if dynamic crossfade switch throws")
    func switchFailureFallsBackToTapRecreationOnTargetDevice() async throws {
        let fix = ReconnectFixture(scarlettSoftwareGain: 0.0625)
        let firstTap = try #require(fix.latestTap)
        firstTap.failNextSwitch = true

        fix.volumeMonitor.defaultDeviceID = fix.scarlett.id
        fix.volumeMonitor.defaultDeviceUID = fix.scarlett.uid
        fix.volumeMonitor.onDefaultDeviceChanged?(fix.scarlett.uid)
        fix.deviceMonitor.connect(fix.scarlett, notify: true)
        await fix.drainMainActorTasks()

        // Old tap invalidated; new tap created directly on Scarlett with persisted software volume.
        #expect(firstTap.invalidateCount == 1)
        let replacementTap = try #require(fix.latestTap)
        #expect(replacementTap !== firstTap)
        #expect(replacementTap.currentDeviceUID == fix.scarlett.uid)
        #expect(abs(replacementTap.volume - 0.0625) < 1e-6)
    }

    @Test("Highest-priority reconnect before macOS updates defaultDeviceUID still uses stream-specific tap source")
    func programmaticDefaultSwitchUsesStreamSpecificTapSource() async throws {
        let fix = ReconnectFixture(scarlettSoftwareGain: 0.0625)
        let tap = try #require(fix.latestTap)

        // Simulate macOS NOT having updated defaultDeviceUID yet when FineTune calls setDefaultDevice
        // (CoreAudio property listener updates defaultDeviceUID asynchronously).
        fix.volumeMonitor.deferDefaultUIDUpdate = true

        fix.deviceMonitor.connect(fix.scarlett, notify: true)
        await fix.drainMainActorTasks()

        #expect(fix.volumeMonitor.setDefaultCalls.contains(fix.scarlett.id))
        #expect(tap.currentDeviceUID == fix.scarlett.uid)
        #expect(tap.tapSourceDeviceUID == fix.scarlett.uid)
    }
}

// FineTuneTests/AudioEngineProcessListChangeTests.swift
//
// Regression tests for issue #534:
// When a parent app (e.g. Terminal) stays alive while its child audio process
// (e.g. ffplay) exits and restarts with a new CoreAudio AudioObjectID, the
// existing tap must be replaced to capture the new processObjectIDs while
// preserving mute, volume, boost, EQ, and device routing.

import Testing
import Foundation
import AppKit
import AudioToolbox
@testable import FineTune

@MainActor
private final class TrackingTapController: ProcessTapControlling {
    enum Event: Equatable {
        case activate(isMutedAtActivate: Bool, volumeAtActivate: Float, eqSettings: EQSettings)
        case invalidate
    }

    let app: AudioApp
    let createdWithDeviceUIDs: [String]
    private(set) var events: [Event] = []
    var shouldThrowOnActivate = false

    var volume: Float = 1.0
    var isMuted: Bool = false
    var currentDeviceVolume: Float = 1.0
    var isDeviceMuted: Bool = false
    var audioLevel: Float = 0.0
    private(set) var currentDeviceUIDs: [String]
    var currentDeviceUID: String? { currentDeviceUIDs.first }
    var tapSourceDeviceUID: String? = nil

    private let onEvent: (TrackingTapController, Event) -> Void

    init(
        app: AudioApp,
        deviceUIDs: [String],
        preferredTapSourceDeviceUID: String?,
        onEvent: @escaping (TrackingTapController, Event) -> Void
    ) {
        self.app = app
        self.createdWithDeviceUIDs = deviceUIDs
        self.currentDeviceUIDs = deviceUIDs
        self.tapSourceDeviceUID = preferredTapSourceDeviceUID
        self.onEvent = onEvent
    }

    func activate(initial: TapInitialState) throws {
        if shouldThrowOnActivate {
            throw NSError(domain: "TestError", code: 1, userInfo: [NSLocalizedDescriptionKey: "Simulated activation failure"])
        }
        let event = Event.activate(
            isMutedAtActivate: isMuted,
            volumeAtActivate: volume,
            eqSettings: initial.eqSettings
        )
        events.append(event)
        onEvent(self, event)
    }

    func invalidate() {
        events.append(.invalidate)
        onEvent(self, .invalidate)
    }

    func updateEQSettings(_ settings: EQSettings) {}
    func updateAutoEQProfile(_ profile: AutoEQProfile?) {}
    func setAutoEQPreampEnabled(_ enabled: Bool) {}
    func updateLoudnessCompensation(volume: Float, enabled: Bool) {}
    func updateLoudnessEqualization(_ settings: LoudnessEqualizerSettings) {}

    func switchDevice(to newDeviceUID: String, preferredTapSourceDeviceUID: String?, sourceDeviceDead: Bool) async throws {
        currentDeviceUIDs = [newDeviceUID]
        tapSourceDeviceUID = preferredTapSourceDeviceUID
    }

    func updateDevices(to newDeviceUIDs: [String], preferredTapSourceDeviceUID: String?, sourceDeviceDead: Bool) async throws {
        currentDeviceUIDs = newDeviceUIDs
        tapSourceDeviceUID = preferredTapSourceDeviceUID
    }

    func hasRecentAudioCallback(within seconds: Double) -> Bool { false }
    func isHealthCheckEligible(minActiveSeconds: Double) -> Bool { false }
}

@MainActor
private final class TapTracker {
    var taps: [TrackingTapController] = []
    var globalEvents: [(objectIDs: [AudioObjectID], event: TrackingTapController.Event)] = []
    var nextTapShouldThrowOnActivate = false
}

@MainActor
private struct ProcessChangeFixture {
    let engine: AudioEngine
    let settings: SettingsManager
    let deviceMonitor: MockAudioDeviceMonitor
    let deviceVolume: MockDeviceVolumeProviding
    let processMonitor: StubProcessMonitor
    let tracker: TapTracker
    let deviceA: AudioDevice
    let deviceB: AudioDevice

    func emitApps(_ apps: [AudioApp]) {
        processMonitor.activeApps = apps
        processMonitor.onAppsChanged?(apps)
    }
}

@MainActor
private func makeProcessChangeFixture() -> ProcessChangeFixture {
    let tempDir = FileManager.default.temporaryDirectory
        .appendingPathComponent(UUID().uuidString)
    let settings = SettingsManager(directory: tempDir)

    let deviceMonitor = MockAudioDeviceMonitor()
    let deviceA = AudioDevice(id: AudioDeviceID(10), uid: "uid-a", name: "Speakers", icon: nil, supportsAutoEQ: false)
    let deviceB = AudioDevice(id: AudioDeviceID(20), uid: "uid-b", name: "Headphones", icon: nil, supportsAutoEQ: false)
    deviceMonitor.addOutputDevice(deviceA)
    deviceMonitor.addOutputDevice(deviceB)

    let mockVolume = MockDeviceVolumeProviding(deviceMonitor: deviceMonitor)
    mockVolume.defaultDeviceUID = deviceA.uid
    mockVolume.volumes[deviceA.id] = 1.0
    mockVolume.volumes[deviceB.id] = 1.0

    let processMonitor = StubProcessMonitor()
    let tracker = TapTracker()

    let permission = AudioRecordingPermission()
    permission.status = .authorized

    let engine = AudioEngine(
        permission: permission,
        settingsManager: settings,
        autoEQProfileManager: AutoEQProfileManager(),
        deviceProvider: deviceMonitor,
        processMonitor: processMonitor,
        deviceVolumeMonitor: mockVolume,
        tapFactory: { app, uids, preferredSource in
            let tap = TrackingTapController(
                app: app,
                deviceUIDs: uids,
                preferredTapSourceDeviceUID: preferredSource
            ) { tap, event in
                tracker.globalEvents.append((tap.app.processObjectIDs, event))
            }
            if tracker.nextTapShouldThrowOnActivate {
                tracker.nextTapShouldThrowOnActivate = false
                tap.shouldThrowOnActivate = true
            }
            tracker.taps.append(tap)
            return tap
        },
        isAlive: { _ in true },
        startMonitorsAutomatically: false
    )

    return ProcessChangeFixture(
        engine: engine,
        settings: settings,
        deviceMonitor: deviceMonitor,
        deviceVolume: mockVolume,
        processMonitor: processMonitor,
        tracker: tracker,
        deviceA: deviceA,
        deviceB: deviceB
    )
}

private func makeTerminalApp(pid: pid_t = 500, objectIDs: [AudioObjectID], bundleID: String? = "com.apple.Terminal") -> AudioApp {
    AudioApp(
        id: pid,
        processObjectIDs: objectIDs,
        name: "Terminal",
        icon: NSImage(),
        bundleID: bundleID,
        isHelperBacked: true
    )
}

@Suite("AudioEngine processObjectIDs lifecycle (#534)")
@MainActor
struct AudioEngineProcessListChangeTests {

    @Test("Muted Terminal replaces tap and stays muted when ffplay exits and restarts within grace period")
    func sequentialRestartWhileMutedPreservesMute() async throws {
        let fix = makeProcessChangeFixture()
        let firstRun = makeTerminalApp(objectIDs: [101])
        let secondRun = makeTerminalApp(objectIDs: [202])

        // 1. Start ffplay #1 in Terminal
        fix.emitApps([firstRun])
        let firstTap = try #require(fix.tracker.taps.first)
        #expect(firstTap.app.processObjectIDs == [101])

        // 2. Mute Terminal
        fix.engine.setMute(for: firstRun, to: true)
        #expect(firstTap.isMuted == true)

        // 3. Quit ffplay #1 and let stale cleanup debounce schedule the 30s grace task
        fix.emitApps([])
        try await Task.sleep(for: .milliseconds(450))
        #expect(firstTap.events.contains(.invalidate) == false)

        // 4. Restart ffplay #2 with a new AudioObjectID under the same Terminal PID
        fix.emitApps([secondRun])

        try #require(fix.tracker.taps.count == 2)
        let secondTap = fix.tracker.taps[1]
        #expect(secondTap.app.processObjectIDs == [202])
        #expect(secondTap.isMuted == true)
        #expect(secondTap.events == [.activate(isMutedAtActivate: true, volumeAtActivate: 1.0, eqSettings: .flat)])
        #expect(firstTap.events.contains(.invalidate))

        // Wait past debounce to confirm stale cleanup does not tear down the replacement tap
        try await Task.sleep(for: .milliseconds(450))
        #expect(secondTap.events.contains(.invalidate) == false)
    }

    @Test("Concurrent second child process replaces tap and activates before invalidating old tap")
    func concurrentChildProcessReplacesTapWithoutUnmutedGap() throws {
        let fix = makeProcessChangeFixture()
        let singleChild = makeTerminalApp(objectIDs: [101])
        let twoChildren = makeTerminalApp(objectIDs: [101, 202])

        fix.emitApps([singleChild])
        fix.engine.setMute(for: singleChild, to: true)

        fix.emitApps([twoChildren])

        try #require(fix.tracker.taps.count == 2)
        let newTap = fix.tracker.taps[1]
        #expect(newTap.app.processObjectIDs == [101, 202])
        #expect(newTap.isMuted == true)

        // New tap must activate with mute=true BEFORE old tap is invalidated
        let newActivateIndex = try #require(fix.tracker.globalEvents.firstIndex(where: { entry in
            guard entry.objectIDs == [101, 202] else { return false }
            if case .activate(isMutedAtActivate: true, _, _) = entry.event { return true }
            return false
        }))
        let oldInvalidateIndex = try #require(fix.tracker.globalEvents.firstIndex(where: { entry in
            entry.objectIDs == [101] && entry.event == .invalidate
        }))
        #expect(newActivateIndex < oldInvalidateIndex)
    }

    @Test("Child exit leaving a sibling running does not recreate the tap")
    func shrinkingProcessListKeepsExistingTap() {
        let fix = makeProcessChangeFixture()
        fix.emitApps([makeTerminalApp(objectIDs: [101, 202])])
        fix.emitApps([makeTerminalApp(objectIDs: [202])])

        #expect(fix.tracker.taps.count == 1)
        #expect(fix.tracker.taps[0].events.contains(.invalidate) == false)
    }

    @Test("Transient pause/resume flicker with same AudioObjectID does not recreate the tap")
    func sameObjectIDFlickerKeepsExistingTap() async throws {
        let fix = makeProcessChangeFixture()
        let app = makeTerminalApp(objectIDs: [101])

        fix.emitApps([app])
        fix.emitApps([])
        try await Task.sleep(for: .milliseconds(450))
        fix.emitApps([app])

        #expect(fix.tracker.taps.count == 1)
        #expect(fix.tracker.taps[0].events.contains(.invalidate) == false)
    }

    @Test("Replacement tap preserves volume, boost, EQ, mute, and explicit device routing")
    func replacementTapPreservesAllPerAppSettings() throws {
        let fix = makeProcessChangeFixture()
        let firstRun = makeTerminalApp(objectIDs: [101])
        let secondRun = makeTerminalApp(objectIDs: [202])

        let customEQ = EQSettings(bandGains: [2, 0, -1, 0, 0, 0, 0, 0, 0, 3], isEnabled: true)
        fix.settings.setDeviceRouting(for: firstRun.persistenceIdentifier, deviceUID: fix.deviceB.uid)
        fix.settings.setEQSettings(customEQ, for: firstRun.persistenceIdentifier)

        fix.emitApps([firstRun])
        fix.engine.setVolume(for: firstRun, to: 0.4)
        fix.engine.setBoost(for: firstRun, to: .x2)
        fix.engine.setMute(for: firstRun, to: true)

        fix.emitApps([secondRun])

        try #require(fix.tracker.taps.count == 2)
        let newTap = fix.tracker.taps[1]
        #expect(newTap.app.processObjectIDs == [202])
        #expect(newTap.createdWithDeviceUIDs == [fix.deviceB.uid])
        #expect(newTap.tapSourceDeviceUID == nil)
        guard case let .activate(isMutedAtActivate, volumeAtActivate, eqSettings) = newTap.events.first else {
            Issue.record("Expected activate event on replacement tap")
            return
        }
        #expect(isMutedAtActivate == true)
        #expect(abs(volumeAtActivate - 0.8) < 1e-6)
        #expect(eqSettings == customEQ)
    }

    @Test("Replacement tap preserves multi-device routing")
    func replacementTapPreservesMultiDeviceRouting() throws {
        let fix = makeProcessChangeFixture()
        let firstRun = makeTerminalApp(objectIDs: [101])
        let secondRun = makeTerminalApp(objectIDs: [202])

        fix.settings.setDeviceSelectionMode(for: firstRun.persistenceIdentifier, to: .multi)
        fix.settings.setSelectedDeviceUIDs(for: firstRun.persistenceIdentifier, to: [fix.deviceA.uid, fix.deviceB.uid])

        fix.emitApps([firstRun])
        fix.engine.setMute(for: firstRun, to: true)

        fix.emitApps([secondRun])

        try #require(fix.tracker.taps.count == 2)
        let newTap = fix.tracker.taps[1]
        #expect(newTap.app.processObjectIDs == [202])
        #expect(newTap.createdWithDeviceUIDs == [fix.deviceA.uid, fix.deviceB.uid])
        #expect(newTap.isMuted == true)
    }

    @Test("Follows-default app uses updated default device when child restarts after default change")
    func followsDefaultUsesCurrentDefaultOnRestart() async throws {
        let fix = makeProcessChangeFixture()
        let firstRun = makeTerminalApp(objectIDs: [101])
        let secondRun = makeTerminalApp(objectIDs: [202])

        fix.emitApps([firstRun])
        fix.engine.setMute(for: firstRun, to: true)
        fix.emitApps([])

        fix.deviceVolume.defaultDeviceUID = fix.deviceB.uid
        fix.deviceVolume.onDefaultDeviceChanged?(fix.deviceB.uid)

        fix.emitApps([secondRun])

        try #require(fix.tracker.taps.count == 2)
        let newTap = fix.tracker.taps[1]
        #expect(newTap.app.processObjectIDs == [202])
        #expect(newTap.createdWithDeviceUIDs == [fix.deviceB.uid])
        #expect(newTap.tapSourceDeviceUID == fix.deviceB.uid)
        #expect(newTap.isMuted == true)
    }

    @Test("Failed replacement activation keeps existing tap alive")
    func failedReplacementKeepsOldTap() {
        let fix = makeProcessChangeFixture()
        let firstRun = makeTerminalApp(objectIDs: [101])
        let secondRun = makeTerminalApp(objectIDs: [202])

        fix.emitApps([firstRun])
        fix.engine.setMute(for: firstRun, to: true)
        fix.tracker.nextTapShouldThrowOnActivate = true

        fix.emitApps([secondRun])

        #expect(fix.tracker.taps.count == 2)
        #expect(fix.tracker.taps[0].events.contains(.invalidate) == false)
        #expect(fix.engine.isMuted(for: secondRun) == true)
    }

    @Test("PID reuse by a different bundleID does not replace the old app tap")
    func pidReuseDoesNotReplaceTap() {
        let fix = makeProcessChangeFixture()
        let original = makeTerminalApp(pid: 500, objectIDs: [101], bundleID: "com.apple.Terminal")
        let reused = AudioApp(
            id: 500,
            processObjectIDs: [202],
            name: "OtherApp",
            icon: NSImage(),
            bundleID: "com.example.Other",
            isHelperBacked: true
        )

        fix.emitApps([original])
        fix.emitApps([reused])

        #expect(fix.tracker.taps.count == 1)
        #expect(fix.tracker.taps[0].events.contains(.invalidate) == false)
    }
}

// FineTuneTests/AudioEngineTapInitialStateTests.swift
//
// Verifies AudioEngine derives TapInitialState from persisted settings and
// hands it to activate(initial:) before any post-activation mutation.

import Testing
import Foundation
import AppKit
import AudioToolbox
@testable import FineTune

// MARK: - Recording Mock

/// Records every method invocation against `ProcessTapControlling` in order.
/// Tests assert on `events` to verify the engine's apply-initial-state contract.
@MainActor
final class RecordingProcessTapController: ProcessTapControlling {
    enum Event: Equatable {
        case activate(TapInitialStateSnapshot)
        case updateEQSettings(EQSettings)
        case updateAutoEQProfile(profileID: String?)
        case setAutoEQPreampEnabled(Bool)
        case updateLoudnessCompensation(volume: Float, enabled: Bool)
        case updateLoudnessEqualization(LoudnessEqualizerSettings)
        case invalidate
    }

    /// Plain snapshot of `TapInitialState` so test asserts don't depend on
    /// the source-type's identity (defensive against future mutations).
    struct TapInitialStateSnapshot: Equatable {
        var eqSettings: EQSettings
        var autoEQProfileID: String?
        var autoEQPreampEnabled: Bool
        var loudnessVolume: Float
        var loudnessCompensationEnabled: Bool
        var loudnessEqualizerSettings: LoudnessEqualizerSettings

        @MainActor
        init(_ s: TapInitialState) {
            self.eqSettings = s.eqSettings
            self.autoEQProfileID = s.autoEQProfile?.id
            self.autoEQPreampEnabled = s.autoEQPreampEnabled
            self.loudnessVolume = s.loudnessVolume
            self.loudnessCompensationEnabled = s.loudnessCompensationEnabled
            self.loudnessEqualizerSettings = s.loudnessEqualizerSettings
        }
    }

    let app: AudioApp
    private(set) var events: [Event] = []

    // Mutable surface — recorded as plain property writes (not events).
    var volume: Float = 1.0
    var isMuted: Bool = false
    var currentDeviceVolume: Float = 1.0
    var isDeviceMuted: Bool = false
    var audioLevel: Float = 0.0
    private(set) var currentDeviceUIDs: [String]
    var currentDeviceUID: String? { currentDeviceUIDs.first }
    var tapSourceDeviceUID: String? = nil
    private(set) var refreshTapSourceCalls: [String?] = []
    private(set) var switchDeviceCalls: [(deviceUID: String, preferredTapSource: String?)] = []
    private(set) var updateDevicesCalls: [(deviceUIDs: [String], preferredTapSource: String?)] = []

    init(app: AudioApp, deviceUIDs: [String], tapSourceDeviceUID: String? = nil) {
        self.app = app
        self.currentDeviceUIDs = deviceUIDs
        self.tapSourceDeviceUID = tapSourceDeviceUID
    }

    func activate(initial: TapInitialState) throws {
        events.append(.activate(TapInitialStateSnapshot(initial)))
    }

    func invalidate() {
        events.append(.invalidate)
    }

    func updateEQSettings(_ settings: EQSettings) {
        events.append(.updateEQSettings(settings))
    }

    func updateAutoEQProfile(_ profile: AutoEQProfile?) {
        events.append(.updateAutoEQProfile(profileID: profile?.id))
    }

    func setAutoEQPreampEnabled(_ enabled: Bool) {
        events.append(.setAutoEQPreampEnabled(enabled))
    }

    func updateLoudnessCompensation(volume: Float, enabled: Bool) {
        events.append(.updateLoudnessCompensation(volume: volume, enabled: enabled))
    }

    func updateLoudnessEqualization(_ settings: LoudnessEqualizerSettings) {
        events.append(.updateLoudnessEqualization(settings))
    }

    func switchDevice(to newDeviceUID: String, preferredTapSourceDeviceUID: String?, sourceDeviceDead: Bool) async throws {
        currentDeviceUIDs = [newDeviceUID]
        tapSourceDeviceUID = preferredTapSourceDeviceUID
        switchDeviceCalls.append((deviceUID: newDeviceUID, preferredTapSource: preferredTapSourceDeviceUID))
    }

    func updateDevices(to newDeviceUIDs: [String], preferredTapSourceDeviceUID: String?, sourceDeviceDead: Bool) async throws {
        currentDeviceUIDs = newDeviceUIDs
        tapSourceDeviceUID = preferredTapSourceDeviceUID
        updateDevicesCalls.append((deviceUIDs: newDeviceUIDs, preferredTapSource: preferredTapSourceDeviceUID))
    }

    func hasRecentAudioCallback(within seconds: Double) -> Bool { false }
    func isHealthCheckEligible(minActiveSeconds: Double) -> Bool { false }

    func refreshTapSource(_ preferredDeviceUID: String?) async throws {
        tapSourceDeviceUID = preferredDeviceUID
        refreshTapSourceCalls.append(preferredDeviceUID)
    }
}

// MARK: - Process monitor stub

@MainActor
final class StubProcessMonitor: AudioProcessMonitoring {
    var activeApps: [AudioApp] = []
    var onAppsChanged: (([AudioApp]) -> Void)?
    func start() {}
    func stop() {}
}

// MARK: - Fixture

@MainActor
private struct Fixture {
    let engine: AudioEngine
    let settings: SettingsManager
    let deviceMonitor: MockAudioDeviceMonitor
    let deviceVolume: MockDeviceVolumeProviding
    let app: AudioApp
    let device: AudioDevice
    let lastTap: () -> RecordingProcessTapController?
}

@MainActor
private func makeFixture(
    supportsAutoEQ: Bool = true,
    deviceVolume: Float = 0.75
) -> Fixture {
    let tempDir = FileManager.default.temporaryDirectory
        .appendingPathComponent(UUID().uuidString)
    let settings = SettingsManager(directory: tempDir)

    let deviceMonitor = MockAudioDeviceMonitor()
    let device = AudioDevice(
        id: AudioDeviceID(99),
        uid: "uid-test",
        name: "Test Output",
        icon: nil,
        supportsAutoEQ: supportsAutoEQ
    )
    deviceMonitor.addOutputDevice(device)

    let mockVolume = MockDeviceVolumeProviding(deviceMonitor: deviceMonitor)
    mockVolume.volumes[device.id] = deviceVolume

    let app = AudioApp(
        id: 12345,
        processObjectIDs: [],
        name: "TestApp",
        icon: NSImage(),
        bundleID: "com.test.tapinitial"
    )

    let processMonitor = StubProcessMonitor()
    processMonitor.activeApps = [app]

    // Capture every tap the factory hands out so tests can read the captured
    // event log. Mutable box lets the closure write into the test scope.
    let box = TapBox()

    // ensureTapExists guards on permission.status == .authorized. The TCC SPI
    // preflight returns -1 (unknown) under xctest, so we force it to authorized
    // via the internal(set) status property exposed by @testable import.
    let permission = AudioRecordingPermission()
    permission.status = .authorized

    let engine = AudioEngine(
        permission: permission,
        settingsManager: settings,
        autoEQProfileManager: AutoEQProfileManager(),
        deviceProvider: deviceMonitor,
        processMonitor: processMonitor,
        deviceVolumeMonitor: mockVolume,
        tapFactory: { app, uids, _ in
            let tap = RecordingProcessTapController(app: app, deviceUIDs: uids)
            box.last = tap
            return tap
        },
        startMonitorsAutomatically: false
    )

    return Fixture(
        engine: engine,
        settings: settings,
        deviceMonitor: deviceMonitor,
        deviceVolume: mockVolume,
        app: app,
        device: device,
        lastTap: { box.last }
    )
}

@MainActor
private final class TapBox {
    var last: RecordingProcessTapController?
}

// MARK: - Suite

@Suite("AudioEngine.tapInitialState — first-sound fix (PR-1)")
@MainActor
struct AudioEngineTapInitialStateTests {

    // MARK: Single-knob derivation

    @Test("EQ settings persisted for this app land in TapInitialState.eqSettings")
    func eqSettingsAreCarried() throws {
        let fix = makeFixture()
        let custom = EQSettings(bandGains: [3, 0, -2, 0, 0, 0, 0, 0, 0, 4], isEnabled: true)
        fix.settings.setEQSettings(custom, for: fix.app.persistenceIdentifier)

        fix.engine.setDevice(for: fix.app, deviceUID: fix.device.uid)

        let snap = try #require(capturedInitial(fix))
        #expect(snap.eqSettings == custom)
    }

    @Test("autoEQPreampEnabled mirrors settingsManager.autoEQPreampEnabled",
          arguments: [true, false])
    func autoEQPreampEnabledMirrored(value: Bool) throws {
        let fix = makeFixture()
        fix.settings.autoEQPreampEnabled = value

        fix.engine.setDevice(for: fix.app, deviceUID: fix.device.uid)

        let snap = try #require(capturedInitial(fix))
        #expect(snap.autoEQPreampEnabled == value)
    }

    @Test("loudnessCompensationEnabled mirrors appSettings.loudnessCompensationEnabled",
          arguments: [true, false])
    func loudnessCompensationFlagMirrored(value: Bool) throws {
        let fix = makeFixture()
        var s = fix.settings.appSettings
        s.loudnessCompensationEnabled = value
        fix.settings.updateAppSettings(s)

        fix.engine.setDevice(for: fix.app, deviceUID: fix.device.uid)

        let snap = try #require(capturedInitial(fix))
        #expect(snap.loudnessCompensationEnabled == value)
    }

    @Test("loudnessEqualizerSettings.enabled mirrors appSettings.loudnessEqualizationEnabled",
          arguments: [true, false])
    func loudnessEqualizerFlagMirrored(value: Bool) throws {
        let fix = makeFixture()
        var s = fix.settings.appSettings
        s.loudnessEqualizationEnabled = value
        fix.settings.updateAppSettings(s)

        fix.engine.setDevice(for: fix.app, deviceUID: fix.device.uid)

        let snap = try #require(capturedInitial(fix))
        #expect(snap.loudnessEqualizerSettings.enabled == value)
    }

    @Test("loudnessVolume = currentDeviceVolume × per-app volume")
    func loudnessVolumeIsProduct() throws {
        let fix = makeFixture(deviceVolume: 0.5)
        fix.engine.volumeState.setVolume(for: fix.app.id, to: 0.4, identifier: fix.app.persistenceIdentifier)

        fix.engine.setDevice(for: fix.app, deviceUID: fix.device.uid)

        let snap = try #require(capturedInitial(fix))
        // applyTapOutputState() runs before tapInitialState() is built, so
        // currentDeviceVolume is 0.5 (from MockDeviceVolumeProviding.volumes).
        // loudnessVolume should be deviceVolume (0.5) × appVolume (0.4) = 0.2.
        #expect(abs(snap.loudnessVolume - 0.2) < 1e-6)
    }

    // MARK: AutoEQ profile resolution

    @Test("autoEQProfile is nil when the device does not support AutoEQ")
    func autoEQNilForUnsupportedDevice() throws {
        let fix = makeFixture(supportsAutoEQ: false)
        // Even if a selection exists, an unsupported device must skip AutoEQ.
        fix.settings.setAutoEQSelection(
            for: fix.device.uid,
            to: AutoEQSelection(profileID: "any-id", isEnabled: true)
        )

        fix.engine.setDevice(for: fix.app, deviceUID: fix.device.uid)

        let snap = try #require(capturedInitial(fix))
        #expect(snap.autoEQProfileID == nil)
    }

    @Test("autoEQProfile is nil when no selection is persisted for the device")
    func autoEQNilWithNoSelection() throws {
        let fix = makeFixture(supportsAutoEQ: true)
        // Don't set any selection.

        fix.engine.setDevice(for: fix.app, deviceUID: fix.device.uid)

        let snap = try #require(capturedInitial(fix))
        #expect(snap.autoEQProfileID == nil)
    }

    @Test("autoEQProfile is nil when the selection is disabled")
    func autoEQNilWhenSelectionDisabled() throws {
        let fix = makeFixture(supportsAutoEQ: true)
        fix.settings.setAutoEQSelection(
            for: fix.device.uid,
            to: AutoEQSelection(profileID: "any-id", isEnabled: false)
        )

        fix.engine.setDevice(for: fix.app, deviceUID: fix.device.uid)

        let snap = try #require(capturedInitial(fix))
        #expect(snap.autoEQProfileID == nil)
    }

    @Test("autoEQProfile is nil when selection is enabled but profile is not in the cache")
    func autoEQNilWhenProfileNotCached() throws {
        // Default AutoEQProfileManager has no profiles cached for "missing-id".
        // The pre-activate synchronous lookup must return nil so that
        // ensureTapExists falls through to the async resolve branch.
        let fix = makeFixture(supportsAutoEQ: true)
        fix.settings.setAutoEQSelection(
            for: fix.device.uid,
            to: AutoEQSelection(profileID: "missing-id", isEnabled: true)
        )

        fix.engine.setDevice(for: fix.app, deviceUID: fix.device.uid)

        let snap = try #require(capturedInitial(fix))
        #expect(snap.autoEQProfileID == nil)
    }

    // MARK: Ordering / post-activation behaviour

    @Test("activate(initial:) is the first event the controller observes")
    func activateIsFirstEvent() throws {
        let fix = makeFixture()
        fix.engine.setDevice(for: fix.app, deviceUID: fix.device.uid)

        let tap = try #require(fix.lastTap())
        let firstEvent = try #require(tap.events.first)
        if case .activate = firstEvent {
            // ok
        } else {
            Issue.record("First event was \(firstEvent), expected .activate")
        }
    }

    @Test("No EQ/AutoEQ/Loudness mutation runs BEFORE activate(initial:) — the apply-initial-state contract")
    func noMutationBeforeActivate() throws {
        // The core PR-1 invariant: every processor-state knob the audio thread
        // can observe must be set via TapInitialState, not via post-construction
        // calls that race with AudioDeviceStart. We assert this by checking
        // that no .updateEQSettings / .updateAutoEQProfile / .setAutoEQPreampEnabled
        // / .updateLoudnessCompensation / .updateLoudnessEqualization is recorded
        // BEFORE the .activate event in the tap's event log.
        //
        // Exercises a realistic config (AutoEQ-capable device with an enabled
        // selection whose profile is uncached) so applyAutoEQToTap runs
        // post-activate — proving the engine's fallback path doesn't accidentally
        // fire before activate.
        let fix = makeFixture(supportsAutoEQ: true)
        fix.settings.setAutoEQSelection(
            for: fix.device.uid,
            to: AutoEQSelection(profileID: "missing-id", isEnabled: true)
        )
        let custom = EQSettings(bandGains: [1, 1, 1, 1, 1, 1, 1, 1, 1, 1], isEnabled: true)
        fix.settings.setEQSettings(custom, for: fix.app.persistenceIdentifier)
        var s = fix.settings.appSettings
        s.loudnessCompensationEnabled = true
        s.loudnessEqualizationEnabled = true
        fix.settings.updateAppSettings(s)

        fix.engine.setDevice(for: fix.app, deviceUID: fix.device.uid)

        let tap = try #require(fix.lastTap())
        let activateIndex = try #require(tap.events.firstIndex { event in
            if case .activate = event { return true }
            return false
        })

        for event in tap.events.prefix(activateIndex) {
            switch event {
            case .updateEQSettings, .updateAutoEQProfile, .setAutoEQPreampEnabled,
                 .updateLoudnessCompensation, .updateLoudnessEqualization:
                Issue.record("Pre-activate mutation breaks the apply-initial-state contract: \(event)")
            case .activate, .invalidate:
                break
            }
        }
    }

    @Test("Cache-miss AutoEQ: applyAutoEQToTap fires its sync nil-set after activate")
    func cacheMissTriggersPostActivateNilSet() throws {
        // Device supports AutoEQ + selection is enabled but profile is missing
        // from cache → ensureTapExists calls applyAutoEQToTap, which sets the
        // profile to nil synchronously before kicking off async resolution.
        // Verifies the engine's fallback path is reached when (and only when)
        // the synchronous pre-activate lookup misses.
        let fix = makeFixture(supportsAutoEQ: true)
        fix.settings.setAutoEQSelection(
            for: fix.device.uid,
            to: AutoEQSelection(profileID: "missing-id", isEnabled: true)
        )

        fix.engine.setDevice(for: fix.app, deviceUID: fix.device.uid)

        let tap = try #require(fix.lastTap())
        // The first event must still be .activate (apply-initial-state ordering)
        if case .activate = tap.events.first {
            // ok
        } else {
            Issue.record("activate(initial:) was not first event")
        }
        // A post-activate updateAutoEQProfile(nil) must be present from
        // applyAutoEQToTap's sync nil-set on cache miss.
        let postActivateAutoEQ = tap.events.dropFirst().compactMap { event -> String?? in
            if case let .updateAutoEQProfile(id) = event { return Optional(id) }
            return nil
        }
        #expect(postActivateAutoEQ.contains(where: { $0 == nil }))
    }
}

// MARK: - Helpers

@MainActor
private func capturedInitial(_ fix: Fixture) -> RecordingProcessTapController.TapInitialStateSnapshot? {
    guard let tap = fix.lastTap() else { return nil }
    for event in tap.events {
        if case let .activate(snapshot) = event { return snapshot }
    }
    return nil
}

// MARK: - Mock contract

@Suite("RecordingProcessTapController — protocol contract")
@MainActor
struct RecordingProcessTapControllerContractTests {
    @Test("Mock records activate, then mutation events, in invocation order")
    func recordsCallOrder() throws {
        let app = AudioApp(
            id: 1,
            processObjectIDs: [],
            name: "X",
            icon: NSImage(),
            bundleID: "com.x"
        )
        let tap = RecordingProcessTapController(app: app, deviceUIDs: ["uid"])

        try tap.activate(initial: TapInitialState())
        tap.updateEQSettings(EQSettings.flat)
        tap.updateAutoEQProfile(nil)

        #expect(tap.events.count == 3)
        if case .activate = tap.events[0] {} else { Issue.record("expected .activate at 0") }
        if case .updateEQSettings = tap.events[1] {} else { Issue.record("expected .updateEQSettings at 1") }
        if case .updateAutoEQProfile = tap.events[2] {} else { Issue.record("expected .updateAutoEQProfile at 2") }
    }

    @Test("Default property values match real controller defaults")
    func defaultsMatchProductionController() {
        let app = AudioApp(
            id: 1,
            processObjectIDs: [],
            name: "X",
            icon: NSImage(),
            bundleID: "com.x"
        )
        let tap = RecordingProcessTapController(app: app, deviceUIDs: ["uid"])

        // ProcessTapController's nonisolated(unsafe) defaults from source.
        #expect(tap.volume == 1.0)
        #expect(tap.isMuted == false)
        #expect(tap.currentDeviceVolume == 1.0)
        #expect(tap.isDeviceMuted == false)
        #expect(tap.audioLevel == 0.0)
        #expect(tap.tapSourceDeviceUID == nil)
        #expect(tap.currentDeviceUID == "uid")
    }

    @Test("Backward-compatible activate() convenience routes through activate(initial:)")
    func convenienceActivateRoutesThroughInitial() throws {
        let app = AudioApp(
            id: 1,
            processObjectIDs: [],
            name: "X",
            icon: NSImage(),
            bundleID: "com.x"
        )
        let tap = RecordingProcessTapController(app: app, deviceUIDs: ["uid"])

        // Convenience extension on the protocol: should funnel through activate(initial:)
        // with a default TapInitialState — proves no caller can sneak around the
        // initial-state contract by calling the old no-arg overload.
        try tap.activate()
        if case let .activate(snap) = tap.events.first {
            #expect(snap.autoEQProfileID == nil)
            #expect(snap.loudnessCompensationEnabled == false)
            #expect(snap.loudnessEqualizerSettings.enabled == false)
            #expect(snap.autoEQPreampEnabled == false)
            #expect(snap.eqSettings == EQSettings.flat)
            #expect(snap.loudnessVolume == 1.0)
        } else {
            Issue.record("activate() did not record an .activate event")
        }
    }
}

// MARK: - Multichannel Default Tap Source Regression Tests (#508)

@MainActor
private struct MultichannelFixture {
    let engine: AudioEngine
    let settings: SettingsManager
    let deviceMonitor: MockAudioDeviceMonitor
    let deviceVolume: MockDeviceVolumeProviding
    let app: AudioApp
    let speakers2ch: AudioDevice
    let solo2ch: AudioDevice
    let studioDisplay8ch: AudioDevice
    let blackHole16ch: AudioDevice
    let scarlett20ch: AudioDevice
    let lastTap: () -> RecordingProcessTapController?
    let factorySources: () -> [String?]
}

@MainActor
private func makeMultichannelFixture(initialDefaultUID: String) -> MultichannelFixture {
    let tempDir = FileManager.default.temporaryDirectory
        .appendingPathComponent(UUID().uuidString)
    let settings = SettingsManager(directory: tempDir)

    let deviceMonitor = MockAudioDeviceMonitor()
    let speakers2ch = AudioDevice(
        id: AudioDeviceID(101), uid: "uid-speakers-2ch", name: "MacBook Speakers",
        icon: nil, supportsAutoEQ: false, outputChannelCount: 2
    )
    let solo2ch = AudioDevice(
        id: AudioDeviceID(102), uid: "uid-scarlett-solo-2ch", name: "Scarlett Solo",
        icon: nil, supportsAutoEQ: false, outputChannelCount: 2
    )
    let studioDisplay8ch = AudioDevice(
        id: AudioDeviceID(103), uid: "uid-studio-display-8ch", name: "Studio Display Speakers",
        icon: nil, supportsAutoEQ: false, outputChannelCount: 8
    )
    let blackHole16ch = AudioDevice(
        id: AudioDeviceID(104), uid: "uid-blackhole-16ch", name: "BlackHole 16ch",
        icon: nil, supportsAutoEQ: false, outputChannelCount: 16
    )
    let scarlett20ch = AudioDevice(
        id: AudioDeviceID(105), uid: "uid-scarlett-18i20-20ch", name: "Scarlett 18i20",
        icon: nil, supportsAutoEQ: false, outputChannelCount: 20
    )
    for device in [speakers2ch, solo2ch, studioDisplay8ch, blackHole16ch, scarlett20ch] {
        deviceMonitor.addOutputDevice(device)
    }

    let mockVolume = MockDeviceVolumeProviding(deviceMonitor: deviceMonitor)
    mockVolume.defaultDeviceUID = initialDefaultUID
    if let initialDevice = deviceMonitor.device(for: initialDefaultUID) {
        mockVolume.defaultDeviceID = initialDevice.id
    }

    let app = AudioApp(
        id: 54321,
        processObjectIDs: [],
        name: "Spotify",
        icon: NSImage(),
        bundleID: "com.spotify.client"
    )
    let processMonitor = StubProcessMonitor()
    processMonitor.activeApps = [app]

    let box = TapBox()
    let sourceRecorder = TapSourceRecorder()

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
            sourceRecorder.sources.append(preferredSource)
            let tap = RecordingProcessTapController(
                app: app,
                deviceUIDs: uids,
                tapSourceDeviceUID: preferredSource
            )
            box.last = tap
            return tap
        },
        isAlive: { _ in true },
        startMonitorsAutomatically: false
    )

    return MultichannelFixture(
        engine: engine,
        settings: settings,
        deviceMonitor: deviceMonitor,
        deviceVolume: mockVolume,
        app: app,
        speakers2ch: speakers2ch,
        solo2ch: solo2ch,
        studioDisplay8ch: studioDisplay8ch,
        blackHole16ch: blackHole16ch,
        scarlett20ch: scarlett20ch,
        lastTap: { box.last },
        factorySources: { sourceRecorder.sources }
    )
}

@MainActor
private final class TapSourceRecorder {
    var sources: [String?] = []
}

@MainActor
private func waitForCondition(
    timeoutIterations: Int = 50,
    _ condition: @MainActor () -> Bool
) async {
    for _ in 0..<timeoutIterations {
        if condition() { return }
        await Task.yield()
    }
}

@Suite("AudioEngine — Multichannel default tap source (#508)")
@MainActor
struct AudioEngineMultichannelTapSourceTests {

    @Test("Explicitly-routed app on 2ch target uses stream-specific tap when default is 8ch Studio Display")
    func explicitTwoChannelTargetWith8chDefault() throws {
        let fix = makeMultichannelFixture(initialDefaultUID: "uid-studio-display-8ch")

        fix.engine.setDevice(for: fix.app, deviceUID: fix.solo2ch.uid)

        let tap = try #require(fix.lastTap())
        #expect(tap.currentDeviceUID == fix.solo2ch.uid)
        #expect(fix.factorySources() == [fix.studioDisplay8ch.uid])
        #expect(tap.tapSourceDeviceUID == fix.studioDisplay8ch.uid)
    }

    @Test("Explicitly-routed app on 20ch Scarlett uses stream-specific tap when default is 16ch BlackHole")
    func explicit20chTargetWith16chDefault() throws {
        let fix = makeMultichannelFixture(initialDefaultUID: "uid-blackhole-16ch")

        fix.engine.setDevice(for: fix.app, deviceUID: fix.scarlett20ch.uid)

        let tap = try #require(fix.lastTap())
        #expect(tap.currentDeviceUID == fix.scarlett20ch.uid)
        #expect(tap.tapSourceDeviceUID == fix.blackHole16ch.uid)
    }

    @Test("Explicitly-routed app keeps stereo mixdown (nil) when default is 2ch")
    func explicitTargetWith2chDefaultUsesStereoMixdown() throws {
        let fix = makeMultichannelFixture(initialDefaultUID: "uid-speakers-2ch")

        fix.engine.setDevice(for: fix.app, deviceUID: fix.scarlett20ch.uid)

        let tap = try #require(fix.lastTap())
        #expect(tap.currentDeviceUID == fix.scarlett20ch.uid)
        #expect(tap.tapSourceDeviceUID == nil)
    }

    @Test("Switching system default 2ch -> 8ch -> 16ch -> 2ch refreshes explicitly-routed tap even with no followsDefault apps")
    func defaultSwitchRefreshesExplicitTapSource() async throws {
        let fix = makeMultichannelFixture(initialDefaultUID: "uid-speakers-2ch")
        fix.engine.setDevice(for: fix.app, deviceUID: fix.solo2ch.uid)

        let tap = try #require(fix.lastTap())
        #expect(tap.tapSourceDeviceUID == nil)

        // 2ch -> 8ch via macOS System Settings callback
        fix.deviceVolume.defaultDeviceUID = fix.studioDisplay8ch.uid
        fix.deviceVolume.onDefaultDeviceChanged?(fix.studioDisplay8ch.uid)
        await waitForCondition { tap.refreshTapSourceCalls.count == 1 }
        #expect(tap.tapSourceDeviceUID == fix.studioDisplay8ch.uid)

        // 8ch -> 16ch
        fix.deviceVolume.defaultDeviceUID = fix.blackHole16ch.uid
        fix.deviceVolume.onDefaultDeviceChanged?(fix.blackHole16ch.uid)
        await waitForCondition { tap.refreshTapSourceCalls.count == 2 }
        #expect(tap.tapSourceDeviceUID == fix.blackHole16ch.uid)

        // 16ch -> 2ch
        fix.deviceVolume.defaultDeviceUID = fix.speakers2ch.uid
        fix.deviceVolume.onDefaultDeviceChanged?(fix.speakers2ch.uid)
        await waitForCondition { tap.refreshTapSourceCalls.count == 3 }
        #expect(tap.tapSourceDeviceUID == nil)
        #expect(tap.refreshTapSourceCalls == [fix.studioDisplay8ch.uid, fix.blackHole16ch.uid, nil])
    }

    @Test("Changing system default via FineTune UI setDefaultOutputDevice refreshes explicitly-routed taps even while HAL defaultDeviceUID is still stale")
    func setDefaultOutputDeviceRefreshesExplicitTap() async throws {
        let fix = makeMultichannelFixture(initialDefaultUID: "uid-speakers-2ch")
        fix.engine.setDevice(for: fix.app, deviceUID: fix.solo2ch.uid)

        let tap = try #require(fix.lastTap())
        #expect(tap.tapSourceDeviceUID == nil)

        // Intentionally do NOT pre-set fix.deviceVolume.defaultDeviceUID: in production
        // setDefaultDevice updates defaultDeviceUID asynchronously via HAL callback.
        let changed = fix.engine.setDefaultOutputDevice(fix.scarlett20ch.id)
        #expect(changed)

        await waitForCondition { tap.refreshTapSourceCalls.count == 1 }
        #expect(tap.tapSourceDeviceUID == fix.scarlett20ch.uid)
    }

    @Test("Pinning a follows-default app to the same 20ch device keeps its stream-specific tap source")
    func pinFollowsDefaultOn20chKeepsStreamTap() async throws {
        let fix = makeMultichannelFixture(initialDefaultUID: "uid-scarlett-18i20-20ch")
        fix.engine.setDevice(for: fix.app, deviceUID: nil)

        let tap = try #require(fix.lastTap())
        #expect(tap.tapSourceDeviceUID == fix.scarlett20ch.uid)

        // Pin explicitly to the same 20ch device (still system default)
        fix.engine.setDevice(for: fix.app, deviceUID: fix.scarlett20ch.uid)
        await Task.yield()
        await Task.yield()

        #expect(tap.tapSourceDeviceUID == fix.scarlett20ch.uid)
        #expect(tap.refreshTapSourceCalls.isEmpty)
    }

    @Test("Pinning a follows-default app to the same 2ch device still transitions tap source to stereo mixdown")
    func pinFollowsDefaultOn2chTransitionsToMixdown() async throws {
        let fix = makeMultichannelFixture(initialDefaultUID: "uid-speakers-2ch")
        fix.engine.setDevice(for: fix.app, deviceUID: nil)

        let tap = try #require(fix.lastTap())
        #expect(tap.tapSourceDeviceUID == fix.speakers2ch.uid)

        fix.engine.setDevice(for: fix.app, deviceUID: fix.speakers2ch.uid)
        await waitForCondition { tap.refreshTapSourceCalls.count == 1 }

        #expect(tap.tapSourceDeviceUID == nil)
        #expect(tap.refreshTapSourceCalls == [nil])
    }

    @Test("Multi-device routed app uses multichannel default as tap source and refreshes on default switch")
    func multiDeviceAppRefreshesOnMultichannelDefault() async throws {
        let fix = makeMultichannelFixture(initialDefaultUID: "uid-studio-display-8ch")
        fix.engine.setSelectedDeviceUIDs(for: fix.app, to: [fix.solo2ch.uid, fix.speakers2ch.uid])
        fix.engine.setDeviceSelectionMode(for: fix.app, to: .multi)

        await waitForCondition { fix.lastTap() != nil }
        let tap = try #require(fix.lastTap())
        #expect(tap.tapSourceDeviceUID == fix.studioDisplay8ch.uid)

        fix.deviceVolume.defaultDeviceUID = fix.speakers2ch.uid
        fix.deviceVolume.onDefaultDeviceChanged?(fix.speakers2ch.uid)
        await waitForCondition { tap.refreshTapSourceCalls.count == 1 }
        #expect(tap.tapSourceDeviceUID == nil)
    }

    @Test("Rapid back-to-back default flips (2ch -> 8ch -> 2ch) settle on the latest default without stale lock-in")
    func rapidDefaultFlipsDoNotLockInStaleSource() async throws {
        let fix = makeMultichannelFixture(initialDefaultUID: "uid-speakers-2ch")
        fix.engine.setDevice(for: fix.app, deviceUID: fix.solo2ch.uid)

        let tap = try #require(fix.lastTap())
        #expect(tap.tapSourceDeviceUID == nil)

        // Fire 2ch -> 8ch -> 2ch synchronously before any Task runs
        fix.deviceVolume.defaultDeviceUID = fix.studioDisplay8ch.uid
        fix.deviceVolume.onDefaultDeviceChanged?(fix.studioDisplay8ch.uid)
        fix.deviceVolume.defaultDeviceUID = fix.speakers2ch.uid
        fix.deviceVolume.onDefaultDeviceChanged?(fix.speakers2ch.uid)

        for _ in 0..<20 { await Task.yield() }
        #expect(tap.tapSourceDeviceUID == nil)
    }

    @Test("Disconnecting multichannel default updates explicit tap cleanly without racing already-switched fallback tap")
    func disconnectMultichannelDefaultSwitchesWithoutRacing() async throws {
        let fix = makeMultichannelFixture(initialDefaultUID: "uid-studio-display-8ch")
        // Priority: blackHole16ch > speakers2ch
        fix.settings.setDevicePriorityOrder([
            fix.studioDisplay8ch.uid,
            fix.blackHole16ch.uid,
            fix.speakers2ch.uid,
            fix.solo2ch.uid,
            fix.scarlett20ch.uid
        ])
        // App explicitly pinned to solo2ch while studioDisplay8ch is default
        fix.engine.setDevice(for: fix.app, deviceUID: fix.solo2ch.uid)

        let tap = try #require(fix.lastTap())
        #expect(tap.tapSourceDeviceUID == fix.studioDisplay8ch.uid)

        // Simulate studioDisplay8ch disconnecting while defaultDeviceUID is still stale on HAL
        fix.deviceMonitor.removeOutputDevice(uid: fix.studioDisplay8ch.uid)
        fix.deviceMonitor.onDeviceDisconnected?(fix.studioDisplay8ch.uid, fix.studioDisplay8ch.name)

        await waitForCondition { tap.tapSourceDeviceUID == fix.blackHole16ch.uid }
        #expect(tap.tapSourceDeviceUID == fix.blackHole16ch.uid)
        #expect(tap.refreshTapSourceCalls == [fix.blackHole16ch.uid])
    }

    @Test("Reconnecting higher-priority multichannel device switches pinned app once with new multichannel tap source")
    func reconnectHigherPriorityMultichannelDeviceDoesNotSelfCancel() async throws {
        let fix = makeMultichannelFixture(initialDefaultUID: "uid-speakers-2ch")
        // Remove scarlett20ch initially, persist pinning to scarlett20ch, and put scarlett20ch at top of priority
        fix.settings.setDevicePriorityOrder([
            fix.scarlett20ch.uid,
            fix.speakers2ch.uid,
            fix.solo2ch.uid
        ])
        fix.deviceMonitor.removeOutputDevice(uid: fix.scarlett20ch.uid)
        // Start app on speakers2ch, then persist preference to scarlett20ch (simulating prior disconnect)
        fix.engine.setDevice(for: fix.app, deviceUID: fix.speakers2ch.uid)
        fix.settings.setDeviceRouting(for: fix.app.persistenceIdentifier, deviceUID: fix.scarlett20ch.uid)

        let tap = try #require(fix.lastTap())
        #expect(tap.currentDeviceUID == fix.speakers2ch.uid)
        #expect(tap.tapSourceDeviceUID == nil)

        // Reconnect scarlett20ch (which is also highest priority → becomes new default)
        fix.deviceMonitor.addOutputDevice(fix.scarlett20ch)
        fix.deviceMonitor.onDeviceConnected?(fix.scarlett20ch.uid, fix.scarlett20ch.name)

        await waitForCondition { tap.currentDeviceUID == fix.scarlett20ch.uid }
        for _ in 0..<10 { await Task.yield() }

        #expect(tap.currentDeviceUID == fix.scarlett20ch.uid)
        #expect(tap.tapSourceDeviceUID == fix.scarlett20ch.uid)
        #expect(tap.switchDeviceCalls.count == 1)
        #expect(tap.refreshTapSourceCalls.isEmpty)
    }

    @Test("Reconnecting higher-priority multichannel device that macOS already made default before debounce refreshes explicit taps")
    func reconnectDeviceAlreadyDefaultRefreshesExplicitTap() async throws {
        let fix = makeMultichannelFixture(initialDefaultUID: "uid-speakers-2ch")
        fix.settings.setDevicePriorityOrder([
            fix.studioDisplay8ch.uid,
            fix.speakers2ch.uid,
            fix.solo2ch.uid
        ])
        fix.deviceMonitor.removeOutputDevice(uid: fix.studioDisplay8ch.uid)
        fix.engine.setDevice(for: fix.app, deviceUID: fix.solo2ch.uid)

        let tap = try #require(fix.lastTap())
        #expect(tap.tapSourceDeviceUID == nil)

        // Simulate macOS switching default BEFORE 50ms device-list debounce adds studioDisplay8ch
        fix.deviceVolume.defaultDeviceUID = fix.studioDisplay8ch.uid
        fix.deviceVolume.onDefaultDeviceChanged?(fix.studioDisplay8ch.uid)
        for _ in 0..<5 { await Task.yield() }
        #expect(tap.tapSourceDeviceUID == nil)

        // Now device list refreshes and reports studioDisplay8ch connected
        fix.deviceMonitor.addOutputDevice(fix.studioDisplay8ch)
        fix.deviceMonitor.onDeviceConnected?(fix.studioDisplay8ch.uid, fix.studioDisplay8ch.name)

        await waitForCondition { tap.tapSourceDeviceUID == fix.studioDisplay8ch.uid }
        #expect(tap.tapSourceDeviceUID == fix.studioDisplay8ch.uid)
    }

    @Test("Switching explicit 2ch app to follows-default on the same 2ch device upgrades tap source from nil to defaultUID")
    func explicitToFollowsDefaultOnSame2chDeviceRefreshesTapSource() async throws {
        let fix = makeMultichannelFixture(initialDefaultUID: "uid-speakers-2ch")
        fix.engine.setDevice(for: fix.app, deviceUID: fix.speakers2ch.uid)

        let tap = try #require(fix.lastTap())
        #expect(tap.tapSourceDeviceUID == nil)

        fix.engine.setDevice(for: fix.app, deviceUID: nil)
        await waitForCondition { tap.refreshTapSourceCalls.count == 1 }
        #expect(tap.tapSourceDeviceUID == fix.speakers2ch.uid)
    }
}

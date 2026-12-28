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
    var hasStableBluetoothOutput = false
    private(set) var gainAtActivation: Float?

    init(app: AudioApp, deviceUIDs: [String]) {
        self.app = app
        self.currentDeviceUIDs = deviceUIDs
    }

    func activate(initial: TapInitialState) throws {
        gainAtActivation = volume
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
    }

    func updateDevices(to newDeviceUIDs: [String], preferredTapSourceDeviceUID: String?, sourceDeviceDead: Bool) async throws {
        currentDeviceUIDs = newDeviceUIDs
    }

    func hasRecentAudioCallback(within seconds: Double) -> Bool { false }
    func isHealthCheckEligible(minActiveSeconds: Double) -> Bool { false }

    func refreshTapSource(_ preferredDeviceUID: String?) async throws {}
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
    let processMonitor: StubProcessMonitor
    let lastTap: () -> RecordingProcessTapController?
}

@MainActor
private func makeFixture(
    supportsAutoEQ: Bool = true,
    deviceVolume: Float = 0.75,
    bluetooth: Bool = false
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
        isBluetooth: { bluetooth && $0 == device.id },
        isAlive: { _ in true },
        startMonitorsAutomatically: false
    )

    return Fixture(
        engine: engine,
        settings: settings,
        deviceMonitor: deviceMonitor,
        deviceVolume: mockVolume,
        app: app,
        device: device,
        processMonitor: processMonitor,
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

@MainActor
@Suite("AudioEngine — idle Bluetooth handoff")
struct BluetoothHandoffTests {
    private func startPlayback(_ fix: Fixture) throws -> RecordingProcessTapController {
        fix.deviceVolume.defaultDeviceID = fix.device.id
        fix.deviceVolume.defaultDeviceUID = fix.device.uid
        fix.engine.applyPersistedSettings()
        let tap = try #require(fix.lastTap())
        tap.hasStableBluetoothOutput = true
        return tap
    }

    private func setPlaying(_ playing: Bool, _ fix: Fixture) {
        fix.processMonitor.activeApps = playing ? [fix.app] : []
        fix.processMonitor.onAppsChanged?(fix.processMonitor.activeApps)
    }

    @Test("Release the idle Bluetooth output promptly, then recreate the tap on resume")
    func releasesAndResumes() async throws {
        let fix = makeFixture()
        defer { fix.engine.stop() }
        let tap = try startPlayback(fix)
        setPlaying(false, fix)
        try await Task.sleep(for: .seconds(2))
        #expect(tap.events.contains(.invalidate))
        setPlaying(true, fix)
        #expect(fix.lastTap() !== tap)
    }

    @Test("A quick resume keeps the existing tap until playback stops again")
    func quickResume() async throws {
        let fix = makeFixture()
        defer { fix.engine.stop() }
        let tap = try startPlayback(fix)
        setPlaying(false, fix)
        try await Task.sleep(for: .milliseconds(600))
        setPlaying(true, fix)
        try await Task.sleep(for: .seconds(1))
        #expect(fix.lastTap() === tap)
        #expect(!tap.events.contains(.invalidate))
        setPlaying(false, fix)
        try await Task.sleep(for: .seconds(2))
        #expect(tap.events.contains(.invalidate))
    }

    enum ProtectedRoute: CaseIterable {
        case wired, software, explicit, multiple, switchedDefault, transitioning
    }

    @Test("Keep the normal grace outside stable native Bluetooth playback",
          arguments: ProtectedRoute.allCases)
    func preservesNormalGrace(_ route: ProtectedRoute) async throws {
        let fix = makeFixture()
        defer { fix.engine.stop() }
        let identifier = fix.app.persistenceIdentifier
        switch route {
        case .software:
            fix.deviceVolume.defaultTier = .software
        case .explicit:
            fix.settings.setDeviceRouting(for: identifier, deviceUID: fix.device.uid)
        case .multiple:
            fix.settings.setDeviceSelectionMode(for: identifier, to: .multi)
            fix.settings.setSelectedDeviceUIDs(for: identifier, to: [fix.device.uid])
        default:
            break
        }
        let tap = try startPlayback(fix)
        if route == .wired { tap.hasStableBluetoothOutput = false }
        setPlaying(false, fix)
        try await Task.sleep(for: .milliseconds(650))
        if route == .switchedDefault { fix.deviceVolume.defaultDeviceUID = "another-device" }
        if route == .transitioning { tap.hasStableBluetoothOutput = false }
        try await Task.sleep(for: .milliseconds(1350))
        #expect(!tap.events.contains(.invalidate))
        setPlaying(true, fix)
        #expect(fix.lastTap() === tap)
    }
}

@MainActor
@Suite("AudioEngine — native Bluetooth playback")
struct NativeBluetoothPlaybackTests {
    private func fixture() -> Fixture {
        let fix = makeFixture(bluetooth: true)
        fix.deviceVolume.defaultDeviceID = fix.device.id
        fix.deviceVolume.defaultDeviceUID = fix.device.uid
        return fix
    }

    @Test("A player can keep rendering after pause without FineTune owning the output")
    func nativeUntilNeeded() throws {
        let fix = fixture()
        defer { fix.engine.stop() }
        fix.engine.applyPersistedSettings()
        #expect(fix.lastTap() == nil)
        #expect(fix.engine.getDeviceUID(for: fix.app) == fix.device.uid)
        #expect(fix.engine.isFollowingDefault(for: fix.app))
        fix.deviceVolume.setVolume(for: fix.device.id, to: 0.25)
        fix.deviceVolume.setMute(for: fix.device.id, to: true)
        #expect(fix.lastTap() == nil)
        fix.engine.setMetersVisible(true)
        let meter = try #require(fix.lastTap())
        meter.hasStableBluetoothOutput = true
        fix.engine.setMetersVisible(false)
        #expect(meter.events.contains(.invalidate))
        fix.engine.setMute(for: fix.app, to: true)
        let muted = try #require(fix.lastTap())
        #expect(muted !== meter)
        #expect(muted.isMuted)
        muted.hasStableBluetoothOutput = true
        fix.engine.setMetersVisible(false)
        #expect(!muted.events.contains(.invalidate))
    }

    enum Processing: CaseIterable {
        case volume, mute, boost, equalizer, correction, compensation, loudness, explicit, multiple, software
    }

    @Test("Saved processing and explicit routes always get a tap", arguments: Processing.allCases)
    func persisted(_ kind: Processing) {
        let fix = fixture()
        defer { fix.engine.stop() }
        let id = fix.app.persistenceIdentifier
        switch kind {
        case .volume: fix.settings.setVolume(for: id, to: 0.5)
        case .mute: fix.settings.setMute(for: id, to: true)
        case .boost: fix.settings.setBoost(for: id, to: .x2)
        case .equalizer: fix.settings.setEQSettings(EQSettings(bandGains: [1]), for: id)
        case .correction: fix.settings.setAutoEQSelection(for: fix.device.uid, to: AutoEQSelection(profileID: "test", isEnabled: true))
        case .compensation: fix.settings.appSettings.loudnessCompensationEnabled = true
        case .loudness: fix.settings.appSettings.loudnessEqualizationEnabled = true
        case .explicit: fix.settings.setDeviceRouting(for: id, deviceUID: fix.device.uid)
        case .multiple: fix.settings.setDeviceSelectionMode(for: id, to: .multi)
        case .software: fix.deviceVolume.defaultTier = .software
        }
        fix.engine.applyPersistedSettings()
        #expect(fix.lastTap() != nil)
    }

    @Test("Use the latest browser audio helper when processing starts")
    func replacedHelper() throws {
        let fix = fixture()
        defer { fix.engine.stop() }
        fix.engine.applyPersistedSettings()
        let app = AudioApp(id: fix.app.id, processObjectIDs: [42], name: fix.app.name,
                           icon: fix.app.icon, bundleID: fix.app.bundleID, isHelperBacked: true)
        fix.processMonitor.activeApps = [app]
        fix.processMonitor.onAppsChanged?([app])
        fix.engine.setMetersVisible(true)
        let tap = try #require(fix.lastTap())
        #expect(tap.app.processObjectIDs == [42])
    }

    @Test("A control change starts processing immediately", arguments: Processing.allCases)
    func controls(_ kind: Processing) throws {
        let fix = fixture()
        defer { fix.engine.stop() }
        fix.engine.applyPersistedSettings()
        #expect(fix.lastTap() == nil)
        switch kind {
        case .volume: fix.engine.setVolume(for: fix.app, to: 0.5)
        case .mute: fix.engine.setMute(for: fix.app, to: true)
        case .boost: fix.engine.setBoost(for: fix.app, to: .x2)
        case .equalizer: fix.engine.setEQSettings(EQSettings(bandGains: [1]), for: fix.app)
        case .correction: fix.engine.setAutoEQProfile(for: fix.device.uid, profileID: "test")
        case .compensation: fix.engine.setLoudnessCompensationEnabled(true)
        case .loudness: fix.engine.setLoudnessEqualizationEnabled(true)
        case .explicit: fix.engine.setDevice(for: fix.app, deviceUID: fix.device.uid)
        case .multiple: fix.engine.setDeviceSelectionMode(for: fix.app, to: .multi)
        case .software:
            fix.deviceVolume.defaultTier = .software
            fix.deviceVolume.setVolume(for: fix.device.id, to: 0.25)
        }
        let tap = try #require(fix.lastTap())
        if kind == .volume { #expect(tap.volume == 0.5) }
        if kind == .boost { #expect(tap.volume == 2) }
        if kind == .mute { #expect(tap.isMuted) }
    }

    @Test("Return to USB during process disappearance seeds gain before starting the tap",
          arguments: [true, false])
    func fallback(muted: Bool) throws {
        let fix = fixture()
        defer { fix.engine.stop() }
        fix.engine.applyPersistedSettings()
        #expect(fix.lastTap() == nil)
        let desk = AudioDevice(id: 100, uid: "usb", name: "Desk", icon: nil, supportsAutoEQ: false)
        fix.deviceMonitor.addOutputDevice(desk)
        fix.deviceVolume.autoDetectedTiersByID[desk.id] = .software
        fix.deviceVolume.volumes[desk.id] = 0.12
        fix.deviceVolume.muteStates[desk.id] = muted
        fix.processMonitor.activeApps = []
        fix.processMonitor.onAppsChanged?([])
        fix.deviceVolume.defaultDeviceUID = desk.uid
        fix.deviceVolume.defaultDeviceID = desk.id
        fix.deviceVolume.onDefaultDeviceChanged?(desk.uid)
        let tap = try #require(fix.lastTap())
        #expect(tap.currentDeviceUID == desk.uid)
        #expect(tap.gainAtActivation == (muted ? 0 : 0.12))
        #expect(fix.engine.getDeviceUID(for: fix.app) == desk.uid)
    }
}

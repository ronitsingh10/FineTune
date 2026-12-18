// FineTuneTests/AudioEngineScreenCaptureTests.swift
//
// Verifies that taps are released while another app screen-captures system audio
// (so the capture doesn't hear every app twice, #118 / #292) and restored afterwards.

import Testing
import Foundation
import AppKit
import AudioToolbox
@testable import FineTune

@MainActor
final class StubSystemAudioCaptureMonitor: SystemAudioCaptureMonitoring {
    var isCapturing = false
    var onCaptureStateChanged: ((Bool) -> Void)?
    func start() {}
    func stop() {}

    func setCapturing(_ capturing: Bool) {
        isCapturing = capturing
        onCaptureStateChanged?(capturing)
    }
}

@MainActor
private final class CreatedTaps {
    var all: [RecordingProcessTapController] = []
    var live: [RecordingProcessTapController] {
        all.filter { !$0.events.contains(.invalidate) }
    }
}

@MainActor
private struct Fixture {
    let engine: AudioEngine
    let settings: SettingsManager
    let capture: StubSystemAudioCaptureMonitor
    let taps: CreatedTaps
    let app: AudioApp
}

@MainActor
private func makeFixture(capturingAtStart: Bool = false) -> Fixture {
    let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let settings = SettingsManager(directory: tempDir)

    let deviceMonitor = MockAudioDeviceMonitor()
    let device = AudioDevice(id: AudioDeviceID(77), uid: "uid-capture", name: "Speakers", icon: nil, supportsAutoEQ: false)
    deviceMonitor.addOutputDevice(device)
    let volume = MockDeviceVolumeProviding(deviceMonitor: deviceMonitor)
    volume.defaultDeviceUID = device.uid

    let app = AudioApp(id: 4242, processObjectIDs: [], name: "Game", icon: NSImage(), bundleID: "com.test.screencapture")
    let processMonitor = StubProcessMonitor()
    processMonitor.activeApps = [app]

    let capture = StubSystemAudioCaptureMonitor()
    capture.isCapturing = capturingAtStart

    let permission = AudioRecordingPermission()
    permission.status = .authorized

    let taps = CreatedTaps()
    let engine = AudioEngine(
        permission: permission,
        settingsManager: settings,
        autoEQProfileManager: AutoEQProfileManager(),
        deviceProvider: deviceMonitor,
        processMonitor: processMonitor,
        systemAudioCaptureMonitor: capture,
        deviceVolumeMonitor: volume,
        tapFactory: { app, uids, _ in
            let tap = RecordingProcessTapController(app: app, deviceUIDs: uids)
            taps.all.append(tap)
            return tap
        },
        startMonitorsAutomatically: false
    )
    return Fixture(engine: engine, settings: settings, capture: capture, taps: taps, app: app)
}

@Suite("AudioEngine — screen capture passthrough")
@MainActor
struct AudioEngineScreenCaptureTests {

    @Test("Apps are tapped normally when nothing is screen-capturing")
    func tapsWhenNotCapturing() {
        let fix = makeFixture()
        fix.engine.applyPersistedSettings()
        #expect(fix.taps.live.count == 1)
    }

    @Test("No tap is created while system audio is being screen-captured")
    func noTapWhileCapturing() {
        let fix = makeFixture(capturingAtStart: true)
        fix.engine.applyPersistedSettings()
        #expect(fix.taps.all.isEmpty)
        #expect(fix.engine.isPassingThroughForScreenCapture)
    }

    @Test("Capture starting releases live taps; capture ending re-taps")
    func releaseAndRestore() {
        let fix = makeFixture()
        fix.engine.applyPersistedSettings()
        #expect(fix.taps.live.count == 1)

        fix.capture.setCapturing(true)
        #expect(fix.taps.live.isEmpty)
        #expect(fix.taps.all.count == 1)

        // App-list churn mid-capture must not sneak a tap back in.
        fix.engine.applyPersistedSettings()
        #expect(fix.taps.live.isEmpty)

        fix.capture.setCapturing(false)
        #expect(fix.taps.live.count == 1)
        #expect(fix.taps.all.count == 2)
        #expect(fix.taps.live.first?.currentDeviceUIDs == ["uid-capture"])
    }

    @Test("Volume changed mid-capture is applied when the app is re-tapped")
    func volumeChangedDuringCaptureIsKept() {
        let fix = makeFixture()
        fix.engine.applyPersistedSettings()
        fix.capture.setCapturing(true)

        fix.engine.setVolume(for: fix.app, to: 0.3)

        fix.capture.setCapturing(false)
        #expect(fix.taps.live.count == 1)
        #expect(fix.taps.live.first?.volume == 0.3)
    }

    @Test("Setting off keeps taps during capture (previous behavior)")
    func settingOffKeepsTaps() {
        let fix = makeFixture()
        fix.settings.appSettings.pauseDuringScreenCapture = false
        fix.engine.applyPersistedSettings()

        fix.capture.setCapturing(true)
        #expect(fix.taps.live.count == 1)
        #expect(!fix.engine.isPassingThroughForScreenCapture)
    }

    @Test("Toggling the setting mid-capture releases or restores taps")
    func toggleMidCapture() {
        let fix = makeFixture()
        fix.settings.appSettings.pauseDuringScreenCapture = false
        fix.engine.applyPersistedSettings()
        fix.capture.setCapturing(true)
        #expect(fix.taps.live.count == 1)

        fix.settings.appSettings.pauseDuringScreenCapture = true
        fix.engine.reconcileScreenCapturePassthrough()
        #expect(fix.taps.live.isEmpty)

        fix.settings.appSettings.pauseDuringScreenCapture = false
        fix.engine.reconcileScreenCapturePassthrough()
        #expect(fix.taps.live.count == 1)
    }

    @Test("pauseDuringScreenCapture defaults to on, including for older settings files")
    func settingDefaultsOn() throws {
        #expect(AppSettings().pauseDuringScreenCapture == true)
        let decoded = try JSONDecoder().decode(AppSettings.self, from: Data("{}".utf8))
        #expect(decoded.pauseDuringScreenCapture == true)
    }
}

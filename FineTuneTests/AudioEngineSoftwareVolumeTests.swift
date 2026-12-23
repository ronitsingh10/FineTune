// FineTuneTests/AudioEngineSoftwareVolumeTests.swift
//
// Volume steps on devices without their own volume control (many USB mixers and interfaces)
// are applied by FineTune to every tap, on the main thread, once per key press.

import Testing
import Foundation
import AppKit
import AudioToolbox
@testable import FineTune

@Suite("AudioEngine — software device volume")
@MainActor
struct AudioEngineSoftwareVolumeTests {
    private let device = AudioDevice(id: 99, uid: "uid-usb", name: "USB Mixer", icon: nil, supportsAutoEQ: false)

    private func makeEngine(
        tier: VolumeControlTier,
        appCount: Int
    ) -> (engine: AudioEngine, volume: MockDeviceVolumeProviding, taps: [RecordingProcessTapController]) {
        let settings = SettingsManager(directory: FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString))
        let deviceMonitor = MockAudioDeviceMonitor()
        deviceMonitor.addOutputDevice(device)
        let volume = MockDeviceVolumeProviding(deviceMonitor: deviceMonitor)
        volume.defaultTier = tier
        volume.volumes[device.id] = 1.0

        let apps = (1...appCount).map {
            AudioApp(id: pid_t(1000 + $0), processObjectIDs: [], name: "App \($0)", icon: NSImage(), bundleID: "com.test.app\($0)")
        }
        let processMonitor = StubProcessMonitor()
        processMonitor.activeApps = apps
        let permission = AudioRecordingPermission()
        permission.status = .authorized

        final class Box { var taps: [RecordingProcessTapController] = [] }
        let box = Box()
        let engine = AudioEngine(
            permission: permission,
            settingsManager: settings,
            autoEQProfileManager: AutoEQProfileManager(),
            deviceProvider: deviceMonitor,
            processMonitor: processMonitor,
            deviceVolumeMonitor: volume,
            tapFactory: { app, uids, _ in
                let tap = RecordingProcessTapController(app: app, deviceUIDs: uids)
                box.taps.append(tap)
                return tap
            },
            startMonitorsAutomatically: false
        )
        for app in apps { engine.setDevice(for: app, deviceUID: device.uid) }
        return (engine, volume, box.taps)
    }

    @Test("A volume step reaches every tap on the device, scaled by each app's own volume")
    func stepReachesEveryTap() {
        let (engine, volume, taps) = makeEngine(tier: .software, appCount: 3)
        engine.setVolume(for: taps[0].app, to: 0.5)

        volume.setVolume(for: device.id, to: 0.25)

        #expect(taps.count == 3)
        for tap in taps {
            #expect(tap.volume == engine.getVolume(for: tap.app) * 0.25)
        }
        #expect(taps[0].volume == 0.125)
    }

    @Test("Muting silences every tap and unmuting restores the gain")
    func muteAndUnmute() {
        let (engine, volume, taps) = makeEngine(tier: .software, appCount: 2)
        volume.setVolume(for: device.id, to: 0.25)

        volume.setMute(for: device.id, to: true)
        #expect(taps.allSatisfy { $0.volume == 0 })

        volume.setMute(for: device.id, to: false)
        #expect(taps.allSatisfy { $0.volume == engine.getVolume(for: $0.app) * 0.25 })
    }

    @Test("Hardware volume is left to the device")
    func hardwareUntouched() {
        let (engine, volume, taps) = makeEngine(tier: .hardware, appCount: 2)
        volume.setVolume(for: device.id, to: 0.25)
        #expect(taps.allSatisfy { $0.volume == engine.getVolume(for: $0.app) })
    }

    @Test("A volume step costs the same number of Core Audio lookups for 1 app and 30")
    func lookupsDoNotScaleWithTaps() {
        func lookupsPerStep(appCount: Int) -> Int {
            let (engine, volume, _) = makeEngine(tier: .software, appCount: appCount)
            let before = volume.outputVolumeBackendCallCount
            volume.setVolume(for: device.id, to: 0.25)
            withExtendedLifetime(engine) {}
            return volume.outputVolumeBackendCallCount - before
        }
        let single = lookupsPerStep(appCount: 1)
        #expect(single > 0)
        #expect(lookupsPerStep(appCount: 30) == single)
    }
}

// FineTuneTests/DDCVolumeScalingTests.swift
// Tests for DDC VCP 0x62 volume scaling across monitors with non-100 maximums (#533).

#if !APP_STORE

import AudioToolbox
import Foundation
import Testing
@testable import FineTune

private final class MockDDCVolumeService: DDCVolumeControlling, @unchecked Sendable {
    struct WriteCall: Equatable, Sendable {
        let volume: Int
        let max: Int
    }

    private let lock = NSLock()
    private var readResult: (current: Int, max: Int)
    private var _writes: [WriteCall] = []

    init(current: Int = 0, max: Int = 100) {
        self.readResult = (current: current, max: max)
    }

    var writes: [WriteCall] {
        lock.lock()
        defer { lock.unlock() }
        return _writes
    }

    func clearWrites() {
        lock.lock()
        defer { lock.unlock() }
        _writes.removeAll()
    }

    func getAudioVolume() throws -> (current: Int, max: Int) {
        lock.lock()
        defer { lock.unlock() }
        return readResult
    }

    func setAudioVolume(_ volume: Int, max maxValue: Int) throws {
        lock.lock()
        defer { lock.unlock() }
        _writes.append(WriteCall(volume: volume, max: maxValue))
    }

    func waitForWrites(count: Int, timeout: Duration = .seconds(2)) async -> [WriteCall] {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            let snapshot = writes
            if snapshot.count >= count {
                return snapshot
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return writes
    }
}

@MainActor
private func makeController() throws -> (controller: DDCController, settings: SettingsManager, tempDir: URL) {
    let tempDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("FineTuneDDCTests-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    let settings = SettingsManager(directory: tempDir)
    let controller = DDCController(settingsManager: settings)
    return (controller, settings, tempDir)
}

@Suite("DDCController — VCP 0x62 volume scaling (#533)")
@MainActor
struct DDCControllerVolumeScalingTests {

    @Test("BenQ MA270U (max 50): read normalizes raw current to 0-100 percentage")
    func readNormalizesMax50() throws {
        let (controller, _, tempDir) = try makeController()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let deviceID: AudioDeviceID = 101
        let mock = MockDDCVolumeService(current: 38, max: 50)
        controller.applyProbeResults(
            services: [deviceID: mock],
            deviceUIDs: [deviceID: "BENQ-MA270U-1"],
            readVolumes: [deviceID: (current: 38, max: 50)]
        )

        #expect(controller.getVolume(for: deviceID) == 76)
    }

    @Test("BenQ MA270U (max 50): setVolume writes scaled raw value while caching percentage")
    func setVolumeScalesMax50() async throws {
        let (controller, settings, tempDir) = try makeController()
        defer {
            controller.stop()
            try? FileManager.default.removeItem(at: tempDir)
        }

        let deviceID: AudioDeviceID = 102
        let uid = "BENQ-MA270U-2"
        let mock = MockDDCVolumeService(current: 25, max: 50)
        controller.applyProbeResults(
            services: [deviceID: mock],
            deviceUIDs: [deviceID: uid],
            readVolumes: [deviceID: (current: 25, max: 50)]
        )
        #expect(controller.getVolume(for: deviceID) == 50)

        controller.setVolume(for: deviceID, to: 50)
        #expect(controller.getVolume(for: deviceID) == 50)
        #expect(settings.getDDCVolume(for: uid) == 50)
        var writes = await mock.waitForWrites(count: 1)
        #expect(writes == [.init(volume: 25, max: 50)])

        mock.clearWrites()
        controller.setVolume(for: deviceID, to: 76)
        writes = await mock.waitForWrites(count: 1)
        #expect(writes == [.init(volume: 38, max: 50)])

        mock.clearWrites()
        controller.setVolume(for: deviceID, to: 100)
        writes = await mock.waitForWrites(count: 1)
        #expect(writes == [.init(volume: 50, max: 50)])

        mock.clearWrites()
        controller.setVolume(for: deviceID, to: 0)
        writes = await mock.waitForWrites(count: 1)
        #expect(writes == [.init(volume: 0, max: 50)])
    }

    @Test("BenQ MA270U (max 50): restoring saved percentage writes scaled raw value")
    func restoreSavedVolumeScalesMax50() async throws {
        let (controller, settings, tempDir) = try makeController()
        defer {
            controller.stop()
            try? FileManager.default.removeItem(at: tempDir)
        }

        let deviceID: AudioDeviceID = 103
        let uid = "BENQ-MA270U-3"
        settings.setDDCVolume(for: uid, to: 50)

        let mock = MockDDCVolumeService(current: 10, max: 50)
        controller.applyProbeResults(
            services: [deviceID: mock],
            deviceUIDs: [deviceID: uid],
            readVolumes: [deviceID: (current: 10, max: 50)]
        )

        #expect(controller.getVolume(for: deviceID) == 50)
        let writes = await mock.waitForWrites(count: 1)
        #expect(writes == [.init(volume: 25, max: 50)])
    }

    @Test("Standard monitor (max 100): read, write, and restore are identity")
    func max100Identity() async throws {
        let (controller, settings, tempDir) = try makeController()
        defer {
            controller.stop()
            try? FileManager.default.removeItem(at: tempDir)
        }

        let deviceID: AudioDeviceID = 104
        let uid = "STD-100"
        settings.setDDCVolume(for: uid, to: 63)

        let mock = MockDDCVolumeService(current: 42, max: 100)
        controller.applyProbeResults(
            services: [deviceID: mock],
            deviceUIDs: [deviceID: uid],
            readVolumes: [deviceID: (current: 42, max: 100)]
        )
        #expect(controller.getVolume(for: deviceID) == 63)
        var writes = await mock.waitForWrites(count: 1)
        #expect(writes == [.init(volume: 63, max: 100)])

        mock.clearWrites()
        controller.setVolume(for: deviceID, to: 37)
        #expect(controller.getVolume(for: deviceID) == 37)
        writes = await mock.waitForWrites(count: 1)
        #expect(writes == [.init(volume: 37, max: 100)])
    }

    @Test("Zero max falls back to 100 without division by zero")
    func maxZeroFallbackTo100() async throws {
        let (controller, _, tempDir) = try makeController()
        defer {
            controller.stop()
            try? FileManager.default.removeItem(at: tempDir)
        }

        let deviceID: AudioDeviceID = 105
        let mock = MockDDCVolumeService(current: 40, max: 0)
        controller.applyProbeResults(
            services: [deviceID: mock],
            deviceUIDs: [deviceID: "ZERO-MAX"],
            readVolumes: [deviceID: (current: 40, max: 0)]
        )

        #expect(controller.getVolume(for: deviceID) == 40)

        controller.setVolume(for: deviceID, to: 55)
        let writes = await mock.waitForWrites(count: 1)
        #expect(writes == [.init(volume: 55, max: 100)])
    }

    @Test("Monitor with max > 100 (max 255): read, write, and restore scale cleanly")
    func max255Scaling() async throws {
        let (controller, settings, tempDir) = try makeController()
        defer {
            controller.stop()
            try? FileManager.default.removeItem(at: tempDir)
        }

        let readID: AudioDeviceID = 106
        let readMock = MockDDCVolumeService(current: 128, max: 255)
        let restoreID: AudioDeviceID = 107
        let restoreUID = "MAX-255-RESTORE"
        settings.setDDCVolume(for: restoreUID, to: 80)
        let restoreMock = MockDDCVolumeService(current: 0, max: 255)

        controller.applyProbeResults(
            services: [readID: readMock, restoreID: restoreMock],
            deviceUIDs: [readID: "MAX-255-READ", restoreID: restoreUID],
            readVolumes: [readID: (current: 128, max: 255), restoreID: (current: 0, max: 255)]
        )

        #expect(controller.getVolume(for: readID) == 50)
        #expect(controller.getVolume(for: restoreID) == 80)

        let restoreWrites = await restoreMock.waitForWrites(count: 1)
        #expect(restoreWrites == [.init(volume: 204, max: 255)])

        readMock.clearWrites()
        controller.setVolume(for: readID, to: 100)
        let maxWrites = await readMock.waitForWrites(count: 1)
        #expect(maxWrites == [.init(volume: 255, max: 255)])
    }

    @Test("Malformed current > max clamps cached percentage to 100")
    func currentExceedingMaxClampsTo100() throws {
        let (controller, _, tempDir) = try makeController()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let deviceID: AudioDeviceID = 108
        let mock = MockDDCVolumeService(current: 60, max: 50)
        controller.applyProbeResults(
            services: [deviceID: mock],
            deviceUIDs: [deviceID: "OVER-MAX"],
            readVolumes: [deviceID: (current: 60, max: 50)]
        )

        #expect(controller.getVolume(for: deviceID) == 100)
    }

    @Test("Re-probe updates max and clears stale max when display disconnects")
    func reprobeReplacesAndClearsMax() async throws {
        let (controller, _, tempDir) = try makeController()
        defer {
            controller.stop()
            try? FileManager.default.removeItem(at: tempDir)
        }

        let deviceID: AudioDeviceID = 109
        let uid = "REPROBE-DISPLAY"
        let mock50 = MockDDCVolumeService(current: 25, max: 50)
        controller.applyProbeResults(
            services: [deviceID: mock50],
            deviceUIDs: [deviceID: uid],
            readVolumes: [deviceID: (current: 25, max: 50)]
        )

        // Disconnect all displays
        controller.applyProbeResults(services: [:], deviceUIDs: [:], readVolumes: [:])
        #expect(controller.isDDCBacked(deviceID) == false)

        // Reconnect same deviceID with no readVolumes (e.g. transient read failure)
        // must fall back to max=100, NOT retain stale max=50.
        let mockUnknown = MockDDCVolumeService(current: 0, max: 100)
        controller.applyProbeResults(
            services: [deviceID: mockUnknown],
            deviceUIDs: [deviceID: uid],
            readVolumes: [:]
        )

        controller.setVolume(for: deviceID, to: 50)
        let writes = await mockUnknown.waitForWrites(count: 1)
        #expect(writes == [.init(volume: 50, max: 100)])
    }

    @Test("Mute and unmute on max 50 preserve normalized percentage and scale raw writes")
    func muteUnmuteScalesMax50() async throws {
        let (controller, settings, tempDir) = try makeController()
        defer {
            controller.stop()
            try? FileManager.default.removeItem(at: tempDir)
        }

        let deviceID: AudioDeviceID = 110
        let uid = "BENQ-MUTE-50"
        let mock = MockDDCVolumeService(current: 38, max: 50)
        controller.applyProbeResults(
            services: [deviceID: mock],
            deviceUIDs: [deviceID: uid],
            readVolumes: [deviceID: (current: 38, max: 50)]
        )
        #expect(controller.getVolume(for: deviceID) == 76)

        controller.mute(for: deviceID)
        #expect(settings.getDDCSavedVolume(for: uid) == 76)
        #expect(controller.getVolume(for: deviceID) == 0)
        var writes = await mock.waitForWrites(count: 1)
        #expect(writes == [.init(volume: 0, max: 50)])

        mock.clearWrites()
        controller.unmute(for: deviceID)
        #expect(controller.getVolume(for: deviceID) == 76)
        writes = await mock.waitForWrites(count: 1)
        #expect(writes == [.init(volume: 38, max: 50)])
    }

    @Test("Out-of-range saved volume is clamped before caching and scaling")
    func outOfRangeSavedVolumeClamped() async throws {
        let (controller, settings, tempDir) = try makeController()
        defer {
            controller.stop()
            try? FileManager.default.removeItem(at: tempDir)
        }

        let deviceID: AudioDeviceID = 111
        let uid = "CLAMP-SAVED"
        settings.setDDCVolume(for: uid, to: 150)

        let mock = MockDDCVolumeService(current: 0, max: 50)
        controller.applyProbeResults(
            services: [deviceID: mock],
            deviceUIDs: [deviceID: uid],
            readVolumes: [deviceID: (current: 0, max: 50)]
        )

        #expect(controller.getVolume(for: deviceID) == 100)
        let writes = await mock.waitForWrites(count: 1)
        #expect(writes == [.init(volume: 50, max: 50)])
    }
}

@Suite("DDC volume scaling helpers")
struct DDCVolumeScalingMathTests {

    @Test("effectiveMaxVolume handles nil, zero, negative, valid, and overflow values",
          arguments: [
            (nil as Int?, 100),
            (0, 100),
            (-10, 100),
            (50, 50),
            (100, 100),
            (255, 255),
            (Int(UInt16.max) + 100, Int(UInt16.max)),
          ])
    func effectiveMax(reported: Int?, expected: Int) {
        #expect(DDCController.effectiveMaxVolume(reported) == expected)
    }

    @Test("percentToRawVolume scales and clamps across max values",
          arguments: [
            (0, 50, 0),
            (50, 50, 25),
            (57, 50, 29),   // avoids 0.57 * 50.0 = 28.499999999999996 drift
            (76, 50, 38),
            (100, 50, 50),
            (-10, 50, 0),
            (120, 50, 50),
            (0, 100, 0),
            (37, 100, 37),
            (100, 100, 100),
            (50, 0, 50),
            (0, 255, 0),
            (50, 255, 128),
            (80, 255, 204),
            (100, 255, 255),
            (150, 255, 255),
          ])
    func percentToRaw(percent: Int, max: Int, expectedRaw: Int) {
        #expect(DDCController.percentToRawVolume(percent, max: max) == expectedRaw)
    }

    @Test("rawToPercentVolume scales and clamps across max values",
          arguments: [
            (0, 50, 0),
            (25, 50, 50),
            (38, 50, 76),
            (50, 50, 100),
            (60, 50, 100),
            (-5, 50, 0),
            (42, 100, 42),
            (150, 100, 100),
            (40, 0, 40),
            (0, 255, 0),
            (128, 255, 50),
            (255, 255, 100),
            (300, 255, 100),
          ])
    func rawToPercent(raw: Int, max: Int, expectedPercent: Int) {
        #expect(DDCController.rawToPercentVolume(raw, max: max) == expectedPercent)
    }

    @Test("DDCService.clampedRawVolume enforces 0...effectiveMax and UInt16 bounds",
          arguments: [
            (-5, 50, UInt16(0)),
            (25, 50, UInt16(25)),
            (60, 50, UInt16(50)),
            (100, 100, UInt16(100)),
            (150, 100, UInt16(100)),
            (128, 255, UInt16(128)),
            (300, 255, UInt16(255)),
            (50, 0, UInt16(50)),
            (150, 0, UInt16(100)),
            (Int(UInt16.max) + 10, Int(UInt16.max) + 100, UInt16.max),
          ])
    func serviceClampedRawVolume(volume: Int, max: Int, expected: UInt16) {
        #expect(DDCService.clampedRawVolume(volume, max: max) == expected)
    }
}

#endif

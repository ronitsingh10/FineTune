// FineTune/Audio/DDC/DDCController.swift
// High-level DDC display enumeration, CoreAudio matching, and volume control

#if !APP_STORE

import AppKit
import AudioToolbox
import IOKit
import os

@Observable
@MainActor
final class DDCController {
    /// Set of CoreAudio AudioDeviceIDs that are backed by DDC volume control
    private(set) var ddcBackedDevices: Set<AudioDeviceID> = []

    /// Cached DDC volumes for each backed device (0-100)
    private(set) var cachedVolumes: [AudioDeviceID: Int] = [:]

    /// Fallback VCP 0x62 maximum when a display reports 0/invalid or has not been read yet.
    nonisolated static let defaultMaxVolume = 100

    private var services: [AudioDeviceID: any DDCVolumeControlling] = [:]
    private var deviceUIDs: [AudioDeviceID: String] = [:]  // For persistence keying
    private var maxVolumes: [AudioDeviceID: Int] = [:]     // Reported VCP 0x62 max per device
    private var debounceTimers: [AudioDeviceID: DispatchWorkItem] = [:]
    private var probeWorkItem: DispatchWorkItem?
    private var displayChangeObserver: NSObjectProtocol?

    private let ddcQueue = DispatchQueue(label: "com.finetune.ddc", qos: .utility)
    private let settingsManager: SettingsManager
    private let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "FineTune", category: "DDCController")

    /// Callback when DDC probe completes (triggers device list refresh)
    var onProbeCompleted: (() -> Void)?

    /// EDID identifiers read directly from a monitor over I2C.
    private struct DisplayEDID: Sendable {
        let vendorID: UInt32
        let productID: UInt32
        let serialNumber: UInt32
    }

    init(settingsManager: SettingsManager) {
        self.settingsManager = settingsManager
    }

    // MARK: - Lifecycle

    func start() {
        probe()
        setupDisplayChangeObserver()
    }

    func stop() {
        if let obs = displayChangeObserver {
            NotificationCenter.default.removeObserver(obs)
            displayChangeObserver = nil
        }
        probeWorkItem?.cancel()
        probeWorkItem = nil
        for (_, item) in debounceTimers { item.cancel() }
        debounceTimers.removeAll()
    }

    // MARK: - Public API

    /// Whether this CoreAudio device has DDC volume control.
    func isDDCBacked(_ deviceID: AudioDeviceID) -> Bool {
        ddcBackedDevices.contains(deviceID)
    }

    /// Gets the cached DDC volume for a device (0-100), or nil if not DDC-backed.
    func getVolume(for deviceID: AudioDeviceID) -> Int? {
        cachedVolumes[deviceID]
    }

    /// Sets the DDC volume for a device (0-100). Debounced to avoid I2C bus spam.
    func setVolume(for deviceID: AudioDeviceID, to volume: Int) {
        let clamped = max(0, min(100, volume))
        cachedVolumes[deviceID] = clamped

        // Persist
        if let uid = deviceUIDs[deviceID] {
            settingsManager.setDDCVolume(for: uid, to: clamped)
        }

        // Keep the work item @Sendable and avoid `self`; otherwise it inherits
        // @MainActor isolation here and traps when run on `ddcQueue`.
        debounceTimers[deviceID]?.cancel()
        let service = services[deviceID]
        let maxVolume = Self.effectiveMaxVolume(maxVolumes[deviceID])
        let rawVolume = Self.percentToRawVolume(clamped, max: maxVolume)
        let logger = self.logger
        let item = DispatchWorkItem { @Sendable in
            do {
                try service?.setAudioVolume(rawVolume, max: maxVolume)
            } catch {
                logger.error("DDC write failed for device \(deviceID): \(error)")
            }
        }
        debounceTimers[deviceID] = item
        ddcQueue.asyncAfter(deadline: .now() + .milliseconds(100), execute: item)
    }

    /// Software mute: saves current volume, sets to 0.
    func mute(for deviceID: AudioDeviceID) {
        guard let uid = deviceUIDs[deviceID] else { return }
        let currentVolume = cachedVolumes[deviceID] ?? 50
        if currentVolume > 0 {
            settingsManager.setDDCSavedVolume(for: uid, to: currentVolume)
        }
        settingsManager.setDDCMuteState(for: uid, to: true)
        // Flush immediately so pre-mute volume survives a crash
        settingsManager.flushSync()
        setVolume(for: deviceID, to: 0)
    }

    /// Software unmute: restores saved volume.
    func unmute(for deviceID: AudioDeviceID) {
        guard let uid = deviceUIDs[deviceID] else { return }
        let savedVolume = settingsManager.getDDCSavedVolume(for: uid) ?? 50
        settingsManager.setDDCMuteState(for: uid, to: false)
        setVolume(for: deviceID, to: savedVolume)
    }

    /// Returns software mute state.
    func isMuted(for deviceID: AudioDeviceID) -> Bool {
        guard let uid = deviceUIDs[deviceID] else { return false }
        return settingsManager.getDDCMuteState(for: uid)
    }

    // MARK: - Display Probing

    /// Probes for DDC-capable displays on a background queue, then matches to CoreAudio devices.
    private func probe() {
        // Cancel pending debounced DDC writes — services will be replaced by re-probe
        for (_, item) in debounceTimers { item.cancel() }
        debounceTimers.removeAll()

        // TODO(Swift 6): This closure captures @MainActor self and runs on ddcQueue.
        // Currently safe because accessed properties are nonisolated or dispatched
        // to @MainActor via Task { @MainActor in }.
        let logger = self.logger
        ddcQueue.async { [weak self, logger] in
            guard let self else { return }

            // 1. Discover all DCPAVServiceProxy entries and create DDC services
            let discovered = DDCService.discoverServices()
            logger.info("DDC probe: found \(discovered.count) DCPAVServiceProxy entries")
            guard !discovered.isEmpty else {
                Task { @MainActor [weak self] in
                    self?.ddcBackedDevices = []
                    self?.services = [:]
                    self?.maxVolumes = [:]
                    self?.onProbeCompleted?()
                }
                return
            }

            // 2. Probe each service for audio volume support (VCP 0x62)
            //    Read EDID via I2C (address 0x50) directly from each monitor.
            //    The IORegistry parent walk from DCPAVServiceProxy does NOT work on Apple
            //    Silicon: IODisplay nodes are siblings of DCPAVServiceProxy, not ancestors,
            //    so getDisplayName/getDisplayEDID via IORegistry return "External Display"/nil
            //    for both entries, making name matching and IOKit-EDID matching fail.
            //    I2C EDID reads from the same physical bus as DDC commands, guaranteeing
            //    the EDID belongs to the exact monitor this DDCService controls.
            var audioCapable: [(entry: io_service_t, service: DDCService, displayName: String, edid: DisplayEDID?)] = []
            for (index, (entry, service)) in discovered.enumerated() {
                let name = Self.getDisplayName(for: entry)

                // Read EDID directly from the monitor over I2C
                let edid: DisplayEDID? = {
                    guard let raw = service.readEDID() else { return nil }
                    return DisplayEDID(vendorID: raw.vendorID, productID: raw.productID, serialNumber: raw.serialNumber)
                }()

                logger.info("DDC probe: display \(index + 1) '\(name)' EDID(\(edid != nil ? "I2C" : "none")): \(edid.map { "v\($0.vendorID) p\($0.productID) s\($0.serialNumber)" } ?? "–")")
                if service.supportsAudioVolume() {
                    audioCapable.append((entry: entry, service: service, displayName: name, edid: edid))
                    logger.info("DDC audio-capable display: '\(name)'")
                } else {
                    logger.info("DDC probe: '\(name)' does not support VCP 0x62")
                    IOObjectRelease(entry)
                }
            }

            guard !audioCapable.isEmpty else {
                logger.info("DDC probe: no audio-capable displays found")
                // Entries that failed supportsAudioVolume() were already released above
                Task { @MainActor [weak self] in
                    self?.ddcBackedDevices = []
                    self?.services = [:]
                    self?.maxVolumes = [:]
                    self?.onProbeCompleted?()
                }
                return
            }

            // 3. Get all CoreAudio output devices (candidates for DDC matching)
            let coreAudioDevices = self.getCoreAudioOutputDevices()
            for ca in coreAudioDevices {
                logger.info("DDC probe: CoreAudio candidate: '\(ca.name)' (uid: \(ca.uid))")
            }

            // 4. Match DDC displays to CoreAudio devices
            var matched: [AudioDeviceID: any DDCVolumeControlling] = [:]
            var matchedUIDs: [AudioDeviceID: String] = [:]
            var volumes: [AudioDeviceID: (current: Int, max: Int)] = [:]
            var matchedDDCIndices = Set<Int>()

            // 4a. First pass: match by display name (fuzzy: case-insensitive, trimmed, substring)
            for caDevice in coreAudioDevices {
                for (i, ddcDisplay) in audioCapable.enumerated() where !matchedDDCIndices.contains(i) {
                    if Self.namesMatch(caDevice.name, ddcDisplay.displayName) {
                        matched[caDevice.id] = ddcDisplay.service
                        matchedUIDs[caDevice.id] = caDevice.uid
                        matchedDDCIndices.insert(i)

                        if let vol = try? ddcDisplay.service.getAudioVolume() {
                            volumes[caDevice.id] = vol
                        }

                        logger.info("Matched CoreAudio '\(caDevice.name)' → DDC '\(ddcDisplay.displayName)' (by name)")
                        break
                    }
                }
            }

            // 4b. Second pass: match by I2C EDID vendor+product prefix embedded in the CoreAudio UID.
            //     On Apple Silicon, CoreAudio UIDs for HDMI/DP monitors encode the EDID vendor and
            //     product IDs as the first 8 hex characters: "{vendor:04x}{product:04x}-..."
            //     Example: "1E6D5077-0000-0000-071F-..." → vendor=0x1E6D, product=0x5077.
            //     Reading the same values from the monitor via I2C gives a guaranteed 1:1 mapping.
            for (i, ddcDisplay) in audioCapable.enumerated() where !matchedDDCIndices.contains(i) {
                guard let edid = ddcDisplay.edid else { continue }

                for caDevice in coreAudioDevices where !matched.keys.contains(caDevice.id) {
                    if Self.edidMatchesUID(edid, uid: caDevice.uid) {
                        matched[caDevice.id] = ddcDisplay.service
                        matchedUIDs[caDevice.id] = caDevice.uid
                        matchedDDCIndices.insert(i)

                        if let vol = try? ddcDisplay.service.getAudioVolume() {
                            volumes[caDevice.id] = vol
                        }

                        logger.info("Matched CoreAudio '\(caDevice.name)' → DDC '\(ddcDisplay.displayName)' (by I2C EDID uid prefix v\(edid.vendorID) p\(edid.productID))")
                        break
                    }
                }
            }

            // 4c. Third pass: transport fallback for any remaining unmatched entries
            //     (HDMI, DisplayPort, Thunderbolt — these are monitor connections)
            let displayTransports: Set<TransportType> = [.hdmi, .displayPort, .thunderbolt]
            let unmatchedDisplayDevices = coreAudioDevices.filter { ca in
                !matched.keys.contains(ca.id) && displayTransports.contains(ca.transport)
            }
            let unmatchedDDC = audioCapable.enumerated().filter { !matchedDDCIndices.contains($0.offset) }

            for (i, ddcDisplay) in unmatchedDDC {
                for caDevice in unmatchedDisplayDevices where !matched.keys.contains(caDevice.id) {
                    matched[caDevice.id] = ddcDisplay.service
                    matchedUIDs[caDevice.id] = caDevice.uid
                    matchedDDCIndices.insert(i)

                    if let vol = try? ddcDisplay.service.getAudioVolume() {
                        volumes[caDevice.id] = vol
                    }

                    logger.info("Matched CoreAudio '\(caDevice.name)' → DDC '\(ddcDisplay.displayName)' (by transport fallback: \(caDevice.transport))")
                    break
                }
            }

            // Release IOKit entries
            for item in audioCapable {
                IOObjectRelease(item.entry)
            }

            // 5. Publish results on main thread
            let matchedSnapshot = matched
            let matchedUIDsSnapshot = matchedUIDs
            let volumesSnapshot = volumes
            Task { @MainActor [weak self] in
                self?.applyProbeResults(
                    services: matchedSnapshot,
                    deviceUIDs: matchedUIDsSnapshot,
                    readVolumes: volumesSnapshot
                )
            }
        }
    }

    func applyProbeResults(
        services matchedSnapshot: [AudioDeviceID: any DDCVolumeControlling],
        deviceUIDs matchedUIDsSnapshot: [AudioDeviceID: String],
        readVolumes volumesSnapshot: [AudioDeviceID: (current: Int, max: Int)]
    ) {
        var newMaxVolumes: [AudioDeviceID: Int] = [:]
        for (deviceID, vol) in volumesSnapshot {
            newMaxVolumes[deviceID] = Self.effectiveMaxVolume(vol.max)
        }

        self.services = matchedSnapshot
        self.deviceUIDs = matchedUIDsSnapshot
        self.maxVolumes = newMaxVolumes
        self.ddcBackedDevices = Set(matchedSnapshot.keys)

        // Use persisted volumes if available, otherwise use read values (both cached as 0-100%)
        for (deviceID, uid) in matchedUIDsSnapshot {
            let maxVolume = Self.effectiveMaxVolume(newMaxVolumes[deviceID])
            if let savedVolume = self.settingsManager.getDDCVolume(for: uid) {
                let clampedSaved = max(0, min(100, savedVolume))
                self.cachedVolumes[deviceID] = clampedSaved
                // Restore saved volume (0-100%) scaled to the display's reported max
                let service = matchedSnapshot[deviceID]
                let rawVolume = Self.percentToRawVolume(clampedSaved, max: maxVolume)
                self.ddcQueue.async {
                    try? service?.setAudioVolume(rawVolume, max: maxVolume)
                }
            } else if let readVolume = volumesSnapshot[deviceID] {
                self.cachedVolumes[deviceID] = Self.rawToPercentVolume(readVolume.current, max: maxVolume)
            }
        }

        self.logger.info("DDC probe complete: \(matchedSnapshot.count) display(s) matched")
        self.onProbeCompleted?()
    }

    // MARK: - Volume Scaling Helpers

    /// Returns a display's effective VCP 0x62 maximum, falling back to 100 when
    /// the reported max is nil/zero/negative, and capping to `UInt16.max`.
    nonisolated static func effectiveMaxVolume(_ reportedMax: Int?) -> Int {
        guard let reportedMax, reportedMax > 0 else { return defaultMaxVolume }
        return min(reportedMax, Int(UInt16.max))
    }

    /// Converts a normalized percentage (0-100) to a raw VCP 0x62 value (0...effectiveMax).
    nonisolated static func percentToRawVolume(_ percent: Int, max reportedMax: Int) -> Int {
        let clampedPercent = Swift.max(0, Swift.min(100, percent))
        let maxVol = effectiveMaxVolume(reportedMax)
        if maxVol == defaultMaxVolume { return clampedPercent }
        // Multiply before dividing to avoid IEEE 754 drift (e.g. 0.57 * 50.0 = 28.499999999999996).
        let scaled = (Double(clampedPercent * maxVol) / 100.0).rounded()
        return Swift.max(0, Swift.min(maxVol, Int(scaled)))
    }

    /// Converts a raw VCP 0x62 value to a normalized percentage (0-100).
    nonisolated static func rawToPercentVolume(_ raw: Int, max reportedMax: Int) -> Int {
        let maxVol = effectiveMaxVolume(reportedMax)
        let clampedRaw = Swift.max(0, Swift.min(maxVol, raw))
        if maxVol == defaultMaxVolume { return clampedRaw }
        let scaled = (Double(clampedRaw * 100) / Double(maxVol)).rounded()
        return Swift.max(0, Swift.min(100, Int(scaled)))
    }

    // MARK: - CoreAudio Device Discovery

    private struct CoreAudioDeviceInfo: Sendable {
        let id: AudioDeviceID
        let uid: String
        let name: String
        let transport: TransportType
    }

    /// Gets all CoreAudio output devices as candidates for DDC matching.
    /// Includes devices both with and without CoreAudio volume control,
    /// since some monitors report having volume control that doesn't actually work.
    private nonisolated func getCoreAudioOutputDevices() -> [CoreAudioDeviceInfo] {
        guard let deviceIDs = try? AudioObjectID.readDeviceList() else { return [] }

        var results: [CoreAudioDeviceInfo] = []
        for deviceID in deviceIDs {
            guard !deviceID.isAggregateDevice(),
                  !deviceID.isVirtualDevice(),
                  deviceID.hasOutputStreams() else { continue }

            guard let uid = try? deviceID.readDeviceUID(),
                  let name = try? deviceID.readDeviceName() else { continue }

            results.append(CoreAudioDeviceInfo(id: deviceID, uid: uid, name: name, transport: deviceID.readTransportType()))
        }
        return results
    }

    // MARK: - Matching Helpers

    /// Returns true if the EDID vendor+product IDs match the prefix encoded in a CoreAudio UID.
    /// On Apple Silicon, HDMI/DP UIDs have the format "{vendor:04x}{product:04x}-..." (case-insensitive).
    /// The vendor (bytes 8-9) is big-endian in EDID and matches directly.
    /// The product (bytes 10-11) is little-endian in EDID but the UID encodes the raw bytes
    /// big-endian ({byte10:02x}{byte11:02x}), so we swap before comparing.
    private nonisolated static func edidMatchesUID(_ edid: DisplayEDID, uid: String) -> Bool {
        let productSwapped = ((edid.productID & 0xFF) << 8) | ((edid.productID >> 8) & 0xFF)
        let prefix = String(format: "%04x%04x", edid.vendorID, productSwapped)
        return uid.lowercased().hasPrefix(prefix)
    }

    /// Fuzzy name matching: case-insensitive, trimmed, with substring fallback.
    /// CoreAudio device names and IOKit display names both come from EDID but may
    /// differ in casing, whitespace, or truncation.
    private nonisolated static func namesMatch(_ a: String, _ b: String) -> Bool {
        let normA = a.trimmingCharacters(in: .whitespaces).lowercased()
        let normB = b.trimmingCharacters(in: .whitespaces).lowercased()
        if normA == normB { return true }
        // Substring fallback: one contains the other
        if normA.contains(normB) || normB.contains(normA) { return true }
        return false
    }

    // MARK: - Display Name from IOKit

    /// Gets the display product name from the IORegistry entry or its parent framebuffer.
    private nonisolated static func getDisplayName(for entry: io_service_t) -> String {
        // Walk up to find a parent with display info
        var current = entry
        IOObjectRetain(current)

        // Try up to 10 levels of parents to find display info
        // `needsRelease` tracks whether `current` holds an unreleased io_service_t
        var needsRelease = true
        for _ in 0..<10 {
            if let name = displayNameFromEntry(current) {
                IOObjectRelease(current)
                return name
            }

            var next: io_registry_entry_t = 0
            let kr = IORegistryEntryGetParentEntry(current, kIOServicePlane, &next)
            IOObjectRelease(current)
            guard kr == kIOReturnSuccess else {
                needsRelease = false  // `current` was already released above
                break
            }
            current = next
        }

        // Release the final `current` if the loop exhausted all 10 levels
        if needsRelease {
            IOObjectRelease(current)
        }

        // No display name found in registry hierarchy
        return "External Display"
    }

    private nonisolated static func displayNameFromEntry(_ entry: io_service_t) -> String? {
        guard let info = IODisplayCreateInfoDictionary(entry, IOOptionBits(kIODisplayOnlyPreferredName))?.takeRetainedValue() as? [String: Any],
              let names = info[kDisplayProductName] as? [String: String],
              let name = names.values.first else {
            return nil
        }
        return name
    }

    // MARK: - Display Change Observer

    private func setupDisplayChangeObserver() {
        displayChangeObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.probeWorkItem?.cancel()
                let item = DispatchWorkItem { [weak self] in
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        self.logger.debug("Display configuration changed, re-probing DDC (after delay)")
                        self.probe()
                    }
                }
                self.probeWorkItem = item
                DispatchQueue.main.asyncAfter(deadline: .now() + 3.0, execute: item)
            }
        }
    }
}

#endif

// FineTune/Audio/Monitors/SystemAudioCaptureMonitor.swift
import AudioToolbox
import os

@MainActor
protocol SystemAudioCaptureMonitoring: AnyObject {
    /// True while macOS is recording system audio for a screen share or screen recording.
    var isCapturing: Bool { get }
    var onCaptureStateChanged: ((Bool) -> Void)? { get set }

    func start()
    func stop()
}

/// Detects when another app is recording system audio through ScreenCaptureKit
/// (Discord/FaceTime/Meet screen share, OBS, CleanShot, QuickTime, ...).
///
/// ScreenCaptureKit records each app's audio at the process level, before a process
/// tap's `mutedWhenTapped` takes effect, and it also records FineTune's own playback of
/// that same audio. While a whole-display capture is running, every tapped app is
/// therefore captured twice (#118, #292).
///
/// All ScreenCaptureKit audio is captured by the `replayd` system service, so its
/// `kAudioProcessPropertyIsRunningInput` is true exactly while some app is recording
/// system audio, whichever app that is.
@MainActor
final class SystemAudioCaptureMonitor: SystemAudioCaptureMonitoring {
    /// Bundle IDs of the system services that record audio for screen capture.
    static let captureServiceBundleIDs: Set<String> = ["com.apple.replayd"]

    /// How long capture must stay stopped before it is reported as ended. Absorbs brief
    /// input restarts (e.g. when a share switches source) so taps aren't rebuilt mid-share.
    static let endDebounce: Duration = .seconds(2)

    private(set) var isCapturing = false
    var onCaptureStateChanged: ((Bool) -> Void)?

    private let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "FineTune", category: "SystemAudioCaptureMonitor")

    private var processListListenerBlock: AudioObjectPropertyListenerBlock?
    private var inputListenerBlocks: [AudioObjectID: AudioObjectPropertyListenerBlock] = [:]
    private var endTask: Task<Void, Never>?
    private var periodicRefreshTask: Task<Void, Never>?

    private var processListAddress = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyProcessObjectList,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )

    func start() {
        guard processListListenerBlock == nil else { return }

        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            Task { @MainActor [weak self] in
                self?.refresh()
            }
        }
        let status = AudioObjectAddPropertyListenerBlock(.system, &processListAddress, .main, block)
        if status != noErr {
            logger.error("Failed to add process list listener: \(status)")
        }
        processListListenerBlock = block

        refresh()

        // Safety net for missed HAL notifications, matching AudioProcessMonitor's cadence.
        periodicRefreshTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(10))
                guard !Task.isCancelled, let self else { return }
                self.refresh()
            }
        }
    }

    func stop() {
        periodicRefreshTask?.cancel()
        periodicRefreshTask = nil
        endTask?.cancel()
        endTask = nil

        if let block = processListListenerBlock {
            AudioObjectRemovePropertyListenerBlock(.system, &processListAddress, .main, block)
            processListListenerBlock = nil
        }
        for objectID in Array(inputListenerBlocks.keys) {
            removeInputListener(for: objectID)
        }
    }

    private func refresh() {
        let processIDs = (try? AudioObjectID.readProcessList()) ?? []
        let services = processIDs.filter { objectID in
            guard let bundleID = objectID.readProcessBundleID() else { return false }
            return Self.captureServiceBundleIDs.contains(bundleID)
        }

        updateInputListeners(for: Set(services))
        apply(capturing: services.contains { $0.readProcessIsRunningInput() })
    }

    private func apply(capturing: Bool) {
        if capturing {
            endTask?.cancel()
            endTask = nil
            guard !isCapturing else { return }
            isCapturing = true
            logger.info("System audio capture started")
            onCaptureStateChanged?(true)
        } else {
            guard isCapturing, endTask == nil else { return }
            endTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: Self.endDebounce)
                guard !Task.isCancelled, let self else { return }
                self.endTask = nil
                self.isCapturing = false
                self.logger.info("System audio capture ended")
                self.onCaptureStateChanged?(false)
            }
        }
    }

    // MARK: - Per-service input listeners

    private func updateInputListeners(for services: Set<AudioObjectID>) {
        let current = Set(inputListenerBlocks.keys)
        for objectID in current.subtracting(services) {
            removeInputListener(for: objectID)
        }
        for objectID in services.subtracting(current) {
            addInputListener(for: objectID)
        }
    }

    private func addInputListener(for objectID: AudioObjectID) {
        var address = Self.isRunningInputAddress
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            Task { @MainActor [weak self] in
                self?.refresh()
            }
        }
        let status = AudioObjectAddPropertyListenerBlock(objectID, &address, .main, block)
        if status == noErr {
            inputListenerBlocks[objectID] = block
        } else {
            logger.warning("Failed to add isRunningInput listener for \(objectID): \(status)")
        }
    }

    private func removeInputListener(for objectID: AudioObjectID) {
        guard let block = inputListenerBlocks.removeValue(forKey: objectID) else { return }
        var address = Self.isRunningInputAddress
        let status = AudioObjectRemovePropertyListenerBlock(objectID, &address, .main, block)
        // Tolerate kAudioHardwareBadObjectError (-66680): process object already destroyed
        if status != noErr && status != OSStatus(kAudioHardwareBadObjectError) {
            logger.warning("Failed to remove isRunningInput listener for \(objectID): \(status)")
        }
    }

    private static let isRunningInputAddress = AudioObjectPropertyAddress(
        mSelector: kAudioProcessPropertyIsRunningInput,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
}

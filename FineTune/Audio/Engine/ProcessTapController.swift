// FineTune/Audio/Engine/ProcessTapController.swift
import AudioToolbox
import Foundation
import os

// MARK: - Threading Model
//
// ProcessTapController bridges two execution domains:
//
// 1. **Main thread / @MainActor**: All setup, teardown, and state management.
//    - activate(), invalidate(), updateDevices(), performCrossfadeSwitch()
//    - Property writes to nonisolated(unsafe) vars (_volume, _isMuted, etc.)
//    - The class is @MainActor; the HAL callback is explicitly nonisolated.
//
// 2. **HAL I/O thread (real-time)**: Audio processing callback.
//    - processAudioCallback() — unified callback with runtime role via callbackID
//    - Reads nonisolated(unsafe) vars; writes _peakLevel/_secondaryPeakLevel,
//      _primaryCurrentVolume/_secondaryCurrentVolume, _lastRenderHostTime, _hasRenderedAudio
//    - MUST NOT allocate, lock, log, or call ObjC. See .claude/rules/rt-safety.md
//
// The nonisolated(unsafe) annotation marks variables that cross the thread boundary.
// Aligned Float32/Bool/Int reads/writes are atomic on Apple ARM64/x86-64.

@MainActor
final class ProcessTapController: ProcessTapControlling {
    let app: AudioApp
    private let logger: Logger
    // Note: This queue is passed to AudioDeviceCreateIOProcIDWithBlock but the actual
    // audio callback runs on CoreAudio's real-time HAL I/O thread, not this queue.
    private let queue = DispatchQueue(label: "ProcessTapController", qos: .userInitiated)

    /// Weak reference to device monitor for O(1) device lookups during crossfade
    private weak var deviceMonitor: AudioDeviceMonitor?
    /// Optional device UID to use for stream-specific tap capture.
    /// When nil, tap creation always uses stereo mixdown capture.
    private var preferredTapSourceDeviceUID: String?

    /// Exposes the current tap source device UID for diagnostics and tap source refresh logic.
    /// Non-nil means stream-specific tap; nil means stereo mixdown.
    var tapSourceDeviceUID: String? { preferredTapSourceDeviceUID }

    // MARK: - RT-Safe State (nonisolated(unsafe) for lock-free audio thread access)
    //
    // These variables are accessed from CoreAudio's real-time thread without locks.
    // SAFETY: Aligned Float32/Bool reads/writes are atomic on Apple ARM/Intel platforms.
    // The audio callback reads these values; the main thread writes them.
    // No lock is needed because single-word aligned loads/stores are atomic.

    /// Target gain set by AudioEngine (volume × boost). Range 0.0-4.0 (1.0 = unity, 4.0 = +12dB).
    private nonisolated(unsafe) var _volume: Float = 1.0
    /// Current ramped volume for primary tap (smoothly approaches _volume)
    private nonisolated(unsafe) var _primaryCurrentVolume: Float = 1.0
    /// Current ramped volume for secondary tap during crossfade
    private nonisolated(unsafe) var _secondaryCurrentVolume: Float = 1.0
    /// Emergency silence flag - zeroes output immediately (used during destructive device switch)
    /// Unlike _isMuted, this bypasses all processing including VU metering
    private nonisolated(unsafe) var _forceSilence: Bool = false
    /// User-controlled mute - still tracks VU levels but outputs silence
    private nonisolated(unsafe) var _isMuted: Bool = false
    // Device volume compensation removed — was dead code (always 1.0).
    // If implementing, ensure both primary and secondary callbacks disable
    // compensation during crossfade to avoid gain jumps (RT-013).
    /// Smoothed peak level for VU meter display (exponential moving average)
    private nonisolated(unsafe) var _peakLevel: Float = 0.0
    /// Separate peak level for secondary tap during crossfade (avoids torn RMW from concurrent callbacks)
    private nonisolated(unsafe) var _secondaryPeakLevel: Float = 0.0
    private nonisolated(unsafe) var _currentDeviceVolume: Float = 1.0
    private nonisolated(unsafe) var _isDeviceMuted: Bool = false
    private nonisolated(unsafe) var _primaryPreferredStereoLeftChannel: Int = 0
    private nonisolated(unsafe) var _primaryPreferredStereoRightChannel: Int = 1
    private nonisolated(unsafe) var _secondaryPreferredStereoLeftChannel: Int = 0
    private nonisolated(unsafe) var _secondaryPreferredStereoRightChannel: Int = 1
    private nonisolated(unsafe) var _primarySourcePreferredStereoLeftChannel: Int = 0
    private nonisolated(unsafe) var _primarySourcePreferredStereoRightChannel: Int = 1
    private nonisolated(unsafe) var _secondarySourcePreferredStereoLeftChannel: Int = 0
    private nonisolated(unsafe) var _secondarySourcePreferredStereoRightChannel: Int = 1
    /// Monotonic host tick of the last audio callback execution.
    private nonisolated(unsafe) var _lastRenderHostTime: UInt64 = 0
    /// Monotonic host tick of successful activation.
    private nonisolated(unsafe) var _activationHostTime: UInt64 = 0
    /// Set once any audio callback has rendered at least one buffer.
    private nonisolated(unsafe) var _hasRenderedAudio: Bool = false

    /// Callback role identification — RT-safe via atomic UInt32 reads.
    /// Each IO proc closure captures an immutable callbackID at creation.
    /// The callback compares against these to determine primary/secondary role.
    /// After promotion, _primaryCallbackID is reassigned so the promoted callback
    /// seamlessly switches to primary-role behavior on its next invocation.
    private nonisolated(unsafe) var _primaryCallbackID: UInt32 = 0
    private nonisolated(unsafe) var _secondaryCallbackID: UInt32 = 0
    /// Monotonic counter for unique callback IDs. Only written from main thread.
    private var nextCallbackID: UInt32 = 0

    /// Crossfade state machine (RT-safe).
    /// During device switch, we run two taps simultaneously with complementary gain curves:
    /// - Primary uses cos(progress * π/2) → fades from 1.0 to 0.0
    /// - Secondary uses sin(progress * π/2) → fades from 0.0 to 1.0
    /// This "equal power" crossfade maintains perceived loudness throughout the transition.
    /// See CrossfadeState for phase machine details.
    private nonisolated(unsafe) var crossfadeState = CrossfadeState()

    /// Output-gate state machine for silent→non-silent soft-start. Phases:
    ///   0 = armed (output muted, waiting for first non-silent input)
    ///   1 = ramping (half-cosine fade-in over `_outputGateRampSamples`)
    ///   2 = open   (passthrough)
    /// After sustained input silence ≥ `_outputGateSilenceHoldSamples`, re-arms to 0.
    /// UInt8 / Float / Int32 reads/writes are atomic on Apple ARM64/x86-64. Only the
    /// primary callback advances this state; the secondary callback uses crossfadeState.
    private nonisolated(unsafe) var _outputGateRawPhase: UInt8 = 0
    private nonisolated(unsafe) var _outputGateProgress: Float = 0
    private nonisolated(unsafe) var _outputGateSilentSamples: Int32 = 0
    /// Sample count for the 40 ms half-cosine ramp (recomputed in activate from device rate).
    private nonisolated(unsafe) var _outputGateRampSamples: Float = 1920
    /// Sample count for the 200 ms silence-hold before re-arming (recomputed in activate).
    private nonisolated(unsafe) var _outputGateSilenceHoldSamples: Int32 = 9600
    /// Input below this peak magnitude is treated as silence (≈ -80 dBFS).
    nonisolated private static let outputGateSilenceThreshold: Float = 0.0001

    // MARK: - Non-RT State (modified only from main thread)

    /// VU meter smoothing factor. 0.3 gives ~30ms attack/decay at typical 30fps UI refresh.
    /// Lower = smoother but slower response; higher = jittery but more responsive.
    private let levelSmoothingFactor: Float = 0.3
    /// Volume ramp coefficient computed as: 1 - exp(-1 / (sampleRate * rampTime))
    /// Default 0.0007 corresponds to ~30ms ramp at 48kHz. Prevents clicks on volume changes.
    private nonisolated(unsafe) var rampCoefficient: Float = 0.0007
    private nonisolated(unsafe) var secondaryRampCoefficient: Float = 0.0007
    private nonisolated(unsafe) var eqProcessor: EQProcessor?
    private nonisolated(unsafe) var autoEQProcessor: AutoEQProcessor?
    private nonisolated(unsafe) var loudnessCompensator: LoudnessCompensator?
    private nonisolated(unsafe) var loudnessEqualizerProcessor: LoudnessEqualizer?
    /// Last effective loudness volume (device × app) passed to updateLoudnessCompensation.
    /// Used by createSecondaryTap to initialize secondary compensator with the correct volume.
    private var _lastLoudnessVolume: Float = 1.0
    /// Independent EQ processors for secondary tap during crossfade.
    /// Each tap needs its own biquad delay buffers — sharing would corrupt filter state
    /// because both callbacks write concurrently from different HAL I/O threads.
    private nonisolated(unsafe) var secondaryEQProcessor: EQProcessor?
    private nonisolated(unsafe) var secondaryAutoEQProcessor: AutoEQProcessor?
    private nonisolated(unsafe) var secondaryLoudnessCompensator: LoudnessCompensator?
    private nonisolated(unsafe) var secondaryLoudnessEqualizerProcessor: LoudnessEqualizer?

    // Target device UIDs for synchronized multi-output (first is clock source)
    private var targetDeviceUIDs: [String]
    // Current active device UIDs
    private(set) var currentDeviceUIDs: [String] = []

    /// Primary device UID (clock source, first in array) - for backward compatibility
    var currentDeviceUID: String? { currentDeviceUIDs.first }

    // Core Audio resources (primary tap) — TapResources enforces correct teardown order
    private var primaryResources = TapResources()
    private var activated = false

    // Secondary tap for crossfade
    private var secondaryResources = TapResources()

    /// Guard against re-entrant crossfade (ORCH-001)
    private var isSwitching = false
    /// Cancellable crossfade task — cancelled when a new switch starts
    private var crossfadeTask: Task<Void, Error>?
    private var didLogEQBypassForMultichannel = false

    // MARK: - Public Properties

    var audioLevel: Float { crossfadeState.isActive ? max(_peakLevel, _secondaryPeakLevel) : _peakLevel }

    private static let hostTimeNanosScale: Double = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        guard info.denom != 0 else { return 1.0 }
        return Double(info.numer) / Double(info.denom)
    }()

    /// Returns true when the audio callback has run within the requested interval.
    func hasRecentAudioCallback(within seconds: Double) -> Bool {
        let last = _lastRenderHostTime
        guard last != 0 else { return false }
        let now = mach_absolute_time()
        let deltaNanos = Double(now &- last) * Self.hostTimeNanosScale
        return deltaNanos <= (seconds * 1_000_000_000.0)
    }

    /// Health checks should only run after activation has settled and at least one callback occurred.
    func isHealthCheckEligible(minActiveSeconds: Double) -> Bool {
        guard _hasRenderedAudio else { return false }
        let started = _activationHostTime
        guard started != 0 else { return false }
        let deltaNanos = Double(mach_absolute_time() &- started) * Self.hostTimeNanosScale
        return deltaNanos >= (minActiveSeconds * 1_000_000_000.0)
    }

    var currentDeviceVolume: Float {
        get { _currentDeviceVolume }
        set { _currentDeviceVolume = newValue }
    }

    var isDeviceMuted: Bool {
        get { _isDeviceMuted }
        set { _isDeviceMuted = newValue }
    }

    var volume: Float {
        get { _volume }
        set { _volume = newValue }
    }

    var isMuted: Bool {
        get { _isMuted }
        set { _isMuted = newValue }
    }

    // MARK: - Initialization

    /// Initialize with multiple output devices for synchronized multi-device output.
    /// First device in array is the clock source, others have drift compensation enabled.
    init(
        app: AudioApp,
        targetDeviceUIDs: [String],
        deviceMonitor: AudioDeviceMonitor? = nil,
        preferredTapSourceDeviceUID: String? = nil
    ) {
        precondition(!targetDeviceUIDs.isEmpty, "Must have at least one target device")
        self.app = app
        self.targetDeviceUIDs = targetDeviceUIDs
        self.deviceMonitor = deviceMonitor
        self.preferredTapSourceDeviceUID = preferredTapSourceDeviceUID
        self.logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "FineTune", category: "ProcessTapController(\(app.name))")
    }

    /// Convenience initializer for single device output.
    convenience init(
        app: AudioApp,
        targetDeviceUID: String,
        deviceMonitor: AudioDeviceMonitor? = nil,
        preferredTapSourceDeviceUID: String? = nil
    ) {
        self.init(
            app: app,
            targetDeviceUIDs: [targetDeviceUID],
            deviceMonitor: deviceMonitor,
            preferredTapSourceDeviceUID: preferredTapSourceDeviceUID
        )
    }

    // MARK: - Public Methods

    func updateEQSettings(_ settings: EQSettings) {
        eqProcessor?.updateSettings(settings)
        secondaryEQProcessor?.updateSettings(settings)
    }

    func updateAutoEQProfile(_ profile: AutoEQProfile?) {
        autoEQProcessor?.updateProfile(profile)
        secondaryAutoEQProcessor?.updateProfile(profile)
    }

    func setAutoEQPreampEnabled(_ enabled: Bool) {
        autoEQProcessor?.setPreampEnabled(enabled)
        secondaryAutoEQProcessor?.setPreampEnabled(enabled)
    }

    func updateLoudnessCompensation(volume: Float, enabled: Bool) {
        _lastLoudnessVolume = volume
        if enabled {
            loudnessCompensator?.updateForVolume(volume)
            secondaryLoudnessCompensator?.updateForVolume(volume)
        } else {
            loudnessCompensator?.setEnabled(false)
            secondaryLoudnessCompensator?.setEnabled(false)
        }
    }

    func updateLoudnessEqualization(_ settings: LoudnessEqualizerSettings) {
        // Atomic swap pattern: create new instance, swap pointer, defer-destroy old.
        // LoudnessEqualizer is immutable after init — no runtime mutation methods.
        // This eliminates the data race between main-thread settings changes and
        // RT-thread process() calls.
        if let sampleRate = try? primaryResources.aggregateDeviceID.readNominalSampleRate() {
            let newProcessor = LoudnessEqualizer(settings: settings, sampleRate: Float(sampleRate))
            let old = loudnessEqualizerProcessor
            loudnessEqualizerProcessor = newProcessor
            if let old {
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.5) { _ = old }
            }
        }
        if let secondary = secondaryLoudnessEqualizerProcessor,
           let sampleRate = try? secondaryResources.aggregateDeviceID.readNominalSampleRate() {
            let newSecondary = LoudnessEqualizer(settings: settings, sampleRate: Float(sampleRate))
            secondaryLoudnessEqualizerProcessor = newSecondary
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.5) { _ = secondary }
        }
    }

    // MARK: - Multi-Device Aggregate Configuration

    /// Resolved plan for FineTune's private wrapping aggregate: which hardware sub-devices
    /// to include, whether to stack them, and which one is the clock/main device.
    struct AggregatePlan: Equatable {
        var subDeviceUIDs: [String]
        var isStacked: Bool
        var clockDeviceUID: String
    }

    /// Pure planning step for `buildAggregateDescription`.
    ///
    /// Three CoreAudio constraints drive this:
    ///   1. An aggregate device cannot be nested as a sub-device of another aggregate (the
    ///      wrapping aggregate would report 0 output channels). User-created aggregates are
    ///      therefore *flattened* into their hardware sub-devices via `expand`.
    ///   2. A *stacked* aggregate collapses a multichannel sub-device's output to a single
    ///      stereo pair, which discards the device's preferred (e.g. 3/4) stereo channel
    ///      assignment. A flattened single output is therefore kept *non-stacked*, exposing
    ///      every channel so the IO callback can place audio on the preferred channels.
    ///   3. The IO callback can only honour that placement when the wrapper exposes exactly
    ///      ONE output stream: preferred-channel indices are device-global, and the callback
    ///      locates the tap as the trailing input buffer(s). A flatten that yields several
    ///      sub-devices (or one device with several output streams) produces a multi-stream
    ///      wrapper where neither holds, so those stay stacked — which also makes
    ///      Multi-Output Device targets mirror correctly instead of playing one sub-device.
    ///
    /// - Parameters:
    ///   - outputUIDs: The user-selected output device UIDs (1 = single, >1 = mirroring).
    ///   - expand: Returns an aggregate's hardware sub-device UIDs, or `nil` for non-aggregates.
    ///   - outputStreamCount: Returns a device's output-stream count (0 if unknown).
    static func planAggregate(
        outputUIDs: [String],
        expand: (String) -> [String]?,
        outputStreamCount: (String) -> Int
    ) -> AggregatePlan {
        precondition(!outputUIDs.isEmpty, "Must have at least one output device")

        var flatUIDs: [String] = []
        var didFlatten = false
        for uid in outputUIDs {
            if let subDevices = expand(uid), !subDevices.isEmpty {
                flatUIDs.append(contentsOf: subDevices)
                didFlatten = true
            } else {
                flatUIDs.append(uid)
            }
        }

        // De-duplicate while preserving order (a device could appear in more than one aggregate).
        var seen = Set<String>()
        flatUIDs = flatUIDs.filter { seen.insert($0).inserted }

        let isMirroring = outputUIDs.count > 1
        let isSingleFlatten = didFlatten && !isMirroring && flatUIDs.count == 1
        let isStacked = !(isSingleFlatten && outputStreamCount(flatUIDs[0]) == 1)

        return AggregatePlan(
            subDeviceUIDs: flatUIDs,
            isStacked: isStacked,
            clockDeviceUID: flatUIDs[0]
        )
    }

    /// Builds aggregate device description for synchronized multi-device output.
    /// First device is clock source (no drift compensation), others sync to it via drift compensation.
    private func buildAggregateDescription(outputUIDs: [String], tapUUID: UUID, name: String) -> [String: Any] {
        precondition(!outputUIDs.isEmpty, "Must have at least one output device")

        let plan = Self.planAggregate(
            outputUIDs: outputUIDs,
            expand: { uid in
                // If this output is a user aggregate, return its hardware sub-devices so they can
                // be flattened into FineTune's aggregate (nested aggregates aren't supported).
                audioDeviceID(for: uid)?.aggregateSubDeviceUIDs()
            },
            outputStreamCount: { uid in
                audioDeviceID(for: uid)?.streamCount(scope: kAudioObjectPropertyScopeOutput) ?? 0
            }
        )

        if plan.subDeviceUIDs != outputUIDs {
            logger.info("Flattened output \(outputUIDs, privacy: .public) → sub-devices \(plan.subDeviceUIDs, privacy: .public) (stacked=\(plan.isStacked))")
        }

        // Build sub-device list - first device is clock source
        var subDevices: [[String: Any]] = []
        for (index, deviceUID) in plan.subDeviceUIDs.enumerated() {
            subDevices.append([
                kAudioSubDeviceUIDKey: deviceUID,
                // First device (index 0) is clock source - no drift compensation needed
                // All other devices have drift compensation enabled to sync to clock
                kAudioSubDeviceDriftCompensationKey: index > 0
            ])
        }

        // Sub-tap drift comp must be OFF when the tap source and output share a clock domain:
        // Bluetooth (tap and output both follow the BT clock — enabling it makes the HAL insert/
        // delete a sample on the ~50ppm BT-vs-crystal offset every ~0.7s, the rhythmic call crackle)
        // and virtual clock domains (burst delivery looks like drift). ON for cross-domain wired/USB
        // outputs (including virtual multichannel default → USB hardware) where the clock domains
        // genuinely differ. Defaults OFF on an unresolvable clock device (less wrong on unknown BT).
        let clockDeviceID = audioDeviceID(for: plan.clockDeviceUID)
        let isPrimaryBTOutput = clockDeviceID?.isBluetoothDevice() ?? true
        let isClockDeviceVirtual = clockDeviceID?.isVirtualDevice() ?? false
        let tapSourceMatchesClock = preferredTapSourceDeviceUID == plan.clockDeviceUID
        let tapDriftCompensation = Self.shouldEnableTapDriftCompensation(
            isTapSourceVirtual: isTapSourceVirtual(),
            tapSourceMatchesClock: tapSourceMatchesClock,
            isClockDeviceVirtual: isClockDeviceVirtual,
            isPrimaryBTOutput: isPrimaryBTOutput
        )

        return [
            kAudioAggregateDeviceNameKey: name,
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceMainSubDeviceKey: plan.clockDeviceUID,
            kAudioAggregateDeviceClockDeviceKey: plan.clockDeviceUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            // Stacked mirrors the same audio to every sub-device (needed for multi-device output);
            // a single flattened aggregate stays non-stacked so all its channels stay addressable.
            kAudioAggregateDeviceIsStackedKey: plan.isStacked,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: subDevices,
            kAudioAggregateDeviceTapListKey: [
                [
                    kAudioSubTapDriftCompensationKey: tapDriftCompensation,
                    kAudioSubTapUIDKey: tapUUID.uuidString
                ]
            ]
        ]
    }

    /// Determines whether CoreAudio should apply drift compensation to the process tap sub-tap.
    /// Drift compensation must be OFF when the tap source and output share a clock domain
    /// (Bluetooth or same virtual device) or when the clock device itself is virtual,
    /// and ON when bridging distinct clock domains (e.g. virtual multichannel default → USB hardware).
    static func shouldEnableTapDriftCompensation(
        isTapSourceVirtual: Bool,
        tapSourceMatchesClock: Bool,
        isClockDeviceVirtual: Bool,
        isPrimaryBTOutput: Bool
    ) -> Bool {
        if isPrimaryBTOutput || isClockDeviceVirtual {
            return false
        }
        if isTapSourceVirtual && tapSourceMatchesClock {
            return false
        }
        return true
    }

    private func isTapSourceVirtual() -> Bool {
        guard let uid = preferredTapSourceDeviceUID,
              let deviceID = audioDeviceID(for: uid) else { return false }
        return deviceID.isVirtualDevice()
    }

    /// Recreates the aggregate at the device's new rate on a Bluetooth A2DP↔SCO change. Recreation is
    /// the only reliable way to re-rate the IOProc — in-place nominal-rate or buffer-size writes
    /// silence a running aggregate's IOProc, which can't be reconfigured live. Routed through the
    /// destructive switch with `sourceAlreadySilent: true` so the old aggregate is force-silenced
    /// first (cutting the rate-mismatched garbage) before the rebuild, then volume ramps back up — a
    /// brief clean dip rather than a crackle. The switch can't be fully gapless: the BT link itself
    /// renegotiates across the profile change.
    func recreateForOutputRateChange() async throws {
        guard activated, let primaryUID = currentDeviceUIDs.first else { return }
        guard primaryResources.tapDescription != nil else { throw CrossfadeError.noTapDescription }
        logger.info("[RATE] \(self.app.name): recreating aggregate at new rate")
        try await performDestructiveDeviceSwitch(to: primaryUID, allDeviceUIDs: currentDeviceUIDs, sourceAlreadySilent: true)
    }

    private func preferredStereoChannels(for deviceUID: String?) -> (left: Int, right: Int) {
        guard let deviceUID, let deviceID = audioDeviceID(for: deviceUID) else {
            return (0, 1)
        }
        return deviceID.preferredStereoChannelIndices()
    }

    /// Per-input-stream "is used" flags for `kAudioDevicePropertyIOProcStreamUsage`, or `nil`
    /// when there is nothing to disable. Only the trailing `outputCount` input streams (the
    /// process tap — the only input the audio callback reads) are marked used.
    static func inputStreamUsageFlags(inputCount: Int, outputCount: Int) -> [UInt32]? {
        // outputCount == 0 also covers a failed stream-count read; an all-unused map would
        // disable the tap stream itself (the HAL delivers NULL buffers for unused streams).
        guard inputCount > 0, outputCount > 0 else { return nil }
        let usedInputStreams = min(outputCount, inputCount)
        guard inputCount > usedInputStreams else { return nil }  // nothing extra to disable
        return (0..<inputCount).map { $0 >= inputCount - usedInputStreams ? 1 : 0 }
    }

    /// Tells the HAL that this IO proc does not use the wrapped device's *hardware input*
    /// streams, so they are never powered on — otherwise macOS treats a duplex output
    /// (e.g. a USB audio interface) as microphone use and prompts for permission.
    /// The audio callback only reads the trailing tap stream(s), so the map cannot change
    /// the audio it produces. No-op for plain output devices and the stacked path;
    /// failures are non-fatal — audio still works, the prompt may appear.
    private func disableHardwareInputStreams(aggregateID: AudioObjectID, procID: AudioDeviceIOProcID?) {
        guard let procID else { return }

        let inputCount = aggregateID.streamCount(scope: kAudioObjectPropertyScopeInput)
        let outputCount = aggregateID.streamCount(scope: kAudioObjectPropertyScopeOutput)
        guard let flagsArray = Self.inputStreamUsageFlags(inputCount: inputCount, outputCount: outputCount) else { return }
        let usedInputStreams = flagsArray.reduce(0) { $0 + Int($1) }

        // AudioHardwareIOProcStreamUsage is a variable-length C struct:
        //   { void* mIOProc; UInt32 mNumberStreams; UInt32 mStreamIsOn[mNumberStreams]; }
        let headerSize = MemoryLayout<UnsafeMutableRawPointer>.size + MemoryLayout<UInt32>.size
        let totalSize = headerSize + inputCount * MemoryLayout<UInt32>.size
        let raw = UnsafeMutableRawPointer.allocate(
            byteCount: totalSize,
            alignment: MemoryLayout<UnsafeMutableRawPointer>.alignment
        )
        defer { raw.deallocate() }

        raw.storeBytes(of: unsafeBitCast(procID, to: UnsafeMutableRawPointer.self), as: UnsafeMutableRawPointer.self)
        raw.storeBytes(of: UInt32(inputCount), toByteOffset: MemoryLayout<UnsafeMutableRawPointer>.size, as: UInt32.self)
        let flags = raw.advanced(by: headerSize)
        for (i, isUsed) in flagsArray.enumerated() {
            flags.advanced(by: i * MemoryLayout<UInt32>.size).storeBytes(of: isUsed, as: UInt32.self)
        }

        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyIOProcStreamUsage,
            mScope: kAudioObjectPropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        let err = AudioObjectSetPropertyData(aggregateID, &address, 0, nil, UInt32(totalSize), raw)
        if err == noErr {
            logger.info("Disabled \(inputCount - usedInputStreams) hardware input stream(s); kept \(usedInputStreams) tap stream(s)")
        } else {
            logger.warning("Could not disable hardware input streams (\(err)); microphone permission may be requested")
        }
    }

    private func outputStreamIndex(for deviceUID: String?) -> UInt? {
        guard let deviceUID, let deviceID = audioDeviceID(for: deviceUID) else {
            return nil
        }
        return try? deviceID.firstOutputStreamIndex()
    }

    private func audioDeviceID(for deviceUID: String) -> AudioDeviceID? {
        if let monitored = deviceMonitor?.device(for: deviceUID)?.id {
            return monitored
        }

        guard let deviceIDs = try? AudioObjectID.readDeviceList() else { return nil }
        for id in deviceIDs {
            if (try? id.readDeviceUID()) == deviceUID {
                return id
            }
        }
        return nil
    }

    private func maybeLogEQBypass(for tapID: AudioObjectID, targetOutputUID: String?) {
        guard !didLogEQBypassForMultichannel else { return }
        guard let asbd = try? tapID.readAudioTapStreamBasicDescription() else { return }
        guard asbd.mChannelsPerFrame != 2 else { return }
        if let targetUID = targetOutputUID,
           let targetID = audioDeviceID(for: targetUID),
           targetID.outputChannelCount() == 2 {
            return
        }

        didLogEQBypassForMultichannel = true
        logger.info("EQ processing is stereo-only and will be bypassed for tap format with \(asbd.mChannelsPerFrame) channels.")
    }

    /// Creates a process tap, preferring a device-stream tap to preserve multichannel routing.
    /// Falls back to stereo mixdown if stream-specific tap creation fails.
    private func createProcessTap(
        preferredDeviceUID: String?,
        targetOutputUID: String?
    ) throws -> (description: CATapDescription, tapID: AudioObjectID) {
        var lastError: OSStatus = noErr

        if let deviceUID = preferredDeviceUID {
            if let outputStream = outputStreamIndex(for: deviceUID) {
                let streamTap = CATapDescription(processes: app.processObjectIDs, deviceUID: deviceUID, stream: outputStream)
                streamTap.uuid = UUID()
                streamTap.muteBehavior = .mutedWhenTapped
                streamTap.isPrivate = true

                var tapID: AudioObjectID = .unknown
                let err = AudioHardwareCreateProcessTap(streamTap, &tapID)
                if err == noErr {
                    logger.info("Created stream-specific tap for device \(deviceUID, privacy: .public) (stream \(outputStream))")
                    maybeLogEQBypass(for: tapID, targetOutputUID: targetOutputUID)
                    return (streamTap, tapID)
                }

                lastError = err
                logger.warning("Stream-specific tap creation failed for device \(deviceUID, privacy: .public) stream \(outputStream): \(err). Falling back to stereo mixdown.")
            } else {
                logger.warning("Could not resolve an output stream index for device \(deviceUID, privacy: .public). Falling back to stereo mixdown.")
            }
        }

        let mixdownTap = CATapDescription(stereoMixdownOfProcesses: app.processObjectIDs)
        mixdownTap.uuid = UUID()
        mixdownTap.muteBehavior = .mutedWhenTapped
        mixdownTap.isPrivate = true

        var mixdownTapID: AudioObjectID = .unknown
        let mixdownErr = AudioHardwareCreateProcessTap(mixdownTap, &mixdownTapID)
        guard mixdownErr == noErr else {
            throw NSError(
                domain: NSOSStatusErrorDomain,
                code: Int(mixdownErr),
                userInfo: [
                    NSLocalizedDescriptionKey: "Failed to create process tap (stream-specific err: \(lastError), mixdown err: \(mixdownErr))"
                ]
            )
        }

        if preferredDeviceUID != nil {
            logger.info("Using stereo mixdown tap fallback")
        }
        maybeLogEQBypass(for: mixdownTapID, targetOutputUID: targetOutputUID)
        return (mixdownTap, mixdownTapID)
    }

    func activate(initial: TapInitialState) throws {
        guard !activated else { return }

        logger.debug("Activating tap for \(self.app.name)")

        // Reset health tracking for fresh activation
        _lastRenderHostTime = 0
        _activationHostTime = mach_absolute_time()
        _hasRenderedAudio = false

        // Create process tap. Prefer stream-specific tap for multichannel devices to avoid
        // stereo matrix attenuation on interfaces with many output channels.
        let (tapDesc, tapID) = try createProcessTap(
            preferredDeviceUID: preferredTapSourceDeviceUID,
            targetOutputUID: targetDeviceUIDs.first
        )
        primaryResources.tapDescription = tapDesc
        let preferred = preferredStereoChannels(for: targetDeviceUIDs.first)
        _primaryPreferredStereoLeftChannel = preferred.left
        _primaryPreferredStereoRightChannel = preferred.right
        let sourcePreferred = preferredStereoChannels(for: preferredTapSourceDeviceUID)
        _primarySourcePreferredStereoLeftChannel = sourcePreferred.left
        _primarySourcePreferredStereoRightChannel = sourcePreferred.right

        primaryResources.tapID = tapID
        logger.debug("Created process tap #\(tapID)")

        // Build multi-device aggregate description
        // First device is clock source, others have drift compensation for sync
        let description = buildAggregateDescription(
            outputUIDs: targetDeviceUIDs,
            tapUUID: tapDesc.uuid,
            name: "FineTune-\(app.id)"
        )

        var err: OSStatus
        var aggID: AudioObjectID = .unknown
        err = AudioHardwareCreateAggregateDevice(description as CFDictionary, &aggID)
        guard err == noErr else {
            cleanupPartialActivation()
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(err), userInfo: [NSLocalizedDescriptionKey: "Failed to create aggregate device: \(err)"])
        }
        primaryResources.aggregateDeviceID = aggID
        CrashGuard.trackDevice(aggID)

        guard primaryResources.aggregateDeviceID.waitUntilReady(timeout: 2.0) else {
            cleanupPartialActivation()
            throw NSError(domain: "ProcessTapController", code: -1, userInfo: [NSLocalizedDescriptionKey: "Aggregate device not ready within timeout"])
        }

        logger.debug("Created aggregate device #\(self.primaryResources.aggregateDeviceID)")

        // Compute ramp coefficient from actual device sample rate.
        // Formula: coeff = 1 - exp(-1 / (sampleRate * rampTime))
        // This gives exponential smoothing where the signal reaches ~63% of target in rampTime.
        // 30ms ramp prevents audible clicks when volume changes abruptly.
        let sampleRate: Float64
        if let deviceSampleRate = try? primaryResources.aggregateDeviceID.readNominalSampleRate() {
            sampleRate = deviceSampleRate
            logger.info("Device sample rate: \(sampleRate) Hz")
        } else {
            sampleRate = 48000
            logger.warning("Failed to read sample rate, using default: \(sampleRate) Hz")
        }
        let rampTimeSeconds: Float = 0.030  // 30ms - fast enough to feel responsive, slow enough to avoid clicks
        rampCoefficient = 1 - exp(-1 / (Float(sampleRate) * rampTimeSeconds))
        logger.debug("Ramp coefficient: \(self.rampCoefficient)")

        eqProcessor = EQProcessor(sampleRate: sampleRate)
        autoEQProcessor = AutoEQProcessor(sampleRate: sampleRate)
        loudnessEqualizerProcessor = LoudnessEqualizer(settings: initial.loudnessEqualizerSettings, sampleRate: Float(sampleRate))
        loudnessCompensator = LoudnessCompensator(sampleRate: sampleRate)

        // Apply persisted state to fresh processors before AudioDeviceStart so the
        // first IOProc callback sees correct EQ/AutoEQ/Loudness coefficients.
        eqProcessor?.updateSettings(initial.eqSettings)
        autoEQProcessor?.setPreampEnabled(initial.autoEQPreampEnabled)
        if let profile = initial.autoEQProfile {
            autoEQProcessor?.updateProfile(profile)
        }
        loudnessCompensator?.setEnabled(initial.loudnessCompensationEnabled)
        if initial.loudnessCompensationEnabled {
            loudnessCompensator?.updateForVolume(initial.loudnessVolume)
        }
        _lastLoudnessVolume = initial.loudnessVolume

        // Create IO proc with gain processing
        nextCallbackID += 1
        _primaryCallbackID = nextCallbackID
        let activateCallbackID = nextCallbackID
        err = AudioDeviceCreateIOProcIDWithBlock(&primaryResources.deviceProcID, primaryResources.aggregateDeviceID, queue) { @Sendable [weak self] _, inInputData, _, outOutputData, _ in
            guard let self else {
                // Zero output to prevent garbage audio if controller is deallocated
                let outputs = UnsafeMutableAudioBufferListPointer(outOutputData)
                for buf in outputs {
                    if let data = buf.mData { memset(data, 0, Int(buf.mDataByteSize)) }
                }
                return
            }
            self.processAudioCallback(inInputData, to: outOutputData, callbackID: activateCallbackID)
        }
        guard err == noErr else {
            cleanupPartialActivation()
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(err), userInfo: [NSLocalizedDescriptionKey: "Failed to create IO proc: \(err)"])
        }

        disableHardwareInputStreams(aggregateID: primaryResources.aggregateDeviceID, procID: primaryResources.deviceProcID)

        // Seed the ramp target before AudioDeviceStart so the first IOProc callback
        // ramps from userVolume→userVolume (no-op) instead of 1.0→userVolume.
        _primaryCurrentVolume = _volume

        // Reset output gate to armed; size the ramp/hold windows from device sample rate.
        _outputGateRawPhase = 0
        _outputGateProgress = 0
        _outputGateSilentSamples = 0
        _outputGateRampSamples = Float(sampleRate) * 0.040
        _outputGateSilenceHoldSamples = Int32(sampleRate * 0.200)

        err = AudioDeviceStart(primaryResources.aggregateDeviceID, primaryResources.deviceProcID)
        guard err == noErr else {
            cleanupPartialActivation()
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(err), userInfo: [NSLocalizedDescriptionKey: "Failed to start device: \(err)"])
        }

        // Track current devices for external queries
        currentDeviceUIDs = targetDeviceUIDs

        activated = true
        logger.info("Tap activated for \(self.app.name) on \(self.targetDeviceUIDs.count) device(s)")
    }

    /// Switch to a single device (convenience for backward compatibility).
    /// - Parameter sourceDeviceDead: If true, skips crossfade (source has no audio to blend from).
    func switchDevice(to newDeviceUID: String, preferredTapSourceDeviceUID: String? = nil, sourceDeviceDead: Bool = false) async throws {
        try await updateDevices(to: [newDeviceUID], preferredTapSourceDeviceUID: preferredTapSourceDeviceUID, sourceDeviceDead: sourceDeviceDead)
    }

    /// Updates output devices using crossfade for seamless transition.
    /// Creates a second tap+aggregate for the new device set, crossfades, then destroys the old one.
    /// - Parameter sourceDeviceDead: If true, skips crossfade and uses destructive switch
    ///   (the source device is disconnected, so there's no audio to blend from).
    func updateDevices(to newDeviceUIDs: [String], preferredTapSourceDeviceUID: String? = nil, sourceDeviceDead: Bool = false) async throws {
        precondition(!newDeviceUIDs.isEmpty, "Must have at least one target device")
        let oldPreferred = self.preferredTapSourceDeviceUID

        guard activated else {
            self.preferredTapSourceDeviceUID = preferredTapSourceDeviceUID
            targetDeviceUIDs = newDeviceUIDs
            return
        }

        if newDeviceUIDs == currentDeviceUIDs {
            if oldPreferred != preferredTapSourceDeviceUID {
                try await refreshTapSource(preferredTapSourceDeviceUID)
            }
            return
        }

        let startTime = CFAbsoluteTimeGetCurrent()
        logger.info("[UPDATE] Switching \(self.app.name) to \(newDeviceUIDs.count) device(s)\(sourceDeviceDead ? " (source dead)" : "")")

        // For now, crossfade uses the first (primary) device
        // All devices in the aggregate will be included
        let primaryDeviceUID = newDeviceUIDs[0]

        if sourceDeviceDead {
            // Cancel and await any in-flight crossfade so its defer cleanup cannot race with the destructive switch.
            let previousCrossfade = crossfadeTask
            previousCrossfade?.cancel()
            _ = await previousCrossfade?.result
            if crossfadeTask == previousCrossfade { crossfadeTask = nil }
            guard activated else { return }

            self.preferredTapSourceDeviceUID = preferredTapSourceDeviceUID
            // Source device is disconnected — no audio to crossfade from.
            // Go straight to destructive switch with shortened settle time.
            guard primaryResources.tapDescription != nil else {
                throw CrossfadeError.noTapDescription
            }
            try await performDestructiveDeviceSwitch(to: primaryDeviceUID, allDeviceUIDs: newDeviceUIDs, sourceAlreadySilent: true)
        } else {
            let previousCrossfade = crossfadeTask
            previousCrossfade?.cancel()
            _ = await previousCrossfade?.result
            guard activated else { return }

            self.preferredTapSourceDeviceUID = preferredTapSourceDeviceUID
            let task = Task {
                try await performCrossfadeSwitch(to: primaryDeviceUID, allDeviceUIDs: newDeviceUIDs)
            }
            crossfadeTask = task
            do {
                try await task.value
            } catch is CancellationError {
                logger.info("[UPDATE] Crossfade cancelled by invalidate()")
                if crossfadeTask == task { crossfadeTask = nil }
                return
            } catch {
                logger.warning("[UPDATE] Crossfade failed: \(error.localizedDescription), using fallback")
                if crossfadeTask == task { crossfadeTask = nil }
                guard primaryResources.tapDescription != nil else {
                    throw CrossfadeError.noTapDescription
                }
                try await performDestructiveDeviceSwitch(to: primaryDeviceUID, allDeviceUIDs: newDeviceUIDs)
            }
            if crossfadeTask == task { crossfadeTask = nil }
        }

        targetDeviceUIDs = newDeviceUIDs
        currentDeviceUIDs = newDeviceUIDs

        let endTime = CFAbsoluteTimeGetCurrent()
        logger.info("[UPDATE] === END === Total time: \((endTime - startTime) * 1000)ms")
    }

    /// Refreshes the process tap source (stream-specific ↔ stereo mixdown) without changing
    /// the output device. Used when the system default changes and an explicitly-routed app's
    /// stream-specific tap becomes stale (captures silence on the old default's stream).
    func refreshTapSource(_ preferredDeviceUID: String?) async throws {
        let oldPreferred = self.preferredTapSourceDeviceUID
        guard activated, !currentDeviceUIDs.isEmpty else {
            self.preferredTapSourceDeviceUID = preferredDeviceUID
            return
        }
        guard oldPreferred != preferredDeviceUID else { return }

        let previousCrossfade = crossfadeTask
        previousCrossfade?.cancel()
        _ = await previousCrossfade?.result
        guard activated, let primaryUID = currentDeviceUIDs.first else { return }

        self.preferredTapSourceDeviceUID = preferredDeviceUID
        let allUIDs = currentDeviceUIDs
        logger.info("[REFRESH] Tap source changing for \(self.app.name): \(oldPreferred ?? "mixdown") → \(preferredDeviceUID ?? "mixdown")")

        let task = Task {
            try await performCrossfadeSwitch(to: primaryUID, allDeviceUIDs: allUIDs)
        }
        crossfadeTask = task
        do {
            try await task.value
        } catch is CancellationError {
            logger.info("[REFRESH] Tap source refresh cancelled")
            if crossfadeTask == task { crossfadeTask = nil }
            self.preferredTapSourceDeviceUID = oldPreferred
            return
        } catch {
            logger.warning("[REFRESH] Crossfade failed, using destructive switch: \(error.localizedDescription)")
            if crossfadeTask == task { crossfadeTask = nil }
            guard primaryResources.tapDescription != nil else {
                self.preferredTapSourceDeviceUID = oldPreferred
                throw CrossfadeError.noTapDescription
            }
            do {
                try await performDestructiveDeviceSwitch(to: primaryUID, allDeviceUIDs: allUIDs)
            } catch {
                self.preferredTapSourceDeviceUID = oldPreferred
                throw error
            }
        }
        if crossfadeTask == task { crossfadeTask = nil }

        logger.info("[REFRESH] Tap source refresh complete for \(self.app.name)")
    }

    /// Tears down the tap and releases all CoreAudio resources.
    /// Safe to call multiple times - subsequent calls are no-ops.
    private var _invalidating = false
    func invalidate() {
        guard beginInvalidation() else { return }
        defer { endInvalidation() }

        // destroyAsync() captures IDs, clears instance state immediately,
        // then dispatches blocking teardown to a background queue.
        // Safe even if activate() is called again before cleanup completes.
        secondaryResources.destroyAsync()
        primaryResources.destroyAsync()

        logger.info("Tap invalidated for \(self.app.name)")
    }

    /// Awaitable invalidation: suspends until CoreAudio resources are fully
    /// destroyed. Prevents orphaned IO procs when a new tap is created immediately after.
    func invalidateAsync() async {
        guard beginInvalidation() else { return }
        defer { endInvalidation() }

        // Await full teardown of both resource sets (uses .userInitiated QoS for timely cleanup)
        await withCheckedContinuation { continuation in
            secondaryResources.destroyAsync(on: .global(qos: .userInitiated)) {
                continuation.resume()
            }
        }
        await withCheckedContinuation { continuation in
            primaryResources.destroyAsync(on: .global(qos: .userInitiated)) {
                continuation.resume()
            }
        }

        logger.info("Tap invalidated (async) for \(self.app.name)")
    }

    // MARK: - Invalidation Helpers

    /// Shared preamble for invalidation. Returns false if already invalidating or not activated.
    private func beginInvalidation() -> Bool {
        guard activated, !_invalidating else { return false }
        _invalidating = true
        activated = false

        _lastRenderHostTime = 0
        _activationHostTime = 0
        _hasRenderedAudio = false

        crossfadeTask?.cancel()
        crossfadeTask = nil

        logger.debug("Invalidating tap for \(self.app.name)")

        crossfadeState.complete()
        _primaryCallbackID = 0
        _secondaryCallbackID = 0

        return true
    }

    /// Shared epilogue for invalidation. Clears EQ state and resets the reentrant guard.
    private func endInvalidation() {
        secondaryEQProcessor = nil
        secondaryAutoEQProcessor = nil
        secondaryLoudnessCompensator = nil
        secondaryLoudnessEqualizerProcessor = nil
        _invalidating = false
    }

    isolated deinit {
        invalidate()
    }

    // MARK: - Crossfade Operations

    private func performCrossfadeSwitch(to primaryDeviceUID: String, allDeviceUIDs: [String]? = nil) async throws {
        let deviceUIDs = allDeviceUIDs ?? [primaryDeviceUID]

        // Re-entrant guard (ORCH-001): if already switching, tear down in-progress secondary
        if isSwitching {
            logger.warning("[CROSSFADE] Re-entrant switch detected — tearing down in-progress secondary")
            cleanupSecondaryTap()
            crossfadeState.complete()
        }
        isSwitching = true
        defer { isSwitching = false }

        logger.info("[CROSSFADE] Step 1: Reading device volumes for compensation")

        var isBluetoothDestination = false
        if let destDevice = deviceMonitor?.device(for: primaryDeviceUID) {
            let transport = destDevice.id.readTransportType()
            isBluetoothDestination = (transport == .bluetooth || transport == .bluetoothLE)
            logger.debug("[CROSSFADE] Destination device: BT=\(isBluetoothDestination)")
        }

        logger.info("[CROSSFADE] Step 2: Preparing crossfade state")

        // Enter warmingUp phase before tap creation so audio callbacks see correct state.
        // totalSamples is set inside createSecondaryTap after reading sample rate.
        crossfadeState.beginWarmup()

        logger.info("[CROSSFADE] Step 3: Creating secondary tap for \(deviceUIDs.count) device(s)")
        try createSecondaryTap(for: deviceUIDs)

        // LIFE-004/005: Ensure secondary tap is cleaned up if crossfade fails or is cancelled
        var crossfadeCompleted = false
        defer {
            if !crossfadeCompleted {
                logger.warning("[CROSSFADE] Cleaning up secondary tap after failure/cancellation")
                cleanupSecondaryTap()
                crossfadeState.complete()
            }
        }

        if isBluetoothDestination {
            logger.info("[CROSSFADE] Destination is Bluetooth - using extended warmup")
        }

        let warmupMs = isBluetoothDestination ? 300 : 50
        logger.info("[CROSSFADE] Step 4: Waiting for secondary tap warmup (\(warmupMs)ms)...")
        try await Task.sleep(for: .milliseconds(UInt64(warmupMs)))

        // Transition to crossfading phase now that warmup sleep has elapsed
        crossfadeState.beginCrossfading()
        logger.info("[CROSSFADE] Step 5: Crossfade in progress (\(CrossfadeConfig.duration * 1000)ms)")

        let timeoutMs = Int(CrossfadeConfig.duration * 1000) + (isBluetoothDestination ? 400 : 100)
        let pollIntervalMs: UInt64 = 5
        var elapsedMs: Int = 0

        while (!crossfadeState.isCrossfadeComplete || !crossfadeState.isWarmupComplete) && elapsedMs < timeoutMs {
            try await Task.sleep(for: .milliseconds(pollIntervalMs))
            elapsedMs += Int(pollIntervalMs)
        }

        // Handle timeout - force completion if progress incomplete
        let progressAtTimeout = crossfadeState.progress
        if progressAtTimeout < 1.0 {
            logger.warning("[CROSSFADE] Timeout at \(progressAtTimeout * 100)% - forcing completion")
            crossfadeState.progress = 1.0
        }

        // Verify secondary tap is valid before promotion
        guard secondaryResources.aggregateDeviceID.isValid, secondaryResources.deviceProcID != nil else {
            logger.error("[CROSSFADE] Secondary tap invalid after timeout")
            // defer will handle cleanup (cleanupSecondaryTap + crossfadeState.complete)
            throw CrossfadeError.secondaryTapFailed
        }

        try await Task.sleep(for: .milliseconds(10))

        logger.info("[CROSSFADE] Crossfade complete, promoting secondary")

        destroyPrimaryTap()
        promoteSecondaryToPrimary()

        crossfadeState.complete()
        crossfadeCompleted = true

        logger.info("[CROSSFADE] Complete")
    }

    private func createSecondaryTap(for outputUIDs: [String]) throws {
        precondition(!outputUIDs.isEmpty, "Must have at least one output device")

        let (tapDesc, tapID) = try createProcessTap(
            preferredDeviceUID: preferredTapSourceDeviceUID,
            targetOutputUID: outputUIDs.first
        )
        secondaryResources.tapDescription = tapDesc
        let preferred = preferredStereoChannels(for: outputUIDs.first)
        _secondaryPreferredStereoLeftChannel = preferred.left
        _secondaryPreferredStereoRightChannel = preferred.right
        let sourcePreferred = preferredStereoChannels(for: preferredTapSourceDeviceUID)
        _secondarySourcePreferredStereoLeftChannel = sourcePreferred.left
        _secondarySourcePreferredStereoRightChannel = sourcePreferred.right

        secondaryResources.tapID = tapID
        logger.debug("[CROSSFADE] Created secondary tap #\(tapID)")

        // Build multi-device aggregate description using helper
        let description = buildAggregateDescription(
            outputUIDs: outputUIDs,
            tapUUID: tapDesc.uuid,
            name: "FineTune-\(app.id)-secondary"
        )

        var err: OSStatus
        var aggID: AudioObjectID = .unknown
        err = AudioHardwareCreateAggregateDevice(description as CFDictionary, &aggID)
        guard err == noErr else {
            // TapResources.destroy() handles correct teardown order + CrashGuard.untrackDevice
            secondaryResources.destroy()
            throw CrossfadeError.aggregateCreationFailed(err)
        }
        secondaryResources.aggregateDeviceID = aggID
        CrashGuard.trackDevice(aggID)

        guard secondaryResources.aggregateDeviceID.waitUntilReady(timeout: 2.0) else {
            secondaryResources.destroy()
            throw CrossfadeError.deviceNotReady
        }

        logger.debug("[CROSSFADE] Created secondary aggregate #\(self.secondaryResources.aggregateDeviceID)")

        let sampleRate: Double
        if let deviceSampleRate = try? secondaryResources.aggregateDeviceID.readNominalSampleRate() {
            sampleRate = deviceSampleRate
        } else {
            sampleRate = 48000
        }
        crossfadeState.totalSamples = CrossfadeConfig.totalSamples(at: sampleRate)

        let rampTimeSeconds: Float = 0.030
        secondaryRampCoefficient = 1 - exp(-1 / (Float(sampleRate) * rampTimeSeconds))

        _secondaryCurrentVolume = _primaryCurrentVolume

        // Create independent EQ processors for the secondary tap.
        // Each tap needs its own biquad delay buffers — sharing would corrupt filter state
        // because both callbacks run concurrently on different HAL I/O threads.
        let secEQ = EQProcessor(sampleRate: sampleRate)
        if let settings = eqProcessor?.currentSettings {
            secEQ.updateSettings(settings)
        }
        secondaryEQProcessor = secEQ

        let secAutoEQ = AutoEQProcessor(sampleRate: sampleRate)
        if let profile = autoEQProcessor?.currentProfile {
            secAutoEQ.updateProfile(profile)
        }
        secondaryAutoEQProcessor = secAutoEQ

        let secLoudnessEqualizer = LoudnessEqualizer(settings: loudnessEqualizerProcessor?.currentSettings ?? LoudnessEqualizerSettings(), sampleRate: Float(sampleRate))
        secondaryLoudnessEqualizerProcessor = secLoudnessEqualizer

        let secLoudness = LoudnessCompensator(sampleRate: sampleRate)
        secLoudness.updateForVolume(_lastLoudnessVolume)
        if !(loudnessCompensator?.isEnabled ?? false) { secLoudness.setEnabled(false) }
        secondaryLoudnessCompensator = secLoudness

        nextCallbackID += 1
        _secondaryCallbackID = nextCallbackID
        let secondaryCallbackID = nextCallbackID
        err = AudioDeviceCreateIOProcIDWithBlock(&secondaryResources.deviceProcID, secondaryResources.aggregateDeviceID, queue) { @Sendable [weak self] _, inInputData, _, outOutputData, _ in
            guard let self else {
                // Zero output to prevent garbage audio if controller is deallocated
                let outputs = UnsafeMutableAudioBufferListPointer(outOutputData)
                for buf in outputs {
                    if let data = buf.mData { memset(data, 0, Int(buf.mDataByteSize)) }
                }
                return
            }
            self.processAudioCallback(inInputData, to: outOutputData, callbackID: secondaryCallbackID)
        }
        guard err == noErr else {
            secondaryResources.destroy()
            throw CrossfadeError.tapCreationFailed(err)
        }

        disableHardwareInputStreams(aggregateID: secondaryResources.aggregateDeviceID, procID: secondaryResources.deviceProcID)

        err = AudioDeviceStart(secondaryResources.aggregateDeviceID, secondaryResources.deviceProcID)
        guard err == noErr else {
            secondaryResources.destroy()
            throw CrossfadeError.tapCreationFailed(err)
        }

        logger.debug("[CROSSFADE] Secondary tap started")
    }

    private func destroyPrimaryTap() {
        primaryResources.destroyAsync()
    }

    /// Tears down any in-progress secondary tap (used by re-entrant crossfade guard).
    private func cleanupSecondaryTap() {
        guard secondaryResources.isActive else { return }
        _secondaryCallbackID = 0
        secondaryResources.destroy()
        secondaryEQProcessor = nil
        secondaryAutoEQProcessor = nil
        secondaryLoudnessCompensator = nil
        secondaryLoudnessEqualizerProcessor = nil
    }

    private func promoteSecondaryToPrimary() {
        primaryResources = secondaryResources
        secondaryResources = TapResources()

        if let deviceSampleRate = try? primaryResources.aggregateDeviceID.readNominalSampleRate() {
            let rampTimeSeconds: Float = 0.030
            rampCoefficient = 1 - exp(-1 / (Float(deviceSampleRate) * rampTimeSeconds))
        }

        // Adopt secondary EQ processors as primary.
        // The old primary processors may still be referenced by a just-completed primary callback,
        // so defer their deallocation to ensure no use-after-free on the RT thread.
        let oldEQ = eqProcessor
        let oldAutoEQ = autoEQProcessor
        let oldLoudness = loudnessCompensator
        let oldLoudnessEqualizer = loudnessEqualizerProcessor
        eqProcessor = secondaryEQProcessor
        autoEQProcessor = secondaryAutoEQProcessor
        loudnessCompensator = secondaryLoudnessCompensator
        loudnessEqualizerProcessor = secondaryLoudnessEqualizerProcessor
        secondaryEQProcessor = nil
        secondaryAutoEQProcessor = nil
        secondaryLoudnessCompensator = nil
        secondaryLoudnessEqualizerProcessor = nil

        // Deferred cleanup: hold old processors alive briefly so any in-flight RT callback
        // that read the pointer before the swap finishes its buffer without accessing freed memory.
        // 0.5s is conservative — audio callbacks run at ~5ms intervals.
        if oldEQ != nil || oldAutoEQ != nil || oldLoudness != nil || oldLoudnessEqualizer != nil {
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.5) {
                _ = oldEQ
                _ = oldAutoEQ
                _ = oldLoudness
                _ = oldLoudnessEqualizer
            }
        }

        _primaryCurrentVolume = _secondaryCurrentVolume
        _secondaryCurrentVolume = 0
        _primaryPreferredStereoLeftChannel = _secondaryPreferredStereoLeftChannel
        _primaryPreferredStereoRightChannel = _secondaryPreferredStereoRightChannel
        _primarySourcePreferredStereoLeftChannel = _secondarySourcePreferredStereoLeftChannel
        _primarySourcePreferredStereoRightChannel = _secondarySourcePreferredStereoRightChannel

        // Reassign callback role AFTER all state is swapped.
        // The barrier ensures the HAL I/O thread sees the updated EQ processors,
        // volume, ramp coefficient, and stereo channels BEFORE it sees the new
        // _primaryCallbackID and switches to primary-role behavior.
        OSMemoryBarrier()  // Flush all prior state stores before publishing new role
        _primaryCallbackID = _secondaryCallbackID
        _secondaryCallbackID = 0

        // CrossfadeState reset is handled by the caller (performCrossfadeSwitch calls complete())
    }

    /// Performs a destructive (non-crossfade) device switch with silence padding.
    /// - Parameter sourceAlreadySilent: If true (e.g. source device disconnected), skips the
    ///   pre-switch silence wait and uses a shorter post-switch settle time.
    private func performDestructiveDeviceSwitch(to primaryDeviceUID: String, allDeviceUIDs: [String]? = nil, sourceAlreadySilent: Bool = false) async throws {
        let deviceUIDs = allDeviceUIDs ?? [primaryDeviceUID]
        let originalVolume = _volume

        _forceSilence = true
        OSMemoryBarrier()
        // LIFE-011: Ensure _forceSilence is always cleared, even if switch throws
        defer { _forceSilence = false; OSMemoryBarrier() }
        logger.info("[SWITCH-DESTROY] Enabled _forceSilence=true (sourceAlreadySilent=\(sourceAlreadySilent))")

        if !sourceAlreadySilent {
            // Wait for current audio to drain before tearing down the old device
            try await Task.sleep(for: .milliseconds(100))
        }

        try performDeviceSwitch(to: deviceUIDs)

        _primaryCurrentVolume = 0
        _volume = 0

        // Post-switch settle: shorter when source was already silent (no old audio to drain)
        let settleMs = sourceAlreadySilent ? 80 : 150
        try await Task.sleep(for: .milliseconds(settleMs))

        _forceSilence = false

        for i in 1...10 {
            _volume = originalVolume * Float(i) / 10.0
            try await Task.sleep(for: .milliseconds(20))
        }

        logger.info("[SWITCH-DESTROY] Complete")
    }

    private func performDeviceSwitch(to outputUIDs: [String]) throws {
        precondition(!outputUIDs.isEmpty, "Must have at least one output device")

        var newResources = TapResources()

        let (newTapDesc, tapID) = try createProcessTap(
            preferredDeviceUID: preferredTapSourceDeviceUID,
            targetOutputUID: outputUIDs.first
        )
        newResources.tapDescription = newTapDesc
        // SAFETY: _forceSilence must be true before reaching here (set by performDestructiveDeviceSwitch).
        // The old IO proc is still running until primaryResources.destroy() below, but both
        // _forceSilence (primary role zeros output) and the stale callbackID (after reassignment
        // below, old callback no longer matches _primaryCallbackID → zeros output) prevent races
        // with processMappedBuffers().
        let preferred = preferredStereoChannels(for: outputUIDs.first)
        _primaryPreferredStereoLeftChannel = preferred.left
        _primaryPreferredStereoRightChannel = preferred.right
        let sourcePreferred = preferredStereoChannels(for: preferredTapSourceDeviceUID)
        _primarySourcePreferredStereoLeftChannel = sourcePreferred.left
        _primarySourcePreferredStereoRightChannel = sourcePreferred.right

        newResources.tapID = tapID

        // Build multi-device aggregate description using helper
        let description = buildAggregateDescription(
            outputUIDs: outputUIDs,
            tapUUID: newTapDesc.uuid,
            name: "FineTune-\(app.id)"
        )

        var err: OSStatus
        var aggID: AudioObjectID = .unknown
        err = AudioHardwareCreateAggregateDevice(description as CFDictionary, &aggID)
        guard err == noErr else {
            newResources.destroy()
            throw CrossfadeError.aggregateCreationFailed(err)
        }
        newResources.aggregateDeviceID = aggID
        CrashGuard.trackDevice(aggID)

        guard newResources.aggregateDeviceID.waitUntilReady(timeout: 2.0) else {
            newResources.destroy()
            throw CrossfadeError.deviceNotReady
        }

        nextCallbackID += 1
        _primaryCallbackID = nextCallbackID
        let switchCallbackID = nextCallbackID
        err = AudioDeviceCreateIOProcIDWithBlock(&newResources.deviceProcID, newResources.aggregateDeviceID, queue) { @Sendable [weak self] _, inInputData, _, outOutputData, _ in
            guard let self else {
                // Zero output to prevent garbage audio if controller is deallocated
                let outputs = UnsafeMutableAudioBufferListPointer(outOutputData)
                for buf in outputs {
                    if let data = buf.mData { memset(data, 0, Int(buf.mDataByteSize)) }
                }
                return
            }
            self.processAudioCallback(inInputData, to: outOutputData, callbackID: switchCallbackID)
        }
        guard err == noErr else {
            newResources.destroy()
            throw CrossfadeError.tapCreationFailed(err)
        }

        disableHardwareInputStreams(aggregateID: newResources.aggregateDeviceID, procID: newResources.deviceProcID)

        err = AudioDeviceStart(newResources.aggregateDeviceID, newResources.deviceProcID)
        guard err == noErr else {
            newResources.destroy()
            throw CrossfadeError.tapCreationFailed(err)
        }

        // Destroy old resources, adopt new
        primaryResources.destroy()
        primaryResources = newResources
        targetDeviceUIDs = outputUIDs
        currentDeviceUIDs = outputUIDs

        if let deviceSampleRate = try? primaryResources.aggregateDeviceID.readNominalSampleRate() {
            rampCoefficient = 1 - exp(-1 / (Float(deviceSampleRate) * 0.030))
            eqProcessor?.updateSampleRate(deviceSampleRate)
            autoEQProcessor?.updateSampleRate(deviceSampleRate)
            loudnessCompensator?.updateSampleRate(deviceSampleRate)

            // LoudnessEqualizer is immutable — swap to new instance at new sample rate
            if let oldLE = loudnessEqualizerProcessor {
                let newLE = LoudnessEqualizer(
                    settings: oldLE.currentSettings,
                    sampleRate: Float(deviceSampleRate)
                )
                loudnessEqualizerProcessor = newLE
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.5) { _ = oldLE }
            }
        }
    }

    private func cleanupPartialActivation() {
        primaryResources.destroy()
    }

    /// Advance the output-gate state machine for one buffer and return the multiplier
    /// to apply to this buffer's output. Pure function; no class state. RT-safe:
    /// no allocations, no locks, no Foundation. One `cos` per buffer (not per sample).
    ///
    /// Phase encoding: 0 armed (muted), 1 ramping (half-cosine fade-in), 2 open.
    /// Transitions: armed→ramping on first non-silent buffer; ramping→open at progress≥1.
    /// open→armed after `silenceHoldSamples` of sustained silence (re-arm next wake).
    @inline(__always)
    nonisolated static func advanceOutputGate(
        phase: inout UInt8,
        progress: inout Float,
        silentSamples: inout Int32,
        maxPeak: Float,
        frameCount: Int,
        rampSamples: Float,
        silenceHoldSamples: Int32
    ) -> Float {
        let isSilent = maxPeak <= outputGateSilenceThreshold
        switch phase {
        case 0:  // armed — wait for non-silent input
            if !isSilent {
                phase = 1
                progress = 0
                silentSamples = 0
            }
            return 0
        case 1:  // ramping — half-cosine fade-in
            progress = min(1.0, progress + Float(frameCount) / rampSamples)
            if progress >= 1.0 {
                phase = 2
                silentSamples = 0
                return 1.0
            }
            return 0.5 * (1 - cos(.pi * progress))
        case 2:  // open — passthrough; track sustained silence for re-arm
            if isSilent {
                silentSamples = silentSamples &+ Int32(frameCount)
                if silentSamples >= silenceHoldSamples {
                    phase = 0
                    silentSamples = 0
                }
            } else {
                silentSamples = 0
            }
            return 1.0
        default:
            return 1.0  // defensive; should be unreachable
        }
    }

    @inline(__always)
    nonisolated static func processMappedBuffers(
        inputBuffers: UnsafeMutableAudioBufferListPointer,
        outputBuffers: UnsafeMutableAudioBufferListPointer,
        targetVol: Float,
        crossfadeMultiplier: Float,
        outputGateMultiplier: Float,
        rampCoefficient: Float,
        preferredStereoLeft: Int,
        preferredStereoRight: Int,
        sourcePreferredStereoLeft: Int = 0,
        sourcePreferredStereoRight: Int = 1,
        currentVol: inout Float,
        eqProc: EQProcessor?,
        autoEQProc: AutoEQProcessor?,
        loudnessEqualizerProc: LoudnessEqualizer?,
        loudnessCompensatorProc: LoudnessCompensator?
    ) {
        let inputBufferCount = inputBuffers.count
        let outputBufferCount = outputBuffers.count

        for outputIndex in 0..<outputBufferCount {
            let outputBuffer = outputBuffers[outputIndex]
            guard let outputData = outputBuffer.mData else { continue }

            let inputIndex: Int
            if inputBufferCount > outputBufferCount {
                inputIndex = inputBufferCount - outputBufferCount + outputIndex
            } else {
                inputIndex = outputIndex
            }

            guard inputIndex < inputBufferCount else {
                memset(outputData, 0, Int(outputBuffer.mDataByteSize))
                continue
            }

            let inputBuffer = inputBuffers[inputIndex]
            guard let inputData = inputBuffer.mData else {
                memset(outputData, 0, Int(outputBuffer.mDataByteSize))
                continue
            }

            let inputSamples = inputData.assumingMemoryBound(to: Float.self)
            let outputSamples = outputData.assumingMemoryBound(to: Float.self)
            let inputChannels = max(1, Int(inputBuffer.mNumberChannels))
            let outputChannels = max(1, Int(outputBuffer.mNumberChannels))
            let inputSampleCount = Int(inputBuffer.mDataByteSize) / MemoryLayout<Float>.size
            let outputSampleCount = Int(outputBuffer.mDataByteSize) / MemoryLayout<Float>.size
            let inputFrameCount = inputSampleCount / inputChannels
            let outputFrameCount = outputSampleCount / outputChannels
            let frameCount = min(inputFrameCount, outputFrameCount)

            guard frameCount > 0 else {
                memset(outputData, 0, Int(outputBuffer.mDataByteSize))
                continue
            }

            let safeLeft = min(max(preferredStereoLeft, 0), max(outputChannels - 1, 0))
            let safeRight = min(max(preferredStereoRight, 0), max(outputChannels - 1, 0))
            let safeSourceLeft = min(max(sourcePreferredStereoLeft, 0), max(inputChannels - 1, 0))
            let safeSourceRight = min(max(sourcePreferredStereoRight, 0), max(inputChannels - 1, 0))

            let eq = eqProc  // Parameter read — each callback passes its own processor
            let eqCanProcessStereoInterleaved = (outputChannels == 2)

            if inputChannels == outputChannels && (inputChannels <= 2 || (safeSourceLeft == safeLeft && safeSourceRight == safeRight)) {
                let sampleCount = frameCount * inputChannels
                for frame in 0..<frameCount {
                    currentVol += (targetVol - currentVol) * rampCoefficient
                    let gain = currentVol * crossfadeMultiplier * outputGateMultiplier
                    let base = frame * inputChannels
                    for ch in 0..<inputChannels {
                        outputSamples[base + ch] = inputSamples[base + ch] * gain
                    }
                }
                if sampleCount < outputSampleCount {
                    memset(outputSamples.advanced(by: sampleCount), 0, (outputSampleCount - sampleCount) * MemoryLayout<Float>.size)
                }
            } else if inputChannels == 2 && outputChannels > 2 {
                for frame in 0..<frameCount {
                    currentVol += (targetVol - currentVol) * rampCoefficient
                    let gain = currentVol * crossfadeMultiplier * outputGateMultiplier
                    let inBase = frame * 2
                    let outBase = frame * outputChannels
                    let left = inputSamples[inBase] * gain
                    let right = inputSamples[inBase + 1] * gain

                    for ch in 0..<outputChannels {
                        outputSamples[outBase + ch] = 0
                    }
                    outputSamples[outBase + safeLeft] = left
                    outputSamples[outBase + safeRight] = right
                }
                let writtenSamples = frameCount * outputChannels
                if writtenSamples < outputSampleCount {
                    memset(outputSamples.advanced(by: writtenSamples), 0, (outputSampleCount - writtenSamples) * MemoryLayout<Float>.size)
                }
            } else if inputChannels == 1 && outputChannels > 1 {
                for frame in 0..<frameCount {
                    currentVol += (targetVol - currentVol) * rampCoefficient
                    let gain = currentVol * crossfadeMultiplier * outputGateMultiplier
                    let sample = inputSamples[frame] * gain
                    let outBase = frame * outputChannels

                    for ch in 0..<outputChannels {
                        outputSamples[outBase + ch] = 0
                    }
                    outputSamples[outBase + safeLeft] = sample
                    outputSamples[outBase + safeRight] = sample
                }
                let writtenSamples = frameCount * outputChannels
                if writtenSamples < outputSampleCount {
                    memset(outputSamples.advanced(by: writtenSamples), 0, (outputSampleCount - writtenSamples) * MemoryLayout<Float>.size)
                }
            } else if inputChannels > 2 && outputChannels == 2 {
                for frame in 0..<frameCount {
                    currentVol += (targetVol - currentVol) * rampCoefficient
                    let gain = currentVol * crossfadeMultiplier * outputGateMultiplier
                    let inBase = frame * inputChannels
                    let outBase = frame * 2
                    outputSamples[outBase] = inputSamples[inBase + safeSourceLeft] * gain
                    outputSamples[outBase + 1] = inputSamples[inBase + safeSourceRight] * gain
                }
                let writtenSamples = frameCount * 2
                if writtenSamples < outputSampleCount {
                    memset(outputSamples.advanced(by: writtenSamples), 0, (outputSampleCount - writtenSamples) * MemoryLayout<Float>.size)
                }
            } else if inputChannels > 2 && outputChannels > 2 && (safeSourceLeft != safeLeft || safeSourceRight != safeRight) {
                for frame in 0..<frameCount {
                    currentVol += (targetVol - currentVol) * rampCoefficient
                    let gain = currentVol * crossfadeMultiplier * outputGateMultiplier
                    let inBase = frame * inputChannels
                    let outBase = frame * outputChannels
                    let left = inputSamples[inBase + safeSourceLeft] * gain
                    let right = inputSamples[inBase + safeSourceRight] * gain

                    for ch in 0..<outputChannels {
                        outputSamples[outBase + ch] = 0
                    }
                    outputSamples[outBase + safeLeft] = left
                    outputSamples[outBase + safeRight] = right
                }
                let writtenSamples = frameCount * outputChannels
                if writtenSamples < outputSampleCount {
                    memset(outputSamples.advanced(by: writtenSamples), 0, (outputSampleCount - writtenSamples) * MemoryLayout<Float>.size)
                }
            } else {
                for frame in 0..<frameCount {
                    currentVol += (targetVol - currentVol) * rampCoefficient
                    let gain = currentVol * crossfadeMultiplier * outputGateMultiplier
                    let inBase = frame * inputChannels
                    let outBase = frame * outputChannels
                    let copiedChannels = min(inputChannels, outputChannels)
                    for ch in 0..<copiedChannels {
                        outputSamples[outBase + ch] = inputSamples[inBase + ch] * gain
                    }
                    if copiedChannels < outputChannels {
                        for ch in copiedChannels..<outputChannels {
                            outputSamples[outBase + ch] = 0
                        }
                    }
                }
                let writtenSamples = frameCount * outputChannels
                if writtenSamples < outputSampleCount {
                    memset(outputSamples.advanced(by: writtenSamples), 0, (outputSampleCount - writtenSamples) * MemoryLayout<Float>.size)
                }
            }

            if let eq = eq, eq.isEnabled, eqCanProcessStereoInterleaved {
                eq.process(input: outputSamples, output: outputSamples, frameCount: frameCount)
            }

            // Per-device AutoEQ correction (after per-app EQ)
            if let autoEQProc, autoEQProc.isEnabled, eqCanProcessStereoInterleaved {
                autoEQProc.process(input: outputSamples, output: outputSamples, frameCount: frameCount)
            }

            // Loudness Equalization (before loudness compensation)
            if let loudnessEqualizerProc, loudnessEqualizerProc.isEnabled, eqCanProcessStereoInterleaved {
                loudnessEqualizerProc.process(input: UnsafePointer(outputSamples), output: outputSamples, frameCount: frameCount, channelCount: outputChannels)
            }

            // Loudness compensation (after all EQ, before limiting)
            if let loudnessCompensatorProc, loudnessCompensatorProc.isEnabled, eqCanProcessStereoInterleaved {
                loudnessCompensatorProc.process(input: outputSamples, output: outputSamples, frameCount: frameCount)
            }

            let writtenSampleCount = frameCount * outputChannels
            SoftLimiter.processBuffer(outputSamples, sampleCount: writtenSampleCount)
        }
    }

    /// Measures the input peak level (clamped to [0, 1]) and frame count from an input buffer list.
    /// RT-safe: no allocations, no locks, no Foundation.
    /// For multichannel streams (>2ch), samples the source's preferred stereo pair (and channel 0
    /// if distinct) so non-ch0 stereo routing (e.g. ch 3/4) still drives the output gate and VU meter.
    @inline(__always)
    nonisolated static func measureInputPeak(
        inputBuffers: UnsafeMutableAudioBufferListPointer,
        sourcePreferredStereoLeft: Int,
        sourcePreferredStereoRight: Int
    ) -> (rawPeak: Float, frameCount: Int) {
        var maxPeak: Float = 0.0
        var totalFrames: Int = 0
        for inputBuffer in inputBuffers {
            guard let inputData = inputBuffer.mData else { continue }
            let inputSamples = inputData.assumingMemoryBound(to: Float.self)
            let channels = max(1, Int(inputBuffer.mNumberChannels))
            let sampleCount = Int(inputBuffer.mDataByteSize) / MemoryLayout<Float>.size
            let frameCount = sampleCount / channels
            if totalFrames == 0 {
                totalFrames = frameCount
            }
            if channels <= 2 {
                for sampleIndex in 0..<(frameCount * channels) {
                    maxPeak = max(maxPeak, abs(inputSamples[sampleIndex]))
                }
            } else {
                let safeLeft = min(max(sourcePreferredStereoLeft, 0), channels - 1)
                let safeRight = min(max(sourcePreferredStereoRight, 0), channels - 1)
                for frame in 0..<frameCount {
                    let base = frame * channels
                    let pairPeak = max(abs(inputSamples[base + safeLeft]), abs(inputSamples[base + safeRight]))
                    maxPeak = max(maxPeak, max(pairPeak, abs(inputSamples[base])))
                }
            }
        }
        return (min(maxPeak, 1.0), totalFrames)
    }

    // MARK: - RT-Safe Audio Callback (DO NOT MODIFY WITHOUT RT-SAFETY REVIEW)
    // This callback runs on CoreAudio's real-time HAL I/O thread.
    // See .claude/rules/rt-safety.md for constraints.

    /// Unified audio processing callback for both primary and secondary taps.
    /// Role is determined at runtime via callbackID comparison (atomic UInt32 read).
    ///
    /// After crossfade promotion, the promoted IO proc's callbackID is reassigned
    /// to match _primaryCallbackID, so it seamlessly switches to primary-role
    /// state (correct peak level, EQ processors, volume variable, crossfade curve).
    ///
    /// **RT SAFETY CONSTRAINTS — DO NOT:**
    /// - Allocate memory (malloc, Array append, String operations)
    /// - Acquire locks/mutexes
    /// - Use Objective-C messaging
    /// - Call print/logging functions
    /// - Perform file/network I/O
    nonisolated private func processAudioCallback(
        _ inputBufferList: UnsafePointer<AudioBufferList>,
        to outputBufferList: UnsafeMutablePointer<AudioBufferList>,
        callbackID: UInt32
    ) {
        _lastRenderHostTime = mach_absolute_time()
        _hasRenderedAudio = true

        let isPrimary = (callbackID == _primaryCallbackID)
        let isSecondary = !isPrimary && (callbackID == _secondaryCallbackID)

        let outputBuffers = UnsafeMutableAudioBufferListPointer(outputBufferList)

        // Stale callback from a previous generation (e.g., old promoted tap after
        // a second crossfade reassigned _primaryCallbackID) — zero output safely.
        guard isPrimary || isSecondary else {
            for buf in outputBuffers {
                if let data = buf.mData { memset(data, 0, Int(buf.mDataByteSize)) }
            }
            return
        }

        // SAFETY: Mutable cast required by UnsafeMutableAudioBufferListPointer API,
        // but we only read through this pointer. Input buffer data is owned by CoreAudio
        // and valid for callback duration.
        let inputBuffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inputBufferList))

        // Force silence — primary only. During destructive device switch,
        // _forceSilence is set before the old IO proc is torn down.
        if isPrimary && _forceSilence {
            for buf in outputBuffers {
                if let data = buf.mData { memset(data, 0, Int(buf.mDataByteSize)) }
            }
            return
        }

        let sourceStereoLeft = isPrimary
            ? _primarySourcePreferredStereoLeftChannel
            : _secondarySourcePreferredStereoLeftChannel
        let sourceStereoRight = isPrimary
            ? _primarySourcePreferredStereoRightChannel
            : _secondarySourcePreferredStereoRightChannel

        // Track peak level for VU meter and output gate
        let (rawPeak, totalSamplesThisBuffer) = Self.measureInputPeak(
            inputBuffers: inputBuffers,
            sourcePreferredStereoLeft: sourceStereoLeft,
            sourcePreferredStereoRight: sourceStereoRight
        )

        if isPrimary {
            _peakLevel = _peakLevel + levelSmoothingFactor * (rawPeak - _peakLevel)
        } else {
            _secondaryPeakLevel = _secondaryPeakLevel + levelSmoothingFactor * (rawPeak - _secondaryPeakLevel)
            // Only the secondary callback advances crossfade progress (single-writer pattern).
            _ = crossfadeState.updateProgress(samples: totalSamplesThisBuffer)
        }

        // Advance the gate before the _isMuted early-return: feeding synthetic silence
        // while muted lets _outputGateSilentSamples accumulate and re-arm the gate after
        // the silence hold, so unmute after a long mute still gets a fade-in.
        // _forceSilence is left to the destructive-switch path, which always pairs with
        // a fresh activate(initial:) and so resets gate state.
        let outputGateMultiplier: Float
        if isPrimary {
            let gateInputPeak: Float = _isMuted ? 0.0 : rawPeak
            outputGateMultiplier = Self.advanceOutputGate(
                phase: &_outputGateRawPhase,
                progress: &_outputGateProgress,
                silentSamples: &_outputGateSilentSamples,
                maxPeak: gateInputPeak,
                frameCount: totalSamplesThisBuffer,
                rampSamples: _outputGateRampSamples,
                silenceHoldSamples: _outputGateSilenceHoldSamples
            )
        } else {
            // Secondary tap fades in via crossfadeState; skip the gate to avoid double-attenuation.
            outputGateMultiplier = 1.0
        }

        if _isMuted {
            for buf in outputBuffers {
                if let data = buf.mData { memset(data, 0, Int(buf.mDataByteSize)) }
            }
            return
        }

        let targetVol = _volume
        var currentVol: Float
        let crossfadeMultiplier: Float
        let rampCoeff: Float
        let stereoLeft: Int
        let stereoRight: Int
        let eqProc: EQProcessor?
        let autoEQProc: AutoEQProcessor?
        let loudnessEqualizerProc: LoudnessEqualizer?
        let loudnessCompensatorProc: LoudnessCompensator?

        if isPrimary {
            currentVol = _primaryCurrentVolume
            // Equal-power crossfade: primary uses cosine curve (1→0).
            // CrossfadeState.primaryMultiplier handles all phase logic including the
            // race condition guard (returns 0.0 when progress >= 1.0 in idle phase).
            crossfadeMultiplier = crossfadeState.primaryMultiplier
            rampCoeff = rampCoefficient
            stereoLeft = _primaryPreferredStereoLeftChannel
            stereoRight = _primaryPreferredStereoRightChannel
            eqProc = eqProcessor
            autoEQProc = autoEQProcessor
            loudnessEqualizerProc = loudnessEqualizerProcessor
            loudnessCompensatorProc = loudnessCompensator
        } else {
            currentVol = _secondaryCurrentVolume
            // Secondary uses sine curve (0→1).
            // .warmingUp → 0.0 (muted), .crossfading → sin(progress*π/2), .idle → 1.0
            crossfadeMultiplier = crossfadeState.secondaryMultiplier
            rampCoeff = secondaryRampCoefficient
            stereoLeft = _secondaryPreferredStereoLeftChannel
            stereoRight = _secondaryPreferredStereoRightChannel
            eqProc = secondaryEQProcessor
            autoEQProc = secondaryAutoEQProcessor
            loudnessEqualizerProc = secondaryLoudnessEqualizerProcessor
            loudnessCompensatorProc = secondaryLoudnessCompensator
        }

        Self.processMappedBuffers(
            inputBuffers: inputBuffers,
            outputBuffers: outputBuffers,
            targetVol: targetVol,
            crossfadeMultiplier: crossfadeMultiplier,
            outputGateMultiplier: outputGateMultiplier,
            rampCoefficient: rampCoeff,
            preferredStereoLeft: stereoLeft,
            preferredStereoRight: stereoRight,
            sourcePreferredStereoLeft: sourceStereoLeft,
            sourcePreferredStereoRight: sourceStereoRight,
            currentVol: &currentVol,
            eqProc: eqProc,
            autoEQProc: autoEQProc,
            loudnessEqualizerProc: loudnessEqualizerProc,
            loudnessCompensatorProc: loudnessCompensatorProc
        )

        if isPrimary {
            _primaryCurrentVolume = currentVol
        } else {
            _secondaryCurrentVolume = currentVol
        }
    }
}

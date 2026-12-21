// FineTune/Views/MenuBar/MenuBarScrollVolumeController.swift
// Scrolling over the FineTune menu bar icon adjusts the default output
// device's volume. The status bar window belongs to this process, so a
// local scroll-wheel monitor sees those events without Accessibility.

import AppKit

@MainActor
final class MenuBarScrollVolumeController {
    /// Gap after which the next scroll event starts a new gesture and re-reads the device volume.
    static let gestureTimeout: TimeInterval = 0.5

    private let audioEngine: AudioEngine
    private let hudController: MediaKeyHUDPresenting
    private let statusItemProvider: () -> NSStatusItem?
    /// Same write path as the HUD slider: handles auto-mute/unmute and the feedback pop.
    private let volumeWriter: (Double) -> Void
    weak var iconCoordinator: MediaKeyIconFlashing?

    private var monitor: Any?
    /// Slider position accumulated across one gesture. Device volume reads lag the
    /// writes (and quantize on some DACs), so small trackpad deltas would be lost
    /// if every event re-read the device.
    private var gestureFraction: Double?
    private var lastEventTime: TimeInterval = 0

    init(
        audioEngine: AudioEngine,
        hudController: MediaKeyHUDPresenting,
        statusItemProvider: @escaping () -> NSStatusItem?,
        volumeWriter: @escaping (Double) -> Void
    ) {
        self.audioEngine = audioEngine
        self.hudController = hudController
        self.statusItemProvider = statusItemProvider
        self.volumeWriter = volumeWriter
    }

    func start() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
            guard let self, self.isOverStatusItem(event) else { return event }
            self.handle(event)
            return nil
        }
    }

    func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }

    private func isOverStatusItem(_ event: NSEvent) -> Bool {
        guard let window = event.window,
              window.className.contains("NSStatusBarWindow"),
              let button = statusItemProvider()?.button,
              button.window === window else { return false }
        let point = button.convert(event.locationInWindow, from: nil)
        return button.bounds.contains(point)
    }

    private func handle(_ event: NSEvent) {
        let volumeMonitor = audioEngine.deviceVolumeMonitor
        let deviceID = volumeMonitor.defaultDeviceID
        guard deviceID.isValid else { return }
        let tier = volumeMonitor.outputVolumeBackend(for: deviceID)

        var fraction = Self.startingFraction(
            accumulated: gestureFraction,
            secondsSinceLastEvent: event.timestamp - lastEventTime,
            deviceFraction: VolumeMapping.sliderFraction(
                forSystemGain: volumeMonitor.volumes[deviceID] ?? 0,
                tier: tier
            )
        )
        lastEventTime = event.timestamp

        let before = fraction
        ScrollWheelStep.apply(event: event, value: &fraction, sensitivity: 1.0 / 200, in: 0.0...1.0)
        gestureFraction = fraction
        guard fraction != before else { return }

        volumeWriter(fraction)
        let deviceName = audioEngine.deviceMonitor.outputDevices.first { $0.id == deviceID }?.name ?? ""
        hudController.show(sliderFraction: fraction, mute: fraction <= 0.001, deviceName: deviceName)
        iconCoordinator?.flashDevice()
    }

    /// Continue the current gesture's value, or re-sync from the device after a pause
    /// (the volume may have changed elsewhere in between).
    static func startingFraction(
        accumulated: Double?,
        secondsSinceLastEvent: TimeInterval,
        deviceFraction: Double
    ) -> Double {
        if let accumulated, secondsSinceLastEvent < gestureTimeout {
            return accumulated
        }
        return deviceFraction
    }
}

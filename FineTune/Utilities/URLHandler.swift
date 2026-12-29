// FineTune/Utilities/URLHandler.swift
import Foundation
import os

/// Protocol for the AudioEngine surface that URLHandler depends on.
/// Extracted for testability (allows mock injection).
@MainActor
protocol URLHandlerEngine {
    var apps: [AudioApp] { get }
    var settingsManager: SettingsManager { get }
    func setVolume(for app: AudioApp, to volume: Float)
    func getVolume(for app: AudioApp) -> Float
    func setMute(for app: AudioApp, to muted: Bool)
    func getMute(for app: AudioApp) -> Bool
    func setDevice(for app: AudioApp, deviceUID: String?)
    func setVolumeForInactive(identifier: String, to volume: Float)
    func setMuteForInactive(identifier: String, to muted: Bool)
    func getMuteForInactive(identifier: String) -> Bool
    func setEQSettings(_ settings: EQSettings, for app: AudioApp)
    func getEQSettings(for app: AudioApp) -> EQSettings
    func setEQSettingsForInactive(_ settings: EQSettings, identifier: String)
    func getEQSettingsForInactive(identifier: String) -> EQSettings
}

/// Handles URL scheme actions for FineTune (finetune://...)
@MainActor
final class URLHandler {
    private let audioEngine: any URLHandlerEngine
    private let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "FineTune", category: "URLHandler")
    /// Running EQ fades, keyed by app identifier, so a new command cancels the previous fade.
    private var eqFadeTasks: [String: Task<Void, Never>] = [:]

    init(audioEngine: any URLHandlerEngine) {
        self.audioEngine = audioEngine
    }
    
    func handleURL(_ url: URL) {
        logger.info("Received URL: \(url.absoluteString)")
        
        guard url.scheme == "finetune" else {
            logger.warning("Unknown URL scheme: \(url.scheme ?? "nil")")
            return
        }
        
        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let host = components?.host
        let queryItems = components?.queryItems ?? []
      
        switch host {
        // Volume actions
        case "set-volumes":
            handleSetVolumes(queryItems: queryItems)
        case "step-volume":
            handleStepVolume(queryItems: queryItems)
        // Mute actions
        case "set-mute":
            handleSetMute(queryItems: queryItems)
        case "toggle-mute":
            handleToggleMute(queryItems: queryItems)
        // EQ actions
        case "set-eq":
            handleSetEQ(queryItems: queryItems)
        // Other actions
        case "set-device":
            handleSetDevice(queryItems: queryItems)
        case "reset":
            handleReset(queryItems: queryItems)
        default:
            logger.warning("Unknown URL action: \(host ?? "nil")")
        }
    }
    
    // MARK: - Volume Actions

    /// Set volumes for one or more apps
    /// URL format: finetune://set-volumes?app=com.a&volume=100&app=com.b&volume=50
    /// Volume is percentage: 0-100 (gain only, boost is per-app and set separately)
    private func handleSetVolumes(queryItems: [URLQueryItem]) {
        var pairs: [(identifier: String, volume: Int)] = []
        var currentApp: String?

        // Parse app/volume pairs in order
        for item in queryItems {
            switch item.name.lowercased() {
            case "app":
                currentApp = item.value
            case "volume":
                guard let app = currentApp else {
                    logger.warning("set-volumes: volume parameter without preceding app")
                    continue
                }
                guard let volumeStr = item.value,
                      let volume = Int(volumeStr),
                      (0...100).contains(volume) else {
                    logger.warning("set-volumes: invalid volume '\(item.value ?? "nil")' for app \(app) (valid range: 0-100)")
                    currentApp = nil
                    continue
                }
                pairs.append((app, volume))
                currentApp = nil
            default:
                continue
            }
        }

        // Warn about trailing app without volume
        if let trailing = currentApp {
            logger.warning("set-volumes: trailing app '\(trailing)' without volume parameter")
        }

        guard !pairs.isEmpty else {
            logger.error("set-volumes: No valid app/volume pairs found")
            return
        }

        for (identifier, volumePercent) in pairs {
            // Linear conversion: volume=100 → gain 1.0
            let gain = Float(volumePercent) / 100.0

            if let app = findApp(by: identifier) {
                audioEngine.setVolume(for: app, to: gain)
                logger.info("Set volume for \(app.name) to \(volumePercent)%")
            } else {
                // App not active - persist for when it launches
                audioEngine.setVolumeForInactive(identifier: identifier, to: gain)
                logger.info("Set volume for inactive app \(identifier) to \(volumePercent)%")
            }
        }
    }

    /// Step volume up or down for an app
    /// URL format: finetune://step-volume?app=com.a&direction=up (or down)
    /// Steps by 5% slider position
    private func handleStepVolume(queryItems: [URLQueryItem]) {
        guard let appIdentifier = queryItems.first(where: { $0.name == "app" })?.value else {
            logger.error("step-volume: missing app parameter")
            return
        }

        guard let direction = queryItems.first(where: { $0.name == "direction" })?.value else {
            logger.error("step-volume: missing direction parameter (use 'up' or 'down')")
            return
        }

        guard let app = findApp(by: appIdentifier) else {
            logger.warning("step-volume: app not found '\(appIdentifier)'")
            return
        }

        let currentGain = audioEngine.getVolume(for: app)
        let stepAmount: Double = 0.05 // 5% slider position
        var sliderPosition = VolumeMapping.gainToSlider(currentGain)

        switch direction.lowercased() {
        case "up", "+":
            sliderPosition = min(1.0, sliderPosition + stepAmount)
        case "down", "-":
            sliderPosition = max(0.0, sliderPosition - stepAmount)
        default:
            logger.error("step-volume: invalid direction '\(direction)'. Use 'up' or 'down'")
            return
        }

        let newGain = VolumeMapping.sliderToGain(sliderPosition)
        audioEngine.setVolume(for: app, to: newGain)
        let newPercent = Int(round(newGain * 100))
        logger.info("Stepped volume \(direction) for \(app.name) to \(newPercent)%")
    }

    // MARK: - Mute Actions

    /// Set mute state for one or more apps
    /// URL format: finetune://set-mute?app=com.a&muted=true&app=com.b&muted=false
    private func handleSetMute(queryItems: [URLQueryItem]) {
        var pairs: [(identifier: String, muted: Bool)] = []
        var currentApp: String?

        for item in queryItems {
            switch item.name.lowercased() {
            case "app":
                currentApp = item.value
            case "muted":
                guard let app = currentApp else {
                    logger.warning("set-mute: muted parameter without preceding app")
                    continue
                }
                guard let mutedStr = item.value,
                      let muted = parseBool(mutedStr) else {
                    logger.warning("set-mute: invalid muted value '\(item.value ?? "nil")' for app \(app)")
                    currentApp = nil
                    continue
                }
                pairs.append((app, muted))
                currentApp = nil
            default:
                continue
            }
        }

        // Warn about trailing app without muted value
        if let trailing = currentApp {
            logger.warning("set-mute: trailing app '\(trailing)' without muted parameter")
        }

        guard !pairs.isEmpty else {
            logger.error("set-mute: No valid app/muted pairs found")
            return
        }

        for (identifier, muted) in pairs {
            if let app = findApp(by: identifier) {
                audioEngine.setMute(for: app, to: muted)
                logger.info("Set mute for \(app.name) to \(muted)")
            } else {
                audioEngine.setMuteForInactive(identifier: identifier, to: muted)
                logger.info("Set mute for inactive app \(identifier) to \(muted)")
            }
        }
    }

    /// Toggle mute state for apps
    /// URL format: finetune://toggle-mute?app=com.a&app=com.b
    private func handleToggleMute(queryItems: [URLQueryItem]) {
        let identifiers = queryItems
            .filter { $0.name.lowercased() == "app" }
            .compactMap { $0.value }

        guard !identifiers.isEmpty else {
            logger.error("toggle-mute: No app identifiers provided")
            return
        }

        for identifier in identifiers {
            if let app = findApp(by: identifier) {
                let current = audioEngine.getMute(for: app)
                audioEngine.setMute(for: app, to: !current)
                logger.info("Toggled mute for \(app.name) to \(!current)")
            } else {
                let current = audioEngine.getMuteForInactive(identifier: identifier)
                audioEngine.setMuteForInactive(identifier: identifier, to: !current)
                logger.info("Toggled mute for inactive app \(identifier) to \(!current)")
            }
        }
    }

    // MARK: - Other Actions

    /// Set output device for an app
    /// URL format: finetune://set-device?app=com.a&device=<deviceUID>
    private func handleSetDevice(queryItems: [URLQueryItem]) {
        guard let appIdentifier = queryItems.first(where: { $0.name == "app" })?.value else {
            logger.error("set-device: missing app parameter")
            return
        }

        guard let deviceUID = queryItems.first(where: { $0.name == "device" })?.value else {
            logger.error("set-device: missing device parameter")
            return
        }

        guard let app = findApp(by: appIdentifier) else {
            logger.warning("set-device: app not found '\(appIdentifier)'")
            return
        }

        audioEngine.setDevice(for: app, deviceUID: deviceUID)
        logger.info("Routed \(app.name) to device \(deviceUID)")
    }

    /// Reset apps to 100% volume and unmute
    /// URL format: finetune://reset?app=com.a&app=com.b or finetune://reset (all apps)
    private func handleReset(queryItems: [URLQueryItem]) {
        let identifiers = queryItems
            .filter { $0.name.lowercased() == "app" }
            .compactMap { $0.value }

        if identifiers.isEmpty {
            // Reset all active apps to 100% and unmute
            let apps = audioEngine.apps
            for app in apps {
                audioEngine.setVolume(for: app, to: 1.0)
                audioEngine.setMute(for: app, to: false)
            }
            logger.info("Reset all \(apps.count) apps to 100% (unmuted)")
        } else {
            for identifier in identifiers {
                if let app = findApp(by: identifier) {
                    audioEngine.setVolume(for: app, to: 1.0)
                    audioEngine.setMute(for: app, to: false)
                    logger.info("Reset \(app.name) to 100% (unmuted)")
                } else {
                    audioEngine.setVolumeForInactive(identifier: identifier, to: 1.0)
                    audioEngine.setMuteForInactive(identifier: identifier, to: false)
                    logger.info("Reset inactive app \(identifier) to 100% (unmuted)")
                }
            }
        }
    }

    // MARK: - EQ Actions

    /// Set the EQ of one app, optionally fading from the current curve.
    /// URL format: finetune://set-eq?app=com.a&gains=0,1,0,-2,-1,0,2,3,2,1&fade=1000
    ///         or: finetune://set-eq?app=com.a&preset=acoustic&enabled=true
    /// gains: 10 comma-separated dB values (31 Hz ... 16 kHz), clamped to +-12 dB.
    /// preset: an EQPreset raw value (flat, rock, acoustic, ...); ignored when gains is given.
    /// enabled: optional; when absent the app's current on/off state is kept, so turning EQ off
    ///          by hand is not undone by the next command. fade: optional, ms (0-5000), default 0.
    /// A fade stops as soon as someone else (the user's slider) changes the curve.
    /// Ignored while Settings > Audio > "Allow Apps to Change EQ" is off.
    /// name: optional; keeps a user preset of that name with these gains, so the panel shows
    ///       the name instead of "Custom" (created or updated as needed).
    private func handleSetEQ(queryItems: [URLQueryItem]) {
        guard audioEngine.settingsManager.appSettings.externalEQControlEnabled else {
            logger.info("set-eq: ignored, \"Allow Apps to Change EQ\" is off")
            return
        }
        func value(_ name: String) -> String? { queryItems.first(where: { $0.name == name })?.value }

        guard let identifier = value("app"), !identifier.isEmpty else {
            logger.error("set-eq: missing app parameter")
            return
        }

        var target: EQSettings
        if let gainsString = value("gains") {
            let parts = gainsString.split(separator: ",", omittingEmptySubsequences: false).map { Float($0.trimmingCharacters(in: .whitespaces)) }
            guard parts.count == EQSettings.bandCount, parts.allSatisfy({ $0 != nil && $0!.isFinite }) else {
                logger.error("set-eq: gains must be \(EQSettings.bandCount) comma-separated numbers")
                return
            }
            target = EQSettings(bandGains: parts.map { $0! })
            target.bandGains = target.clampedGains
        } else if let presetName = value("preset") {
            guard let preset = EQPreset(rawValue: presetName) else {
                logger.error("set-eq: unknown preset '\(presetName)'")
                return
            }
            target = preset.settings
        } else {
            logger.error("set-eq: give gains or preset")
            return
        }

        if let name = value("name")?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
            syncUserPreset(named: name, to: target)
        }

        let app = findApp(by: identifier)
        let start = app.map { audioEngine.getEQSettings(for: $0) }
            ?? audioEngine.getEQSettingsForInactive(identifier: identifier)

        if let enabledString = value("enabled") {
            guard let enabled = parseBool(enabledString) else {
                logger.error("set-eq: invalid enabled value '\(enabledString)'")
                return
            }
            target.isEnabled = enabled
        } else {
            target.isEnabled = start.isEnabled
        }

        let fadeMs = min(5000, max(0, Int(value("fade") ?? "0") ?? 0))

        eqFadeTasks[identifier]?.cancel()
        eqFadeTasks[identifier] = nil

        guard let app else {
            // Not playing right now: store it so it applies when the app starts audio.
            audioEngine.setEQSettingsForInactive(target, identifier: identifier)
            logger.info("set-eq: stored EQ for inactive app '\(identifier)'")
            return
        }

        // Fading only makes sense when EQ is on before and after.
        guard fadeMs > 0, start.isEnabled, target.isEnabled else {
            audioEngine.setEQSettings(target, for: app)
            // The live call only saves when the app's audio tap exists; persist it either way.
            audioEngine.setEQSettingsForInactive(target, identifier: identifier)
            logger.info("set-eq: applied EQ to \(app.name)")
            return
        }

        let steps = max(1, fadeMs / 50)
        let from = start.clampedGains
        let to = target.bandGains
        eqFadeTasks[identifier] = Task { @MainActor [weak self] in
            var lastSeen = start
            for step in 1...steps {
                if Task.isCancelled { return }
                guard let self else { return }
                // The app may have stopped meanwhile: keep the target for when it plays again.
                guard let current = self.findApp(by: identifier) else {
                    self.audioEngine.setEQSettingsForInactive(target, identifier: identifier)
                    self.eqFadeTasks[identifier] = nil
                    return
                }
                // Someone else changed the curve (the user's slider or EQ switch): they win.
                guard self.audioEngine.getEQSettings(for: current) == lastSeen else {
                    self.logger.info("set-eq: fade stopped, EQ changed by the user")
                    self.eqFadeTasks[identifier] = nil
                    return
                }
                var frame = target
                if step < steps {
                    let t = Float(step) / Float(steps)
                    frame.bandGains = zip(from, to).map { $0 + ($1 - $0) * t }
                }
                self.audioEngine.setEQSettings(frame, for: current)
                lastSeen = self.audioEngine.getEQSettings(for: current)
                if step < steps { try? await Task.sleep(for: .milliseconds(50)) }
            }
            self?.audioEngine.setEQSettingsForInactive(target, identifier: identifier)
            self?.eqFadeTasks[identifier] = nil
        }
        logger.info("set-eq: fading EQ of \(app.name) over \(fadeMs) ms")
    }

    /// Makes sure a user preset called `name` holds exactly `target`'s gains.
    private func syncUserPreset(named name: String, to target: EQSettings) {
        let settingsManager = audioEngine.settingsManager
        if let existing = settingsManager.getUserPresets().first(where: { $0.name == name }) {
            guard existing.settings.bandGains != target.bandGains else { return }
            settingsManager.deleteUserPreset(id: existing.id)
        }
        settingsManager.createUserPreset(name: name, settings: target)
    }

    // MARK: - Helpers

    /// Find an app by bundle ID or persistence identifier
    private func findApp(by identifier: String) -> AudioApp? {
        audioEngine.apps.first { $0.persistenceIdentifier == identifier }
    }

    /// Parse boolean from string (supports true/false, 1/0, yes/no)
    private func parseBool(_ value: String) -> Bool? {
        switch value.lowercased() {
        case "true", "1", "yes": return true
        case "false", "0", "no": return false
        default: return nil
        }
    }
}

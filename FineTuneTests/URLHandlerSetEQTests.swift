// FineTuneTests/URLHandlerSetEQTests.swift
import Testing
import Foundation
import AppKit
@testable import FineTune

/// Records every EQ call in order. Like AudioEngine, both setters update the same
/// per-app store that `getEQSettings` reads.
@MainActor
private final class MockURLEngine: URLHandlerEngine {
    enum Call: Equatable {
        case stored(String, EQSettings)
        case live(String, EQSettings)
    }

    var apps: [AudioApp] = []
    let settingsManager = SettingsManager(
        directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    )
    var store: [String: EQSettings] = [:]
    var calls: [Call] = []

    var liveFrames: [EQSettings] {
        calls.compactMap { if case .live(_, let s) = $0 { s } else { nil } }
    }

    func setEQSettings(_ settings: EQSettings, for app: AudioApp) {
        calls.append(.live(app.persistenceIdentifier, settings))
        store[app.persistenceIdentifier] = settings
    }
    func getEQSettings(for app: AudioApp) -> EQSettings { store[app.persistenceIdentifier] ?? .flat }
    func setEQSettingsForInactive(_ settings: EQSettings, identifier: String) {
        calls.append(.stored(identifier, settings))
        store[identifier] = settings
    }
    func getEQSettingsForInactive(identifier: String) -> EQSettings { store[identifier] ?? .flat }

    func setVolume(for app: AudioApp, to volume: Float) {}
    func getVolume(for app: AudioApp) -> Float { 1 }
    func setMute(for app: AudioApp, to muted: Bool) {}
    func getMute(for app: AudioApp) -> Bool { false }
    func setDevice(for app: AudioApp, deviceUID: String?) {}
    func setVolumeForInactive(identifier: String, to volume: Float) {}
    func setMuteForInactive(identifier: String, to muted: Bool) {}
    func getMuteForInactive(identifier: String) -> Bool { false }
}

@Suite("URLHandler set-eq")
@MainActor
struct URLHandlerSetEQTests {
    private let appID = "com.test.setEQ"
    private let gains: [Float] = [1, 2, 3, 4, 5, -1, -2, -3, -4, -5]
    private var gainsString: String { "1,2,3,4,5,-1,-2,-3,-4,-5" }

    private func makeEngine(active: Bool = true) -> MockURLEngine {
        let engine = MockURLEngine()
        if active {
            engine.apps = [AudioApp(id: 4242, processObjectIDs: [], name: "TestApp", icon: NSImage(), bundleID: appID)]
        }
        return engine
    }

    private func url(_ params: [(String, String)]) -> URL {
        var c = URLComponents()
        c.scheme = "finetune"
        c.host = "set-eq"
        c.queryItems = params.map { URLQueryItem(name: $0.0, value: $0.1) }
        return c.url!
    }

    private func send(_ engine: MockURLEngine, _ params: [(String, String)]) {
        URLHandler(audioEngine: engine).handleURL(url(params))
    }

    private func waitUntil(seconds: Double = 3, _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition() && Date() < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    private func close(_ a: [Float], _ b: [Float]) -> Bool {
        a.count == b.count && zip(a, b).allSatisfy { abs($0 - $1) < 0.001 }
    }

    // MARK: - Parsing

    @Test("valid gains are persisted first, then applied live")
    func validGains() {
        let engine = makeEngine()
        send(engine, [("app", appID), ("gains", gainsString)])
        let expected = EQSettings(bandGains: gains)
        #expect(engine.calls == [.live(appID, expected), .stored(appID, expected)])
    }

    @Test("spaces around gains are accepted")
    func spacedGains() {
        let engine = makeEngine()
        send(engine, [("app", appID), ("gains", " 1, 2,3 ,4,5,-1,-2,-3,-4, -5 ")])
        #expect(engine.liveFrames.first?.bandGains == gains)
    }

    @Test("wrong band count, non-numeric and non-finite gains change nothing", arguments: [
        "1,2,3", "1,2,3,4,5,6,7,8,9", "1,2,3,4,5,6,7,8,9,10,11", "", "a,2,3,4,5,6,7,8,9,10",
        "1;2;3;4;5;6;7;8;9;10", "nan,0,0,0,0,0,0,0,0,0", "inf,0,0,0,0,0,0,0,0,0",
        "-infinity,0,0,0,0,0,0,0,0,0", "1e99,0,0,0,0,0,0,0,0,0",
    ])
    func invalidGains(_ raw: String) {
        let engine = makeEngine()
        send(engine, [("app", appID), ("gains", raw)])
        #expect(engine.calls.isEmpty)
    }

    @Test("an empty field makes the list invalid instead of shifting bands", arguments: [
        "1,,2,3,4,5,6,7,8,9,10", "1,2,3,4,5,6,7,8,9,10,",
    ])
    func emptyField(_ raw: String) {
        let engine = makeEngine()
        send(engine, [("app", appID), ("gains", raw)])
        #expect(engine.calls.isEmpty)
    }

    @Test("out-of-range gains are clamped to +-12 dB")
    func clamping() {
        let engine = makeEngine()
        send(engine, [("app", appID), ("gains", "100,-100,12,-12,12.5,-12.5,0,1e30,0,0")])
        #expect(engine.liveFrames.first?.bandGains == [12, -12, 12, -12, 12, -12, 0, 12, 0, 0])
    }

    @Test("preset is resolved by raw value")
    func presetByName() {
        let engine = makeEngine()
        send(engine, [("app", appID), ("preset", "acoustic")])
        #expect(engine.liveFrames == [EQPreset.acoustic.settings])
    }

    @Test("unknown preset changes nothing", arguments: ["nope", "Acoustic", ""])
    func unknownPreset(_ name: String) {
        let engine = makeEngine()
        send(engine, [("app", appID), ("preset", name)])
        #expect(engine.calls.isEmpty)
    }

    @Test("gains win over preset")
    func gainsOverPreset() {
        let engine = makeEngine()
        send(engine, [("app", appID), ("preset", "rock"), ("gains", gainsString)])
        #expect(engine.liveFrames.first?.bandGains == gains)
    }

    @Test("neither gains nor preset changes nothing")
    func neither() {
        let engine = makeEngine()
        send(engine, [("app", appID), ("enabled", "false")])
        #expect(engine.calls.isEmpty)
    }

    @Test("enabled=false is applied immediately even with a fade")
    func disabled() {
        let engine = makeEngine()
        send(engine, [("app", appID), ("gains", gainsString), ("enabled", "false"), ("fade", "1000")])
        let expected = EQSettings(bandGains: gains, isEnabled: false)
        #expect(engine.calls == [.live(appID, expected), .stored(appID, expected)])
    }

    @Test("invalid enabled value changes nothing")
    func invalidEnabled() {
        let engine = makeEngine()
        send(engine, [("app", appID), ("gains", gainsString), ("enabled", "maybe")])
        #expect(engine.calls.isEmpty)
    }

    @Test("missing app parameter changes nothing")
    func missingApp() {
        let engine = makeEngine()
        send(engine, [("gains", gainsString)])
        #expect(engine.calls.isEmpty)
    }

    @Test("empty app parameter stores nothing")
    func emptyApp() {
        let engine = makeEngine()
        send(engine, [("app", ""), ("gains", gainsString)])
        #expect(engine.calls.isEmpty)
    }

    @Test("inactive app: curve is stored, nothing applied live")
    func inactiveApp() {
        let engine = makeEngine(active: false)
        send(engine, [("app", appID), ("gains", gainsString), ("fade", "1000")])
        #expect(engine.calls == [.stored(appID, EQSettings(bandGains: gains))])
    }

    // MARK: - Immediate apply

    @Test("fade absent, zero, negative or garbage applies immediately", arguments: [nil, "0", "-100", "abc"])
    func immediate(_ fade: String?) {
        let engine = makeEngine()
        var params = [("app", appID), ("gains", gainsString)]
        if let fade { params.append(("fade", fade)) }
        send(engine, params)
        #expect(engine.liveFrames == [EQSettings(bandGains: gains)])
    }

    @Test("fade is skipped when EQ is currently off")
    func fadeFromDisabled() {
        let engine = makeEngine()
        engine.store[appID] = EQSettings(bandGains: [6, 6, 6, 6, 6, 6, 6, 6, 6, 6], isEnabled: false)
        send(engine, [("app", appID), ("gains", gainsString), ("fade", "1000")])
        // The curve changes at once and EQ stays off, as the user left it.
        #expect(engine.liveFrames == [EQSettings(bandGains: gains, isEnabled: false)])
    }

    // MARK: - Fade (handler kept alive by the caller)

    @Test("retained handler: fade ramps from the current curve to the target")
    func fadeRamp() async {
        let engine = makeEngine()
        engine.store[appID] = EQSettings(bandGains: Array(repeating: 2, count: 10))
        let handler = URLHandler(audioEngine: engine)
        handler.handleURL(url([("app", appID), ("gains", "10,10,10,10,10,10,10,10,10,10"), ("fade", "200")]))
        await waitUntil { engine.liveFrames.count >= 4 }

        let firstBand = engine.liveFrames.map { $0.bandGains[0] }
        #expect(close(firstBand, [4, 6, 8, 10]))
        withExtendedLifetime(handler) {}
    }

    @Test("retained handler: fade shorter than one step jumps to the target once")
    func fadeShorterThanStep() async {
        let engine = makeEngine()
        let handler = URLHandler(audioEngine: engine)
        handler.handleURL(url([("app", appID), ("gains", gainsString), ("fade", "10")]))
        await waitUntil { !engine.liveFrames.isEmpty }
        try? await Task.sleep(for: .milliseconds(150))
        #expect(engine.liveFrames.count == 1)
        #expect(close(engine.liveFrames.first?.bandGains ?? [], gains))
        withExtendedLifetime(handler) {}
    }

    @Test("retained handler: a second command cancels the running fade")
    func fadeCancelledBySecondCommand() async {
        let engine = makeEngine()
        let handler = URLHandler(audioEngine: engine)
        handler.handleURL(url([("app", appID), ("gains", "12,12,12,12,12,12,12,12,12,12"), ("fade", "2000")]))
        await waitUntil { engine.liveFrames.count >= 2 }
        #expect(engine.liveFrames.count >= 2)

        handler.handleURL(url([("app", appID), ("gains", gainsString)]))
        let countAfterSecond = engine.calls.count
        try? await Task.sleep(for: .milliseconds(300))

        #expect(engine.calls.count == countAfterSecond)
        #expect(engine.liveFrames.last == EQSettings(bandGains: gains))
        withExtendedLifetime(handler) {}
    }

    // MARK: - Working with the user

    @Test("no enabled parameter keeps EQ off when the user turned it off")
    func keepsUserOnOff() {
        let engine = makeEngine()
        engine.store[appID] = EQSettings(bandGains: Array(repeating: 0, count: 10), isEnabled: false)
        send(engine, [("app", appID), ("gains", gainsString), ("fade", "1000")])
        #expect(engine.store[appID] == EQSettings(bandGains: gains, isEnabled: false))
    }

    @Test("a fade stops when the user moves a slider meanwhile")
    func fadeYieldsToUser() async {
        let engine = makeEngine()
        let handler = URLHandler(audioEngine: engine)
        handler.handleURL(url([("app", appID), ("gains", "12,12,12,12,12,12,12,12,12,12"), ("fade", "1000")]))
        await waitUntil { engine.liveFrames.count >= 2 }
        let user = EQSettings(bandGains: [-3, -3, -3, -3, -3, -3, -3, -3, -3, -3])
        engine.store[appID] = user          // the slider, bypassing the handler
        try? await Task.sleep(for: .milliseconds(300))
        #expect(engine.store[appID] == user)
        withExtendedLifetime(handler) {}
    }

    @Test("the last fade frame is exactly the target and is persisted")
    func fadeEndsOnTarget() async {
        let engine = makeEngine()
        engine.store[appID] = EQSettings(bandGains: Array(repeating: 0.1, count: 10))
        let handler = URLHandler(audioEngine: engine)
        handler.handleURL(url([("app", appID), ("gains", gainsString), ("fade", "150")]))
        await waitUntil { engine.calls.last == .stored(appID, EQSettings(bandGains: gains)) }
        #expect(engine.liveFrames.last == EQSettings(bandGains: gains))
        #expect(engine.calls.last == .stored(appID, EQSettings(bandGains: gains)))
        withExtendedLifetime(handler) {}
    }

    @Test("app stops during a fade: the target is stored for later")
    func fadeAppGone() async {
        let engine = makeEngine()
        let handler = URLHandler(audioEngine: engine)
        handler.handleURL(url([("app", appID), ("gains", gainsString), ("fade", "1000")]))
        await waitUntil { engine.liveFrames.count >= 2 }
        engine.apps = []
        await waitUntil { engine.store[appID] == EQSettings(bandGains: gains) }
        #expect(engine.store[appID] == EQSettings(bandGains: gains))
        withExtendedLifetime(handler) {}
    }

    @Test("name keeps one user preset with the sent gains")
    func namedPreset() {
        let engine = makeEngine()
        send(engine, [("app", appID), ("gains", gainsString), ("name", "Folk / Acoustic")])
        send(engine, [("app", appID), ("gains", gainsString), ("name", "Folk / Acoustic")])
        var presets = engine.settingsManager.getUserPresets().filter { $0.name.hasPrefix("Folk / Acoustic") }
        #expect(presets.count == 1)
        #expect(presets.first?.settings.bandGains == gains)

        send(engine, [("app", appID), ("gains", "0,0,0,0,0,0,0,0,0,1"), ("name", "Folk / Acoustic")])
        presets = engine.settingsManager.getUserPresets().filter { $0.name.hasPrefix("Folk / Acoustic") }
        #expect(presets.count == 1)
        #expect(presets.first?.settings.bandGains == [0, 0, 0, 0, 0, 0, 0, 0, 0, 1])
    }

    @Test("nothing changes while \"Allow Apps to Change EQ\" is off")
    func externalControlOff() {
        let engine = makeEngine()
        var app = engine.settingsManager.appSettings
        app.externalEQControlEnabled = false
        engine.settingsManager.appSettings = app
        send(engine, [("app", appID), ("gains", gainsString), ("name", "Rock")])
        #expect(engine.calls.isEmpty)
        #expect(engine.settingsManager.getUserPresets().isEmpty)
    }
}

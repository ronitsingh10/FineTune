import XCTest
import AppKit
@testable import FineTune

@MainActor
private final class ControlTestTap: ProcessTapControlling {
    let app: AudioApp
    var volume: Float = 1
    var isMuted = false
    var currentDeviceVolume: Float = 1
    var isDeviceMuted = false
    var audioLevel: Float = 0
    var currentDeviceUIDs: [String]
    var currentDeviceUID: String? { currentDeviceUIDs.first }
    var tapSourceDeviceUID: String?
    var pending: [String: CheckedContinuation<Void, Error>] = [:]
    var routingCalls = 0

    init(app: AudioApp, deviceUIDs: [String]) { self.app = app; currentDeviceUIDs = deviceUIDs }
    func activate(initial: TapInitialState) throws {}
    func invalidate() {}
    func updateEQSettings(_ settings: EQSettings) {}
    func updateAutoEQProfile(_ profile: AutoEQProfile?) {}
    func setAutoEQPreampEnabled(_ enabled: Bool) {}
    func updateLoudnessCompensation(volume: Float, enabled: Bool) {}
    func updateLoudnessEqualization(_ settings: LoudnessEqualizerSettings) {}
    func hasRecentAudioCallback(within seconds: Double) -> Bool { false }
    func isHealthCheckEligible(minActiveSeconds: Double) -> Bool { false }
    func switchDevice(to newDeviceUID: String, preferredTapSourceDeviceUID: String?, sourceDeviceDead: Bool) async throws {
        routingCalls += 1
        try await withCheckedThrowingContinuation { pending[newDeviceUID] = $0 }
        currentDeviceUIDs = [newDeviceUID]
    }
    func updateDevices(to newDeviceUIDs: [String], preferredTapSourceDeviceUID: String?, sourceDeviceDead: Bool) async throws {
        routingCalls += 1
        currentDeviceUIDs = newDeviceUIDs
    }
}

@MainActor
private final class ControlTestVolume: DeviceVolumeProviding {
    var defaultDeviceID: UInt32 = 1
    var defaultDeviceUID: String? = "a"
    var defaultInputDeviceUID: String? = "mic"
    var volumes: [UInt32: Float] = [:]
    var muteStates: [UInt32: Bool] = [:]
    var onVolumeChanged: ((UInt32, Float) -> Void)?
    var onMuteChanged: ((UInt32, Bool) -> Void)?
    var onDefaultDeviceChanged: ((String) -> Void)?
    var onDefaultInputDeviceChanged: ((String) -> Void)?
    var succeeds = true
    var selectedInputs: [UInt32] = []
    var selectedOutputs: [UInt32] = []
    func setDefaultDevice(_ deviceID: UInt32) -> Bool { selectedOutputs.append(deviceID); return succeeds }
    func setDefaultInputDevice(_ deviceID: UInt32) -> Bool { selectedInputs.append(deviceID); return succeeds }
    func setVolume(for deviceID: UInt32, to volume: Float) {}
    func setMute(for deviceID: UInt32, to muted: Bool) {}
    func outputVolumeBackend(for deviceID: UInt32) -> VolumeControlTier { .hardware }
    func start() {}
    func stop() {}
}

@MainActor
private final class ControlEngineFixture {
    let settings: SettingsManager
    let permission = AudioRecordingPermission(status: .authorized)
    let devices = MockAudioDeviceMonitor()
    let processes = StubProcessMonitor()
    let volume = ControlTestVolume()
    var taps: [Int32: ControlTestTap] = [:]
    var failTapCreation = false
    var tapCreations = 0
    var ensureTapCalls = 0
    var workspaceApps: [ControlAppCatalogue.RunningApp] = []
    let workspaceNotifications = NotificationCenter()
    var nameLookups = 0
    var messages: [ControlJSON] = []
    var publications: [@MainActor () -> Void] = []
    lazy var service = ControlService(engine: engine, send: { [unowned self] data, _, completed in
        do { messages.append(try JSONDecoder().decode(ControlJSON.self, from: data)); completed() }
        catch { XCTFail("Invalid message: \(error)") }
    }, disconnect: { _ in XCTFail("Unexpected disconnect") }, schedule: { [unowned self] action in
        publications.append(action)
        return Task {}
    })
    lazy var catalogue = ControlAppCatalogue(provider: { [unowned self] in workspaceApps }, resolveName: { [unowned self] id in
        nameLookups += 1
        return "Resolved \(id)"
    }, notificationCenter: workspaceNotifications)
    lazy var engine = AudioEngine(
        permission: permission, settingsManager: settings, autoEQProfileManager: AutoEQProfileManager(loadAutomatically: false),
        deviceProvider: devices, processMonitor: processes, deviceVolumeMonitor: volume,
        tapFactory: { [unowned self] app, uids, _ in
            tapCreations += 1
            if failTapCreation { throw ControlFailure(code: "test", message: "Tap creation failed") }
            let tap = ControlTestTap(app: app, deviceUIDs: uids)
            taps[app.id] = tap
            return tap
        }, isAlive: { _ in true }, startMonitorsAutomatically: false, controlAppCatalogue: catalogue,
        onEnsureTapExists: { [unowned self] in ensureTapCalls += 1 }
    )

    init(directory: URL) {
        settings = SettingsManager(directory: directory)
        for (index, uid) in ["a", "b", "c"].enumerated() {
            devices.addOutputDevice(AudioDevice(id: UInt32(index + 1), uid: uid, name: uid, icon: nil, supportsAutoEQ: false))
        }
        devices.inputDevices = [AudioDevice(id: 9, uid: "mic", name: "Mic", icon: nil, supportsAutoEQ: false)]
        processes.activeApps = [Self.app(pid: 101)]
    }

    static func app(pid: Int32) -> AudioApp {
        AudioApp(id: pid, processObjectIDs: [], name: "Player", icon: NSImage(), bundleID: "test.player")
    }
}

nonisolated final class ControlEngineTests: XCTestCase {
    @MainActor
    private func fixture() -> ControlEngineFixture {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let f = ControlEngineFixture(directory: directory)
        addTeardownBlock {
            await MainActor.run { f.settings.flushSync() }
            try? FileManager.default.removeItem(at: directory)
        }
        return f
    }

    @MainActor
    func testAmbiguousMissingAndStaleAppResolution() throws {
        let f = fixture()
        f.processes.activeApps.append(ControlEngineFixture.app(pid: 102))
        assertFailure("ambiguousApp") { try f.engine.performControlCommand(.mute("test.player", nil, true)) }
        assertFailure("appNotFound") { try f.engine.performControlCommand(.mute("other", nil, true)) }
        assertFailure("staleApp") { try f.engine.performControlCommand(.mute("other", 101, true)) }
        assertFailure("staleApp") { try f.engine.performControlCommand(.mute("test.player", 103, true)) }
        try f.engine.performControlCommand(.mute("test.player", 102, true))
        XCTAssertTrue(f.engine.getMute(for: f.processes.activeApps[1]))
        XCTAssertFalse(f.engine.getMute(for: f.processes.activeApps[0]))
        guard case .array(let rows) = f.engine.controlState().object?["apps"] else { return XCTFail("Missing apps") }
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(rows[0].object?["pids"], .array([.number(101)]))
        XCTAssertEqual(rows[1].object?["pids"], .array([.number(102)]))
    }

    @MainActor
    func testPermissionMultiModeAndWrongDirection() throws {
        let f = fixture()
        let app = f.processes.activeApps[0]
        f.permission.status = .denied
        assertFailure("permissionDenied") { try f.engine.performControlCommand(.volume("test.player", 101, 0.5)) }
        assertFailure("permissionDenied") { try f.engine.performControlCommand(.mute("test.player", 101, true)) }
        try f.engine.performControlCommand(.preferredInput("mic"))
        f.permission.status = .authorized
        f.engine.volumeState.setDeviceSelectionMode(for: app.id, to: .multi, identifier: app.persistenceIdentifier)
        assertFailure("unsupportedRouting") { try f.engine.performControlCommand(.routing("test.player", 101, "a")) }
        try f.engine.performControlCommand(.mute("test.player", 101, true))
        XCTAssertTrue(f.engine.getMute(for: app))
        assertFailure("deviceNotFound") { try f.engine.performControlCommand(.preferredInput("a")) }
        assertFailure("deviceNotFound") { try f.engine.performControlCommand(.defaultOutput("mic")) }
        assertFailure("deviceNotFound") { try f.engine.performControlCommand(.defaultOutput("gone")) }
    }

    @MainActor
    func testPreferredInputPreservesPolicyAndPropagatesFailure() throws {
        let f = fixture()
        f.settings.appSettings.lockInputDevice = false
        try f.engine.performControlCommand(.preferredInput("mic"))
        XCTAssertEqual(f.volume.selectedInputs, [9])
        XCTAssertEqual(f.settings.preferredInputDeviceUID, "mic")
        XCTAssertEqual(f.settings.lockedInputDeviceUID, "mic")
        XCTAssertFalse(f.settings.appSettings.lockInputDevice)
        f.volume.succeeds = false
        assertFailure("commandFailed") { try f.engine.performControlCommand(.preferredInput("mic")) }
        assertFailure("commandFailed") { try f.engine.performControlCommand(.defaultOutput("b")) }
        XCTAssertEqual(f.engine.controlState().object?["defaultInput"], .string("mic"))
        XCTAssertEqual(f.engine.controlState().object?["defaultOutput"], .string("a"))
    }

    @MainActor
    func testStateSchemaExplicitNullsAndDeviceOrdering() throws {
        let f = fixture()
        let state = try XCTUnwrap(f.engine.controlState().object)
        XCTAssertEqual(Set(state.keys), ["apps", "managedApps", "devices", "defaultOutput", "defaultInput", "inputPolicy", "permission"])
        guard case .array(let apps) = state["apps"], case .array(let devices) = state["devices"] else { return XCTFail("Missing arrays") }
        let app = try XCTUnwrap(apps.first?.object)
        XCTAssertEqual(Set(app.keys), ["appId", "pids", "name", "active", "volume", "boost", "muted", "routing"])
        XCTAssertEqual(app["active"], .bool(true))
        XCTAssertEqual(app["routing"]?.object?["appliedDeviceUIDs"], .null)
        XCTAssertEqual(app["routing"]?.object?["error"], .null)
        XCTAssertEqual(app["routing"]?.object?["status"], .string("unavailable"))
        XCTAssertEqual(devices.compactMap { $0.object?["uid"]?.string }, ["mic", "a", "b", "c"])
        XCTAssertEqual(devices.first?.object?["direction"], .string("input"))
        XCTAssertEqual(devices.first?.object?["volume"], .null)
        XCTAssertEqual(devices.first?.object?["muted"], .null)
        XCTAssertEqual(state["inputPolicy"]?.object?["preferredDeviceUID"], .null)
        XCTAssertEqual(state["inputPolicy"]?.object?["lockedDeviceUID"], .null)
        f.processes.activeApps = []
        XCTAssertEqual(f.engine.controlState().object?["apps"], .array([]))
    }

    @MainActor
    func testTapCreationFailureIsAsynchronousRoutingStateNotCommandFailure() throws {
        let f = fixture()
        f.failTapCreation = true
        XCTAssertNoThrow(try f.engine.performControlCommand(.routing("test.player", 101, "a")))
        XCTAssertEqual(f.engine.controlRouting[101]?.status, "failed")
        XCTAssertEqual(f.engine.controlRouting[101]?.error?.code, "routingFailed")
        XCTAssertNil(f.engine.controlAppliedDeviceUIDs(for: 101))
    }

    @MainActor
    func testAsyncRoutingSuccessFailureAndSupersededCompletion() async throws {
        let f = fixture()
        let app = f.processes.activeApps[0]
        f.engine.setDevice(for: app, deviceUID: "a")
        let tap = try XCTUnwrap(f.taps[101])
        XCTAssertEqual(f.engine.controlRouting[101]?.status, "applied")
        f.engine.setDevice(for: app, deviceUID: "b")
        await waitForPending("b", tap: tap)
        XCTAssertEqual(f.engine.controlRouting[101]?.status, "pending")
        f.engine.setDevice(for: app, deviceUID: "c")
        await waitForPending("c", tap: tap)
        tap.pending.removeValue(forKey: "c")?.resume()
        for _ in 0..<10 { await Task.yield() }
        XCTAssertEqual(f.engine.controlRouting[101]?.status, "applied")
        tap.pending.removeValue(forKey: "b")?.resume(throwing: ControlFailure(code: "test", message: "Superseded"))
        for _ in 0..<10 { await Task.yield() }
        XCTAssertEqual(f.engine.controlRouting[101]?.status, "applied")
        XCTAssertNil(f.engine.controlRouting[101]?.error)
        XCTAssertEqual(f.engine.controlAppliedDeviceUIDs(for: 101), ["c"])
        f.engine.setDevice(for: app, deviceUID: "b")
        await waitForPending("b", tap: tap)
        tap.pending.removeValue(forKey: "b")?.resume(throwing: ControlFailure(code: "test", message: "Failed"))
        for _ in 0..<10 { await Task.yield() }
        XCTAssertEqual(f.engine.controlRouting[101]?.status, "failed")
        XCTAssertEqual(f.engine.controlRouting[101]?.error?.code, "routingFailed")
    }

    @MainActor
    private func waitForPending(_ uid: String, tap: ControlTestTap) async {
        for _ in 0..<100 where tap.pending[uid] == nil { await Task.yield() }
        XCTAssertNotNil(tap.pending[uid])
    }

    @MainActor
    private func managed(_ f: ControlEngineFixture, id: String = "test.player") throws -> [String: ControlJSON] {
        guard case .array(let rows) = f.engine.controlState().object?["managedApps"] else {
            XCTFail("Missing managedApps"); return [:]
        }
        return try XCTUnwrap(rows.first(where: { $0.object?["appId"] == .string(id) })?.object)
    }

    @MainActor
    func testRunningBeforePlaybackAndRememberedAfterQuit() throws {
        let f = fixture()
        f.processes.activeApps = []
        f.workspaceApps = [.init(appID: "test.player", pid: 101, name: "Workspace Player")]
        f.settings.appSettings.defaultNewAppVolume = 0.35
        var row = try managed(f)
        XCTAssertEqual(row["name"], .string("Workspace Player"))
        XCTAssertEqual(row["volume"], .number(Double(Float(0.35))))
        XCTAssertEqual(row["active"], .bool(false))
        XCTAssertEqual(row["running"], .bool(true))
        XCTAssertEqual(row["manageable"], .bool(true))
        XCTAssertEqual(row["pids"], .array([.number(101)]))
        XCTAssertEqual(f.engine.controlState().object?["apps"], .array([]))
        assertFailure("staleApp") { try f.engine.performControlCommand(.volume("test.player", 101, 0.4)) }
        assertFailure("appNotFound") { try f.engine.performControlCommand(.routing("test.player", nil, "a")) }
        try f.engine.performControlCommand(.volume("test.player", nil, 0.4))
        try f.engine.performControlCommand(.mute("test.player", nil, true))
        XCTAssertEqual(f.tapCreations, 0)
        XCTAssertTrue(f.settings.getPinnedAppInfo().isEmpty)
        f.workspaceApps = []
        f.catalogue.refresh()
        row = try managed(f)
        XCTAssertEqual(row["pids"], .array([]))
        XCTAssertEqual(row["running"], .bool(false))
        XCTAssertEqual(row["muted"], .bool(true))
        XCTAssertEqual(row["routing"]?.object?["appliedDeviceUIDs"], .null)
        try f.engine.performControlCommand(.volume("test.player", nil, 0.6))
        XCTAssertEqual(f.settings.getVolume(for: "test.player"), 0.6)
        assertFailure("appNotFound") { try f.engine.performControlCommand(.mute("unknown", nil, true)) }
        XCTAssertNil(f.settings.getMute(for: "unknown"))
    }

    @MainActor
    func testWorkspaceLaunchAndTerminationLifecycleWithoutCaptureOrPopup() async throws {
        let f = fixture()
        f.processes.activeApps = []
        f.permission.status = .denied
        _ = f.engine
        f.workspaceApps = [.init(appID: "test.player", pid: 101, name: "Player")]
        f.workspaceNotifications.post(name: NSWorkspace.didLaunchApplicationNotification, object: nil)
        await nextMainTurn()
        XCTAssertEqual(try managed(f)["running"], .bool(true))
        XCTAssertEqual(try managed(f)["manageable"], .bool(false))
        f.settings.setMute(for: "test.player", to: true)
        f.workspaceApps = []
        f.workspaceNotifications.post(name: NSWorkspace.didTerminateApplicationNotification, object: nil)
        await nextMainTurn()
        XCTAssertEqual(try managed(f)["running"], .bool(false))
        XCTAssertEqual(f.tapCreations, 0)
    }

    @MainActor
    func testExactRuntimeIdentityDuplicatesPermissionAndIgnored() throws {
        let f = fixture()
        f.workspaceApps = [.init(appID: "test.player", pid: 101, name: "Same"), .init(appID: "test.player", pid: 102, name: "Other")]
        XCTAssertEqual(try managed(f)["manageable"], .bool(false))
        guard case .array(let rows) = f.engine.controlState().object?["managedApps"] else { return XCTFail("Rows") }
        XCTAssertEqual(rows.count, 2) // matching appId+PID merged, other PID retained
        assertFailure("ambiguousApp") { try f.engine.performControlCommand(.volume("test.player", nil, 0.4)) }
        try f.engine.performControlCommand(.volume("test.player", 101, 0.4))
        assertFailure("staleApp") { try f.engine.performControlCommand(.volume("test.player", 102, 0.4)) }
        f.workspaceApps = [.init(appID: "Test.Player", pid: 102, name: "Case sensitive")]
        f.catalogue.refresh()
        XCTAssertEqual(try managed(f)["manageable"], .bool(true))
        f.permission.status = .denied
        XCTAssertEqual(try managed(f)["manageable"], .bool(false))
        assertFailure("permissionDenied") { try f.engine.performControlCommand(.mute("Test.Player", nil, true)) }
        f.permission.status = .authorized
        f.settings.ignoreApp("test.player", info: IgnoredAppInfo(persistenceIdentifier: "test.player", displayName: "Player", bundleID: "test.player"))
        XCTAssertEqual(try managed(f)["manageable"], .bool(false))
        assertFailure("commandFailed") { try f.engine.performControlCommand(.mute("test.player", 101, true)) }
        f.processes.activeApps = []
        f.workspaceApps = [.init(appID: "test.player", pid: 101, name: "Ignored")]
        f.catalogue.refresh()
        XCTAssertEqual(f.engine.controlState().object?["managedApps"], .array([]))
        assertFailure("appNotFound") { try f.engine.performControlCommand(.mute("test.player", nil, true)) }
        XCTAssertTrue(f.settings.isIgnored("test.player"))
    }

    @MainActor
    func testInactiveWritesUpdateRetainedTapAndResumeWithoutProvisioningOrRouting() async throws {
        let f = fixture()
        f.workspaceApps = [.init(appID: "test.player", pid: 101, name: "Player")]
        let app = f.processes.activeApps[0]
        f.settings.setBoost(for: "test.player", to: .x2)
        f.engine.applyPersistedSettings()
        let tap = try XCTUnwrap(f.taps[101])
        XCTAssertEqual(f.tapCreations, 1)
        let provisionCalls = f.ensureTapCalls
        f.processes.activeApps = []
        f.processes.onAppsChanged?([])
        // Exercise the actual 350ms cleanup debounce and retained-30s path.
        try await Task.sleep(for: .milliseconds(400))
        try f.engine.performControlCommand(.volume("test.player", nil, 0.25))
        try f.engine.performControlCommand(.mute("test.player", nil, true))
        XCTAssertEqual(f.engine.volumeState.getVolume(for: 101), 0.25)
        XCTAssertTrue(f.engine.volumeState.getMute(for: 101))
        XCTAssertEqual(tap.volume, 0.5) // retained boost is preserved
        XCTAssertTrue(tap.isMuted)
        XCTAssertEqual(f.tapCreations, 1)
        XCTAssertEqual(f.ensureTapCalls, provisionCalls)
        XCTAssertEqual(tap.routingCalls, 0)
        XCTAssertEqual(try managed(f)["routing"]?.object?["status"], .string("unavailable"))
        f.processes.activeApps = [app]
        f.processes.onAppsChanged?([app])
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertTrue(f.taps[101] === tap)
        XCTAssertEqual(f.tapCreations, 1)
        XCTAssertEqual(f.ensureTapCalls, provisionCalls)
        XCTAssertEqual(tap.routingCalls, 0)
        XCTAssertEqual(f.engine.getVolume(for: app), 0.25)
        XCTAssertTrue(f.engine.getMute(for: app))
        XCTAssertEqual(tap.volume, 0.5)
        XCTAssertTrue(tap.isMuted)
        f.engine.stop()
    }

    @MainActor
    func testRetainedPIDReuseDoesNotMutateOldTap() throws {
        let f = fixture()
        f.workspaceApps = [.init(appID: "test.player", pid: 101, name: "Player")]
        f.settings.setVolume(for: "test.player", to: 0.8)
        f.engine.applyPersistedSettings()
        let tap = try XCTUnwrap(f.taps[101])
        let oldVolume = tap.volume
        let oldState = f.engine.volumeState.getVolume(for: 101)
        f.processes.activeApps = []
        f.workspaceApps = [.init(appID: "different.app", pid: 101, name: "Reused")]
        try f.engine.performControlCommand(.volume("test.player", nil, 0.2))
        try f.engine.performControlCommand(.mute("test.player", nil, true))
        XCTAssertEqual(f.settings.getVolume(for: "test.player"), 0.2)
        XCTAssertEqual(tap.volume, oldVolume)
        XCTAssertFalse(tap.isMuted)
        XCTAssertEqual(f.engine.volumeState.getVolume(for: 101), oldState)
        XCTAssertEqual(f.tapCreations, 1)
        XCTAssertEqual(tap.routingCalls, 0)
        f.engine.stop()
    }

    @MainActor
    func testBundlelessInactiveWritesReconcileVerifiedRetainedTapOnResume() async throws {
        let f = fixture()
        let app = AudioApp(id: 101, processObjectIDs: [701], name: "Bundleless Player", icon: NSImage(), bundleID: nil)
        let id = app.persistenceIdentifier
        f.processes.activeApps = [app]
        f.settings.setVolume(for: id, to: 0.8)
        f.engine.applyPersistedSettings()
        let tap = try XCTUnwrap(f.taps[101])
        let provisionCalls = f.ensureTapCalls
        f.processes.activeApps = []
        f.processes.onAppsChanged?([])
        try await Task.sleep(for: .milliseconds(400))
        try f.engine.performControlCommand(.volume(id, nil, 0.25))
        try f.engine.performControlCommand(.mute(id, nil, true))
        XCTAssertEqual(try managed(f, id: id)["volume"], .number(0.25))
        XCTAssertEqual(try managed(f, id: id)["muted"], .bool(true))
        // No workspace identity proof: do not trust nil bundle IDs while inactive.
        XCTAssertEqual(tap.volume, 0.8)
        XCTAssertFalse(tap.isMuted)
        f.processes.activeApps = [app]
        f.processes.onAppsChanged?([app])
        XCTAssertEqual(f.engine.volumeState.getVolume(for: 101), 0.25)
        XCTAssertTrue(f.engine.volumeState.getMute(for: 101))
        XCTAssertEqual(tap.volume, 0.25)
        XCTAssertTrue(tap.isMuted)
        XCTAssertTrue(f.taps[101] === tap)
        XCTAssertEqual(f.tapCreations, 1)
        XCTAssertEqual(f.ensureTapCalls, provisionCalls)
        XCTAssertEqual(tap.routingCalls, 0)
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(tap.volume, 0.25)
        XCTAssertTrue(tap.isMuted)
        f.engine.stop()
    }

    @MainActor
    func testPendingInactiveWritesRejectUnverifiedActivePIDReuse() throws {
        let replacements = [
            AudioApp(id: 101, processObjectIDs: [702], name: "Bundleless Player", icon: NSImage(), bundleID: nil),
            AudioApp(id: 101, processObjectIDs: [], name: "Bundleless Player", icon: NSImage(), bundleID: nil),
            AudioApp(id: 101, processObjectIDs: [701], name: "Different Player", icon: NSImage(), bundleID: nil),
            AudioApp(id: 101, processObjectIDs: [701], name: "Bundleless Player", icon: NSImage(), bundleID: "different.app")
        ]
        for replacement in replacements {
            let f = fixture()
            let app = AudioApp(id: 101, processObjectIDs: [701], name: "Bundleless Player", icon: NSImage(), bundleID: nil)
            f.processes.activeApps = [app]
            f.settings.setVolume(for: app.persistenceIdentifier, to: 0.8)
            f.engine.applyPersistedSettings()
            let tap = try XCTUnwrap(f.taps[101])
            let provisionCalls = f.ensureTapCalls
            f.processes.activeApps = []
            try f.engine.performControlCommand(.volume(app.persistenceIdentifier, nil, 0.25))
            try f.engine.performControlCommand(.mute(app.persistenceIdentifier, nil, true))
            f.processes.activeApps = [replacement]
            f.engine.applyPersistedSettings()
            XCTAssertEqual(f.settings.getVolume(for: app.persistenceIdentifier), 0.25)
            XCTAssertEqual(f.engine.volumeState.getVolume(for: 101), 0.8)
            XCTAssertFalse(f.engine.volumeState.getMute(for: 101))
            XCTAssertEqual(tap.volume, 0.8)
            XCTAssertFalse(tap.isMuted)
            XCTAssertTrue(f.taps[101] === tap)
            XCTAssertEqual(f.tapCreations, 1)
            XCTAssertEqual(f.ensureTapCalls, provisionCalls)
            XCTAssertEqual(tap.routingCalls, 0)
            f.engine.stop()
        }
    }

    @MainActor
    func testInactiveSetterReconcilesFreshActiveAppearanceBeforeProcessCallback() throws {
        let f = fixture()
        let app = AudioApp(id: 101, processObjectIDs: [701], name: "Bundleless Player", icon: NSImage(), bundleID: nil)
        f.processes.activeApps = [app]
        f.settings.setVolume(for: app.persistenceIdentifier, to: 0.8)
        f.engine.applyPersistedSettings()
        let tap = try XCTUnwrap(f.taps[101])
        let provisionCalls = f.ensureTapCalls
        f.processes.activeApps = []
        try f.engine.performControlCommand(.volume(app.persistenceIdentifier, nil, 0.25))
        f.processes.activeApps = [app]
        // Inactive setter already chosen, but the process snapshot has just advanced.
        f.engine.setMuteForInactive(identifier: app.persistenceIdentifier, to: true)
        XCTAssertEqual(tap.volume, 0.25)
        XCTAssertTrue(tap.isMuted)
        f.engine.applyPersistedSettings()
        XCTAssertEqual(f.engine.volumeState.getVolume(for: 101), 0.25)
        XCTAssertTrue(f.engine.volumeState.getMute(for: 101))
        XCTAssertTrue(f.taps[101] === tap)
        XCTAssertEqual(f.tapCreations, 1)
        XCTAssertEqual(f.ensureTapCalls, provisionCalls)
        XCTAssertEqual(tap.routingCalls, 0)
        f.engine.stop()
    }

    @MainActor
    func testFreshDispatchAndNextActivationLoadSavedInactiveSettings() throws {
        let f = fixture()
        f.processes.activeApps = []
        f.workspaceApps = [.init(appID: "test.player", pid: 101, name: "Player")]
        XCTAssertEqual(try managed(f)["manageable"], .bool(true))
        // Refresh at dispatch, not just the last published snapshot.
        f.workspaceApps.append(.init(appID: "test.player", pid: 102, name: "Second"))
        assertFailure("ambiguousApp") { try f.engine.performControlCommand(.volume("test.player", nil, 0.2)) }
        f.workspaceApps.removeLast()
        f.permission.status = .denied
        assertFailure("permissionDenied") { try f.engine.performControlCommand(.volume("test.player", nil, 0.2)) }
        f.permission.status = .authorized
        try f.engine.performControlCommand(.volume("test.player", nil, 0.2))
        try f.engine.performControlCommand(.mute("test.player", nil, true))
        XCTAssertEqual(f.tapCreations, 0)
        XCTAssertEqual(f.ensureTapCalls, 0)
        f.processes.activeApps = [ControlEngineFixture.app(pid: 101)]
        f.engine.applyPersistedSettings()
        let tap = try XCTUnwrap(f.taps[101])
        XCTAssertEqual(tap.volume, 0.2)
        XCTAssertTrue(tap.isMuted)
        f.engine.stop()
    }

    @MainActor
    func testRememberedNamesDefaultsExternalUpdatesAndSnapshotHasNoMetadataReads() throws {
        let f = fixture()
        f.processes.activeApps = []
        f.settings.pinApp("pinned", info: PinnedAppInfo(persistenceIdentifier: "pinned", displayName: "Pinned Name", bundleID: "pinned"))
        f.settings.setMute(for: "remembered", to: true)
        f.settings.appSettings.defaultNewAppVolume = 0.3
        _ = f.engine // seeds name metadata outside snapshot
        let lookups = f.nameLookups
        XCTAssertEqual(try managed(f, id: "pinned")["name"], .string("Pinned Name"))
        XCTAssertEqual(try managed(f, id: "remembered")["name"], .string("Resolved remembered"))
        XCTAssertEqual(try managed(f, id: "remembered")["volume"], .number(Double(Float(0.3))))
        f.settings.setVolume(for: "remembered", to: 0.7)
        f.settings.setMute(for: "remembered", to: false)
        for _ in 0..<100 { _ = f.engine.controlState() }
        XCTAssertEqual(f.nameLookups, lookups)
        XCTAssertEqual(try managed(f, id: "remembered")["volume"], .number(Double(Float(0.7))))
        XCTAssertEqual(try managed(f, id: "remembered")["muted"], .bool(false))
        XCTAssertEqual(f.tapCreations, 0)
    }

    @MainActor
    func testManagedCatalogueChangesPublishGapFreeAuthoritativeSnapshots() async throws {
        let f = fixture()
        f.processes.activeApps = []
        f.service.start(listen: false)
        defer { f.service.stop() }
        let client = UUID()
        f.service.connected(client, session: f.service.sessionID)
        guard case .array(let capabilities) = f.messages.first?.object?["capabilities"] else { return XCTFail("Hello") }
        XCTAssertTrue(capabilities.contains(.string("managedApps")))
        func request(_ method: String, id: String) throws {
            let data = try JSONEncoder().encode(ControlJSON.object([
                "type": .string("request"), "id": .string(id), "sessionId": .string(f.service.sessionID),
                "method": .string(method), "params": .object([:])
            ]))
            f.service.received(data, from: client, session: f.service.sessionID)
        }
        // A launch arrives before subscribe; subscribe flushes it without an event gap.
        f.workspaceApps = [.init(appID: "test.player", pid: 101, name: "Player")]
        f.catalogue.refresh()
        try request("subscribe", id: "1")
        XCTAssertEqual(f.messages.count, 2)
        XCTAssertEqual(f.messages.last?.object?["result"]?.object?["state"], f.engine.controlState())
        XCTAssertEqual(f.service.revision, 1)
        await nextMainTurn()
        f.settings.setVolume(for: "test.player", to: 0.2)
        await nextMainTurn()
        f.settings.setMute(for: "test.player", to: true)
        await nextMainTurn()
        f.workspaceApps = []
        f.catalogue.refresh()
        await nextMainTurn()
        let pending = f.publications
        f.publications.removeAll()
        for action in pending { action() }
        XCTAssertEqual(f.messages.last?.object?["type"], .string("event"))
        XCTAssertEqual(f.messages.last?.object?["state"], f.engine.controlState())
        XCTAssertEqual(try managed(f)["running"], .bool(false))
        XCTAssertEqual(try managed(f)["muted"], .bool(true))
        let revision = f.service.revision
        try request("getState", id: "2")
        XCTAssertEqual(f.service.revision, revision)
        XCTAssertEqual(f.messages.last?.object?["result"]?.object?["state"], f.engine.controlState())
        XCTAssertEqual(f.tapCreations, 0)
    }

    @MainActor
    private func nextMainTurn() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

    @MainActor
    private func assertFailure(_ code: String, _ action: () throws -> Void, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try action(), file: file, line: line) { error in
            XCTAssertEqual((error as? ControlFailure)?.code, code, file: file, line: line)
        }
    }
}

// FineTune/Audio/Sonos/SonosMonitor.swift
import Darwin
import Foundation
import Observation
import os

/// Discovers local Sonos speakers via Bonjour (`_sonos._tcp`) and exposes live
/// per-room volume, mute, group Play/Pause, and AirPlay group display names.
///
/// Polling is strictly gated on popup visibility (`setPopupVisible(true)`) so there is
/// zero background network traffic while the FineTune menu bar popup is closed.
@Observable
@MainActor
final class SonosMonitor {
    private(set) var rooms: [SonosRoom] = []
    private(set) var groups: [SonosGroup] = []

    /// Primary playback group for the section header Play/Pause control.
    /// Prefers a multi-room group or AirPlay-capable coordinator when multiple exist.
    var primaryGroup: SonosGroup? {
        groups.first(where: { $0.memberNames.count > 1 })
            ?? groups.first(where: { group in
                rooms.contains(where: { $0.id == group.coordinatorUUID && $0.airPlayEnabled })
            })
            ?? groups.first
    }

    var isPlaying: Bool {
        primaryGroup?.isPlaying ?? false
    }

    private let transport: any SonosTransporting
    private let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "FineTune", category: "SonosMonitor")

    private var browserBridge: SonosBonjourBridge?
    private var seedHosts: [String] = []
    private var isStarted = false
    private var isPopupVisible = false
    private var pollingTask: Task<Void, Never>?
    private var refreshTask: Task<Void, Never>?

    /// Coalesced per-room volume write tasks (60ms debounce while dragging sliders).
    private var pendingVolumeTasks: [String: Task<Void, Never>] = [:]
    /// Per-room timestamp of the most recent local UI edit to avoid poll snap-back.
    private var lastLocalEditTime: [String: Date] = [:]
    private let localEditGraceWindow: TimeInterval = 0.8
    private let volumeWriteDebounce: Duration = .milliseconds(60)
    private let pollInterval: Duration = .seconds(2.5)

    init(transport: any SonosTransporting = SonosUPnPClient()) {
        self.transport = transport
    }

    // MARK: - Lifecycle

    func start() {
        guard !isStarted else { return }
        isStarted = true

        let bridge = SonosBonjourBridge(
            onHostDiscovered: { [weak self] host in
                Task { @MainActor [weak self] in
                    self?.registerSeedHost(host)
                }
            },
            onAllServicesRemoved: { [weak self] in
                Task { @MainActor [weak self] in
                    self?.handleAllBonjourServicesRemoved()
                }
            }
        )
        self.browserBridge = bridge
        bridge.start()
        logger.debug("Started Sonos Bonjour discovery (_sonos._tcp)")
    }

    func stop() {
        isStarted = false
        pollingTask?.cancel()
        pollingTask = nil
        refreshTask?.cancel()
        refreshTask = nil
        for task in pendingVolumeTasks.values {
            task.cancel()
        }
        pendingVolumeTasks.removeAll()
        browserBridge?.stop()
        browserBridge = nil
    }

    func setPopupVisible(_ visible: Bool) {
        isPopupVisible = visible
        pollingTask?.cancel()
        pollingTask = nil

        guard visible else { return }

        // Restart Bonjour browse if we haven't found speakers yet (e.g. switched Wi-Fi)
        if isStarted && seedHosts.isEmpty {
            browserBridge?.restart()
        }

        // Immediate sync on popup open, then periodic poll while open
        scheduleRefresh()
        pollingTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: self?.pollInterval ?? .seconds(2.5))
                guard let self, !Task.isCancelled, self.isPopupVisible else { break }
                await self.refreshNow()
            }
        }
    }

    // MARK: - Discovery Seed Management

    /// Registers a speaker host discovered via Bonjour (or injected in tests) and triggers a refresh.
    func registerSeedHost(_ host: String) {
        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if !seedHosts.contains(trimmed) {
            seedHosts.append(trimmed)
            logger.info("Discovered Sonos host: \(trimmed)")
        }
        if rooms.isEmpty || isPopupVisible {
            scheduleRefresh()
        }
    }

    private func handleAllBonjourServicesRemoved() {
        seedHosts.removeAll()
        rooms.removeAll()
        groups.removeAll()
        logger.info("All Sonos Bonjour services disappeared; cleared Sonos rooms")
    }

    // MARK: - Refresh

    func scheduleRefresh() {
        guard refreshTask == nil else { return }
        refreshTask = Task { @MainActor [weak self] in
            await self?.refreshNow()
            self?.refreshTask = nil
        }
    }

    func refreshNow() async {
        // Prefer known room hosts first (already resolved IPv4), then Bonjour seed hosts.
        var candidateHosts: [String] = []
        for room in rooms where !candidateHosts.contains(room.host) {
            candidateHosts.append(room.host)
        }
        for host in seedHosts where !candidateHosts.contains(host) {
            candidateHosts.append(host)
        }
        guard !candidateHosts.isEmpty else { return }

        var fetchedTopology: SonosTopology?
        for host in candidateHosts {
            do {
                let topo = try await transport.fetchTopology(host: host, port: 1400)
                if !topo.rooms.isEmpty {
                    fetchedTopology = topo
                    break
                }
            } catch {
                logger.debug("Sonos topology query failed for \(host): \(error.localizedDescription)")
            }
        }

        guard let topology = fetchedTopology else {
            // None of the previously known hosts responded (e.g. left home Wi-Fi)
            if !rooms.isEmpty {
                rooms.removeAll()
                groups.removeAll()
            }
            return
        }

        // Preserve existing volume/mute values while fetching fresh room states in parallel
        let existingByID = Dictionary(uniqueKeysWithValues: rooms.map { ($0.id, $0) })
        let transportClient = self.transport

        let roomStates: [String: (volume: Int?, muted: Bool?)] = await withTaskGroup(
            of: (String, Int?, Bool?).self
        ) { group in
            for room in topology.rooms {
                group.addTask {
                    async let vol = try? transportClient.getVolume(host: room.host, port: room.port)
                    async let mute = try? transportClient.getMute(host: room.host, port: room.port)
                    return (room.id, await vol, await mute)
                }
            }
            var result: [String: (Int?, Bool?)] = [:]
            for await (id, vol, mute) in group {
                result[id] = (vol, mute)
            }
            return result
        }

        let groupPlayStates: [String: Bool] = await withTaskGroup(
            of: (String, Bool?).self
        ) { group in
            for sonosGroup in topology.groups {
                group.addTask {
                    let state = try? await transportClient.getTransportState(
                        host: sonosGroup.coordinatorHost,
                        port: sonosGroup.coordinatorPort
                    )
                    return (sonosGroup.id, state?.isPlaying)
                }
            }
            var result: [String: Bool] = [:]
            for await (id, playing) in group {
                if let playing {
                    result[id] = playing
                }
            }
            return result
        }

        let now = Date()
        var mergedRooms: [SonosRoom] = []
        for var room in topology.rooms {
            let previous = existingByID[room.id]
            let isWithinLocalEditGrace: Bool = {
                guard let lastEdit = lastLocalEditTime[room.id] else { return false }
                return now.timeIntervalSince(lastEdit) < localEditGraceWindow
            }()

            if isWithinLocalEditGrace, let previous {
                room.volume = previous.volume
                room.isMuted = previous.isMuted
            } else {
                room.volume = roomStates[room.id]?.volume ?? previous?.volume ?? 0
                room.isMuted = roomStates[room.id]?.muted ?? previous?.isMuted ?? false
            }
            mergedRooms.append(room)
        }

        let existingGroupsByID = Dictionary(uniqueKeysWithValues: groups.map { ($0.id, $0) })
        let mergedGroups: [SonosGroup] = topology.groups.map { group in
            var updated = group
            updated.isPlaying = groupPlayStates[group.id] ?? existingGroupsByID[group.id]?.isPlaying ?? false
            return updated
        }

        rooms = mergedRooms
        groups = mergedGroups
    }

    // MARK: - Room Controls

    func setVolume(for roomID: String, to volume: Int) {
        let clamped = min(max(volume, 0), 100)
        guard let index = rooms.firstIndex(where: { $0.id == roomID }) else { return }
        let host = rooms[index].host
        let port = rooms[index].port

        rooms[index].volume = clamped
        lastLocalEditTime[roomID] = Date()

        pendingVolumeTasks[roomID]?.cancel()
        let transportClient = self.transport
        let debounce = self.volumeWriteDebounce
        pendingVolumeTasks[roomID] = Task { @MainActor [weak self] in
            try? await Task.sleep(for: debounce)
            guard !Task.isCancelled else { return }
            do {
                try await transportClient.setVolume(host: host, port: port, volume: clamped)
            } catch {
                self?.logger.warning("Failed to set Sonos volume for \(roomID): \(error.localizedDescription)")
            }
        }
    }

    func setMute(for roomID: String, to muted: Bool) {
        guard let index = rooms.firstIndex(where: { $0.id == roomID }) else { return }
        let host = rooms[index].host
        let port = rooms[index].port

        rooms[index].isMuted = muted
        lastLocalEditTime[roomID] = Date()

        let transportClient = self.transport
        Task { @MainActor [weak self] in
            do {
                try await transportClient.setMute(host: host, port: port, muted: muted)
            } catch {
                self?.logger.warning("Failed to set Sonos mute for \(roomID): \(error.localizedDescription)")
            }
        }
    }

    func togglePlayPause() {
        guard let group = primaryGroup,
              let index = groups.firstIndex(where: { $0.id == group.id }) else { return }

        let shouldPause = groups[index].isPlaying
        groups[index].isPlaying = !shouldPause

        let host = group.coordinatorHost
        let port = group.coordinatorPort
        let transportClient = self.transport

        Task { @MainActor [weak self] in
            do {
                if shouldPause {
                    try await transportClient.pause(host: host, port: port)
                } else {
                    try await transportClient.play(host: host, port: port)
                }
                try? await Task.sleep(for: .milliseconds(300))
                if let state = try? await transportClient.getTransportState(host: host, port: port),
                   let self,
                   let idx = self.groups.firstIndex(where: { $0.id == group.id }) {
                    self.groups[idx].isPlaying = state.isPlaying
                }
            } catch {
                self?.logger.warning("Failed to toggle Sonos play/pause: \(error.localizedDescription)")
                await self?.refreshNow()
            }
        }
    }

    // MARK: - AirPlay Group Display Name

    /// Returns a friendly display name for an AirPlay output device that corresponds to
    /// a discovered Sonos speaker (e.g. `"Jacuzzi"` → `"Sonos (Jacuzzi + Salón)"` when grouped).
    /// Returns `nil` for non-Sonos devices.
    func airPlayDisplayName(forDeviceName deviceName: String) -> String? {
        guard let room = rooms.first(where: {
            $0.name.localizedCaseInsensitiveCompare(deviceName) == .orderedSame
        }) else {
            return nil
        }

        if let group = groups.first(where: { $0.id == room.groupID }),
           group.memberNames.count > 1 {
            return "Sonos (\(group.memberNames.joined(separator: " + ")))"
        }
        return "Sonos (\(room.name))"
    }
}

// MARK: - Bonjour Discovery Bridge

private final class SonosBonjourBridge: NSObject, NetServiceBrowserDelegate, NetServiceDelegate {
    private let browser = NetServiceBrowser()
    private var resolvingServices: Set<NetService> = []
    private var discoveredServices: Set<NetService> = []
    private let onHostDiscovered: @Sendable (String) -> Void
    private let onAllServicesRemoved: @Sendable () -> Void

    init(
        onHostDiscovered: @escaping @Sendable (String) -> Void,
        onAllServicesRemoved: @escaping @Sendable () -> Void
    ) {
        self.onHostDiscovered = onHostDiscovered
        self.onAllServicesRemoved = onAllServicesRemoved
        super.init()
        browser.delegate = self
    }

    func start() {
        browser.searchForServices(ofType: "_sonos._tcp.", inDomain: "local.")
    }

    func stop() {
        browser.stop()
        for service in resolvingServices {
            service.stop()
            service.delegate = nil
        }
        resolvingServices.removeAll()
        discoveredServices.removeAll()
    }

    func restart() {
        stop()
        start()
    }

    // MARK: NetServiceBrowserDelegate

    func netServiceBrowser(
        _ browser: NetServiceBrowser,
        didFind service: NetService,
        moreComing: Bool
    ) {
        discoveredServices.insert(service)
        resolvingServices.insert(service)
        service.delegate = self
        service.resolve(withTimeout: 5.0)
    }

    func netServiceBrowser(
        _ browser: NetServiceBrowser,
        didRemove service: NetService,
        moreComing: Bool
    ) {
        discoveredServices.remove(service)
        resolvingServices.remove(service)
        if discoveredServices.isEmpty {
            onAllServicesRemoved()
        }
    }

    // MARK: NetServiceDelegate

    func netServiceDidResolveAddress(_ sender: NetService) {
        resolvingServices.remove(sender)
        let ipv4 = Self.extractIPv4(from: sender.addresses)
        let hostName = sender.hostName?.trimmingCharacters(in: CharacterSet(charactersIn: "."))
        if let resolvedHost = ipv4 ?? hostName, !resolvedHost.isEmpty {
            onHostDiscovered(resolvedHost)
        }
    }

    func netService(_ sender: NetService, didNotResolve errorDict: [String: NSNumber]) {
        resolvingServices.remove(sender)
    }

    private static func extractIPv4(from addresses: [Data]?) -> String? {
        guard let addresses else { return nil }
        for data in addresses {
            guard data.count >= MemoryLayout<sockaddr_in>.size else { continue }
            let ip: String? = data.withUnsafeBytes { rawBuffer in
                guard let base = rawBuffer.baseAddress else { return nil }
                let sa = base.assumingMemoryBound(to: sockaddr.self)
                guard sa.pointee.sa_family == sa_family_t(AF_INET) else { return nil }
                var addr = base.assumingMemoryBound(to: sockaddr_in.self).pointee.sin_addr
                var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                guard inet_ntop(AF_INET, &addr, &buf, socklen_t(INET_ADDRSTRLEN)) != nil else {
                    return nil
                }
                let bytes = buf.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
                return String(decoding: bytes, as: UTF8.self)
            }
            if let ip { return ip }
        }
        return nil
    }
}

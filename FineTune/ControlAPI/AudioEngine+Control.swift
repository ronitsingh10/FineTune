import Foundation

extension AudioEngine: ControlEngine {
    private struct ManagedIdentity {
        let appID: String
        let pid: Int32?
        let name: String
        let activeApp: AudioApp?
    }

    private func managedIdentities() -> [ManagedIdentity] {
        var rows = apps.map { ManagedIdentity(appID: $0.persistenceIdentifier, pid: $0.id, name: $0.name, activeApp: $0) }
        for app in controlAppCatalogue.runningApps where !settingsManager.isIgnored(app.appID) {
            if !rows.contains(where: { $0.appID == app.appID && $0.pid == app.pid }) {
                rows.append(ManagedIdentity(appID: app.appID, pid: app.pid, name: app.name, activeApp: nil))
            }
        }
        let pinned = settingsManager.getPinnedAppInfo()
        for id in settingsManager.controlRememberedAppIdentifiers where !id.isEmpty && id != Bundle.main.bundleIdentifier && !settingsManager.isIgnored(id) {
            guard !rows.contains(where: { $0.appID == id }) else { continue }
            let name = pinned.first(where: { $0.persistenceIdentifier == id })?.displayName ?? controlAppCatalogue.names[id] ?? id
            rows.append(ManagedIdentity(appID: id, pid: nil, name: name, activeApp: nil))
        }
        return rows.sorted {
            if $0.appID == $1.appID { return ($0.pid ?? 0) < ($1.pid ?? 0) }
            return $0.appID < $1.appID
        }
    }

    func controlState() -> ControlJSON {
        let sortedApps = apps.sorted {
            if $0.persistenceIdentifier == $1.persistenceIdentifier { return $0.id < $1.id }
            return $0.persistenceIdentifier < $1.persistenceIdentifier
        }
        let appRows = sortedApps.map { app -> ControlJSON in
            let requested: ControlJSON
            if getDeviceSelectionMode(for: app) == .multi {
                requested = .object([
                    "mode": .string("multi"),
                    "deviceUIDs": .array(getSelectedDeviceUIDs(for: app).sorted().map(ControlJSON.string))
                ])
            } else if isFollowingDefault(for: app) || getDeviceUID(for: app) == nil {
                requested = .object(["mode": .string("followDefault")])
            } else {
                requested = .object(["mode": .string("single"), "deviceUID": .optional(getDeviceUID(for: app))])
            }
            let applied = controlAppliedDeviceUIDs(for: app.id)
            let routing = controlRouting[app.id]
            return .object([
                "appId": .string(app.persistenceIdentifier), "pids": .array([.number(Double(app.id))]),
                "name": .string(app.name), "active": .bool(true),
                "volume": .number(Double(getVolume(for: app))), "boost": .number(Double(getBoost(for: app).rawValue)),
                "muted": .bool(getMute(for: app)),
                "routing": .object([
                    "requested": requested,
                    "appliedDeviceUIDs": applied.map { .array($0.map(ControlJSON.string)) } ?? .null,
                    "status": .string(routing?.status ?? (applied == nil ? "unavailable" : "applied")),
                    "error": routing?.error?.json ?? .null
                ])
            ])
        }
        let identities = managedIdentities()
        let managedRows = identities.map { identity -> ControlJSON in
            let unique = identities.filter { $0.appID == identity.appID }.count == 1
            let manageable = unique && permission.status == .authorized && !settingsManager.isIgnored(identity.appID)
            if let app = identity.activeApp,
               let index = sortedApps.firstIndex(where: { $0.id == app.id }),
               var row = appRows[index].object {
                row["running"] = .bool(true)
                row["manageable"] = .bool(manageable)
                return .object(row)
            }
            let id = identity.appID
            let requested: ControlJSON
            if getDeviceSelectionModeForInactive(identifier: id) == .multi {
                requested = .object(["mode": .string("multi"), "deviceUIDs": .array(getSelectedDeviceUIDsForInactive(identifier: id).sorted().map(ControlJSON.string))])
            } else if isFollowingDefaultForInactive(identifier: id) || getDeviceRoutingForInactive(identifier: id) == nil {
                requested = .object(["mode": .string("followDefault")])
            } else {
                requested = .object(["mode": .string("single"), "deviceUID": .optional(getDeviceRoutingForInactive(identifier: id))])
            }
            return .object([
                "appId": .string(id), "pids": .array(identity.pid.map { [.number(Double($0))] } ?? []),
                "name": .string(identity.name), "active": .bool(false), "running": .bool(identity.pid != nil),
                "manageable": .bool(manageable), "volume": .number(Double(getVolumeForInactive(identifier: id))),
                "boost": .number(Double(getBoostForInactive(identifier: id).rawValue)), "muted": .bool(getMuteForInactive(identifier: id)),
                "routing": .object(["requested": requested, "appliedDeviceUIDs": .null, "status": .string("unavailable"), "error": .null])
            ])
        }
        var devices: [ControlJSON] = []
        for (direction, connected) in [("input", inputDevices), ("output", outputDevices)] {
            for device in connected.sorted(by: { $0.uid < $1.uid }) {
                let input = direction == "input"
                let readback = (deviceVolumeMonitor as? DeviceVolumeMonitor)?.controlReadback(for: device.id, input: input)
                devices.append(.object([
                    "uid": .string(device.uid), "name": .string(device.name), "direction": .string(direction),
                    "isDefault": .bool(device.uid == (input ? deviceVolumeMonitor.defaultInputDeviceUID : deviceVolumeMonitor.defaultDeviceUID)),
                    "volume": .optional(readback?.volume), "muted": .optional(readback?.muted),
                    "volumeSource": .optional(readback?.source),
                    "capabilities": .object([
                        "volumeReadable": .bool(readback?.volume != nil),
                        "muteReadable": .bool(readback?.muted != nil), "selectable": .bool(true)
                    ])
                ]))
            }
        }
        let permissionStatus: String
        switch permission.status {
        case .unknown: permissionStatus = "unknown"
        case .authorized: permissionStatus = "authorized"
        case .denied: permissionStatus = "denied"
        }
        #if ENABLE_TCC_SPI
        let permissionSource = "preflight"
        #else
        let permissionSource = "assumed"
        #endif
        return .object([
            "apps": .array(appRows), "managedApps": .array(managedRows), "devices": .array(devices),
            "defaultOutput": .optional(deviceVolumeMonitor.defaultDeviceUID),
            "defaultInput": .optional(deviceVolumeMonitor.defaultInputDeviceUID),
            "inputPolicy": .object([
                "lockEnabled": .bool(settingsManager.appSettings.lockInputDevice),
                "preferredDeviceUID": .optional(settingsManager.preferredInputDeviceUID),
                "lockedDeviceUID": .optional(settingsManager.lockedInputDeviceUID)
            ]),
            "permission": .object(["audioCapture": .string(permissionStatus), "source": .string(permissionSource)])
        ])
    }

    func performControlCommand(_ command: ControlCommand) throws {
        controlAppCatalogue.refresh(remembered: settingsManager.controlRememberedAppIdentifiers)
        func resolve(_ appID: String, _ pid: Int32?) throws -> AudioApp {
            let matches = apps.filter { $0.persistenceIdentifier == appID }
            if let pid {
                guard let app = matches.first(where: { $0.id == pid }) else {
                    throw ControlFailure(code: "staleApp", message: "The process no longer matches this app")
                }
                return app
            }
            guard !matches.isEmpty else { throw ControlFailure(code: "appNotFound", message: "App is not active") }
            guard matches.count == 1 else { throw ControlFailure(code: "ambiguousApp", message: "Specify a current process ID") }
            return matches[0]
        }
        func requireCapture() throws {
            guard permission.status == .authorized else {
                throw ControlFailure(code: "permissionDenied", message: "Audio capture permission is required")
            }
        }
        func resolveManaged(_ appID: String, _ pid: Int32?) throws -> AudioApp? {
            let app: AudioApp?
            if let pid {
                app = try resolve(appID, pid)
            } else {
                let matches = managedIdentities().filter { $0.appID == appID }
                guard !matches.isEmpty else { throw ControlFailure(code: "appNotFound", message: "App is not managed") }
                guard matches.count == 1 else { throw ControlFailure(code: "ambiguousApp", message: "Specify a current active process ID") }
                app = matches[0].activeApp
            }
            try requireCapture()
            guard !settingsManager.isIgnored(appID) else {
                throw ControlFailure(code: "commandFailed", message: "Ignored apps cannot be controlled")
            }
            return app
        }
        switch command {
        case .getState, .subscribe: break
        case .volume(let appID, let pid, let volume):
            if let app = try resolveManaged(appID, pid) { setVolume(for: app, to: volume) }
            else { setVolumeForInactive(identifier: appID, to: volume) }
        case .mute(let appID, let pid, let muted):
            if let app = try resolveManaged(appID, pid) { setMute(for: app, to: muted) }
            else { setMuteForInactive(identifier: appID, to: muted) }
        case .routing(let appID, let pid, let uid):
            let app = try resolve(appID, pid)
            try requireCapture()
            guard !settingsManager.isIgnored(appID) else {
                throw ControlFailure(code: "commandFailed", message: "Ignored apps cannot be controlled")
            }
            guard getDeviceSelectionMode(for: app) != .multi else {
                throw ControlFailure(code: "unsupportedRouting", message: "Multi-output routing is read-only")
            }
            if let uid, !outputDevices.contains(where: { $0.uid == uid }) {
                throw ControlFailure(code: "deviceNotFound", message: "Output device is not connected")
            }
            setDevice(for: app, deviceUID: uid)
        case .defaultOutput(let uid):
            guard let device = outputDevices.first(where: { $0.uid == uid }) else {
                throw ControlFailure(code: "deviceNotFound", message: "Output device is not connected")
            }
            guard setDefaultOutputDevice(device.id) else {
                throw ControlFailure(code: "commandFailed", message: "Unable to select output device")
            }
        case .preferredInput(let uid):
            guard let device = inputDevices.first(where: { $0.uid == uid }) else {
                throw ControlFailure(code: "deviceNotFound", message: "Input device is not connected")
            }
            guard setLockedInputDevice(device) else {
                throw ControlFailure(code: "commandFailed", message: "Unable to select input device")
            }
        }
    }
}

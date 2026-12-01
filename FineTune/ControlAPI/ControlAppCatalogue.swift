import AppKit
import Observation

/// Control-only workspace metadata. Never feeds the audio-process monitor.
@Observable
@MainActor
final class ControlAppCatalogue {
    struct RunningApp: Equatable {
        let appID: String
        let pid: Int32
        let name: String
    }

    private(set) var runningApps: [RunningApp] = []
    private(set) var names: [String: String] = [:]
    private let provider: @MainActor () -> [RunningApp]
    private let resolveName: @MainActor (String) -> String?
    private let processIdentity: @MainActor (Int32) -> String?
    private let notificationCenter: NotificationCenter?
    private var observers: [NSObjectProtocol] = []

    init(
        provider: @escaping @MainActor () -> [RunningApp],
        resolveName: @escaping @MainActor (String) -> String? = { _ in nil },
        processIdentity: (@MainActor (Int32) -> String?)? = nil,
        notificationCenter: NotificationCenter? = nil
    ) {
        self.provider = provider
        self.resolveName = resolveName
        self.notificationCenter = notificationCenter
        self.processIdentity = processIdentity ?? { pid in
            let matches = provider().filter { $0.pid == pid }
            return matches.count == 1 ? matches[0].appID : nil
        }
        refresh()
        if let notificationCenter {
            for notification in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
                observers.append(notificationCenter.addObserver(forName: notification, object: nil, queue: .main) { [weak self] _ in
                    Task { @MainActor in self?.refresh() }
                })
            }
        }
    }

    static func workspace() -> ControlAppCatalogue {
        let catalogue = ControlAppCatalogue(provider: {
            NSWorkspace.shared.runningApplications.compactMap { app in
                guard app.activationPolicy == .regular, app.processIdentifier > 0,
                      let id = app.bundleIdentifier, !id.isEmpty,
                      id != Bundle.main.bundleIdentifier else { return nil }
                return RunningApp(appID: id, pid: app.processIdentifier, name: app.localizedName ?? id)
            }
        }, resolveName: { id in
            guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) else { return nil }
            return FileManager.default.displayName(atPath: url.path)
        }, processIdentity: { NSRunningApplication(processIdentifier: $0)?.bundleIdentifier },
            notificationCenter: NSWorkspace.shared.notificationCenter)
        return catalogue
    }

    func refresh(remembered: Set<String> = []) {
        let current = provider().filter { !$0.appID.isEmpty && $0.pid > 0 && $0.appID != Bundle.main.bundleIdentifier }
        if runningApps != current { runningApps = current }
        for app in current where names[app.appID] != app.name { names[app.appID] = app.name }
        for id in remembered where names[id] == nil {
            names[id] = resolveName(id) ?? id
        }
    }

    func matchesCurrentProcess(pid: Int32, appID: String) -> Bool {
        processIdentity(pid) == appID
    }

    func observeRememberedApps(in settings: SettingsManager) {
        let identifiers = withObservationTracking {
            settings.controlRememberedAppIdentifiers
        } onChange: { [weak self, weak settings] in
            DispatchQueue.main.async {
                guard let self, let settings else { return }
                self.observeRememberedApps(in: settings)
            }
        }
        refresh(remembered: identifiers)
    }

    isolated deinit {
        for observer in observers { notificationCenter?.removeObserver(observer) }
    }
}

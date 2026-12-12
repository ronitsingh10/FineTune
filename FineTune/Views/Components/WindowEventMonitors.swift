import AppKit

/// Owns the registrations for one popup or editor. AppKit monitor removal
/// always runs on the main actor, including when the owner is dropped off-main.
@MainActor
final class WindowEventMonitors {
    // The tokens are opaque. The only cross-thread transfer is the final
    // snapshot from deinit to the main queue; it is never used off-main.
    private struct Tokens: @unchecked Sendable {
        var local: Any?
        var global: Any?
        var deactivation: NSObjectProtocol?

        var isEmpty: Bool { local == nil && global == nil && deactivation == nil }

        @MainActor
        func remove() {
            if let local { NSEvent.removeMonitor(local) }
            if let global { NSEvent.removeMonitor(global) }
            if let deactivation { NotificationCenter.default.removeObserver(deactivation) }
        }
    }

    // Main-actor state while this owner is alive. Deinit has exclusive access.
    private nonisolated(unsafe) var tokens = Tokens()

    var local: Any? {
        get { tokens.local }
        set { tokens.local = newValue }
    }

    var global: Any? {
        get { tokens.global }
        set { tokens.global = newValue }
    }

    var deactivation: NSObjectProtocol? {
        get { tokens.deactivation }
        set { tokens.deactivation = newValue }
    }

    func removeAll() {
        let registered = tokens
        tokens = Tokens()
        registered.remove()
    }

    deinit {
        let registered = tokens
        guard !registered.isEmpty else { return }
        if Thread.isMainThread {
            MainActor.assumeIsolated { registered.remove() }
        } else {
            DispatchQueue.main.async { registered.remove() }
        }
    }
}

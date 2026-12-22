import Testing
@testable import FineTune

@Suite("AudioProcessMonitor")
@MainActor
struct AudioProcessMonitorTests {
    @Test("Filter MediaRemoteUIService even when its display name is invisible")
    func mediaRemoteUIService() {
        #expect(AudioProcessMonitor.isSystemDaemon(bundleID: "com.apple.MediaRemoteUIService", name: "\u{200E}"))
    }

    @Test("Match daemon prefixes regardless of case", arguments: [
        "com.apple.mediaremoted", "com.apple.CoreSpeech", "com.apple.UserNotifications",
        "com.apple.FrontBoardServices", "com.apple.SpeechRecognitionCore"
    ])
    func daemonPrefixes(bundleID: String) {
        #expect(AudioProcessMonitor.isSystemDaemon(bundleID: bundleID, name: "Service"))
    }

    @Test("Keep user apps visible and preserve the process name fallback")
    func otherProcesses() {
        #expect(!AudioProcessMonitor.isSystemDaemon(bundleID: "com.apple.Music", name: "Music"))
        #expect(!AudioProcessMonitor.isSystemDaemon(bundleID: "org.example.MediaRemoteUIService", name: "\u{200E}"))
        #expect(AudioProcessMonitor.isSystemDaemon(bundleID: nil, name: "CoreAudioD"))
    }
}

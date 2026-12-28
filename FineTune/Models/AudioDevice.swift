// FineTune/Models/AudioDevice.swift
import AppKit
import AudioToolbox

struct AudioDevice: Identifiable, Hashable {
    let id: AudioDeviceID
    let uid: String
    let name: String
    let icon: NSImage?
    let supportsAutoEQ: Bool

    /// The user-chosen name when one exists, otherwise the system name.
    func displayName(overrides: [String: String]) -> String {
        overrides[uid] ?? name
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(uid)
    }

    static func == (lhs: AudioDevice, rhs: AudioDevice) -> Bool {
        lhs.uid == rhs.uid
    }
}

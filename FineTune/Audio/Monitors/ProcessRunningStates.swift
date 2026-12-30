// FineTune/Audio/Monitors/ProcessRunningStates.swift
import AudioToolbox

/// Remembered `kAudioProcessPropertyIsRunning` values, one per Core Audio process object.
///
/// Reading the property is a synchronous round-trip to coreaudiod that can take several
/// milliseconds, so reading it for every process costs hundreds of milliseconds. UI and tap
/// code must use these values instead of the property itself.
nonisolated struct ProcessRunningStates: Equatable {
    private(set) var running: Set<AudioObjectID> = []
    /// Bumped by every notification, so a slower full re-read can tell that it is outdated.
    private(set) var revision: UInt64 = 0

    func isRunning(anyOf objectIDs: [AudioObjectID]) -> Bool {
        objectIDs.contains { running.contains($0) }
    }

    mutating func record(_ objectID: AudioObjectID, isRunning: Bool) {
        revision &+= 1
        if isRunning {
            running.insert(objectID)
        } else {
            running.remove(objectID)
        }
    }

    /// Applies a full re-read of `objectIDs`. Returns `false`, changing nothing, when a
    /// notification arrived after the re-read began: its value is newer.
    @discardableResult
    mutating func apply(
        running newRunning: Set<AudioObjectID>,
        ifStillAt startRevision: UInt64
    ) -> Bool {
        guard revision == startRevision else { return false }
        running = newRunning
        return true
    }
}

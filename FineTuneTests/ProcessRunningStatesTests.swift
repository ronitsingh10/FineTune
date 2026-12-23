// FineTuneTests/ProcessRunningStatesTests.swift
import Testing
import AudioToolbox
@testable import FineTune

@Suite("ProcessRunningStates")
struct ProcessRunningStatesTests {
    @Test("An app is running when any of its processes is")
    func anyProcessCounts() {
        var states = ProcessRunningStates()
        states.record(2, isRunning: true)
        #expect(states.isRunning(anyOf: [1, 2]))
        #expect(!states.isRunning(anyOf: [1, 3]))
        #expect(!states.isRunning(anyOf: []))

        states.record(2, isRunning: false)
        #expect(!states.isRunning(anyOf: [1, 2]))
    }

    @Test("A full re-read corrects a missed notification")
    func rereadCorrects() {
        var states = ProcessRunningStates()
        states.record(1, isRunning: true)
        let applied = states.apply(running: [2], ifStillAt: states.revision)
        #expect(applied)
        #expect(states.running == [2])
    }

    @Test("A re-read that a notification overtook is ignored")
    func staleRereadIgnored() {
        var states = ProcessRunningStates()
        let start = states.revision
        states.record(1, isRunning: true)
        let applied = states.apply(running: [], ifStillAt: start)
        #expect(!applied)
        #expect(states.running == [1])
    }
}

import Darwin
import Foundation
import Testing
@testable import FineTune

@Suite("ProcessOwner")
struct ProcessOwnerTests {
    private static let me: uid_t = 501

    private func isOther(effective: uid_t, real: uid_t, currentUID: uid_t = Self.me) -> Bool {
        ProcessOwner(effectiveUID: effective, realUID: real).isOtherLoginAccount(currentUID: currentUID)
    }

    // MARK: - Classification

    @Test("Own processes are kept")
    func ownProcess() {
        #expect(!isOther(effective: 501, real: 501))
    }

    @Test("Another login account's processes are excluded")
    func otherAccount() {
        #expect(isOther(effective: 502, real: 502))
    }

    @Test("Exclusion works in both directions between two accounts")
    func symmetric() {
        #expect(isOther(effective: 501, real: 501, currentUID: 502))
        #expect(!isOther(effective: 502, real: 502, currentUID: 502))
    }

    @Test("Guest account processes are excluded despite the sub-500 UID")
    func guestAccount() {
        #expect(isOther(effective: 201, real: 201))
        #expect(!isOther(effective: 201, real: 201, currentUID: 201))
    }

    @Test("Shared system daemons are kept", arguments: [uid_t(0), 202, 294])
    func systemDaemon(uid: uid_t) {
        #expect(!isOther(effective: uid, real: uid))
    }

    @Test("Setuid-root apps follow the user who launched them")
    func setuidRoot() {
        #expect(!isOther(effective: 0, real: 501))
        #expect(isOther(effective: 0, real: 502))
    }

    @Test("Root-launched processes follow the user they run as")
    func launchedByRoot() {
        #expect(!isOther(effective: 501, real: 0))
        #expect(isOther(effective: 502, real: 0))
    }

    // MARK: - Lookup

    @Test("Lookup reads this process's own UIDs")
    func lookupSelf() {
        #expect(ProcessOwner.lookup(pid: getpid()) == ProcessOwner(effectiveUID: geteuid(), realUID: getuid()))
    }

    @Test("Lookup can read a process owned by another user")
    func lookupLaunchd() {
        #expect(ProcessOwner.lookup(pid: 1) == ProcessOwner(effectiveUID: 0, realUID: 0))
    }

    @Test("Lookup returns nil for invalid PIDs", arguments: [pid_t(0), -1, .max])
    func lookupInvalid(pid: pid_t) {
        #expect(ProcessOwner.lookup(pid: pid) == nil)
    }
}

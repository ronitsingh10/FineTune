// FineTune/Utilities/ProcessOwner.swift
import Darwin

/// The user IDs a process runs under, used to tell this account's apps apart
/// from those of other accounts logged in through fast user switching.
struct ProcessOwner: Equatable {
    let effectiveUID: uid_t
    let realUID: uid_t

    /// Returns the owner of a PID, or nil when the PID is invalid or the lookup fails.
    static func lookup(pid: pid_t) -> ProcessOwner? {
        guard pid > 0 else { return nil }

        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.size
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]

        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0 else { return nil }

        // `sysctl` zeroes `size` when the PID is not found.
        guard size > 0 else { return nil }

        return ProcessOwner(
            effectiveUID: info.kp_eproc.e_ucred.cr_uid,
            realUID: info.kp_eproc.e_pcred.p_ruid
        )
    }

    /// True when the process belongs to a login account other than `currentUID`.
    ///
    /// System daemons (root and role accounts) serve every account, so they don't count.
    /// Both IDs are checked because setuid apps run as root but keep the launching
    /// user as their real UID.
    func isOtherLoginAccount(currentUID: uid_t = getuid()) -> Bool {
        guard effectiveUID != currentUID, realUID != currentUID else { return false }
        return Self.isLoginAccount(effectiveUID) || Self.isLoginAccount(realUID)
    }

    /// macOS numbers regular accounts from 500 up; the built-in Guest account is 201.
    private static func isLoginAccount(_ uid: uid_t) -> Bool {
        uid >= 500 || uid == 201
    }
}

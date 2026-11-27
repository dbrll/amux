import Darwin

public enum ForegroundTerminal {
    public static func ownsInput(_ fd: Int32 = STDIN_FILENO) -> Bool {
        let foreground = tcgetpgrp(fd)
        return foreground > 0 && foreground == getpgrp()
    }

    /// A suspended, background, dead, or detached process cannot reserve a tab.
    /// Query the kernel rather than relying on heartbeat age or PID existence.
    public static func isActive(pid: Int32, executable: String? = nil, observedAt: Double? = nil) -> Bool {
        guard pid > 1 else { return false }
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.size
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, u_int(mib.count), &info, &size, nil, 0) == 0,
              size == MemoryLayout<kinfo_proc>.size, info.kp_proc.p_pid == pid else { return false }
        if let observedAt {
            let start = info.kp_proc.p_un.__p_starttime
            let startedAt = Double(start.tv_sec) + Double(start.tv_usec) / 1_000_000
            guard startedAt <= observedAt else { return false } // PID reused since registration.
        }
        if let executable {
            let name = withUnsafeBytes(of: info.kp_proc.p_comm) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
            guard name == executable else { return false }
        }
        let state = Int32(info.kp_proc.p_stat)
        return state != SSTOP && state != SZOMB && info.kp_eproc.e_tpgid > 0 && info.kp_eproc.e_pgid == info.kp_eproc.e_tpgid
    }
}

public enum ProcessLookup {
    /// Current directory of a process, which may differ from its session's.
    public static func directory(of pid: Int32) -> String? {
        var info = proc_vnodepathinfo()
        let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, size) == size else { return nil }
        let path = withUnsafeBytes(of: info.pvi_cdir.vip_path) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        return path.isEmpty ? nil : path
    }

    /// Parent PID and short command name (p_comm, at most 16 bytes) of a live process.
    public static func parent(of pid: Int32) -> (ppid: Int32, name: String)? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.size
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, u_int(mib.count), &info, &size, nil, 0) == 0,
              size == MemoryLayout<kinfo_proc>.size, info.kp_proc.p_pid == pid else { return nil }
        let name = withUnsafeBytes(of: info.kp_proc.p_comm) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        return (info.kp_eproc.e_ppid, name)
    }

    /// Start time of a live process, in seconds since 1970: with the PID, identifies it uniquely.
    /// Nil for a zombie, which has exited but not yet been reaped.
    public static func startTime(of pid: Int32) -> Double? {
        guard pid > 1 else { return nil }
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.size
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, u_int(mib.count), &info, &size, nil, 0) == 0,
              size == MemoryLayout<kinfo_proc>.size, info.kp_proc.p_pid == pid,
              Int32(info.kp_proc.p_stat) != SZOMB else { return nil }
        let start = info.kp_proc.p_un.__p_starttime
        return Double(start.tv_sec) + Double(start.tv_usec) / 1_000_000
    }

    /// The nearest ancestor (self excluded) whose command name is `name`.
    public static func ancestor(named name: String, of pid: Int32 = getpid(),
                                lookup: (Int32) -> (ppid: Int32, name: String)? = parent(of:)) -> Int32? {
        var current = lookup(pid)?.ppid ?? 0
        for _ in 0..<20 where current > 1 {
            guard let row = lookup(current) else { return nil }
            if row.name == name { return current }
            current = row.ppid
        }
        return nil
    }
}

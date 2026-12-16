import Darwin
import Foundation

/// Process facts read through `sysctl`/libproc.
enum ProcessInfoReader {
    /// Start time in microseconds since 1970, or nil when no such process.
    static func startTime(of pid: pid_t) -> UInt64? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0 else { return nil }
        let time = info.kp_proc.p_un.__p_starttime
        return UInt64(time.tv_sec) * 1_000_000 + UInt64(time.tv_usec)
    }

    static func allProcessIDs() -> [pid_t] {
        let estimated = max(Int(proc_listallpids(nil, 0)), 0)
        guard estimated > 0 else { return [] }
        var pids = [pid_t](repeating: 0, count: estimated + 64)
        let actual = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.stride))
        guard actual > 0 else { return [] }
        return Array(pids.prefix(min(Int(actual), pids.count)))
    }

    static func executablePath(of pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        return String(cString: buffer)
    }
}

/// The helper's pid file: identity plus executable path, 0600.
public struct SessionHostPIDFile: Codable, Equatable, Sendable {
    public var identity: SessionHostIdentity
    public var executablePath: String?

    public static func read(_ paths: SessionHostPaths) -> SessionHostPIDFile? {
        guard let data = try? Data(contentsOf: paths.pidFileURL) else { return nil }
        return try? JSONDecoder().decode(SessionHostPIDFile.self, from: data)
    }

    func write(_ paths: SessionHostPaths) throws {
        try SecureFiles.writeAtomically(try JSONEncoder().encode(self), to: paths.pidFileURL)
    }

    /// True only when the recorded pid still runs and started at the
    /// recorded time, i.e. the pid was not recycled.
    public var isRunning: Bool {
        ProcessInfoReader.startTime(of: identity.pid) == identity.startTime
    }

    /// Sends `signal` to the recorded helper after verifying its identity.
    @discardableResult
    public func signalIfRunning(_ signal: Int32 = SIGTERM) -> Bool {
        guard identity.pid > 1, identity.pid != getpid(), isRunning else { return false }
        return kill(identity.pid, signal) == 0
    }
}

/// Signals every process in a shell's Unix session, the way mTerm's
/// `ProcessTreeTerminator` does: job-control groups change while commands
/// run, but the session ID stays tied to the PTY shell that created it.
enum UnixSessionTerminator {
    static func processes(inSession sessionID: pid_t) -> [pid_t] {
        guard sessionID > 1 else { return [] }
        let me = getpid()
        return ProcessInfoReader.allProcessIDs().filter {
            $0 > 1 && $0 != me && getsid($0) == sessionID
        }
    }

    static func signal(session sessionID: pid_t, _ signal: Int32) {
        guard sessionID > 1, sessionID != getsid(getpid()) else { return }
        let pids = processes(inSession: sessionID)
        // Groups first so commands forking during teardown cannot escape the
        // snapshot as easily, then each pid for unusual group layouts.
        let ownGroup = getpgrp()
        let groups = Set(pids.map(getpgid).filter { $0 > 1 && $0 != ownGroup })
        for group in groups {
            _ = kill(-group, signal)
        }
        for pid in pids {
            _ = kill(pid, signal)
        }
    }

    /// SIGTERM now, SIGKILL after `escalationDelay` for whatever remains.
    static func terminate(session sessionID: pid_t, escalationDelay: TimeInterval, queue: DispatchQueue) {
        signal(session: sessionID, SIGTERM)
        queue.asyncAfter(deadline: .now() + escalationDelay) {
            signal(session: sessionID, SIGKILL)
        }
    }
}

import Darwin
import Foundation

/// Forks a process on a new pseudo-terminal. `forkpty` gives the child its
/// own Unix session with the PTY as controlling terminal. Between fork and
/// exec the child only makes async-signal-safe calls on memory prepared
/// before the fork: it restores default signal handling (the helper's
/// dispositions and mask must not leak into shells) and closes every
/// descriptor above stderr, so no shell inherits a client socket or another
/// session's master.
enum PTYSpawner {
    struct Spawned {
        let pid: pid_t
        let masterFD: Int32
    }

    static func spawn(executable: String, argv: [String], environment: [String],
                      currentDirectory: String?, cols: Int, rows: Int,
                      pixelWidth: Int = 0, pixelHeight: Int = 0) throws -> Spawned {
        let cArgv = CStringArray(argv)
        let cEnv = CStringArray(environment)
        let cExecutable = strdup(executable)!
        let cDirectory = currentDirectory.map { strdup($0)! }
        defer {
            free(cExecutable)
            if let cDirectory { free(cDirectory) }
        }
        var size = winsize(ws_row: UInt16(clamping: max(rows, 1)), ws_col: UInt16(clamping: max(cols, 1)),
                           ws_xpixel: UInt16(clamping: max(pixelWidth, 0)),
                           ws_ypixel: UInt16(clamping: max(pixelHeight, 0)))
        var limit = rlimit()
        let maxDescriptor: Int32 = getrlimit(RLIMIT_NOFILE, &limit) == 0
            ? Int32(clamping: min(limit.rlim_cur, 65_536)) : 4_096

        var master: Int32 = -1
        let pid = forkpty(&master, nil, nil, &size)
        if pid < 0 {
            throw UnixSocket.posixError("forkpty")
        }
        if pid == 0 {
            var action = sigaction()
            action.__sigaction_u.__sa_handler = SIG_DFL
            action.sa_mask = 0
            action.sa_flags = 0
            var signalNumber: Int32 = 1
            while signalNumber < NSIG {
                if signalNumber != SIGKILL && signalNumber != SIGSTOP {
                    sigaction(signalNumber, &action, nil)
                }
                signalNumber += 1
            }
            var emptyMask: sigset_t = 0
            sigprocmask(SIG_SETMASK, &emptyMask, nil)
            var descriptor: Int32 = 3
            while descriptor < maxDescriptor {
                close(descriptor)
                descriptor += 1
            }
            if let cDirectory {
                _ = chdir(cDirectory)
            }
            execve(cExecutable, cArgv.pointer, cEnv.pointer)
            _exit(127)
        }
        UnixSocket.setCloseOnExec(master)
        withExtendedLifetime((cArgv, cEnv)) {}
        return Spawned(pid: pid, masterFD: master)
    }

    /// A NULL-terminated `char *[]` that outlives the fork.
    private final class CStringArray {
        let pointer: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>
        private let count: Int

        init(_ strings: [String]) {
            count = strings.count
            pointer = .allocate(capacity: strings.count + 1)
            for (index, string) in strings.enumerated() {
                pointer[index] = strdup(string)
            }
            pointer[strings.count] = nil
        }

        deinit {
            for index in 0..<count {
                free(pointer[index])
            }
            pointer.deallocate()
        }
    }
}

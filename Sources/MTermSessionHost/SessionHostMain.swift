import Darwin
import Foundation

/// Entry point of the `mterm-session-host` executable (and of the helper
/// app bundle's binary). Arguments: `--root <dir>` overrides the default
/// session-host directory.
public enum SessionHostMain {
    public static func run(arguments: [String] = CommandLine.arguments) -> Never {
        var paths = SessionHostPaths.default
        var index = 1
        while index < arguments.count {
            if arguments[index] == "--root", index + 1 < arguments.count {
                paths = SessionHostPaths(root: URL(fileURLWithPath: arguments[index + 1], isDirectory: true))
                index += 1
            }
            index += 1
        }
        // Belt and braces next to SO_NOSIGPIPE; PTYSpawner restores the
        // default in every shell.
        signal(SIGPIPE, SIG_IGN)

        let server = SessionHostServer(configuration: SessionHostServerConfiguration(paths: paths))
        server.onIdleExit = { exit(0) }
        do {
            try server.start()
        } catch let error as SessionHostError where error.code == .alreadyRunning {
            exit(0)
        } catch {
            FileHandle.standardError.write(Data("mterm-session-host: \(error)\n".utf8))
            exit(1)
        }

        signal(SIGTERM, SIG_IGN)
        let terminate = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        terminate.setEventHandler {
            server.stop()
            exit(0)
        }
        terminate.activate()
        withExtendedLifetime(terminate) {
            dispatchMain()
        }
    }
}

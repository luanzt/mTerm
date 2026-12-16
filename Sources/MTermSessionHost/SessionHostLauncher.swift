import Darwin
import Foundation
import Security

/// Result of `SessionHostLauncher.connectOrLaunch()`.
public enum SessionHostAvailability: Sendable {
    case connected(SessionHostClient)
    /// The app should keep using in-process PTYs.
    case unavailable(reason: String)
}

/// Allows at most `limit` launches per sliding `window`.
public struct RespawnThrottle: Sendable {
    public var limit: Int
    public var window: TimeInterval
    private var launches: [TimeInterval] = []

    public init(limit: Int = 5, window: TimeInterval = 60) {
        self.limit = limit
        self.window = window
    }

    /// Records a launch at `now` and returns true, or returns false without
    /// recording when the window is full.
    public mutating func recordLaunch(at now: TimeInterval) -> Bool {
        launches.removeAll { now - $0 >= window }
        guard launches.count < limit else { return false }
        launches.append(now)
        return true
    }
}

/// Finds a running helper or starts one.
///
/// - Bundle mode (packaged app): `Contents/Helpers/mTerm Sessions.app` is
///   cloned to `<root>/<cdhash>/app.noindex/`, stripped of quarantine,
///   checked against the running app's designated requirement, published
///   with one `rename`, and started by `launchctl bootstrap gui/<uid>` so it
///   survives the app and Sparkle updates. Copies no process uses are pruned.
/// - Development mode (`swift run`, tests): the `mterm-session-host`
///   executable next to the running binary is spawned in its own session.
/// - Otherwise, or for an ad-hoc signed app, or on any failure:
///   `.unavailable(reason)`.
public final class SessionHostLauncher: @unchecked Sendable {
    public enum Mode: Equatable, Sendable {
        case bundle(helperApp: URL)
        case development(executable: URL)
        case none
    }

    public struct Configuration: Sendable {
        public var paths: SessionHostPaths
        public var historyRoot: URL?
        public var clientName: String
        public var mode: Mode
        public var launchTimeout: TimeInterval
        /// Drives the respawn throttle.
        public var clock: any SessionHostClock
        public var launchdLabel: String

        public init(paths: SessionHostPaths = .default,
                    historyRoot: URL? = SessionHostPaths.defaultHistoryRoot,
                    clientName: String = "mTerm",
                    mode: Mode = SessionHostLauncher.detectMode(),
                    launchTimeout: TimeInterval = 10,
                    clock: any SessionHostClock = SystemSessionHostClock(),
                    launchdLabel: String = "com.luanzt.mterm.session-host") {
            self.paths = paths
            self.historyRoot = historyRoot
            self.clientName = clientName
            self.mode = mode
            self.launchTimeout = launchTimeout
            self.clock = clock
            self.launchdLabel = launchdLabel
        }
    }

    public static let helperBundleName = "mTerm Sessions.app"
    public static let executableName = "mterm-session-host"

    public let configuration: Configuration
    private let lock = NSLock()
    private var throttle: RespawnThrottle

    public init(configuration: Configuration, throttle: RespawnThrottle = RespawnThrottle()) {
        self.configuration = configuration
        self.throttle = throttle
    }

    /// Bundle mode inside an app bundle that ships the helper, development
    /// mode when the executable sits next to the running binary.
    public static func detectMode(bundle: Bundle = .main) -> Mode {
        let helper = bundle.bundleURL.appendingPathComponent("Contents/Helpers/\(helperBundleName)")
        if bundle.bundleURL.pathExtension == "app", FileManager.default.fileExists(atPath: helper.path) {
            return .bundle(helperApp: helper)
        }
        if let executable = bundle.executableURL?.resolvingSymlinksInPath() {
            let candidate = executable.deletingLastPathComponent().appendingPathComponent(executableName)
            if FileManager.default.isExecutableFile(atPath: candidate.path) {
                return .development(executable: candidate)
            }
        }
        return .none
    }

    /// Connects to the running helper, launching it when none answers.
    public func connectOrLaunch() async -> SessionHostAvailability {
        do {
            return .connected(try await connect())
        } catch let error as SessionHostError where error.code == .notRunning {
            // Launch below.
        } catch {
            return .unavailable(reason: "\(error)")
        }
        let allowed = lock.withLock { throttle.recordLaunch(at: configuration.clock.now()) }
        guard allowed else {
            return .unavailable(reason: "helper relaunched too often")
        }
        do {
            switch configuration.mode {
            case .none:
                return .unavailable(reason: "no session helper in this build")
            case .development(let executable):
                try launchDevelopment(executable)
            case .bundle(let helperApp):
                try launchBundle(helperApp)
            }
        } catch {
            return .unavailable(reason: "\(error)")
        }
        let deadline = Date().addingTimeInterval(configuration.launchTimeout)
        var lastError: Error = SessionHostError(.timeout, "helper did not start")
        while Date() < deadline {
            do {
                return .connected(try await connect())
            } catch let error as SessionHostError where error.code == .notRunning || error.code == .unauthorized {
                // Not listening yet, or the token is from the previous helper.
                lastError = error
            } catch {
                return .unavailable(reason: "\(error)")
            }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return .unavailable(reason: "\(lastError)")
    }

    private func connect() async throws -> SessionHostClient {
        try await SessionHostClient.connect(paths: configuration.paths,
                                            historyRoot: configuration.historyRoot,
                                            clientName: configuration.clientName)
    }

    // MARK: Development mode

    private static var reapers: [pid_t: DispatchSourceProcess] = [:]
    private static let reaperLock = NSLock()

    /// Spawns the executable detached in its own session, stdio on the log.
    func launchDevelopment(_ executable: URL) throws {
        try configuration.paths.prepareDirectories()
        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT
                                                    | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK))
        var allSignals = sigset_t()
        allSignals = ~0
        posix_spawnattr_setsigdefault(&attributes, &allSignals)
        var noSignals: sigset_t = 0
        posix_spawnattr_setsigmask(&attributes, &noSignals)

        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_addopen(&actions, 1, configuration.paths.logURL.path,
                                         O_WRONLY | O_CREAT | O_APPEND, 0o600)
        posix_spawn_file_actions_adddup2(&actions, 1, 2)

        let arguments = [executable.path, "--root", configuration.paths.root.path]
        var cArguments = arguments.map { strdup($0) } + [nil]
        defer { cArguments.forEach { free($0) } }
        var environment = ProcessInfo.processInfo.environment
        environment["MTERM_SESSION_HOST"] = "1"
        var cEnvironment = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { cEnvironment.forEach { free($0) } }

        var pid: pid_t = 0
        let result = posix_spawn(&pid, executable.path, &actions, &attributes, &cArguments, &cEnvironment)
        guard result == 0 else { throw UnixSocket.posixError("posix_spawn \(executable.path)", result) }
        // We are the parent until we exit: reap it so it never lingers as a zombie.
        let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .global(qos: .utility))
        source.setEventHandler {
            var status: Int32 = 0
            waitpid(pid, &status, WNOHANG)
            Self.reaperLock.withLock { Self.reapers[pid]?.cancel(); Self.reapers[pid] = nil }
        }
        Self.reaperLock.withLock { Self.reapers[pid] = source }
        source.activate()
    }

    // MARK: Bundle mode

    func launchBundle(_ helperApp: URL) throws {
        let requirement = try HelperCodeSigning.runningAppRequirement()
        let installed = try HelperInstaller.install(helperApp: helperApp, root: configuration.paths.root) {
            try HelperCodeSigning.validate($0, against: requirement)
        }
        HelperInstaller.prune(root: configuration.paths.root, keeping: installed.cdhashDirectory)
        try LaunchdJob.bootstrap(label: configuration.launchdLabel,
                                 program: installed.executable,
                                 arguments: ["--root", configuration.paths.root.path],
                                 paths: configuration.paths)
    }
}

enum HelperCodeSigning {
    /// The running app's designated requirement; fails for ad-hoc or
    /// unsigned builds, whose requirement (a cdhash) no helper copy matches.
    static func runningAppRequirement() throws -> SecRequirement {
        var code: SecCode?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code else {
            throw SessionHostError(.io, "cannot read the app's code signature")
        }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode else {
            throw SessionHostError(.io, "cannot read the app's static code")
        }
        return try designatedRequirement(of: staticCode)
    }

    static func designatedRequirement(ofBundle url: URL) throws -> SecRequirement {
        try designatedRequirement(of: staticCode(url))
    }

    /// Certificate-signed code's designated requirement; throws for ad-hoc
    /// (including linker-signed) and unsigned code.
    static func designatedRequirement(of staticCode: SecStaticCode) throws -> SecRequirement {
        var information: CFDictionary?
        guard SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation),
                                            &information) == errSecSuccess,
              let info = information as? [String: Any] else {
            throw SessionHostError(.io, "cannot read signing information")
        }
        let flags = (info[kSecCodeInfoFlags as String] as? NSNumber)?.uint32Value ?? 0
        let adHoc: UInt32 = 0x0002 // kSecCodeSignatureAdhoc
        guard flags & adHoc == 0, info[kSecCodeInfoCertificates as String] != nil else {
            throw SessionHostError(.io, "ad-hoc signed or unsigned code")
        }
        var requirement: SecRequirement?
        guard SecCodeCopyDesignatedRequirement(staticCode, [], &requirement) == errSecSuccess,
              let requirement else {
            throw SessionHostError(.io, "no designated requirement")
        }
        return requirement
    }

    static func cdhash(of bundle: URL) throws -> String {
        let code = try staticCode(bundle)
        var information: CFDictionary?
        guard SecCodeCopySigningInformation(code, [], &information) == errSecSuccess,
              let info = information as? [String: Any],
              let unique = info[kSecCodeInfoUnique as String] as? Data else {
            throw SessionHostError(.io, "the helper bundle is not signed")
        }
        return unique.map { String(format: "%02x", $0) }.joined()
    }

    static func validate(_ bundle: URL, against requirement: SecRequirement) throws {
        let code = try staticCode(bundle)
        let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSStrictValidate
                               | kSecCSCheckNestedCode)
        let status = SecStaticCodeCheckValidity(code, flags, requirement)
        guard status == errSecSuccess else {
            throw SessionHostError(.io, "helper copy fails the app's designated requirement (OSStatus \(status))")
        }
    }

    private static func staticCode(_ bundle: URL) throws -> SecStaticCode {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(bundle as CFURL, [], &code) == errSecSuccess, let code else {
            throw SessionHostError(.io, "cannot open \(bundle.path) as code")
        }
        return code
    }
}

enum HelperInstaller {
    struct Installed {
        let cdhashDirectory: URL
        let app: URL
        let executable: URL
    }

    /// Clones the helper to `<root>/<cdhash>/app.noindex/<name>.app` once,
    /// publishing the directory with a single `rename`. `validate` must
    /// throw unless the copy satisfies the running app's designated
    /// requirement; an existing copy is re-validated before reuse.
    static func install(helperApp: URL, root: URL, validate: (URL) throws -> Void) throws -> Installed {
        let cdhash = try HelperCodeSigning.cdhash(of: helperApp)
        let target = root.appendingPathComponent(cdhash, isDirectory: true)
        // Read from the shipped bundle: the copy may not exist yet, and
        // `Bundle(url:)` returns nil for a missing path.
        let executableName = Bundle(url: helperApp)?.executableURL?.lastPathComponent
            ?? (helperApp.lastPathComponent as NSString).deletingPathExtension
        let installed = paths(target, appName: helperApp.lastPathComponent, executableName: executableName)
        if FileManager.default.fileExists(atPath: installed.app.path) {
            if (try? validate(installed.app)) != nil {
                return installed
            }
            try? FileManager.default.removeItem(at: target)
        }
        let staging = root.appendingPathComponent(".staging-\(UUID().uuidString)", isDirectory: true)
        let staged = paths(staging, appName: helperApp.lastPathComponent, executableName: executableName)
        do {
            try FileManager.default.createDirectory(at: staged.app.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            if clonefile(helperApp.path, staged.app.path, UInt32(CLONE_NOFOLLOW)) != 0 {
                try FileManager.default.copyItem(at: helperApp, to: staged.app)
            }
            stripQuarantine(staged.app)
            try validate(staged.app)
            if rename(staging.path, target.path) != 0 {
                // Another launcher published the same cdhash first.
                guard errno == EEXIST || errno == ENOTEMPTY,
                      FileManager.default.fileExists(atPath: installed.app.path) else {
                    throw UnixSocket.posixError("rename \(staging.path)")
                }
                try? FileManager.default.removeItem(at: staging)
            }
        } catch {
            try? FileManager.default.removeItem(at: staging)
            throw error
        }
        return installed
    }

    private static func paths(_ directory: URL, appName: String, executableName: String) -> Installed {
        let app = directory.appendingPathComponent("app.noindex", isDirectory: true)
            .appendingPathComponent(appName, isDirectory: true)
        return Installed(cdhashDirectory: directory, app: app,
                         executable: app.appendingPathComponent("Contents/MacOS/\(executableName)"))
    }

    /// A launchd-started binary has no "Open Anyway" path, so the copy must
    /// not carry the DMG's quarantine attribute.
    static func stripQuarantine(_ url: URL) {
        removexattr(url.path, "com.apple.quarantine", XATTR_NOFOLLOW)
        guard let enumerator = FileManager.default.enumerator(atPath: url.path) else { return }
        for case let relative as String in enumerator {
            removexattr(url.appendingPathComponent(relative).path, "com.apple.quarantine", XATTR_NOFOLLOW)
        }
    }

    /// Removes other cdhash copies whose executables no process runs.
    static func prune(root: URL, keeping: URL) {
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: root, includingPropertiesForKeys: nil) else { return }
        let running = Set(ProcessInfoReader.allProcessIDs().compactMap(ProcessInfoReader.executablePath(of:)))
        for entry in entries where entry.standardizedFileURL != keeping.standardizedFileURL {
            let name = entry.lastPathComponent
            let isCopy = name.count >= 40 && name.allSatisfy(\.isHexDigit)
            let isStaleStaging = name.hasPrefix(".staging-")
            guard isCopy || isStaleStaging else { continue }
            let prefix = entry.standardizedFileURL.path + "/"
            if running.contains(where: { $0.hasPrefix(prefix) }) { continue }
            try? FileManager.default.removeItem(at: entry)
        }
    }
}

enum LaunchdJob {
    /// Boots a non-persistent job in the user's GUI domain from a 0600 temp
    /// plist. A loaded job with the same label whose process is gone is
    /// booted out first (KeepAlive=false jobs stay loaded after exit).
    static func bootstrap(label: String, program: URL, arguments: [String], paths: SessionHostPaths) throws {
        let domain = "gui/\(getuid())"
        if SessionHostPIDFile.read(paths)?.isRunning != true {
            _ = try? run(["bootout", "\(domain)/\(label)"])
        }
        let plist: [String: Any] = [
            "Label": label,
            "ProgramArguments": [program.path] + arguments,
            "RunAtLoad": true,
            "KeepAlive": false,
            "AbandonProcessGroup": true,
            "AssociatedBundleIdentifiers": ["com.luanzt.mterm"],
            "StandardOutPath": paths.logURL.path,
            "StandardErrorPath": paths.logURL.path,
            "ProcessType": "Interactive",
        ]
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        let plistURL = paths.root.appendingPathComponent("launch-\(UUID().uuidString).plist")
        try SecureFiles.writeAtomically(data, to: plistURL)
        defer { unlink(plistURL.path) }
        let status = try run(["bootstrap", domain, plistURL.path])
        guard status == 0 else {
            throw SessionHostError(.io, "launchctl bootstrap exited with \(status)")
        }
    }

    private static func run(_ arguments: [String]) throws -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        return process.terminationStatus
    }
}

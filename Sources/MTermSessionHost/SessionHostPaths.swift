import Darwin
import Foundation

/// File locations shared by the helper and its clients.
///
/// Everything lives in a 0700 directory (default
/// `~/Library/Application Support/mTerm/session-host`). The socket moves to a
/// short per-uid directory under `/tmp` when its path would not fit in
/// `sun_path`; that directory is keyed by a hash of the root so separate roots
/// (tests, other users) never share a socket.
public struct SessionHostPaths: Equatable, Sendable {
    public let root: URL

    public init(root: URL) {
        self.root = root.standardizedFileURL
    }

    public static func applicationSupportDirectory() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("mTerm", isDirectory: true)
    }

    /// `~/Library/Application Support/mTerm/session-host`.
    public static var `default`: SessionHostPaths {
        SessionHostPaths(root: applicationSupportDirectory().appendingPathComponent("session-host", isDirectory: true))
    }

    /// The Tier B checkpoint root the helper seeds from after a client crash.
    public static var defaultHistoryRoot: URL {
        applicationSupportDirectory().appendingPathComponent("terminal-history", isDirectory: true)
    }

    public var tokenURL: URL { root.appendingPathComponent("token") }
    public var lockURL: URL { root.appendingPathComponent("host.lock") }
    public var pidFileURL: URL { root.appendingPathComponent("host.pid") }
    public var logURL: URL { root.appendingPathComponent("host.log") }

    var primarySocketPath: String {
        root.appendingPathComponent(SessionHostProtocol.socketName).path
    }

    var fallbackDirectory: String {
        "/tmp/mterm-sh-\(geteuid())/\(Self.fnv1a(root.path))"
    }

    public var usesFallbackSocketDirectory: Bool {
        primarySocketPath.utf8.count > UnixSocket.maxPathLength
    }

    public var socketPath: String {
        usesFallbackSocketDirectory
            ? fallbackDirectory + "/" + SessionHostProtocol.socketName
            : primarySocketPath
    }

    static func fnv1a(_ text: String) -> String {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in text.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01b3
        }
        return String(hash, radix: 16)
    }

    /// Creates the root (and the socket fallback directory when needed) with
    /// mode 0700, refusing directories owned by another user.
    func prepareDirectories() throws {
        try SecureFiles.ensurePrivateDirectory(root.path)
        if usesFallbackSocketDirectory {
            let parent = (fallbackDirectory as NSString).deletingLastPathComponent
            try SecureFiles.ensurePrivateDirectory(parent, createIntermediates: false)
            try SecureFiles.ensurePrivateDirectory(fallbackDirectory, createIntermediates: false)
        }
    }

    /// Client side of `prepareDirectories`, without creating or fixing
    /// anything: every directory on the way to the socket that the helper
    /// creates must be a real directory (not a symlink) owned by this user
    /// with mode 0700. Another local user could otherwise pre-create the
    /// shared `/tmp` fallback and receive the token, every spawn's
    /// environment, and hand back descriptors of its own. A missing
    /// directory means no helper runs yet (`.notRunning`).
    func verifySocketDirectories() throws {
        var directories = [root.path]
        if usesFallbackSocketDirectory {
            directories = [(fallbackDirectory as NSString).deletingLastPathComponent, fallbackDirectory]
        }
        for path in directories {
            try SecureFiles.verifyPrivateDirectory(path)
        }
    }

    /// The token clients present in hello: 32 random bytes in a 0600 file.
    func readToken() throws -> [UInt8] {
        let data = try Data(contentsOf: tokenURL)
        guard data.count == 32 else {
            throw SessionHostError(.unauthorized, "token file has \(data.count) bytes")
        }
        return [UInt8](data)
    }

    func writeNewToken() throws -> [UInt8] {
        var token = [UInt8](repeating: 0, count: 32)
        arc4random_buf(&token, token.count)
        try SecureFiles.writeAtomically(Data(token), to: tokenURL)
        return token
    }
}

enum SecureFiles {
    static func ensurePrivateDirectory(_ path: String, createIntermediates: Bool = true) throws {
        if createIntermediates {
            let parent = (path as NSString).deletingLastPathComponent
            try FileManager.default.createDirectory(atPath: parent, withIntermediateDirectories: true)
        }
        if mkdir(path, 0o700) != 0 && errno != EEXIST {
            throw UnixSocket.posixError("mkdir \(path)")
        }
        var info = stat()
        guard lstat(path, &info) == 0 else { throw UnixSocket.posixError("stat \(path)") }
        guard info.st_mode & S_IFMT == S_IFDIR, info.st_uid == geteuid() else {
            throw SessionHostError(.io, "\(path) is not a directory owned by this user")
        }
        if info.st_mode & 0o777 != 0o700 {
            guard chmod(path, 0o700) == 0 else { throw UnixSocket.posixError("chmod \(path)") }
        }
    }

    static func verifyPrivateDirectory(_ path: String) throws {
        var info = stat()
        guard lstat(path, &info) == 0 else {
            if errno == ENOENT {
                throw SessionHostError(.notRunning, "\(path) does not exist")
            }
            throw UnixSocket.posixError("stat \(path)")
        }
        guard info.st_mode & S_IFMT == S_IFDIR, info.st_uid == geteuid(), info.st_mode & 0o777 == 0o700 else {
            throw SessionHostError(.unauthorized, "\(path) is not a private directory owned by this user")
        }
    }

    /// Writes through a 0600 temp file and `rename`, so readers never see a
    /// partial file and the final file is never world-readable.
    static func writeAtomically(_ data: Data, to url: URL) throws {
        let temp = url.deletingLastPathComponent()
            .appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString)")
        let fd = open(temp.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw UnixSocket.posixError("open \(temp.path)") }
        var ok = true
        data.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let written = write(fd, raw.baseAddress! + offset, raw.count - offset)
                if written < 0 {
                    if errno == EINTR { continue }
                    ok = false
                    return
                }
                offset += written
            }
        }
        close(fd)
        guard ok, rename(temp.path, url.path) == 0 else {
            let error = UnixSocket.posixError("write \(url.path)")
            unlink(temp.path)
            throw error
        }
    }
}

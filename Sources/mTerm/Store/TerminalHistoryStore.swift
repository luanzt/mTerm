import Foundation

/// Private on-disk terminal history for cold scrollback restore.
///
/// Layout (shared with the session helper's crash recovery):
///
///     <root>/                         0700, excluded from backup
///       <session-uuid-lowercase>/     0700
///         meta.json                   0600
///         checkpoint.ansi             0600
///
/// `checkpoint.ansi` is the ANSI text of a session's normal buffer (scrollback
/// tail + screen, SGR, no cursor or mode state, trailing blank rows trimmed).
/// Both files are written to a private temporary file and renamed into place,
/// so a failed write leaves the previous checkpoint readable. Scrollback can
/// contain secrets, so modes are set explicitly instead of relying on the
/// umask, which leaves `Data.write(options: .atomic)` files world-readable.
///
/// Every mutation runs on one serial utility queue: a delete after a queued
/// write always wins, and there is never more than one write in flight.
final class TerminalHistoryStore: @unchecked Sendable {
    enum Reason: String, Codable {
        /// The shell returned to its prompt after a command.
        case idle
        /// Output went quiet, or kept streaming past the maximum interval.
        case periodic
        /// mTerm was hidden or resigned active.
        case background
        /// Taken when an agent TUI started; frozen until the shell is idle.
        case preAgent
        /// The pane's shell exited on its own.
        case exit
        /// Final checkpoint while mTerm quits.
        case quit
    }

    struct Meta: Codable, Equatable {
        static let currentSchemaVersion = 1

        var schemaVersion: Int
        var sessionID: UUID
        var cols: Int
        var rows: Int
        var lineCount: Int
        var cwd: String?
        var startedAt: Date?
        var checkpointedAt: Date
        var reason: Reason
        var generation: Int
        var appVersion: String?
        /// Nil while the session may be restored; set once it ended on purpose.
        /// Always written, as `null` while restorable.
        var endedAt: Date?

        private enum CodingKeys: String, CodingKey {
            case schemaVersion, sessionID, cols, rows, lineCount, cwd, startedAt
            case checkpointedAt, reason, generation, appVersion, endedAt
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(schemaVersion, forKey: .schemaVersion)
            try container.encode(sessionID, forKey: .sessionID)
            try container.encode(cols, forKey: .cols)
            try container.encode(rows, forKey: .rows)
            try container.encode(lineCount, forKey: .lineCount)
            try container.encodeIfPresent(cwd, forKey: .cwd)
            try container.encodeIfPresent(startedAt, forKey: .startedAt)
            try container.encode(checkpointedAt, forKey: .checkpointedAt)
            try container.encode(reason, forKey: .reason)
            try container.encode(generation, forKey: .generation)
            try container.encodeIfPresent(appVersion, forKey: .appVersion)
            try container.encode(endedAt, forKey: .endedAt)
        }
    }

    struct Checkpoint: Equatable {
        var ansi: Data
        var meta: Meta
    }

    static let metaFileName = "meta.json"
    static let checkpointFileName = "checkpoint.ansi"

    static var defaultRootURL: URL {
        let applicationSupport = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        return applicationSupport
            .appendingPathComponent("mTerm", isDirectory: true)
            .appendingPathComponent("terminal-history", isDirectory: true)
    }

    let rootURL: URL
    private let queue = DispatchQueue(label: "com.luanzt.mterm.terminal-history", qos: .utility)

    init(rootURL: URL = TerminalHistoryStore.defaultRootURL) {
        self.rootURL = rootURL
    }

    func directory(for sessionID: UUID) -> URL {
        rootURL.appendingPathComponent(sessionID.uuidString.lowercased(), isDirectory: true)
    }

    // MARK: Writing

    /// Queues a checkpoint write; returns immediately.
    func save(_ checkpoint: Checkpoint) {
        queue.async { [self] in
            try? write(checkpoint)
        }
    }

    /// Writes checkpoints before returning, after every queued mutation.
    func saveSynchronously(_ checkpoints: [Checkpoint]) {
        queue.sync {
            for checkpoint in checkpoints {
                try? write(checkpoint)
            }
        }
    }

    /// Removes one session's history (the session was closed). Later saves
    /// for that session are dropped: a capture already in flight when the
    /// session closed must not recreate its directory.
    func delete(_ sessionID: UUID) {
        let directory = directory(for: sessionID)
        queue.async { [self] in
            deletedSessionIDs.insert(sessionID)
            try? FileManager.default.removeItem(at: directory)
        }
    }

    /// Removes history directories of sessions that no longer exist. Call only
    /// after the workspace snapshot loaded (or there was none): an unreadable
    /// snapshot still names sessions this cannot see.
    func prune(keeping sessionIDs: Set<UUID>) {
        let root = rootURL
        queue.async {
            let manager = FileManager.default
            guard let entries = try? manager.contentsOfDirectory(
                at: root,
                includingPropertiesForKeys: nil) else { return }
            for entry in entries {
                guard let id = UUID(uuidString: entry.lastPathComponent),
                      entry.lastPathComponent == id.uuidString.lowercased(),
                      !sessionIDs.contains(id) else { continue }
                try? manager.removeItem(at: entry)
            }
        }
    }

    /// Removes all saved scrollback before returning.
    func purgeAll() {
        let root = rootURL
        queue.sync {
            try? FileManager.default.removeItem(at: root)
        }
    }

    /// Blocks until every queued mutation finished.
    func waitUntilIdle() {
        queue.sync {}
    }

    // MARK: Reading

    /// The checkpoint to seed a restored session with, or nil when there is
    /// none, it is unreadable, or the session was ended on purpose.
    func restorableCheckpoint(for sessionID: UUID) -> Checkpoint? {
        queue.sync {
            guard let meta = readRestorableMeta(for: sessionID),
                  let ansi = try? Data(contentsOf: directory(for: sessionID)
                      .appendingPathComponent(Self.checkpointFileName)),
                  !ansi.isEmpty else {
                return nil
            }
            return Checkpoint(ansi: ansi, meta: meta)
        }
    }

    /// The `meta.json` of a restorable checkpoint, without reading the
    /// (possibly multi-megabyte) checkpoint itself.
    func restorableMeta(for sessionID: UUID) -> Meta? {
        queue.sync {
            guard let meta = readRestorableMeta(for: sessionID) else { return nil }
            let checkpoint = directory(for: sessionID).appendingPathComponent(Self.checkpointFileName)
            var info = stat()
            guard stat(checkpoint.path, &info) == 0, info.st_size > 0 else { return nil }
            return meta
        }
    }

    /// Runs on `queue`.
    private func readRestorableMeta(for sessionID: UUID) -> Meta? {
        let url = directory(for: sessionID).appendingPathComponent(Self.metaFileName)
        guard let data = try? Data(contentsOf: url),
              let meta = try? Self.decoder.decode(Meta.self, from: data),
              meta.schemaVersion == Meta.currentSchemaVersion,
              meta.sessionID == sessionID,
              meta.endedAt == nil else {
            return nil
        }
        return meta
    }

    // MARK: Private

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }()

    private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()

    private var didPrepareRoot = false
    /// Sessions closed during this run; only touched on `queue`.
    private var deletedSessionIDs: Set<UUID> = []

    /// Runs on `queue`.
    private func write(_ checkpoint: Checkpoint) throws {
        guard !deletedSessionIDs.contains(checkpoint.meta.sessionID) else { return }
        try prepareRoot()
        let directory = directory(for: checkpoint.meta.sessionID)
        try Self.makePrivateDirectory(directory)
        // The checkpoint lands first: a reader always finds a complete
        // checkpoint, at worst described by the previous generation's meta.
        try Self.writePrivateFile(
            checkpoint.ansi,
            to: directory.appendingPathComponent(Self.checkpointFileName))
        try Self.writePrivateFile(
            try Self.encoder.encode(checkpoint.meta),
            to: directory.appendingPathComponent(Self.metaFileName))
    }

    private func prepareRoot() throws {
        // A purge removes the root; re-check instead of trusting the flag.
        if didPrepareRoot, FileManager.default.fileExists(atPath: rootURL.path) { return }
        try FileManager.default.createDirectory(
            at: rootURL.deletingLastPathComponent(),
            withIntermediateDirectories: true)
        try Self.makePrivateDirectory(rootURL)
        var root = rootURL
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? root.setResourceValues(values)
        didPrepareRoot = true
    }

    /// Also used for other private state, such as the remote pairing key.
    static func makePrivateDirectory(_ url: URL) throws {
        try FileManager.default.createDirectory(
            at: url,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        // An existing directory keeps whatever mode it had; tighten it.
        guard chmod(url.path, 0o700) == 0 else { throw posixError() }
    }

    static func writePrivateFile(_ data: Data, to url: URL) throws {
        let temporary = url.deletingLastPathComponent()
            .appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        let descriptor = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw posixError() }
        var renamed = false
        defer {
            if !renamed { unlink(temporary.path) }
        }
        do {
            try data.withUnsafeBytes { (buffer: UnsafeRawBufferPointer) in
                guard let base = buffer.baseAddress else { return }
                var offset = 0
                while offset < buffer.count {
                    let written = Darwin.write(descriptor, base + offset, buffer.count - offset)
                    if written < 0 {
                        if errno == EINTR { continue }
                        throw posixError()
                    }
                    offset += written
                }
            }
            guard fchmod(descriptor, 0o600) == 0 else { throw posixError() }
        } catch {
            close(descriptor)
            throw error
        }
        close(descriptor)
        guard rename(temporary.path, url.path) == 0 else { throw posixError() }
        renamed = true
    }

    private static func posixError() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}

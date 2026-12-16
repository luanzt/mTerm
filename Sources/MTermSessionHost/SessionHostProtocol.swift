import Foundation

/// Wire protocol between mTerm and its session helper.
///
/// Every frame is `[u8 kind][u32 big-endian length][payload]`. A message is
/// one control frame (JSON `ControlMessage`), optionally followed by one data
/// frame (raw bytes such as a screen snapshot) and one descriptor frame whose
/// single file descriptor travels as `SCM_RIGHTS` ancillary data with the
/// frame's first byte. The control frame announces the frames that follow.
///
/// Changes must be additive; `minCompatible` rises only for a breaking change,
/// together with the socket name so an old helper and a new app never talk.
public enum SessionHostProtocol {
    public static let version = 1
    public static let minCompatible = 1
    /// Versioned so an incompatible helper keeps running on its own socket.
    public static let socketName = "host-v1.sock"
    static let maxFrameLength = 64 << 20
    /// Largest snapshot a data frame carries, leaving room under
    /// `maxFrameLength`; live snapshots drop their oldest history to fit.
    public static let maxSnapshotBytes = maxFrameLength - (1 << 20)

    static func isCompatible(peerVersion: Int, peerMinCompatible: Int) -> Bool {
        peerVersion >= minCompatible && version >= peerMinCompatible
    }
}

enum FrameKind: UInt8 {
    case control = 1
    case data = 2
    case descriptor = 3
}

enum MessageType: String, Codable {
    // Requests (client → helper).
    case hello, spawn, attach, detach, list, kill, forget, shutdownIfIdle
    // Replies and events (helper → client).
    case reply, exited, revoked
    /// A type from a newer peer: requests get an error reply, events are
    /// ignored, and the connection stays up.
    case unknown

    init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = MessageType(rawValue: raw) ?? .unknown
    }
}

/// Failure reported by the helper or the client library.
public struct SessionHostError: Error, Equatable, Codable, Sendable, CustomStringConvertible {
    public enum Code: String, Codable, Sendable {
        case unauthorized
        case incompatibleVersion
        case unknownSession
        case sessionExists
        case alreadyAttached
        case notAttached
        case spawnFailed
        case protocolViolation
        case notRunning
        case alreadyRunning
        case disconnected
        case timeout
        case io
    }

    public var code: Code
    public var message: String

    public init(_ code: Code, _ message: String = "") {
        self.code = code
        self.message = message
    }

    public var description: String {
        message.isEmpty ? code.rawValue : "\(code.rawValue): \(message)"
    }
}

/// Identity of a running helper, also stored in its pid file so nothing is
/// ever signalled on the strength of a recycled pid.
public struct SessionHostIdentity: Codable, Equatable, Sendable {
    public var pid: Int32
    /// Process start time in microseconds since 1970, from `kinfo_proc`.
    public var startTime: UInt64
    /// Random per-start value.
    public var nonce: String
    public var protocolVersion: Int
    public var minCompatible: Int
}

/// What the helper needs to fork a shell. The app computes argv, the
/// environment and the directory; the helper never uses its own environment.
public struct SpawnRequest: Codable, Equatable, Sendable {
    public var sessionID: UUID
    public var executable: String
    /// Arguments after argv[0].
    public var arguments: [String]
    /// `KEY=value` entries.
    public var environment: [String]
    public var currentDirectory: String?
    /// argv[0]; defaults to `executable` (use e.g. `-zsh` for a login shell).
    public var argv0: String?
    public var cols: Int
    public var rows: Int
    /// The PTY's pixel size (`ws_xpixel`/`ws_ypixel`) so programs that size
    /// images from `TIOCGWINSZ` see what an in-process PTY reports. Optional
    /// for older clients.
    public var pixelWidth: Int?
    public var pixelHeight: Int?

    public init(sessionID: UUID, executable: String, arguments: [String] = [],
                environment: [String], currentDirectory: String? = nil,
                argv0: String? = nil, cols: Int, rows: Int,
                pixelWidth: Int? = nil, pixelHeight: Int? = nil) {
        self.sessionID = sessionID
        self.executable = executable
        self.arguments = arguments
        self.environment = environment
        self.currentDirectory = currentDirectory
        self.argv0 = argv0
        self.cols = cols
        self.rows = rows
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
    }
}

public struct SessionInfo: Codable, Equatable, Sendable {
    public var sessionID: UUID
    public var pid: Int32
    public var isAlive: Bool
    /// Raw `waitpid` status once the shell exited.
    public var exitStatus: Int32?
    /// The PTY's current grid (`TIOCGWINSZ`).
    public var cols: Int
    public var rows: Int
    /// True while a connected client holds the PTY.
    public var isAttached: Bool
}

/// Last OSC 633 state reported by mTerm's shell integration.
public enum ShellCommandState: Codable, Equatable, Sendable {
    case idle
    case running(command: String)
}

/// What happened in a session while no client held it, returned on attach.
public struct DetachedMetadata: Codable, Equatable, Sendable {
    /// Latest window title (OSC 0/2), or the title the client sent at detach.
    public var title: String?
    public var bellWhileDetached = false
    /// An OSC 777 `notify;…` sequence arrived (Claude Code attention hook).
    public var notifyWhileDetached = false
    public var lastNotifyPayload: String?
    /// An OSC 9 notification arrived (Codex); progress reports (`9;4;…`) excluded.
    public var osc9WhileDetached = false
    public var lastOSC9Payload: String?
    /// Last known OSC 633 state: what the client reported at detach, then
    /// every run/idle marker seen while detached. Nil when neither exists
    /// (the client crashed and no marker arrived since).
    public var shellState: ShellCommandState?
    /// Last directory reported while detached: OSC 7, or the `$PWD` that
    /// mTerm's own idle marker carries.
    public var currentDirectory: String?

    public init(title: String? = nil) {
        self.title = title
    }
}

struct AttachReply: Codable {
    var session: SessionInfo
    var metadata: DetachedMetadata
    /// False when no detached emulator existed (forced takeover from a
    /// client that was still reading); the data frame is then absent.
    var hasSnapshot: Bool
}

/// The single JSON shape of every control frame. Fields are optional so the
/// protocol can grow additively.
struct ControlMessage: Codable {
    var type: MessageType
    var id: UInt64?
    var replyTo: UInt64?
    var error: SessionHostError?
    var hasData: Bool?
    var hasDescriptor: Bool?

    // hello
    var protocolVersion: Int?
    var minCompatible: Int?
    var token: String?
    var historyRoot: String?
    var clientName: String?
    var host: SessionHostIdentity?

    // session requests and replies
    var sessionID: UUID?
    var spawn: SpawnRequest?
    var session: SessionInfo?
    var sessions: [SessionInfo]?
    var attach: AttachReply?
    var title: String?
    /// detach: the shell state the client last saw (additive, protocol 1).
    var shellState: ShellCommandState?
    var force: Bool?
    var status: Int32?
    var shutdown: Bool?

    init(type: MessageType, id: UInt64? = nil, replyTo: UInt64? = nil) {
        self.type = type
        self.id = id
        self.replyTo = replyTo
    }
}

enum FrameCodec {
    static func header(kind: FrameKind, length: Int) -> [UInt8] {
        let value = UInt32(length)
        return [kind.rawValue,
                UInt8(truncatingIfNeeded: value >> 24),
                UInt8(truncatingIfNeeded: value >> 16),
                UInt8(truncatingIfNeeded: value >> 8),
                UInt8(truncatingIfNeeded: value)]
    }

    static func frame(kind: FrameKind, payload: [UInt8]) -> [UInt8] {
        header(kind: kind, length: payload.count) + payload
    }

    /// Parses complete frames from `buffer[offset...]`, advancing `offset`.
    /// Throws on an unknown kind or an oversized length.
    static func nextFrame(in buffer: [UInt8], offset: inout Int) throws -> (FrameKind, ArraySlice<UInt8>)? {
        guard buffer.count - offset >= 5 else { return nil }
        guard let kind = FrameKind(rawValue: buffer[offset]) else {
            throw SessionHostError(.protocolViolation, "unknown frame kind \(buffer[offset])")
        }
        let length = Int(buffer[offset + 1]) << 24 | Int(buffer[offset + 2]) << 16
            | Int(buffer[offset + 3]) << 8 | Int(buffer[offset + 4])
        guard length <= SessionHostProtocol.maxFrameLength else {
            throw SessionHostError(.protocolViolation, "frame of \(length) bytes")
        }
        guard buffer.count - offset - 5 >= length else { return nil }
        let start = offset + 5
        offset = start + length
        return (kind, buffer[start..<(start + length)])
    }
}

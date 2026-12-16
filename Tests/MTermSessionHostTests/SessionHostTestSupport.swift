import Darwin
import SwiftTerm
import XCTest
@testable import MTermSessionHost

final class ManualClock: SessionHostClock, @unchecked Sendable {
    private let lock = NSLock()
    private var value: TimeInterval

    init(_ value: TimeInterval = 0) {
        self.value = value
    }

    func now() -> TimeInterval {
        lock.withLock { value }
    }

    func set(_ newValue: TimeInterval) {
        lock.withLock { value = newValue }
    }
}

final class SilentTerminalDelegate: TerminalDelegate {
    func send(source: Terminal, data: ArraySlice<UInt8>) {}
}

/// Plays the app's side of an attached session: reads the passed PTY
/// descriptor into its own emulator (which, like a client that is not the
/// query authority in these tests, never answers) and snapshots it.
final class PTYEndpoint {
    private(set) var fd: Int32
    let terminal: Terminal
    private let delegate = SilentTerminalDelegate()
    private(set) var transcript: [UInt8] = []

    init(fd: Int32, cols: Int, rows: Int, snapshot: [UInt8]? = nil) {
        self.fd = fd
        terminal = Terminal(delegate: delegate, options: TerminalOptions(cols: cols, rows: rows, scrollback: 20_000))
        if let snapshot {
            terminal.feed(byteArray: snapshot)
        }
    }

    deinit {
        closeDescriptor()
    }

    func closeDescriptor() {
        guard fd >= 0 else { return }
        close(fd)
        fd = -1
    }

    var transcriptText: String { String(decoding: transcript, as: UTF8.self) }

    /// Reads everything currently available.
    @discardableResult
    func pump() -> Int {
        var total = 0
        var buffer = [UInt8](repeating: 0, count: 65_536)
        while true {
            var pollFD = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            guard poll(&pollFD, 1, 0) > 0 else { break }
            let count = read(fd, &buffer, buffer.count)
            guard count > 0 else { break }
            transcript += buffer[0..<count]
            terminal.feed(byteArray: Array(buffer[0..<count]))
            total += count
        }
        return total
    }

    func pump(until condition: (String) -> Bool, timeout: TimeInterval = 10) -> Bool {
        waitUntil(timeout: timeout) {
            pump()
            return condition(transcriptText)
        }
    }

    func write(_ text: String) {
        let bytes = Array(text.utf8)
        var offset = 0
        while offset < bytes.count {
            let written = bytes[offset...].withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
            if written > 0 { offset += written } else if errno != EINTR && errno != EAGAIN { return }
        }
    }

    func snapshot() -> [UInt8] {
        ANSISnapshotSerializer().snapshot(of: terminal, state: TerminalSnapshotState())
    }
}

@discardableResult
func waitUntil(timeout: TimeInterval = 10, _ condition: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if condition() { return true }
        usleep(10_000)
    }
    return condition()
}

func processExists(_ pid: pid_t) -> Bool {
    kill(pid, 0) == 0 || errno == EPERM
}

func lines(of terminal: Terminal) -> [String] {
    var row = terminal.buffer.totalLinesTrimmed
    var result: [String] = []
    while let line = terminal.getScrollInvariantLine(row: row) {
        result.append(line.translateToString(trimRight: true))
        row += 1
    }
    return result
}

/// Every cell (character, width, attribute) of every line, plus the cursor.
func cellDescription(of terminal: Terminal) -> [String] {
    var row = terminal.buffer.totalLinesTrimmed
    var result: [String] = []
    while let line = terminal.getScrollInvariantLine(row: row) {
        var cells: [String] = []
        for column in 0..<min(terminal.cols, line.count) {
            let cell = line[column]
            let character = terminal.getCharacter(for: cell)
            cells.append("\(character == "\u{0}" ? " " : character)|\(cell.width)|\(cell.attribute)")
        }
        while cells.last == " |1|\(CharData.Null.attribute)" { cells.removeLast() }
        result.append((row > terminal.buffer.totalLinesTrimmed && line.isWrapped ? "↩" : "") + cells.joined(separator: ","))
        row += 1
    }
    while result.last == "" { result.removeLast() }
    result.append("cursor \(terminal.buffer.x),\(terminal.buffer.y)")
    return result
}

/// Blocking raw client for wire-level checks.
final class RawConnection {
    private(set) var fd: Int32
    private var buffer: [UInt8] = []
    private var offset = 0

    init(path: String) throws {
        fd = try UnixSocket.makeStreamSocket()
        try UnixSocket.connect(fd, path: path)
        var timeout = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
    }

    deinit { close() }

    func close() {
        guard fd >= 0 else { return }
        Darwin.close(fd)
        fd = -1
    }

    static func frame(_ message: ControlMessage) -> [UInt8] {
        FrameCodec.frame(kind: .control, payload: [UInt8](try! JSONEncoder().encode(message)))
    }

    func send(json: String) {
        send(bytes: FrameCodec.frame(kind: .control, payload: Array(json.utf8)))
    }

    func send(_ message: ControlMessage) {
        send(bytes: Self.frame(message))
    }

    func send(bytes: [UInt8]) {
        _ = bytes.withUnsafeBytes { Darwin.send(fd, $0.baseAddress, $0.count, 0) }
    }

    /// The next control message (data frames are skipped; passed
    /// descriptors are discarded by the kernel), or nil once the helper
    /// closed the socket.
    func receive() -> ControlMessage? {
        while true {
            while let (kind, payload) = try? FrameCodec.nextFrame(in: buffer, offset: &offset) {
                if kind == .control {
                    return try? JSONDecoder().decode(ControlMessage.self, from: Data(payload))
                }
            }
            var chunk = [UInt8](repeating: 0, count: 4096)
            let count = recv(fd, &chunk, chunk.count, 0)
            guard count > 0 else { return nil }
            buffer += chunk[0..<count]
        }
    }
}

class SessionHostTestCase: XCTestCase {
    var baseDirectory: URL!
    var root: URL!
    var historyRoot: URL!
    var workDirectory: URL!
    var servers: [SessionHostServer] = []

    override func setUpWithError() throws {
        // Short on purpose: keeps the socket inside the root (no fallback)
        // unless a test asks for a long path.
        let base = URL(fileURLWithPath: "/tmp", isDirectory: true)
            .appendingPathComponent("mtsh-\(UUID().uuidString.prefix(8))", isDirectory: true)
        baseDirectory = base
        root = base.appendingPathComponent("host", isDirectory: true)
        historyRoot = base.appendingPathComponent("history", isDirectory: true)
        workDirectory = base.appendingPathComponent("work", isDirectory: true)
        try FileManager.default.createDirectory(at: historyRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: workDirectory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        for server in servers {
            server.stop(terminatingSessions: true)
        }
        servers.removeAll()
        if let baseDirectory {
            try? FileManager.default.removeItem(at: baseDirectory)
        }
    }

    var paths: SessionHostPaths { SessionHostPaths(root: root) }

    @discardableResult
    func startServer(_ configure: (inout SessionHostServerConfiguration) -> Void = { _ in }) throws -> SessionHostServer {
        var configuration = SessionHostServerConfiguration(paths: paths)
        configuration.idleCheckInterval = nil
        configure(&configuration)
        let server = SessionHostServer(configuration: configuration)
        try server.start()
        servers.append(server)
        return server
    }

    func connect() async throws -> SessionHostClient {
        try await SessionHostClient.connect(paths: paths, historyRoot: historyRoot, clientName: "test")
    }

    /// An authenticating hello as the app sends it.
    func helloMessage(id: UInt64 = 1) throws -> ControlMessage {
        var hello = ControlMessage(type: .hello, id: id)
        hello.protocolVersion = SessionHostProtocol.version
        hello.minCompatible = SessionHostProtocol.minCompatible
        hello.token = try paths.readToken().map { String(format: "%02x", $0) }.joined()
        hello.historyRoot = historyRoot.path
        return hello
    }

    /// Writes a restorable Tier B checkpoint for `id`.
    func writeCheckpoint(_ text: String, for id: UUID, checkpointedAt: String) throws {
        let directory = historyRoot.appendingPathComponent(id.uuidString.lowercased(), isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data(text.utf8).write(to: directory.appendingPathComponent("checkpoint.ansi"))
        try Data("""
        {"schemaVersion":1,"sessionID":"\(id.uuidString)","cols":80,"rows":24,"lineCount":1,
         "checkpointedAt":"\(checkpointedAt)","reason":"idle","generation":1,"endedAt":null}
        """.utf8).write(to: directory.appendingPathComponent("meta.json"))
    }

    func file(_ name: String) -> URL {
        workDirectory.appendingPathComponent(name)
    }

    func touch(_ name: String) {
        FileManager.default.createFile(atPath: file(name).path, contents: Data())
    }

    func shellRequest(_ script: String, id: UUID = UUID(), cols: Int = 80, rows: Int = 24) -> SpawnRequest {
        SpawnRequest(
            sessionID: id, executable: "/bin/sh", arguments: ["-c", script],
            environment: [
                "PATH=/usr/bin:/bin:/usr/sbin:/sbin",
                "TERM=xterm-256color",
                "LANG=en_US.UTF-8",
                "W=\(workDirectory.path)",
            ],
            currentDirectory: workDirectory.path, cols: cols, rows: rows)
    }

    /// Text of a session's detached emulator, or nil while attached.
    func detachedText(_ server: SessionHostServer, _ id: UUID) -> String? {
        server.withDetachedTerminal(id) { terminal in
            terminal.map { lines(of: $0).joined(separator: "\n") }
        }
    }
}

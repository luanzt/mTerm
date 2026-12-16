import Darwin
import Foundation

/// Asynchronous notifications from the helper.
public enum SessionHostEvent: Equatable, Sendable {
    /// A shell this client holds exited; `status` is the raw `waitpid` status.
    case exited(sessionID: UUID, status: Int32)
    /// Another client took the session over with `attach(force: true)`;
    /// stop using its descriptor.
    case revoked(sessionID: UUID)
    /// The connection to the helper closed.
    case disconnected
}

/// A freshly spawned session. The caller owns `masterFD` (adopt it with
/// `LocalProcessTerminalView.adoptProcess(masterFd:pid:)` or close it).
public struct SpawnedSession: Sendable {
    public var info: SessionInfo
    public var masterFD: Int32
}

/// A session taken over from the helper. Feed `snapshot` into the view
/// first, then adopt `masterFD`; the PTY is not resized by attaching.
public struct AttachedSession: Sendable {
    public var info: SessionInfo
    public var metadata: DetachedMetadata
    /// ANSI bytes rebuilding the helper's emulator; nil when the helper had
    /// no detached emulator (forced takeover from a live client).
    public var snapshot: [UInt8]?
    public var masterFD: Int32
}

/// Connection to the session helper. Methods are safe to call from any
/// thread or actor, including `@MainActor`; replies arrive in request order.
public final class SessionHostClient: @unchecked Sendable {
    public let host: SessionHostIdentity
    public let events: AsyncStream<SessionHostEvent>

    private let queue: DispatchQueue
    private let channel: FrameChannel
    private let eventContinuation: AsyncStream<SessionHostEvent>.Continuation
    private var pending: [UInt64: CheckedContinuation<IncomingMessage, Error>] = [:]
    private var nextRequestID: UInt64 = 1
    private var isClosed = false

    private init(host: SessionHostIdentity, queue: DispatchQueue, channel: FrameChannel,
                 events: AsyncStream<SessionHostEvent>,
                 eventContinuation: AsyncStream<SessionHostEvent>.Continuation) {
        self.host = host
        self.queue = queue
        self.channel = channel
        self.events = events
        self.eventContinuation = eventContinuation
    }

    /// Connects to the helper at `paths` and authenticates. Throws
    /// `.notRunning` when nothing listens, `.unauthorized` or
    /// `.incompatibleVersion` when the helper refuses the hello.
    /// - Parameter historyRoot: Tier B checkpoint root the helper seeds from
    ///   if this client disappears without detaching.
    public static func connect(paths: SessionHostPaths,
                               historyRoot: URL? = SessionHostPaths.defaultHistoryRoot,
                               clientName: String = "mTerm",
                               timeout: TimeInterval = 5,
                               protocolVersion: Int = SessionHostProtocol.version,
                               minCompatible: Int = SessionHostProtocol.minCompatible) async throws -> SessionHostClient {
        // Only talk to a helper this user started: the socket's directory
        // must be a private, non-symlinked directory we own (the /tmp
        // fallback is shared ground), and the listener must run as us.
        try paths.verifySocketDirectories()
        let fd = try UnixSocket.makeStreamSocket()
        do {
            try UnixSocket.connect(fd, path: paths.socketPath)
        } catch {
            Darwin.close(fd)
            throw error
        }
        guard UnixSocket.peerUID(fd) == geteuid() else {
            Darwin.close(fd)
            throw SessionHostError(.unauthorized, "the socket's listener runs as another user")
        }
        let token: [UInt8]
        do {
            token = try paths.readToken()
        } catch {
            Darwin.close(fd)
            throw (error as? SessionHostError) ?? SessionHostError(.unauthorized, "cannot read token: \(error)")
        }
        let queue = DispatchQueue(label: "com.luanzt.mterm.session-host.client")
        let channel = FrameChannel(fd: fd, queue: queue)
        let (stream, continuation) = AsyncStream<SessionHostEvent>.makeStream()
        let handshake = Handshake(channel: channel, queue: queue)

        var hello = ControlMessage(type: .hello, id: 0)
        hello.protocolVersion = protocolVersion
        hello.minCompatible = minCompatible
        hello.token = token.map { String(format: "%02x", $0) }.joined()
        hello.historyRoot = historyRoot?.path
        hello.clientName = clientName
        let reply = try await handshake.run(hello, timeout: timeout)
        if let error = reply.control.error {
            queue.sync { channel.close() }
            throw error
        }
        guard let host = reply.control.host else {
            queue.sync { channel.close() }
            throw SessionHostError(.protocolViolation, "hello reply without identity")
        }
        let client = SessionHostClient(host: host, queue: queue, channel: channel,
                                       events: stream, eventContinuation: continuation)
        queue.sync {
            channel.onMessage = { [weak client] message in client?.received(message) }
            channel.onClose = { [weak client] in client?.connectionClosed() }
            if channel.isClosed {
                client.connectionClosed()
            }
        }
        return client
    }

    deinit {
        let channel = channel
        queue.async { channel.close() }
    }

    // MARK: Requests

    public func spawn(_ request: SpawnRequest) async throws -> SpawnedSession {
        var message = ControlMessage(type: .spawn)
        message.spawn = request
        let reply = try await send(message)
        guard let info = reply.control.session, let fd = reply.descriptor else {
            reply.descriptor.map { _ = Darwin.close($0) }
            throw SessionHostError(.protocolViolation, "spawn reply without session or descriptor")
        }
        return SpawnedSession(info: info, masterFD: fd)
    }

    /// Takes the session: the helper stops reading the PTY and returns its
    /// emulator snapshot. Fails with `.alreadyAttached` while another
    /// connected client holds it unless `force` is set.
    public func attach(sessionID: UUID, force: Bool = false) async throws -> AttachedSession {
        var message = ControlMessage(type: .attach)
        message.sessionID = sessionID
        message.force = force ? true : nil
        let reply = try await send(message)
        guard let attach = reply.control.attach, let fd = reply.descriptor else {
            reply.descriptor.map { _ = Darwin.close($0) }
            throw SessionHostError(.protocolViolation, "attach reply without session or descriptor")
        }
        return AttachedSession(info: attach.session, metadata: attach.metadata,
                               snapshot: attach.hasSnapshot ? (reply.data ?? []) : nil, masterFD: fd)
    }

    /// Hands the session back. Stop reading the PTY first (e.g.
    /// `LocalProcessTerminalView.releaseProcess`), then send the snapshot of
    /// the screen as it stands; the helper seeds its emulator with it at the
    /// PTY's current grid and resumes reading. `shellState` is the foreground
    /// state the client last saw; the next attach reports it (updated by any
    /// marker that arrives meanwhile) so agent detection survives the gap.
    public func detach(sessionID: UUID, snapshot: [UInt8], title: String? = nil,
                       shellState: ShellCommandState? = nil) async throws {
        var message = ControlMessage(type: .detach)
        message.sessionID = sessionID
        message.title = title
        message.shellState = shellState
        _ = try await send(message, data: snapshot)
    }

    public func list() async throws -> [SessionInfo] {
        try await send(ControlMessage(type: .list)).control.sessions ?? []
    }

    /// SIGTERM, then SIGKILL after a short delay, to every process in the
    /// shell's Unix session. The record stays until `forget`.
    public func kill(sessionID: UUID) async throws {
        var message = ControlMessage(type: .kill)
        message.sessionID = sessionID
        _ = try await send(message)
    }

    /// Drops the helper's record and descriptor without signalling.
    public func forget(sessionID: UUID) async throws {
        var message = ControlMessage(type: .forget)
        message.sessionID = sessionID
        _ = try await send(message)
    }

    /// Asks the helper to exit if no shell is alive and no other client is
    /// connected. Returns true when it is shutting down (this connection
    /// then closes).
    public func shutdownIfIdle() async throws -> Bool {
        try await send(ControlMessage(type: .shutdownIfIdle)).control.shutdown ?? false
    }

    /// Closes the connection without detaching. Sessions this client holds
    /// fall back to the helper, seeded from their history checkpoints.
    public func close() {
        queue.sync { channel.close() }
    }

    // MARK: Plumbing

    private func send(_ message: ControlMessage, data: [UInt8]? = nil) async throws -> IncomingMessage {
        let reply: IncomingMessage = try await withCheckedThrowingContinuation { continuation in
            queue.async {
                guard !self.isClosed, !self.channel.isClosed else {
                    continuation.resume(throwing: SessionHostError(.disconnected))
                    return
                }
                var request = message
                let id = self.nextRequestID
                self.nextRequestID += 1
                request.id = id
                self.pending[id] = continuation
                do {
                    try self.channel.send(request, data: data)
                } catch {
                    self.pending[id] = nil
                    continuation.resume(throwing: error)
                }
            }
        }
        if let error = reply.control.error {
            reply.descriptor.map { _ = Darwin.close($0) }
            throw error
        }
        return reply
    }

    private func received(_ message: IncomingMessage) {
        switch message.control.type {
        case .reply:
            guard let id = message.control.replyTo, let continuation = pending.removeValue(forKey: id) else {
                message.descriptor.map { _ = Darwin.close($0) }
                return
            }
            continuation.resume(returning: message)
        case .exited:
            if let id = message.control.sessionID, let status = message.control.status {
                eventContinuation.yield(.exited(sessionID: id, status: status))
            }
        case .revoked:
            if let id = message.control.sessionID {
                eventContinuation.yield(.revoked(sessionID: id))
            }
        default:
            message.descriptor.map { _ = Darwin.close($0) }
        }
    }

    private func connectionClosed() {
        guard !isClosed else { return }
        isClosed = true
        let waiting = pending
        pending.removeAll()
        for continuation in waiting.values {
            continuation.resume(throwing: SessionHostError(.disconnected))
        }
        eventContinuation.yield(.disconnected)
        eventContinuation.finish()
    }

    /// Sends hello and waits for its reply before the client object exists.
    private final class Handshake: @unchecked Sendable {
        let channel: FrameChannel
        let queue: DispatchQueue
        private var continuation: CheckedContinuation<IncomingMessage, Error>?

        init(channel: FrameChannel, queue: DispatchQueue) {
            self.channel = channel
            self.queue = queue
        }

        func run(_ hello: ControlMessage, timeout: TimeInterval) async throws -> IncomingMessage {
            try await withCheckedThrowingContinuation { continuation in
                queue.async {
                    self.continuation = continuation
                    self.channel.onMessage = { [self] message in
                        self.channel.onMessage = nil
                        self.finish(.success(message))
                    }
                    self.channel.onClose = { [self] in
                        self.finish(.failure(SessionHostError(.disconnected, "helper closed the connection")))
                    }
                    self.channel.start()
                    try? self.channel.send(hello)
                    self.queue.asyncAfter(deadline: .now() + timeout) {
                        guard self.continuation != nil else { return }
                        self.channel.close()
                        self.finish(.failure(SessionHostError(.timeout, "no hello reply")))
                    }
                }
            }
        }

        private func finish(_ result: Result<IncomingMessage, Error>) {
            guard let continuation else {
                if case .success(let message) = result, let fd = message.descriptor { Darwin.close(fd) }
                return
            }
            self.continuation = nil
            continuation.resume(with: result)
        }
    }
}

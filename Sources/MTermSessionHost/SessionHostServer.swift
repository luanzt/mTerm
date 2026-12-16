import Darwin
import Foundation
import SwiftTerm

/// Monotonic time source, injectable for idle-exit and throttle tests.
public protocol SessionHostClock: Sendable {
    func now() -> TimeInterval
}

public struct SystemSessionHostClock: SessionHostClock {
    public init() {}
    public func now() -> TimeInterval { ProcessInfo.processInfo.systemUptime }
}

public struct SessionHostServerConfiguration: Sendable {
    public var paths: SessionHostPaths
    /// A helper that no client ever authenticated with exits after this.
    public var adoptionTimeout: TimeInterval = 120
    /// With no clients and no live sessions the helper exits after this.
    public var idleGrace: TimeInterval = 2
    /// Delay between SIGTERM and SIGKILL when a session is killed.
    public var killEscalationDelay: TimeInterval = 0.5
    /// Scrollback of each detached emulator, and of its attach snapshot.
    public var emulatorScrollback = 10_000
    /// Larger history checkpoints are ignored.
    public var maxCheckpointBytes = 16 << 20
    public var serializer: any TerminalSnapshotSerializer = ANSISnapshotSerializer()
    public var clock: any SessionHostClock = SystemSessionHostClock()
    /// Period of the idle check; nil leaves it to explicit `evaluateIdle()`.
    public var idleCheckInterval: TimeInterval? = 1

    public init(paths: SessionHostPaths) {
        self.paths = paths
    }
}

/// The helper: owns shells' PTY master descriptors and serves clients over
/// a Unix socket (protocol in `SessionHostProtocol`).
///
/// While a client holds a session (after spawn or attach) the helper never
/// reads that PTY: the client is the only reader, writer and query
/// responder. When the client detaches (sending its snapshot) or its socket
/// drops (seeding from the newer of the last attach snapshot and the Tier B
/// history checkpoint) the helper parses the output into a
/// `DetachedEmulator`, so programs never block on a full PTY and terminal
/// queries still get exactly one answer. All state lives on one serial
/// queue.
///
/// Ownership rule for a dropped connection: the helper only starts reading
/// a PTY once the client's copies of the master are known to be gone.
/// That holds when the peer closed the connection (EOF, reset, broken pipe:
/// the app exited, crashed or closed it after releasing its panes) or when
/// the peer process has exited. When the helper itself closes the
/// connection (a framing or decoding violation) the app may still be
/// running and reading, so the sessions it held become orphaned: no reader
/// is armed until a client attaches them again (it then holds the PTY and
/// gets no snapshot) or a kqueue exit event confirms the connecting
/// process (`LOCAL_PEERPID`, start time checked) has exited. A peer whose
/// pid is unknown leaves its orphans to a reattach.
public final class SessionHostServer: @unchecked Sendable {
    public let configuration: SessionHostServerConfiguration
    /// Called on the server queue after the helper stopped because it was idle.
    public var onIdleExit: (@Sendable () -> Void)?
    public private(set) var identity: SessionHostIdentity?

    let queue = DispatchQueue(label: "com.luanzt.mterm.session-host")
    private var paths: SessionHostPaths { configuration.paths }
    private var lockFD: Int32 = -1
    private var listenFD: Int32 = -1
    private var listenSource: DispatchSourceRead?
    private var idleTimer: DispatchSourceTimer?
    private var token: [UInt8] = []
    private var clients: [Int: Client] = [:]
    /// Exit watches on processes whose connection the helper closed while
    /// they held sessions, keyed by pid.
    private var peerWatchers: [pid_t: DispatchSourceProcess] = [:]
    private var nextClientID = 1
    private var sessions: [UUID: HostedSession] = [:]
    private var everAdopted = false
    private var startedAt: TimeInterval = 0
    private var idleSince: TimeInterval?
    private var exitAfterClientCloses: Int?
    private var isRunning = false
    private let readBuffer = UnsafeMutableRawBufferPointer.allocate(byteCount: 64 * 1024, alignment: 8)

    public init(configuration: SessionHostServerConfiguration) {
        self.configuration = configuration
    }

    deinit {
        readBuffer.deallocate()
    }

    // MARK: Lifecycle

    /// Takes the helper lock, writes a fresh token and the pid file, and
    /// starts listening. Throws `.alreadyRunning` when another helper holds
    /// the lock for these paths.
    public func start() throws {
        try queue.sync { try startOnQueue() }
    }

    private func startOnQueue() throws {
        guard !isRunning else { return }
        try paths.prepareDirectories()
        let lock = open(paths.lockURL.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard lock >= 0 else { throw UnixSocket.posixError("open lock") }
        guard flock(lock, LOCK_EX | LOCK_NB) == 0 else {
            close(lock)
            throw SessionHostError(.alreadyRunning, "another helper owns \(paths.root.path)")
        }
        lockFD = lock
        do {
            token = try paths.writeNewToken()
            let socketPath = paths.socketPath
            unlink(socketPath)
            let fd = try UnixSocket.makeStreamSocket()
            listenFD = fd
            try UnixSocket.bind(fd, path: socketPath)
            chmod(socketPath, 0o600)
            guard listen(fd, 64) == 0 else { throw UnixSocket.posixError("listen") }
            UnixSocket.setNonBlocking(fd)

            var nonce = [UInt8](repeating: 0, count: 16)
            arc4random_buf(&nonce, nonce.count)
            let me = getpid()
            let identity = SessionHostIdentity(
                pid: me,
                startTime: ProcessInfoReader.startTime(of: me) ?? 0,
                nonce: nonce.map { String(format: "%02x", $0) }.joined(),
                protocolVersion: SessionHostProtocol.version,
                minCompatible: SessionHostProtocol.minCompatible)
            self.identity = identity
            try SessionHostPIDFile(identity: identity, executablePath: ProcessInfoReader.executablePath(of: me))
                .write(paths)
        } catch {
            releaseListenerAndLock()
            throw error
        }

        isRunning = true
        startedAt = configuration.clock.now()
        let source = DispatchSource.makeReadSource(fileDescriptor: listenFD, queue: queue)
        let closer = DescriptorCloser(fd: listenFD)
        closer.openSources = 1
        source.setEventHandler { [weak self] in self?.acceptClients() }
        source.setCancelHandler { closer.sourceCancelled(); closer.requestClose() }
        listenSource = source
        source.activate()

        if let interval = configuration.idleCheckInterval {
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + interval, repeating: interval)
            timer.setEventHandler { [weak self] in self?.checkIdle() }
            idleTimer = timer
            timer.activate()
        }
    }

    /// Stops serving. With `terminatingSessions` every session's Unix
    /// session is killed and reaped; otherwise closing the masters hangs up
    /// shells nobody else holds.
    public func stop(terminatingSessions: Bool = false) {
        queue.sync { stopOnQueue(terminatingSessions: terminatingSessions) }
    }

    private func stopOnQueue(terminatingSessions: Bool) {
        guard isRunning else { return }
        isRunning = false
        idleTimer?.cancel()
        idleTimer = nil
        for client in clients.values {
            client.channel.onClose = nil
            client.channel.close()
        }
        clients.removeAll()
        for watcher in peerWatchers.values {
            watcher.cancel()
        }
        peerWatchers.removeAll()
        for session in sessions.values {
            if terminatingSessions {
                UnixSessionTerminator.signal(session: session.pid, SIGKILL)
                if session.isAlive {
                    var status: Int32 = 0
                    if waitpid(session.pid, &status, 0) == session.pid {
                        session.exitStatus = status
                    }
                }
            }
            session.processSource?.cancel()
            session.processSource = nil
            stopReading(session)
            session.closeMaster()
        }
        sessions.removeAll()
        if let pidFile = SessionHostPIDFile.read(paths), pidFile.identity == identity {
            unlink(paths.pidFileURL.path)
        }
        releaseListenerAndLock()
    }

    private func releaseListenerAndLock() {
        if let listenSource {
            listenSource.cancel()
            self.listenSource = nil
            unlink(paths.socketPath)
        } else if listenFD >= 0 {
            close(listenFD)
        }
        listenFD = -1
        if lockFD >= 0 {
            close(lockFD)
            lockFD = -1
        }
    }

    /// Runs the idle check now (tests drive it with an injected clock).
    @discardableResult
    public func evaluateIdle() -> Bool {
        queue.sync {
            checkIdle()
            return !isRunning
        }
    }

    private func checkIdle() {
        guard isRunning else { return }
        let now = configuration.clock.now()
        let busy = !clients.isEmpty || sessions.values.contains { $0.isAlive }
        if busy {
            idleSince = nil
            return
        }
        if !everAdopted {
            if now - startedAt >= configuration.adoptionTimeout {
                performIdleExit()
            }
            return
        }
        let since = idleSince ?? now
        idleSince = since
        if now - since >= configuration.idleGrace {
            performIdleExit()
        }
    }

    private func performIdleExit() {
        stopOnQueue(terminatingSessions: false)
        onIdleExit?()
    }

    // MARK: Clients

    private final class Client {
        let id: Int
        let channel: FrameChannel
        /// The connecting process, or nil when the kernel did not report it.
        let peer: PeerProcess?
        var isAuthenticated = false
        var historyRoot: URL?

        init(id: Int, channel: FrameChannel, peer: PeerProcess?) {
            self.id = id
            self.channel = channel
            self.peer = peer
        }
    }

    private func acceptClients() {
        while isRunning {
            let fd = accept(listenFD, nil, nil)
            if fd < 0 {
                if errno == EINTR { continue }
                return
            }
            UnixSocket.setCloseOnExec(fd)
            var on: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
            guard UnixSocket.peerUID(fd) == geteuid() else {
                close(fd)
                continue
            }
            let client = Client(id: nextClientID, channel: FrameChannel(fd: fd, queue: queue),
                                peer: PeerProcess(pid: UnixSocket.peerPID(fd)))
            nextClientID += 1
            client.channel.onMessage = { [weak self, unowned client] message in
                self?.handle(message, from: client)
            }
            client.channel.onClose = { [weak self, unowned client] in
                self?.clientClosed(client)
            }
            clients[client.id] = client
            idleSince = nil
            client.channel.start()
        }
    }

    private func clientClosed(_ client: Client) {
        clients[client.id] = nil
        // See the ownership rule on the type: read only once the client's
        // descriptors are known to be gone.
        let descriptorsGone = client.channel.closedByPeer || client.peer?.isRunning == false
        var orphaned = false
        for session in sessions.values where session.attachedClientID == client.id {
            session.attachedClientID = nil
            if let root = client.historyRoot {
                session.historyRoot = root
            }
            if descriptorsGone {
                // Crash or abrupt close: the client's screen is gone, so
                // rebuild from what the helper last knew and keep draining.
                startDetached(session, seed: lostClientSeed(for: session))
            } else {
                session.isOrphaned = true
                session.orphanPeer = client.peer
                orphaned = true
            }
        }
        if orphaned, let peer = client.peer {
            watchPeer(peer)
        }
        if exitAfterClientCloses == client.id {
            performIdleExit()
            return
        }
        checkIdle()
    }

    /// Arms a kqueue exit watch on a peer that may still hold orphaned PTYs.
    private func watchPeer(_ peer: PeerProcess) {
        if peerWatchers[peer.pid] == nil {
            let source = DispatchSource.makeProcessSource(identifier: peer.pid, eventMask: .exit, queue: queue)
            source.setEventHandler { [weak self] in self?.peerExited(peer.pid) }
            peerWatchers[peer.pid] = source
            source.activate()
        }
        // A process that exited before the source was registered never fires it.
        if !peer.isRunning {
            peerExited(peer.pid)
        }
    }

    /// The peer's descriptors are gone: its orphans start draining.
    private func peerExited(_ pid: pid_t) {
        peerWatchers.removeValue(forKey: pid)?.cancel()
        for session in sessions.values where session.isOrphaned && session.orphanPeer?.pid == pid {
            session.isOrphaned = false
            session.orphanPeer = nil
            startDetached(session, seed: lostClientSeed(for: session))
        }
    }

    /// What a session's detached emulator starts from when its client went
    /// away without detaching: the snapshot the last attach handed out, or
    /// the Tier B checkpoint when the client wrote one after that attach.
    /// Checkpoint times have whole seconds, so a tie goes to the checkpoint.
    private func lostClientSeed(for session: HostedSession) -> [UInt8] {
        let saved = session.historyRoot.flatMap { checkpoint(for: session.id, in: $0) }
        if let handedOut = session.handedOutSnapshot {
            let attachedAt = handedOut.at.timeIntervalSince1970.rounded(.down)
            if saved.map({ $0.checkpointedAt.timeIntervalSince1970 < attachedAt }) ?? true {
                return handedOut.bytes
            }
        }
        return saved?.bytes ?? []
    }

    /// The Tier B checkpoint at `<root>/<uuid-lowercase>/`, when its
    /// meta.json marks it restorable (schema 1, same session, `endedAt`
    /// null) and checkpoint.ansi is non-empty. The file ends without a
    /// newline, so a reset and line break follow it before live output.
    /// A missing or unreadable `checkpointedAt` counts as the distant past.
    private func checkpoint(for sessionID: UUID, in root: URL) -> (bytes: [UInt8], checkpointedAt: Date)? {
        struct Meta: Decodable {
            var schemaVersion: Int
            var sessionID: UUID
            var checkpointedAt: String?
            var endedAt: String?
        }
        let directory = root.appendingPathComponent(sessionID.uuidString.lowercased(), isDirectory: true)
        let url = directory.appendingPathComponent("checkpoint.ansi")
        guard let metaData = try? Data(contentsOf: directory.appendingPathComponent("meta.json")),
              let meta = try? JSONDecoder().decode(Meta.self, from: metaData),
              meta.schemaVersion == 1, meta.sessionID == sessionID, meta.endedAt == nil,
              let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attributes[.size] as? Int, size > 0, size <= configuration.maxCheckpointBytes,
              let data = try? Data(contentsOf: url), !data.isEmpty else { return nil }
        let checkpointedAt = meta.checkpointedAt.flatMap { ISO8601DateFormatter().date(from: $0) } ?? .distantPast
        return ([UInt8](data) + Array("\u{1B}[0m\r\n".utf8), checkpointedAt)
    }

    // MARK: Requests

    private func handle(_ message: IncomingMessage, from client: Client) {
        if let descriptor = message.descriptor {
            close(descriptor)
        }
        let request = message.control
        guard client.isAuthenticated else {
            if request.type == .hello {
                hello(request, from: client)
            } else {
                fail(client, request, SessionHostError(.unauthorized, "hello first"), closing: true)
            }
            return
        }
        switch request.type {
        case .spawn: spawn(request, from: client)
        case .attach: attach(request, from: client)
        case .detach: detach(request, snapshot: message.data ?? [], from: client)
        case .list:
            reply(client, to: request) { $0.sessions = self.sessions.values.map(self.info) }
        case .kill: kill(request, from: client)
        case .forget: forget(request, from: client)
        case .shutdownIfIdle: shutdownIfIdle(request, from: client)
        case .hello, .reply, .exited, .revoked, .unknown:
            fail(client, request, SessionHostError(.protocolViolation, "unsupported request"))
        }
    }

    /// Sends a reply. A refused frame (over `maxFrameLength`) is answered
    /// with an error instead, so the client neither hangs nor loses its
    /// connection; returns false then.
    @discardableResult
    private func reply(_ client: Client, to request: ControlMessage, data: [UInt8]? = nil,
                       descriptor: Int32? = nil, _ fill: (inout ControlMessage) -> Void = { _ in }) -> Bool {
        var message = ControlMessage(type: .reply, replyTo: request.id)
        fill(&message)
        do {
            try client.channel.send(message, data: data, descriptor: descriptor)
            return true
        } catch {
            var refusal = ControlMessage(type: .reply, replyTo: request.id)
            refusal.error = (error as? SessionHostError) ?? SessionHostError(.io, "\(error)")
            try? client.channel.send(refusal)
            return false
        }
    }

    private func fail(_ client: Client, _ request: ControlMessage, _ error: SessionHostError, closing: Bool = false) {
        reply(client, to: request) {
            $0.error = error
            $0.host = self.identity
        }
        if closing {
            client.channel.closeAfterFlush()
        }
    }

    private func hello(_ request: ControlMessage, from client: Client) {
        guard let token = request.token, Self.constantTimeEqual(Self.hexBytes(token), self.token) else {
            fail(client, request, SessionHostError(.unauthorized, "bad token"), closing: true)
            return
        }
        guard let version = request.protocolVersion, let minimum = request.minCompatible,
              SessionHostProtocol.isCompatible(peerVersion: version, peerMinCompatible: minimum) else {
            fail(client, request, SessionHostError(
                .incompatibleVersion,
                "helper \(SessionHostProtocol.version) (min \(SessionHostProtocol.minCompatible)), client \(request.protocolVersion ?? 0) (min \(request.minCompatible ?? 0))"),
                 closing: true)
            return
        }
        client.isAuthenticated = true
        client.historyRoot = request.historyRoot.map { URL(fileURLWithPath: $0, isDirectory: true) }
        everAdopted = true
        reply(client, to: request) {
            $0.host = self.identity
            $0.protocolVersion = SessionHostProtocol.version
            $0.minCompatible = SessionHostProtocol.minCompatible
        }
    }

    private func spawn(_ request: ControlMessage, from client: Client) {
        guard let spawn = request.spawn else {
            fail(client, request, SessionHostError(.protocolViolation, "spawn without parameters"))
            return
        }
        guard sessions[spawn.sessionID] == nil else {
            fail(client, request, SessionHostError(.sessionExists, spawn.sessionID.uuidString))
            return
        }
        guard access(spawn.executable, X_OK) == 0 else {
            fail(client, request, SessionHostError(.spawnFailed, "\(spawn.executable) is not executable"))
            return
        }
        let spawned: PTYSpawner.Spawned
        do {
            spawned = try PTYSpawner.spawn(
                executable: spawn.executable,
                argv: [spawn.argv0 ?? spawn.executable] + spawn.arguments,
                environment: spawn.environment,
                currentDirectory: spawn.currentDirectory,
                cols: spawn.cols, rows: spawn.rows,
                pixelWidth: spawn.pixelWidth ?? 0, pixelHeight: spawn.pixelHeight ?? 0)
        } catch {
            fail(client, request, SessionHostError(.spawnFailed, "\(error)"))
            return
        }
        let session = HostedSession(id: spawn.sessionID, pid: spawned.pid, masterFD: spawned.masterFD)
        session.attachedClientID = client.id
        session.historyRoot = client.historyRoot
        sessions[session.id] = session
        watchExit(session)
        reply(client, to: request, descriptor: session.duplicateMaster()) { $0.session = self.info(session) }
    }

    private func attach(_ request: ControlMessage, from client: Client) {
        guard let id = request.sessionID, let session = sessions[id] else {
            fail(client, request, SessionHostError(.unknownSession, request.sessionID?.uuidString ?? ""))
            return
        }
        if let holderID = session.attachedClientID, holderID != client.id, let holder = clients[holderID] {
            guard request.force == true else {
                fail(client, request, SessionHostError(.alreadyAttached, id.uuidString))
                return
            }
            var revoked = ControlMessage(type: .revoked)
            revoked.sessionID = id
            try? holder.channel.send(revoked)
        }
        var snapshot: [UInt8]?
        var metadata = DetachedMetadata(title: session.title)
        let emulator = session.emulator
        if let emulator {
            stopReading(session)
            readPTY(session, budget: 8 << 20)
            snapshot = configuration.serializer.snapshot(of: emulator.terminal, state: emulator.snapshotState)
            metadata = emulator.metadata
        }
        let previousHolder = session.attachedClientID
        session.attachedClientID = client.id
        let attach = AttachReply(session: info(session), metadata: metadata, hasSnapshot: snapshot != nil)
        if emulator != nil {
            // Hand the master back in forkpty's blocking mode, as from spawn.
            session.setMasterNonBlocking(false)
        }
        guard reply(client, to: request, data: snapshot, descriptor: session.duplicateMaster(), { $0.attach = attach }) else {
            // Refused: the session stays where it was and keeps draining.
            session.attachedClientID = previousHolder
            if emulator != nil {
                session.setMasterNonBlocking(true)
                armReader(session)
            }
            return
        }
        if let snapshot {
            session.handedOutSnapshot = (snapshot, Date())
        }
        guard !client.channel.isClosed else {
            // Sending found the connection gone, so `clientClosed` already
            // ran inside the reply. When it started draining into a re-seeded
            // emulator, keep the live one instead; an orphaned session keeps
            // the snapshot above for when it starts draining.
            if let emulator, session.emulator != nil {
                session.emulator = emulator
                session.handedOutSnapshot = nil
            }
            return
        }
        session.isOrphaned = false
        session.orphanPeer = nil
        if emulator != nil {
            session.title = metadata.title
            session.emulator = nil
        }
        if client.historyRoot != nil {
            session.historyRoot = client.historyRoot
        }
    }

    private func detach(_ request: ControlMessage, snapshot: [UInt8], from client: Client) {
        guard let id = request.sessionID, let session = sessions[id] else {
            fail(client, request, SessionHostError(.unknownSession, request.sessionID?.uuidString ?? ""))
            return
        }
        guard session.attachedClientID == client.id else {
            fail(client, request, SessionHostError(.notAttached, id.uuidString))
            return
        }
        session.attachedClientID = nil
        if let title = request.title {
            session.title = title
        }
        startDetached(session, seed: snapshot)
        session.emulator?.noteShellState(request.shellState)
        reply(client, to: request)
    }

    private func kill(_ request: ControlMessage, from client: Client) {
        guard let id = request.sessionID, let session = sessions[id] else {
            fail(client, request, SessionHostError(.unknownSession, request.sessionID?.uuidString ?? ""))
            return
        }
        // forkpty made the shell a session leader, so its pid is the Unix
        // session ID even after the shell itself was reaped.
        UnixSessionTerminator.terminate(session: session.pid,
                                        escalationDelay: configuration.killEscalationDelay,
                                        queue: queue)
        reply(client, to: request)
    }

    private func forget(_ request: ControlMessage, from client: Client) {
        guard let id = request.sessionID, let session = sessions.removeValue(forKey: id) else {
            fail(client, request, SessionHostError(.unknownSession, request.sessionID?.uuidString ?? ""))
            return
        }
        stopReading(session)
        session.emulator = nil
        session.closeMaster()
        // The process source stays armed so a live shell is still reaped.
        reply(client, to: request)
        checkIdle()
    }

    private func shutdownIfIdle(_ request: ControlMessage, from client: Client) {
        let live = sessions.values.contains { $0.isAlive }
        let others = clients.values.contains { $0 !== client }
        let shutdown = !live && !others
        reply(client, to: request) { $0.shutdown = shutdown }
        if shutdown {
            exitAfterClientCloses = client.id
            client.channel.closeAfterFlush()
        }
    }

    // MARK: Sessions

    private func info(_ session: HostedSession) -> SessionInfo {
        let grid = session.gridSize()
        return SessionInfo(
            sessionID: session.id, pid: session.pid, isAlive: session.isAlive,
            exitStatus: session.exitStatus, cols: grid.cols, rows: grid.rows,
            isAttached: session.attachedClientID.map { clients[$0] != nil } ?? false)
    }

    private func watchExit(_ session: HostedSession) {
        let source = DispatchSource.makeProcessSource(identifier: session.pid, eventMask: .exit, queue: queue)
        source.setEventHandler { [weak self] in self?.reap(session) }
        session.processSource = source
        source.activate()
        // A shell that died before the source was registered never fires it.
        reap(session)
    }

    private func reap(_ session: HostedSession) {
        guard session.isAlive else { return }
        var status: Int32 = 0
        let result = waitpid(session.pid, &status, WNOHANG)
        guard result == session.pid else { return }
        session.exitStatus = status
        session.processSource?.cancel()
        session.processSource = nil
        if sessions[session.id] === session, let holderID = session.attachedClientID,
           let holder = clients[holderID] {
            var exited = ControlMessage(type: .exited)
            exited.sessionID = session.id
            exited.status = status
            try? holder.channel.send(exited)
        }
        checkIdle()
    }

    private func startDetached(_ session: HostedSession, seed: [UInt8]) {
        guard session.masterFD >= 0 else { return }
        // The emulator is the newest copy of the screen from here on.
        session.handedOutSnapshot = nil
        // Query replies must never block the queue (see `writeToPTY`).
        session.setMasterNonBlocking(true)
        let grid = session.gridSize()
        let emulator = DetachedEmulator(
            cols: grid.cols, rows: grid.rows, scrollback: configuration.emulatorScrollback,
            title: session.title) { [weak self, weak session] bytes in
                guard let self, let session else { return }
                self.writeToPTY(session, bytes)
            }
        emulator.seed(seed)
        session.emulator = emulator
        armReader(session)
    }

    /// Feeds the PTY into the detached emulator whenever it is readable.
    private func armReader(_ session: HostedSession) {
        guard !session.reachedEOF, session.readSource == nil else { return }
        let source = DispatchSource.makeReadSource(fileDescriptor: session.masterFD, queue: queue)
        source.setEventHandler { [weak self, weak session] in
            guard let self, let session else { return }
            self.readPTY(session, budget: 1 << 20)
        }
        session.watch(source)
        source.activate()
    }

    private func stopReading(_ session: HostedSession) {
        session.readSource?.cancel()
        session.readSource = nil
    }

    /// Feeds whatever the PTY has into the detached emulator, up to
    /// `budget` bytes. `poll` gates every read: FIONREAD reports 0 on a
    /// macOS PTY master and the descriptor may be blocking.
    private func readPTY(_ session: HostedSession, budget: Int) {
        guard let emulator = session.emulator, session.masterFD >= 0 else { return }
        var total = 0
        while total < budget {
            var pollFD = pollfd(fd: session.masterFD, events: Int16(POLLIN), revents: 0)
            let ready = poll(&pollFD, 1, 0)
            if ready < 0 && errno == EINTR { continue }
            guard ready > 0 else { return }
            let count = read(session.masterFD, readBuffer.baseAddress, readBuffer.count)
            if count > 0 {
                let grid = session.gridSize()
                emulator.resizeIfNeeded(cols: grid.cols, rows: grid.rows)
                let bytes = UnsafeRawBufferPointer(rebasing: readBuffer[0..<count])
                emulator.feed(ArraySlice(bytes.bindMemory(to: UInt8.self)))
                total += count
                continue
            }
            if count < 0 && errno == EINTR { continue }
            if count < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) { return }
            // EOF or EIO: every slave descriptor is closed.
            session.reachedEOF = true
            stopReading(session)
            return
        }
    }

    /// Query replies from the detached emulator. The master is non-blocking
    /// while the helper owns it, so a reply the program has no room for
    /// (it is not reading its input) is dropped instead of blocking the
    /// queue; the flag is set again first because an app's DispatchIO
    /// restores the shared file description's flags when it closes its copy.
    private func writeToPTY(_ session: HostedSession, _ bytes: [UInt8]) {
        guard session.masterFD >= 0, session.emulator != nil else { return }
        session.setMasterNonBlocking(true)
        bytes.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let written = write(session.masterFD, raw.baseAddress! + offset, raw.count - offset)
                if written > 0 {
                    offset += written
                } else if written < 0 && errno == EINTR {
                    continue
                } else {
                    return
                }
            }
        }
    }

    // MARK: Helpers

    static func hexBytes(_ text: String) -> [UInt8] {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(text.utf8.count / 2)
        var high: UInt8?
        for character in text.utf8 {
            let value: UInt8
            switch character {
            case 48...57: value = character - 48
            case 97...102: value = character - 87
            case 65...70: value = character - 55
            default: return []
            }
            if let pending = high {
                bytes.append(pending << 4 | value)
                high = nil
            } else {
                high = value
            }
        }
        return high == nil ? bytes : []
    }

    static func constantTimeEqual(_ left: [UInt8], _ right: [UInt8]) -> Bool {
        guard left.count == right.count, !left.isEmpty else { return false }
        var difference: UInt8 = 0
        for index in left.indices {
            difference |= left[index] ^ right[index]
        }
        return difference == 0
    }

    // MARK: Test hooks

    var connectedClientCount: Int {
        queue.sync { clients.count }
    }

    /// The detached emulator of a session, read on the server queue.
    func withDetachedTerminal<T>(_ sessionID: UUID, _ body: (Terminal?) -> T) -> T {
        queue.sync { body(sessions[sessionID]?.emulator?.terminal) }
    }

    /// Whether a session waits for its disconnected client's process to exit.
    func isOrphaned(_ sessionID: UUID) -> Bool {
        queue.sync { sessions[sessionID]?.isOrphaned ?? false }
    }
}

/// One shell the helper owns.
final class HostedSession {
    let id: UUID
    let pid: pid_t
    private(set) var masterFD: Int32
    var exitStatus: Int32?
    var attachedClientID: Int?
    var historyRoot: URL?
    var title: String?
    var emulator: DetachedEmulator?
    var readSource: DispatchSourceRead?
    var processSource: DispatchSourceProcess?
    var reachedEOF = false
    /// The snapshot the last attach handed out and when, until the helper
    /// drains the session again; seeds a lost client's session when no
    /// newer checkpoint exists.
    var handedOutSnapshot: (bytes: [UInt8], at: Date)?
    /// The helper closed the holding client's connection while that
    /// process may still read the PTY: no reader until a reattach or the
    /// exit of `orphanPeer` (nil when unknown).
    var isOrphaned = false
    var orphanPeer: PeerProcess?
    private let closer: DescriptorCloser

    var isAlive: Bool { exitStatus == nil }

    init(id: UUID, pid: pid_t, masterFD: Int32) {
        self.id = id
        self.pid = pid
        self.masterFD = masterFD
        self.closer = DescriptorCloser(fd: masterFD)
    }

    func watch(_ source: DispatchSourceRead) {
        let closer = closer
        closer.openSources += 1
        source.setCancelHandler { closer.sourceCancelled() }
        readSource = source
    }

    /// A close-on-exec duplicate for a client; the receiver owns it.
    func duplicateMaster() -> Int32? {
        guard masterFD >= 0 else { return nil }
        let copy = fcntl(masterFD, F_DUPFD_CLOEXEC, 0)
        return copy >= 0 ? copy : nil
    }

    /// Sets or clears `O_NONBLOCK` on the master's file description, which
    /// clients' duplicates share.
    func setMasterNonBlocking(_ nonBlocking: Bool) {
        guard masterFD >= 0 else { return }
        let flags = fcntl(masterFD, F_GETFL)
        guard flags >= 0 else { return }
        let wanted = nonBlocking ? flags | O_NONBLOCK : flags & ~O_NONBLOCK
        if wanted != flags {
            _ = fcntl(masterFD, F_SETFL, wanted)
        }
    }

    func gridSize() -> (cols: Int, rows: Int) {
        var size = winsize()
        guard masterFD >= 0, ioctl(masterFD, TIOCGWINSZ, &size) == 0 else { return (0, 0) }
        return (Int(size.ws_col), Int(size.ws_row))
    }

    func closeMaster() {
        guard masterFD >= 0 else { return }
        readSource?.cancel()
        readSource = nil
        masterFD = -1
        closer.requestClose()
    }
}

/// A process identified by pid and start time, so a recycled pid never
/// counts as the same process.
struct PeerProcess: Equatable {
    let pid: pid_t
    let startTime: UInt64

    init?(pid: pid_t?) {
        guard let pid, let startTime = ProcessInfoReader.startTime(of: pid) else { return nil }
        self.pid = pid
        self.startTime = startTime
    }

    var isRunning: Bool { ProcessInfoReader.startTime(of: pid) == startTime }
}

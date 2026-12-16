import Foundation
import MTermSessionHost
import SwiftTerm

/// The exact process a pane starts. The session helper and the in-process
/// path receive the same executable, arguments, environment and directory.
struct TerminalShellLaunch: Equatable {
    var executable: String
    var arguments: [String]
    var environment: [String]
    var currentDirectory: String?
}

/// How a pane gets its shell once it has a real size.
enum TerminalShellRoute: Equatable {
    /// Take over a session that kept running in the helper.
    case attach(SessionInfo)
    /// Have the helper fork a new shell.
    case spawn
    /// Fork in-process (today's behavior and the permanent fallback).
    case local
}

/// App side of the Tier A session helper (`MTermSessionHost`).
///
/// - Owns the connection: launched lazily with `connectOrLaunch()` before the
///   first shell starts while "Keep Terminals Running" is selected. A failed
///   launch (ad-hoc build, launchd refusal, crash loop) leaves new shells
///   in-process for the rest of the run and posts one non-modal notice.
/// - Is the single reader of `SessionHostClient.events`.
/// - Maps session IDs to the panes holding helper-backed PTYs.
///
/// Switching the quit setting affects only shells started afterwards: an
/// in-process shell cannot move into the helper, and a helper-hosted shell
/// is killed on a quit that does not keep terminals running.
@MainActor
final class TerminalSessionHosting: ObservableObject {
    /// Shown once per run when the helper was wanted but is unavailable.
    @Published private(set) var notice: String?

    /// "Keep Terminals Running" is selected; new shells go to the helper.
    var isEnabled: Bool

    /// Scrollback lines kept in the snapshot sent with a detach.
    var snapshotScrollbackLines: () -> Int = { 10_000 }

    private let connectOrLaunch: () async -> SessionHostAvailability
    private let connectToRunningHelper: () async -> SessionHostClient?
    private var client: SessionHostClient?
    private var connectTask: Task<SessionHostClient?, Never>?
    private var bootstrapTask: Task<Void, Never>?
    private var didFailLaunch = false
    /// A quit that keeps helper sessions running has begun: nothing new may
    /// be adopted (the registry would SIGKILL it) and nothing is killed.
    private(set) var isQuitKeepingSessions = false
    /// Live helper sessions named by the restored workspace, not yet claimed.
    private var reattachable: [UUID: SessionInfo] = [:]
    /// Routed to `.attach` but not attached yet.
    private var claimed: Set<UUID> = []
    private var hosted: [UUID: HostedSession] = [:]

    private final class HostedSession {
        /// Nil once the helper connection is gone: the PTY then behaves like
        /// an in-process one and is stopped on quit.
        var client: SessionHostClient?
        weak var view: FileDroppableTerminalView?
        let foregroundCommand: () -> String?
        let onExit: () -> Void
        var isReleased = false

        init(client: SessionHostClient, view: FileDroppableTerminalView,
             foregroundCommand: @escaping () -> String?, onExit: @escaping () -> Void) {
            self.client = client
            self.view = view
            self.foregroundCommand = foregroundCommand
            self.onExit = onExit
        }
    }

    init(
        isEnabled: Bool,
        connectOrLaunch: @escaping () async -> SessionHostAvailability,
        connectToRunningHelper: @escaping () async -> SessionHostClient?
    ) {
        self.isEnabled = isEnabled
        self.connectOrLaunch = connectOrLaunch
        self.connectToRunningHelper = connectToRunningHelper
    }

    /// The installed helper (bundle mode inside a packaged app, development
    /// mode next to a `swift build` binary).
    convenience init(isEnabled: Bool, configuration: SessionHostLauncher.Configuration = .init()) {
        let launcher = SessionHostLauncher(configuration: configuration)
        self.init(
            isEnabled: isEnabled,
            connectOrLaunch: { await launcher.connectOrLaunch() },
            connectToRunningHelper: {
                try? await SessionHostClient.connect(
                    paths: configuration.paths,
                    historyRoot: configuration.historyRoot,
                    clientName: configuration.clientName,
                    timeout: 2)
            })
    }

    /// Helper sessions this run holds or has yet to take over: a quit must
    /// detach or end them.
    var hasHelperSessions: Bool { !hosted.isEmpty || !reattachable.isEmpty || !claimed.isEmpty }

    func isHosted(_ id: UUID) -> Bool { hosted[id] != nil }

    /// The pane's PTY belongs to a helper session that outlives this quit:
    /// tearing the pane down must release the descriptor, never signal.
    func isKeptRunningOnQuit(_ id: UUID) -> Bool {
        isQuitKeepingSessions && hosted[id]?.client != nil
    }

    // MARK: Launch

    /// Looks for sessions that survived the last quit. With the setting on,
    /// the helper is launched now (before any shell starts); with it off an
    /// already running helper is still adopted so its sessions come back.
    /// Dead sessions are forgotten (their panes cold-restore); live sessions
    /// the workspace no longer names are stopped when `pruneUnknown`.
    func start(knownSessionIDs: Set<UUID>, pruneUnknown: Bool) {
        guard bootstrapTask == nil else { return }
        bootstrapTask = Task { [weak self] in
            guard let self else { return }
            let client = isEnabled ? await connect() : await adoptRunningHelper()
            guard let client else { return }
            guard let sessions = try? await client.list() else { return }
            for info in sessions where !info.isAttached {
                if info.isAlive && knownSessionIDs.contains(info.sessionID) {
                    reattachable[info.sessionID] = info
                } else if !info.isAlive || pruneUnknown {
                    if info.isAlive { try? await client.kill(sessionID: info.sessionID) }
                    try? await client.forget(sessionID: info.sessionID)
                }
            }
        }
    }

    /// Decides how `id`'s pane starts its shell. Waits for `start` and, when
    /// the helper is wanted but not connected yet, for its launch.
    func route(for id: UUID) async -> TerminalShellRoute {
        await bootstrapTask?.value
        if client != nil, let info = reattachable.removeValue(forKey: id) {
            claimed.insert(id)
            return .attach(info)
        }
        guard isEnabled, await connect() != nil else { return .local }
        return .spawn
    }

    private func connect() async -> SessionHostClient? {
        if let client { return client }
        if let connectTask { return await connectTask.value }
        guard !didFailLaunch else { return nil }
        // Main-actor task: the client is adopted (and the event reader
        // started) before any waiter resumes and uses it.
        let task = Task<SessionHostClient?, Never> { [weak self, connectOrLaunch] in
            let availability = await connectOrLaunch()
            guard let self else { return nil }
            connectTask = nil
            switch availability {
            case .connected(let connected):
                adopt(connected)
                return connected
            case .unavailable(let reason):
                launchFailed(reason)
                return nil
            }
        }
        connectTask = task
        return await task.value
    }

    private func adoptRunningHelper() async -> SessionHostClient? {
        guard let running = await connectToRunningHelper() else { return nil }
        adopt(running)
        return running
    }

    private func launchFailed(_ reason: String) {
        guard !didFailLaunch else { return }
        didFailLaunch = true
        notice = "Terminals will stop when mTerm quits: the session helper is unavailable (\(reason))."
    }

    func dismissNotice() {
        notice = nil
    }

    private func adopt(_ newClient: SessionHostClient) {
        guard client !== newClient else { return }
        client = newClient
        let events = newClient.events
        Task { [weak self, weak newClient] in
            for await event in events {
                guard let self else { return }
                self.handle(event, from: newClient)
            }
        }
    }

    private func handle(_ event: SessionHostEvent, from source: SessionHostClient?) {
        switch event {
        case .exited(let id, _):
            // The pane's adopted process reports the same exit with a nil
            // code; both paths run the pane's idempotent exit handling.
            hosted[id]?.onExit()
        case .revoked(let id):
            guard let session = hosted.removeValue(forKey: id) else { return }
            session.isReleased = true
            session.view?.releaseProcess()
        case .disconnected:
            guard let source, client === source else { return }
            client = nil
            reattachable.removeAll()
            for session in hosted.values where session.client === source {
                session.client = nil
            }
        }
    }

    // MARK: Panes

    /// Takes over a live helper session. The view's grid is pinned to the
    /// PTY's before the process is adopted, so nothing reaches the PTY. The
    /// pin stays until `paneBecameVisible`: the caller unpins a visible pane
    /// once the reattached foreground state is applied, so its one resize
    /// reflows a foreground program's output. The helper's snapshot is fed
    /// first; the cold seed and the resume command are not used. Returns
    /// what happened while no app held the session.
    func attach(
        _ id: UUID,
        info: SessionInfo,
        into view: FileDroppableTerminalView,
        foregroundCommand: @escaping () -> String?,
        onExit: @escaping () -> Void
    ) async throws -> DetachedMetadata {
        claimed.remove(id)
        guard let client else { throw SessionHostError(.disconnected) }
        let attached: AttachedSession
        do {
            attached = try await client.attach(sessionID: id)
        } catch {
            // Never leave an unreachable shell running behind a cold restore,
            // unless the app is quitting and keeps it.
            if !isQuitKeepingSessions {
                try? await client.kill(sessionID: id)
                try? await client.forget(sessionID: id)
            }
            throw error
        }
        guard !isQuitKeepingSessions else {
            // The quit already untracked its sessions; adopting now would
            // register a shell the quit then kills. The helper keeps it when
            // this connection closes and rebuilds its screen.
            close(attached.masterFD)
            throw SessionHostError(.disconnected, "mTerm is quitting")
        }
        view.reattachedGrid = TerminalGridSize(columns: attached.info.cols, rows: attached.info.rows)
        if let snapshot = attached.snapshot, !snapshot.isEmpty {
            view.feed(byteArray: snapshot[...])
        }
        hosted[id] = HostedSession(client: client, view: view,
                                   foregroundCommand: foregroundCommand, onExit: onExit)
        view.adoptProcess(masterFd: attached.masterFD, pid: attached.info.pid)
        return attached.metadata
    }

    /// Has the helper fork `launch` at the view's current grid and pixel
    /// size, then adopts the PTY. Feed any cold seed before calling.
    func spawn(
        _ id: UUID,
        launch: TerminalShellLaunch,
        in view: FileDroppableTerminalView,
        foregroundCommand: @escaping () -> String?,
        onExit: @escaping () -> Void
    ) async throws -> pid_t {
        guard let client else { throw SessionHostError(.disconnected) }
        let size = view.getWindowSize()
        let spawned = try await client.spawn(SpawnRequest(
            sessionID: id,
            executable: launch.executable,
            arguments: launch.arguments,
            environment: launch.environment,
            currentDirectory: launch.currentDirectory,
            cols: Int(size.ws_col),
            rows: Int(size.ws_row),
            pixelWidth: Int(size.ws_xpixel),
            pixelHeight: Int(size.ws_ypixel)))
        guard !isQuitKeepingSessions else {
            close(spawned.masterFD)
            throw SessionHostError(.disconnected, "mTerm is quitting")
        }
        hosted[id] = HostedSession(client: client, view: view,
                                   foregroundCommand: foregroundCommand, onExit: onExit)
        view.adoptProcess(masterFd: spawned.masterFD, pid: spawned.info.pid)
        // The pane may have been resized while the request was in flight.
        let terminal = view.getTerminal()
        if terminal.cols != spawned.info.cols || terminal.rows != spawned.info.rows {
            view.sizeChanged(source: view, newCols: terminal.cols, newRows: terminal.rows)
        }
        return spawned.info.pid
    }

    /// The pane is shown: its grid follows the pane frame again.
    func paneBecameVisible(_ view: FileDroppableTerminalView) {
        view.reattachedGrid = nil
    }

    /// The shell exited on its own; the helper's record is dropped.
    func sessionDidExit(_ id: UUID) {
        guard let session = hosted.removeValue(forKey: id), let client = session.client else { return }
        Task { try? await client.forget(sessionID: id) }
    }

    /// The pane went away: the session was closed (sidebar, workspace
    /// removal, iPad `terminate`), so its helper session is killed and
    /// forgotten. A quit that keeps terminals running leaves it alone.
    func paneWasDismantled(_ id: UUID) {
        guard !isQuitKeepingSessions else { return }
        if claimed.remove(id) != nil, let client {
            // Closed before its attach ran: the shell is still in the helper.
            Task {
                try? await client.kill(sessionID: id)
                try? await client.forget(sessionID: id)
            }
        }
        terminate(id)
    }

    /// Kill + forget for one helper session.
    func terminate(_ id: UUID) {
        guard let session = hosted.removeValue(forKey: id), !session.isReleased,
              let client = session.client else { return }
        Task {
            try? await client.kill(sessionID: id)
            try? await client.forget(sessionID: id)
        }
    }

    // MARK: Quit

    /// Sessions that will outlive the app: helper-backed and not released.
    /// Untrack them in `TerminalProcessRegistry` before it stops the rest.
    func sessionsKeptRunningOnQuit() -> [UUID] {
        isQuitKeepingSessions = true
        return hosted.compactMap { id, session in
            session.client != nil && !session.isReleased ? id : nil
        }
    }

    /// Hands every helper-backed session back: stop reading the PTY (data
    /// already read reaches the view first), snapshot the screen as it
    /// stands, then `detach`. A session whose detach does not complete still
    /// survives: the helper keeps it when the connection closes and rebuilds
    /// its screen from the last history checkpoint.
    func detachAll(title: (UUID) -> String?) async {
        isQuitKeepingSessions = true
        for (id, session) in hosted {
            guard let client = session.client, !session.isReleased, let view = session.view else { continue }
            session.isReleased = true
            await withCheckedContinuation { continuation in
                view.releaseProcess { continuation.resume() }
            }
            let snapshot = RemoteScreenSnapshot.captureForHandover(
                view.getTerminal(),
                maxScrollbackLines: snapshotScrollbackLines())
            let shellState: ShellCommandState = session.foregroundCommand().map { .running(command: $0) } ?? .idle
            try? await client.detach(sessionID: id, snapshot: snapshot, title: title(id), shellState: shellState)
        }
        hosted.removeAll()
    }

    /// Kill + forget every helper session this app holds, plus survivors of
    /// the last quit no pane has taken over yet ("Quit and Close All
    /// Terminals" and the quit settings that stop terminals).
    func terminateAll() async {
        var targets: [(UUID, SessionHostClient)] = hosted.compactMap { id, session in
            guard let client = session.client, !session.isReleased else { return nil }
            return (id, client)
        }
        if let client {
            targets += (Set(reattachable.keys).union(claimed)).map { ($0, client) }
        }
        hosted.removeAll()
        reattachable.removeAll()
        claimed.removeAll()
        for (id, client) in targets {
            try? await client.kill(sessionID: id)
            try? await client.forget(sessionID: id)
        }
    }
}

/// A terminal grid in cells.
struct TerminalGridSize: Equatable {
    var columns: Int
    var rows: Int
}

import AppKit
import Darwin
import SwiftTerm
import XCTest
@testable import MTermSessionHost
@testable import mTerm

/// Tier A in the app: a pane's shell lives in the session helper, survives
/// its view, and a later view takes it over without resizing it. The helper
/// runs in-process on a temporary socket; panes are real
/// `FileDroppableTerminalView`s.
@MainActor
final class TerminalSessionHostingTests: XCTestCase {
    private var base: URL!
    private var server: SessionHostServer!
    private var clients: [SessionHostClient] = []

    private var paths: SessionHostPaths {
        SessionHostPaths(root: base.appendingPathComponent("host", isDirectory: true))
    }

    private var historyRoot: URL { base.appendingPathComponent("history", isDirectory: true) }
    private var work: URL { base.appendingPathComponent("work", isDirectory: true) }

    override func setUp() async throws {
        // Short on purpose so the socket stays inside the root.
        base = URL(fileURLWithPath: "/tmp", isDirectory: true)
            .appendingPathComponent("mtha-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: historyRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        var configuration = SessionHostServerConfiguration(paths: paths)
        configuration.idleCheckInterval = nil
        configuration.killEscalationDelay = 0.1
        server = SessionHostServer(configuration: configuration)
        try server.start()
    }

    override func tearDown() async throws {
        clients.forEach { $0.close() }
        clients.removeAll()
        server?.stop(terminatingSessions: true)
        server = nil
        if let base { try? FileManager.default.removeItem(at: base) }
    }

    // MARK: Helpers

    private func connect() async throws -> SessionHostClient {
        let client = try await SessionHostClient.connect(paths: paths, historyRoot: historyRoot, clientName: "test")
        clients.append(client)
        return client
    }

    /// A hosting layer as one app run sees it: its own helper connection.
    private func makeHosting(enabled: Bool = true) -> TerminalSessionHosting {
        TerminalSessionHosting(
            isEnabled: enabled,
            connectOrLaunch: { [unowned self] in
                do {
                    return .connected(try await connect())
                } catch {
                    return .unavailable(reason: "\(error)")
                }
            },
            connectToRunningHelper: { [unowned self] in try? await connect() })
    }

    private func makeView(width: CGFloat = 700, height: CGFloat = 400) -> FileDroppableTerminalView {
        FileDroppableTerminalView(frame: CGRect(x: 0, y: 0, width: width, height: height))
    }

    private var environment: [String] {
        ["PATH=/usr/bin:/bin:/usr/sbin:/sbin", "TERM=xterm-256color", "LANG=en_US.UTF-8",
         "PS1=$ ", "W=\(work.path)"]
    }

    private func text(of view: TerminalView) -> String {
        let terminal = view.getTerminal()
        var row = terminal.buffer.totalLinesTrimmed
        var lines: [String] = []
        while let line = terminal.getScrollInvariantLine(row: row) {
            lines.append(line.translateToString(trimRight: true))
            row += 1
        }
        return lines.joined(separator: "\n")
    }

    private func waitUntil(timeout: TimeInterval = 10, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return condition()
    }

    private func processExists(_ pid: pid_t) -> Bool {
        kill(pid, 0) == 0 || errno == EPERM
    }

    private func type(_ text: String, into view: FileDroppableTerminalView) {
        view.send(txt: text)
    }

    // MARK: Survival and reattach

    func testHostedShellOutlivesItsViewAndANewViewTakesItOver() async throws {
        let id = UUID()
        let firstRun = makeHosting()
        firstRun.start(knownSessionIDs: [], pruneUnknown: false)
        let route = await firstRun.route(for: id)
        XCTAssertEqual(route, .spawn)

        var firstView: FileDroppableTerminalView? = makeView()
        let pid = try await firstRun.spawn(
            id,
            launch: TerminalShellLaunch(executable: "/bin/sh", arguments: [], environment: environment,
                                        currentDirectory: work.path),
            in: firstView!, foregroundCommand: { nil }, onExit: {})
        type("echo before-$((40+2))\r", into: firstView!)
        let printed = await waitUntil { self.text(of: firstView!).contains("before-42") }
        XCTAssertTrue(printed, text(of: firstView!))

        // Output that arrives while no app holds the session.
        type("(sleep 0.4; echo while-detached-$((5*5))) &\r", into: firstView!)
        try? await Task.sleep(nanoseconds: 100_000_000)

        // ⌘Q with "Keep Terminals Running": hand the PTY back, drop the view.
        XCTAssertEqual(firstRun.sessionsKeptRunningOnQuit(), [id])
        await firstRun.detachAll { _ in "a title" }
        XCTAssertFalse(firstRun.hasHelperSessions)
        firstView?.terminate()
        firstView = nil
        try? await Task.sleep(nanoseconds: 700_000_000)
        XCTAssertTrue(processExists(pid), "the shell must survive its view")

        // Next launch: the restored workspace names the session.
        let secondRun = makeHosting()
        secondRun.start(knownSessionIDs: [id], pruneUnknown: true)
        guard case .attach(let info) = await secondRun.route(for: id) else {
            return XCTFail("a live helper session must be reattached")
        }
        XCTAssertEqual(info.pid, pid)

        let secondView = makeView(width: 900, height: 500)
        var exits = 0
        let metadata = try await secondRun.attach(
            id, info: info, into: secondView,
            foregroundCommand: { nil }, onExit: { exits += 1 })
        XCTAssertEqual(metadata.title, "a title")
        XCTAssertEqual(metadata.shellState, .idle, "the detach reported the idle prompt")
        let restored = text(of: secondView)
        XCTAssertTrue(restored.contains("before-42"), restored)
        XCTAssertTrue(restored.contains("while-detached-25"), restored)

        type("echo after-$((1+1))\r", into: secondView)
        let flowed = await waitUntil { self.text(of: secondView).contains("after-2") }
        XCTAssertTrue(flowed, text(of: secondView))

        // Closing the session kills it in the helper.
        secondRun.terminate(id)
        let ended = await waitUntil { !self.processExists(pid) }
        XCTAssertTrue(ended)
        XCTAssertEqual(exits, 0, "a killed session is closed, not reported as exiting")
        secondView.terminate()
    }

    /// Report §10 Phase 4 item 9: taking over hidden sessions, then parking
    /// their panes at the deck size, never changes a PTY's size (no SIGWINCH
    /// that would make an agent clear and replay its transcript).
    func testReattachingHiddenSessionsNeverResizesTheirPTYs() async throws {
        let grids = [(cols: 80, rows: 24), (cols: 100, rows: 30), (cols: 132, rows: 43)]
        let setup = try await connect()
        var ids: [UUID] = []
        for (index, grid) in grids.enumerated() {
            let id = UUID()
            ids.append(id)
            let spawned = try await setup.spawn(SpawnRequest(
                sessionID: id, executable: "/bin/sh",
                arguments: ["-c", "trap 'echo x >> \"$W/winch-\(index)\"' WINCH; echo ready-\(index); while :; do sleep 0.05; done"],
                environment: environment, currentDirectory: work.path,
                cols: grid.cols, rows: grid.rows))
            close(spawned.masterFD)
            try await setup.detach(sessionID: id, snapshot: Array("old screen \(index)\r\n".utf8))
        }

        let hosting = makeHosting()
        hosting.start(knownSessionIDs: Set(ids), pruneUnknown: true)
        var views: [FileDroppableTerminalView] = []
        for id in ids {
            guard case .attach(let info) = await hosting.route(for: id) else {
                return XCTFail("expected a reattach")
            }
            // Never shown, so parked at the deck size.
            let view = makeView(width: 1200, height: 800)
            _ = try await hosting.attach(id, info: info, into: view,
                                         foregroundCommand: { nil }, onExit: {})
            views.append(view)
        }
        // Layout churn while hidden: re-parking and a window resize.
        for view in views {
            view.setFrameSize(NSSize(width: 1200, height: 800))
            view.setFrameSize(NSSize(width: 640, height: 300))
        }
        try? await Task.sleep(nanoseconds: 400_000_000)

        let listed = try await setup.list()
        for (index, id) in ids.enumerated() {
            let info = try XCTUnwrap(listed.first { $0.sessionID == id })
            XCTAssertEqual(info.cols, grids[index].cols, "session \(index)")
            XCTAssertEqual(info.rows, grids[index].rows, "session \(index)")
            XCTAssertEqual(views[index].getTerminal().cols, grids[index].cols, "the view follows the PTY grid")
            XCTAssertEqual(views[index].getTerminal().rows, grids[index].rows)
            XCTAssertFalse(FileManager.default.fileExists(atPath: work.appendingPathComponent("winch-\(index)").path),
                           "session \(index) received SIGWINCH")
            XCTAssertTrue(text(of: views[index]).contains("old screen \(index)"))
        }

        // Showing a pane hands its grid back to the pane frame: one resize.
        hosting.paneBecameVisible(views[0])
        let resized = await waitUntil {
            FileManager.default.fileExists(atPath: self.work.appendingPathComponent("winch-0").path)
        }
        XCTAssertTrue(resized, "positive control: a shown pane resizes its PTY")
        XCTAssertNotEqual(views[0].getTerminal().cols, grids[0].cols)

        for (id, view) in zip(ids, views) {
            hosting.terminate(id)
            view.terminate()
        }
    }

    func testHelperExitEventReachesThePane() async throws {
        let id = UUID()
        let hosting = makeHosting()
        hosting.start(knownSessionIDs: [], pruneUnknown: false)
        _ = await hosting.route(for: id)
        let view = makeView()
        var exits = 0
        _ = try await hosting.spawn(
            id,
            launch: TerminalShellLaunch(executable: "/bin/sh", arguments: ["-c", "sleep 0.2; exit 3"],
                                        environment: environment, currentDirectory: work.path),
            in: view, foregroundCommand: { nil }, onExit: { exits += 1 })
        let exited = await waitUntil { exits > 0 }
        XCTAssertTrue(exited)
        hosting.sessionDidExit(id)
        XCTAssertFalse(hosting.isHosted(id))
        let observer = try await connect()
        var remaining = try await observer.list().map(\.sessionID)
        let deadline = Date().addingTimeInterval(5)
        while remaining.contains(id), Date() < deadline {
            try? await Task.sleep(nanoseconds: 20_000_000)
            remaining = try await observer.list().map(\.sessionID)
        }
        XCTAssertFalse(remaining.contains(id), "the helper forgets a session that exited")
        view.terminate()
    }

    // MARK: Keep-running quit races

    private func helperSessions() async throws -> [SessionInfo] {
        try await connect().list()
    }

    /// Review P2: a spawn or attach that completes after a keep-running quit
    /// began must not be adopted (the registry would SIGKILL the shell);
    /// the helper keeps the session.
    func testSpawnAndAttachLandingDuringAKeepRunningQuitAreLeftToTheHelper() async throws {
        let survivor = UUID()
        let setup = try await connect()
        let spawnedSurvivor = try await setup.spawn(SpawnRequest(
            sessionID: survivor, executable: "/bin/sh", arguments: ["-c", "while :; do sleep 1; done"],
            environment: environment, currentDirectory: work.path, cols: 80, rows: 24))
        close(spawnedSurvivor.masterFD)
        try await setup.detach(sessionID: survivor, snapshot: [])

        let hosting = makeHosting()
        hosting.start(knownSessionIDs: [survivor], pruneUnknown: false)
        guard case .attach(let info) = await hosting.route(for: survivor) else {
            return XCTFail("expected a reattach")
        }
        let fresh = UUID()
        let freshRoute = await hosting.route(for: fresh)
        XCTAssertEqual(freshRoute, .spawn)
        let attachView = makeView()
        let spawnView = makeView()
        let attaching = Task {
            try await hosting.attach(survivor, info: info, into: attachView,
                                     foregroundCommand: { nil }, onExit: {})
        }
        let spawning = Task {
            try await hosting.spawn(
                fresh,
                launch: TerminalShellLaunch(executable: "/bin/sh", arguments: ["-c", "while :; do sleep 1; done"],
                                            environment: environment, currentDirectory: work.path),
                in: spawnView, foregroundCommand: { nil }, onExit: {})
        }
        // ⌘Q with "Keep Terminals Running" while both requests are in flight.
        XCTAssertEqual(hosting.sessionsKeptRunningOnQuit(), [])

        do {
            _ = try await attaching.value
            XCTFail("an attach landing during the quit must not be adopted")
        } catch {}
        do {
            _ = try await spawning.value
            XCTFail("a spawn landing during the quit must not be adopted")
        } catch {}
        XCTAssertFalse(attachView.process.running)
        XCTAssertFalse(spawnView.process.running)
        XCTAssertFalse(hosting.isHosted(survivor))
        XCTAssertFalse(hosting.isHosted(fresh))
        let sessions = try await helperSessions()
        for id in [survivor, fresh] {
            XCTAssertEqual(sessions.first { $0.sessionID == id }?.isAlive, true, "\(id) must survive the quit")
        }
        try await setup.kill(sessionID: survivor)
        try await setup.kill(sessionID: fresh)
    }

    func testPaneStartLandingDuringAKeepRunningQuitStartsNothing() async throws {
        let hosting = makeHosting()
        hosting.start(knownSessionIDs: [], pruneUnknown: false)
        let coordinator = TerminalHostView.Coordinator(restorationIntent: nil, isVisible: true)
        let view = makeView()
        var registered: [pid_t] = []
        var startedInProcess = false
        coordinator.startHostedShell(
            hosting: hosting, view: view,
            launch: TerminalShellLaunch(executable: "/bin/sh", arguments: [], environment: environment,
                                        currentDirectory: work.path),
            reattachedForeground: nil,
            feedSeed: {},
            startInProcess: { startedInProcess = true },
            onProcessStarted: { registered.append($0) })
        _ = hosting.sessionsKeptRunningOnQuit()
        try? await Task.sleep(nanoseconds: 500_000_000)

        XCTAssertEqual(registered, [], "nothing may join the registry the quit is about to kill")
        XCTAssertFalse(startedInProcess)
        XCTAssertFalse(view.process.running)
    }

    /// Review P3: tearing a pane down after the quit's time cap must not
    /// SIGTERM a shell the helper keeps.
    func testDismantlingAKeptPaneReleasesItsShellWithoutSignalling() async throws {
        let id = UUID()
        let hosting = makeHosting()
        hosting.start(knownSessionIDs: [], pruneUnknown: false)
        _ = await hosting.route(for: id)
        let view = makeView()
        let pid = try await hosting.spawn(
            id,
            launch: TerminalShellLaunch(
                executable: "/bin/sh",
                arguments: ["-c", "trap 'echo x > \"$W/term\"; exit 0' TERM; echo armed; while :; do sleep 0.05; done"],
                environment: environment, currentDirectory: work.path),
            in: view, foregroundCommand: { nil }, onExit: {})
        let armed = await waitUntil { self.text(of: view).contains("armed") }
        XCTAssertTrue(armed)
        let coordinator = TerminalHostView.Coordinator(restorationIntent: nil, isVisible: true)
        coordinator.sessionID = id
        coordinator.hosting = hosting
        coordinator.didStartProcess = true
        var tornDown = false
        coordinator.onProcessTeardown = { tornDown = true }

        _ = hosting.sessionsKeptRunningOnQuit()
        TerminalHostView.dismantleNSView(view, coordinator: coordinator)
        try? await Task.sleep(nanoseconds: 400_000_000)

        XCTAssertFalse(tornDown, "a kept session is not cleaned up like a closed one")
        XCTAssertTrue(processExists(pid))
        XCTAssertFalse(FileManager.default.fileExists(atPath: work.appendingPathComponent("term").path),
                       "the shell received SIGTERM")

        // The app exits: its connection drops and the helper takes the
        // session back (and drains its PTY again).
        clients.forEach { $0.close() }
        clients.removeAll()
        let survivor = try await connect()
        var info = try await survivor.list().first { $0.sessionID == id }
        let deadline = Date().addingTimeInterval(5)
        while info?.isAttached == true, Date() < deadline {
            try? await Task.sleep(nanoseconds: 20_000_000)
            info = try await survivor.list().first { $0.sessionID == id }
        }
        XCTAssertEqual(info?.isAlive, true)
        XCTAssertEqual(info?.isAttached, false)
        try await survivor.kill(sessionID: id)
    }

    /// PTY primaries this process holds open.
    private func openPTYPrimaryCount() -> Int {
        let descriptors = (try? FileManager.default.contentsOfDirectory(atPath: "/dev/fd")) ?? []
        return descriptors.compactMap { Int32($0) }.filter { ptsname($0) != nil }.count
    }

    /// Review P3: a pane closed while its spawn was in flight still adopts
    /// the PTY when the spawn lands; it must close that descriptor too, not
    /// only have the helper kill the shell.
    func testPaneClosedMidSpawnReleasesThePTYItAdopted() async throws {
        let id = UUID()
        let hosting = makeHosting()
        hosting.start(knownSessionIDs: [], pruneUnknown: false)
        let baseline = openPTYPrimaryCount()
        let coordinator = TerminalHostView.Coordinator(restorationIntent: nil, isVisible: true)
        coordinator.sessionID = id
        coordinator.hosting = hosting
        let view = makeView()
        var registered: [pid_t] = []
        var startedInProcess = false
        coordinator.startHostedShell(
            hosting: hosting, view: view,
            launch: TerminalShellLaunch(executable: "/bin/sh", arguments: ["-c", "while :; do sleep 1; done"],
                                        environment: environment, currentDirectory: work.path),
            reattachedForeground: nil,
            // Runs right before the spawn request: the pane closes meanwhile.
            feedSeed: { coordinator.isDismantled = true },
            startInProcess: { startedInProcess = true },
            onProcessStarted: { registered.append($0) })

        let landed = await waitUntil { view.process.isAdopted }
        XCTAssertTrue(landed, "the spawn lands after the pane closed")
        XCTAssertEqual(registered, [])
        XCTAssertFalse(startedInProcess)
        let released = await waitUntil(timeout: 5) { self.openPTYPrimaryCount() <= baseline }
        XCTAssertTrue(released, "the adopted PTY descriptor leaked")
        let observer = try await connect()
        var remaining = try await observer.list().map(\.sessionID)
        let deadline = Date().addingTimeInterval(5)
        while remaining.contains(id), Date() < deadline {
            try? await Task.sleep(nanoseconds: 20_000_000)
            remaining = try await observer.list().map(\.sessionID)
        }
        XCTAssertFalse(remaining.contains(id), "the closed pane's helper session is killed")
    }

    // MARK: Restore typing

    /// A restored workspace whose hidden pane `id` holds a Claude resume;
    /// `resumeHeld` marks a v1.1.66 snapshot that quit before typing it.
    private func makeStore(hiddenRestoreOf id: UUID, claudeID: UUID, resumeHeld: Bool) -> WorkspaceStore {
        let shown = UUID()
        func session(_ sessionID: UUID, agent: AgentResumeDescriptor?) -> SessionSnapshot {
            SessionSnapshot(id: sessionID, stableTitle: "T", workingDirectory: work.path, workspaceID: nil,
                            createdAt: Date(timeIntervalSince1970: 1), wasManuallyRenamed: false,
                            activeAgent: agent)
        }
        var hidden = session(id, agent: .claude(sessionID: claudeID))
        hidden.resumeHeld = resumeHeld ? true : nil
        let snapshotStore = WorkspaceSnapshotStore(fileURL: base.appendingPathComponent("workspace-v1.json"))
        snapshotStore.flush(WorkspaceSnapshot(
            schemaVersion: WorkspaceSnapshot.currentSchemaVersion,
            sessions: [session(shown, agent: nil), hidden],
            grid: PaneGridSnapshot(columns: [.init(panes: [shown], widthFraction: 1, rowFraction: 0.5)]),
            savedGrid: nil,
            selectedSessionID: shown,
            isSidebarVisible: true,
            sessionSequence: 2))
        return WorkspaceStore(defaults: UserDefaults(suiteName: UUID().uuidString)!,
                              snapshotStore: snapshotStore)
    }

    /// A hidden restored pane types its resume at the shell's first idle
    /// prompt, like a visible one, so its agent title and icon come back at
    /// launch instead of when the pane is first shown.
    func testHiddenRestoredPaneTypesItsResumeAtFirstIdle() async throws {
        let id = UUID()
        let claudeID = UUID()
        let store = makeStore(hiddenRestoreOf: id, claudeID: claudeID, resumeHeld: false)
        XCTAssertFalse(store.grid.paneIDs.contains(id), "the pane is hidden")
        let coordinator = TerminalHostView.Coordinator(
            restorationIntent: store.restorationIntent(for: id),
            restorationLaunch: store.restorationLaunch(for: id),
            isVisible: false)
        let view = makeView()
        coordinator.sessionID = id
        coordinator.terminal = view
        coordinator.onRestorationLaunched = { store.reportRestorationLaunched(id) }
        coordinator.installShellIntegrationHandler(on: view) { command, commandLine in
            store.setForeground(id, command: command, commandLine: commandLine)
        }
        // A stand-in shell: one idle prompt marker, then echo the typed line.
        view.startProcess(
            executable: "/bin/sh",
            args: ["-c", "printf '\\033]633;idle\\007$ '; read line; echo \"got:$line\"; sleep 5"],
            environment: environment,
            currentDirectory: work.path)

        let expected = "got:claude --resume '\(claudeID.uuidString.lowercased())'"
        let typed = await waitUntil { self.text(of: view).contains(expected) }
        XCTAssertTrue(typed, text(of: view))
        XCTAssertEqual(store.restorationIntent(for: id), .claude(sessionID: claudeID))
        view.terminate()
    }

    /// Review P1 (v1.1.66 compatibility): the idle shell of a hidden pane
    /// whose resume v1.1.66 held survived the quit in the helper; the
    /// reattach types the resume at once, hidden or not.
    private func assertUntypedResumeIsTypedAtReattach(
        detachedState: ShellCommandState?,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        let id = UUID()
        let claudeID = UUID()
        let setup = try await connect()
        let spawned = try await setup.spawn(SpawnRequest(
            sessionID: id, executable: "/bin/sh", arguments: [],
            environment: environment, currentDirectory: work.path, cols: 100, rows: 30))
        close(spawned.masterFD)
        try await setup.detach(sessionID: id, snapshot: Array("$ ".utf8), shellState: detachedState)

        let store = makeStore(hiddenRestoreOf: id, claudeID: claudeID, resumeHeld: true)
        XCTAssertTrue(store.wasResumeUntypedAtQuit(id), file: file, line: line)
        let hosting = makeHosting()
        hosting.start(knownSessionIDs: [id], pruneUnknown: false)
        let coordinator = TerminalHostView.Coordinator(
            restorationIntent: store.restorationIntent(for: id),
            restorationLaunch: store.restorationLaunch(for: id),
            resumeUntypedAtQuit: store.wasResumeUntypedAtQuit(id),
            isVisible: false)
        let view = makeView()
        coordinator.sessionID = id
        coordinator.terminal = view
        coordinator.hosting = hosting
        coordinator.onReattached = { store.reportReattached(id, foregroundCommand: $0) }
        coordinator.onRestorationLaunched = { store.reportRestorationLaunched(id) }
        var startedInProcess = false
        coordinator.startHostedShell(
            hosting: hosting, view: view,
            launch: TerminalShellLaunch(executable: "/bin/sh", arguments: [], environment: environment,
                                        currentDirectory: work.path),
            reattachedForeground: "claude",
            feedSeed: {},
            startInProcess: { startedInProcess = true },
            onProcessStarted: { _ in })

        let attached = await waitUntil { hosting.isHosted(id) }
        XCTAssertTrue(attached, file: file, line: line)
        XCTAssertFalse(startedInProcess, file: file, line: line)
        XCTAssertNil(coordinator.foregroundCommand, "the shell sits at its prompt", file: file, line: line)
        let expected = "claude --resume '\(claudeID.uuidString.lowercased())'"
        let typed = await waitUntil { self.text(of: view).contains(expected) }
        XCTAssertTrue(typed, text(of: view), file: file, line: line)
        XCTAssertEqual(store.restorationIntent(for: id), .claude(sessionID: claudeID), file: file, line: line)
        XCTAssertFalse(store.wasResumeUntypedAtQuit(id), "typed: the store moved on", file: file, line: line)
        hosting.terminate(id)
        view.terminate()
    }

    func testUntypedResumeIsTypedWhenAKeepRunningQuitReattachesItsIdleShell() async throws {
        try await assertUntypedResumeIsTypedAtReattach(detachedState: .idle)
    }

    /// After an app crash the helper knows no shell state; the v1.1.66 flag
    /// says the agent never started.
    func testUntypedResumeIsTypedWhenACrashLeftItsShellInTheHelper() async throws {
        try await assertUntypedResumeIsTypedAtReattach(detachedState: nil)
    }

    func testUnavailableHelperFallsBackToInProcessWithOneNotice() async {
        let hosting = TerminalSessionHosting(
            isEnabled: true,
            connectOrLaunch: { .unavailable(reason: "ad-hoc build") },
            connectToRunningHelper: { nil })
        hosting.start(knownSessionIDs: [], pruneUnknown: false)
        let first = await hosting.route(for: UUID())
        XCTAssertEqual(first, .local)
        XCTAssertEqual(hosting.notice?.contains("ad-hoc build"), true)
        hosting.dismissNotice()
        let second = await hosting.route(for: UUID())
        XCTAssertEqual(second, .local)
        XCTAssertNil(hosting.notice, "the notice is shown once per run")
    }

    func testDisabledHostingStillReattachesSurvivorsButKeepsNewShellsLocal() async throws {
        let survivor = UUID()
        let setup = try await connect()
        let spawned = try await setup.spawn(SpawnRequest(
            sessionID: survivor, executable: "/bin/sh", arguments: ["-c", "while :; do sleep 1; done"],
            environment: environment, currentDirectory: work.path, cols: 80, rows: 24))
        close(spawned.masterFD)
        try await setup.detach(sessionID: survivor, snapshot: [])
        let orphan = UUID()
        let orphanSpawn = try await setup.spawn(SpawnRequest(
            sessionID: orphan, executable: "/bin/sh", arguments: ["-c", "while :; do sleep 1; done"],
            environment: environment, currentDirectory: work.path, cols: 80, rows: 24))
        close(orphanSpawn.masterFD)
        try await setup.detach(sessionID: orphan, snapshot: [])

        let hosting = makeHosting(enabled: false)
        hosting.start(knownSessionIDs: [survivor], pruneUnknown: true)
        guard case .attach = await hosting.route(for: survivor) else {
            return XCTFail("a survivor of the last quit comes back even with the setting off")
        }
        let fresh = await hosting.route(for: UUID())
        XCTAssertEqual(fresh, .local)
        let orphanGone = await waitUntil { !self.processExists(orphanSpawn.info.pid) }
        XCTAssertTrue(orphanGone, "a live session the workspace no longer names is stopped")
        try await setup.kill(sessionID: survivor)
    }
}

/// A reattached pane resumes nothing: its agent never stopped.
@MainActor
final class TerminalReattachStateTests: XCTestCase {
    func testReattachedAgentPaneTypesNoResumeCommandAndReportsItsAgent() {
        let coordinator = TerminalHostView.Coordinator(
            restorationIntent: .claude(sessionID: UUID()),
            isVisible: true)
        var reported: [String?] = []
        coordinator.onReattached = { reported.append($0) }

        coordinator.didReattach(DetachedMetadata(), assumedForeground: "claude")

        XCTAssertEqual(reported, ["claude"], "unknown state after a crash assumes the recorded agent")
        XCTAssertEqual(coordinator.foregroundCommand, "claude")
        XCTAssertNil(coordinator.restoreCommandCoordinator.shellDidBecomeIdle())
    }

    func testMetadataFromTheDetachedPeriodReachesThePane() {
        let coordinator = TerminalHostView.Coordinator(restorationIntent: nil, isVisible: false)
        var directory: String?
        var attention: [ClaudeIntegration.AttentionKind] = []
        coordinator.onWorkingDirectoryChange = { directory = $0 }
        coordinator.onClaudeAttention = { attention.append($0) }
        var metadata = DetachedMetadata(title: "Claude ✳ refactor")
        metadata.shellState = .running(command: "claude")
        metadata.currentDirectory = "/tmp/project"
        metadata.notifyWhileDetached = true
        metadata.lastNotifyPayload = "notify;\(ClaudeIntegration.payloadMarker);permission_prompt"

        coordinator.didReattach(metadata, assumedForeground: nil)

        XCTAssertEqual(coordinator.foregroundCommand, "claude")
        XCTAssertEqual(directory, "/tmp/project")
        XCTAssertEqual(attention.count, 1)
    }

    func testIdleStateFromTheHelperWinsOverTheRecordedAgent() {
        let coordinator = TerminalHostView.Coordinator(
            restorationIntent: .omp(sessionFile: "/tmp/s.jsonl"), isVisible: true)
        var metadata = DetachedMetadata()
        metadata.shellState = .idle
        coordinator.didReattach(metadata, assumedForeground: "omp")
        XCTAssertNil(coordinator.foregroundCommand)
    }
}

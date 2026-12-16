import XCTest
@testable import mTerm

@MainActor
final class AgentResumeHardeningTests: XCTestCase {
    private var root: URL!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("mterm-resume-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func session(
        _ id: UUID,
        directory: String? = nil,
        agent: AgentResumeDescriptor?,
        launch: AgentLaunchContext? = nil
    ) -> SessionSnapshot {
        SessionSnapshot(
            id: id,
            stableTitle: "T",
            workingDirectory: directory ?? root.path,
            workspaceID: nil,
            createdAt: Date(timeIntervalSince1970: 1),
            wasManuallyRenamed: false,
            activeAgent: agent,
            agentLaunch: launch)
    }

    private func makeStore(
        sessions: [SessionSnapshot],
        visible: [UUID],
        selected: UUID?
    ) -> (WorkspaceStore, WorkspaceSnapshotStore) {
        let snapshotStore = WorkspaceSnapshotStore(fileURL: root.appendingPathComponent("workspace-v1.json"))
        snapshotStore.flush(WorkspaceSnapshot(
            schemaVersion: WorkspaceSnapshot.currentSchemaVersion,
            sessions: sessions,
            grid: PaneGridSnapshot(columns: visible.map {
                .init(panes: [$0], widthFraction: 1 / Double(visible.count), rowFraction: 0.5)
            }),
            savedGrid: nil,
            selectedSessionID: selected,
            isSidebarVisible: true,
            sessionSequence: sessions.count))
        return (reload(snapshotStore), snapshotStore)
    }

    private func reload(_ snapshotStore: WorkspaceSnapshotStore) -> WorkspaceStore {
        WorkspaceStore(
            defaults: UserDefaults(suiteName: UUID().uuidString)!,
            snapshotStore: snapshotStore)
    }

    // MARK: Single claim

    func testOnlyOnePaneClaimsTheSameConversationAndTheVisibleOneWins() {
        let hiddenFirst = UUID()
        let visible = UUID()
        let other = UUID()
        let claude = AgentResumeDescriptor.claude(sessionID: UUID())
        let (store, _) = makeStore(
            sessions: [
                session(hiddenFirst, agent: claude),
                session(visible, agent: claude),
                session(other, agent: .codex(locator: .name("API"))),
            ],
            visible: [visible, other],
            selected: other)

        XCTAssertNil(store.restorationIntent(for: hiddenFirst))
        XCTAssertEqual(store.restorationIntent(for: visible), claude)
        XCTAssertEqual(store.restorationIntent(for: other), .codex(locator: .name("API")))
    }

    func testSelectedPaneWinsTheClaimOverAnotherVisiblePane() {
        let left = UUID()
        let right = UUID()
        let codex = AgentResumeDescriptor.codex(locator: .threadID(UUID()))
        let (store, _) = makeStore(
            sessions: [session(left, agent: codex), session(right, agent: codex)],
            visible: [left, right],
            selected: right)

        XCTAssertNil(store.restorationIntent(for: left))
        XCTAssertEqual(store.restorationIntent(for: right), codex)
    }

    // MARK: Directory

    func testVanishedAgentDirectoryDropsTheResumeButAnExistingOneIsKept() throws {
        let gone = UUID()
        let moved = UUID()
        let agentDirectory = root.appendingPathComponent("project", isDirectory: true)
        try FileManager.default.createDirectory(at: agentDirectory, withIntermediateDirectories: true)
        let (store, _) = makeStore(
            sessions: [
                session(gone, agent: .claude(sessionID: UUID()),
                        launch: AgentLaunchContext(command: "claude", workingDirectory: "/no/such/project")),
                session(moved, directory: "/no/such/pane", agent: .claude(sessionID: UUID()),
                        launch: AgentLaunchContext(command: "claude", workingDirectory: agentDirectory.path)),
            ],
            visible: [gone, moved],
            selected: gone)

        XCTAssertNil(store.restorationIntent(for: gone))
        XCTAssertNil(store.restorationLaunch(for: gone))
        XCTAssertNotNil(store.restorationIntent(for: moved))
        XCTAssertEqual(
            TerminalSessionRestoration.launchDirectory(
                paneDirectory: store.session(for: moved)!.workingDirectory,
                launch: store.restorationLaunch(for: moved)),
            agentDirectory.path,
            "The restored shell starts where the agent ran")
    }

    func testIdleMarkerDirectoryBecomesTheAgentLaunchDirectory() throws {
        let id = UUID()
        let project = root.appendingPathComponent("project", isDirectory: true)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let (store, snapshotStore) = makeStore(sessions: [session(id, agent: nil)], visible: [id], selected: id)

        store.setWorkingDirectory(id, report: project.path)
        store.setForeground(id, command: nil)
        store.setForeground(id, command: "claude", commandLine: "claude --model opus 'do it'")
        let claudeID = UUID()
        store.reportClaudeSessionIdentity(id, sessionID: claudeID)
        store.flushSnapshot()

        let saved = try XCTUnwrap(snapshotStore.load()?.sessions.first)
        XCTAssertEqual(saved.activeAgent, .claude(sessionID: claudeID))
        XCTAssertEqual(saved.agentLaunch, AgentLaunchContext(
            command: "claude",
            workingDirectory: project.path,
            arguments: ["--model", "opus"]))
    }

    // MARK: Launch context lifecycle

    func testClaudeSettingsAreRecordedOnlyWhileClaudeOwnsThePaneAndReplayed() throws {
        let id = UUID()
        let (store, snapshotStore) = makeStore(sessions: [session(id, agent: nil)], visible: [id], selected: id)
        store.reportClaudeSettings(id, .permissionMode("bypassPermissions"))
        XCTAssertNil(store.restorationLaunch(for: id), "Ignored while the shell owns the pane")

        store.setForeground(id, command: "claude", commandLine: "claude --effort low")
        let claudeID = UUID()
        store.reportClaudeSessionIdentity(id, sessionID: claudeID)
        store.reportClaudeSettings(id, .effort("max"))
        store.reportClaudeSettings(id, .permissionMode("bypassPermissions"))
        store.flushSnapshot()

        let relaunched = reload(snapshotStore)
        let command = TerminalSessionRestoration.command(
            for: try XCTUnwrap(relaunched.restorationIntent(for: id)),
            launch: relaunched.restorationLaunch(for: id))
        XCTAssertEqual(
            command,
            "claude --effort 'max' --permission-mode 'bypassPermissions' --resume '\(claudeID.uuidString.lowercased())'")
    }

    func testAgentExitClearsLaunchContextWithItsLocator() throws {
        let id = UUID()
        let (store, snapshotStore) = makeStore(sessions: [session(id, agent: nil)], visible: [id], selected: id)
        store.setForeground(id, command: "claude", commandLine: "claude --model opus")
        store.reportClaudeSessionIdentity(id, sessionID: UUID())
        XCTAssertNotNil(store.restorationLaunch(for: id))

        store.setForeground(id, command: nil)
        store.flushSnapshot()

        XCTAssertNil(store.restorationLaunch(for: id))
        XCTAssertNil(snapshotStore.load()?.sessions.first?.agentLaunch)
    }

    func testPendingRestoreKeepsItsLaunchUntilItIsTyped() {
        let id = UUID()
        let claude = AgentResumeDescriptor.claude(sessionID: UUID())
        let launch = AgentLaunchContext(command: "claude", workingDirectory: root.path, arguments: ["--model", "opus"])
        let (store, _) = makeStore(sessions: [session(id, agent: claude, launch: launch)], visible: [id], selected: id)

        store.setForeground(id, command: nil)       // first idle, command held
        store.setForeground(id, command: "claude", commandLine: "claude")  // unrelated manual run
        XCTAssertEqual(store.restorationLaunch(for: id), launch)

        store.reportRestorationLaunched(id)
        store.setForeground(id, command: "claude", commandLine: "claude --model opus --resume x")
        XCTAssertEqual(store.restorationLaunch(for: id)?.arguments, ["--model", "opus"])
    }

    /// Review P3: Claude only allows switching into bypass mode later when the
    /// session was launched with a bypass flag.
    func testReplayedModeKeepsTheAbilityToReenterBypassAfterABypassLaunch() {
        let claudeID = UUID()
        let resume = "--resume '\(claudeID.uuidString.lowercased())'"
        func command(arguments: [String], mode: String) -> String? {
            TerminalSessionRestoration.command(
                for: .claude(sessionID: claudeID),
                launch: AgentLaunchContext(
                    command: "claude",
                    arguments: arguments,
                    claudePermissionMode: mode))
        }

        XCTAssertEqual(
            command(arguments: ["--dangerously-skip-permissions"], mode: "acceptEdits"),
            "claude --permission-mode 'acceptEdits' --allow-dangerously-skip-permissions \(resume)")
        XCTAssertEqual(
            command(arguments: ["--dangerously-skip-permissions"], mode: "bypassPermissions"),
            "claude --permission-mode 'bypassPermissions' \(resume)")
        XCTAssertEqual(
            command(arguments: ["--model", "opus"], mode: "plan"),
            "claude --model 'opus' --permission-mode 'plan' \(resume)",
            "no bypass flag appears for a session launched without one")
        XCTAssertEqual(
            command(arguments: ["--allow-dangerously-skip-permissions", "--dangerously-skip-permissions"],
                    mode: "plan"),
            "claude --allow-dangerously-skip-permissions --permission-mode 'plan' \(resume)")
    }

    // MARK: Untyped resume from a v1.1.66 snapshot

    /// v1.1.66 held a hidden pane's resume and wrote `resumeHeld: true`.
    /// When the next launch reattaches that idle shell from the helper, the
    /// restore stays pending (the pane types it now), and once typed no new
    /// snapshot carries the flag again.
    func testUntypedResumeFromAV1166SnapshotSurvivesTheReattachOfItsIdleShell() throws {
        let id = UUID()
        let shown = UUID()
        let claude = AgentResumeDescriptor.claude(sessionID: UUID())
        var held = session(id, agent: claude)
        held.resumeHeld = true
        let (store, snapshotStore) = makeStore(
            sessions: [session(shown, agent: nil), held],
            visible: [shown], selected: shown)
        XCTAssertTrue(store.wasResumeUntypedAtQuit(id))

        store.reportReattached(id, foregroundCommand: nil)
        XCTAssertEqual(store.restorationIntent(for: id), claude)
        XCTAssertTrue(store.wasResumeUntypedAtQuit(id), "the pane types it after the reattach")

        store.reportRestorationLaunched(id)
        store.setForeground(id, command: "claude", commandLine: "claude --resume x")
        XCTAssertFalse(store.wasResumeUntypedAtQuit(id))
        XCTAssertEqual(store.restorationIntent(for: id), claude)
        store.flushSnapshot()
        XCTAssertNil(snapshotStore.load()?.sessions.first { $0.id == id }?.resumeHeld)
    }

    /// A hidden pane at its first idle prompt is no longer held: nothing
    /// records it as untyped for the next launch.
    func testHiddenRestoredPaneIsNotRecordedAsUntypedAcrossAQuit() throws {
        let id = UUID()
        let shown = UUID()
        let (store, snapshotStore) = makeStore(
            sessions: [session(shown, agent: nil), session(id, agent: .claude(sessionID: UUID()))],
            visible: [shown], selected: shown)
        XCTAssertFalse(store.wasResumeUntypedAtQuit(id))

        store.setForeground(id, command: nil)
        store.prepareForTermination(.keepRunning)

        XCTAssertNil(snapshotStore.load()?.sessions.first { $0.id == id }?.resumeHeld)
        XCTAssertFalse(reload(snapshotStore).wasResumeUntypedAtQuit(id))
    }

    /// A restore without the v1.1.66 `resumeHeld` flag was typed before the
    /// quit: an idle shell on reattach means the agent ended while detached.
    func testReattachedIdleShellOfATypedRestoreDropsItsLocator() throws {
        let id = UUID()
        let (store, snapshotStore) = makeStore(
            sessions: [session(id, agent: .claude(sessionID: UUID()))], visible: [id], selected: id)
        store.prepareForTermination(.keepRunning)
        XCTAssertNil(snapshotStore.load()?.sessions.first?.resumeHeld)

        let relaunched = reload(snapshotStore)
        XCTAssertNotNil(relaunched.restorationIntent(for: id))
        relaunched.reportReattached(id, foregroundCommand: nil)
        XCTAssertNil(relaunched.restorationIntent(for: id))
    }

    /// An untyped resume whose helper session runs the agent after all is
    /// acknowledged like any reattached agent.
    func testUntypedResumeReattachedWithItsAgentRunningIsAcknowledged() throws {
        let id = UUID()
        let claude = AgentResumeDescriptor.claude(sessionID: UUID())
        var held = session(id, agent: claude)
        held.resumeHeld = true
        let (store, _) = makeStore(sessions: [held], visible: [id], selected: id)
        XCTAssertTrue(store.wasResumeUntypedAtQuit(id))

        store.reportReattached(id, foregroundCommand: "claude")

        XCTAssertFalse(store.wasResumeUntypedAtQuit(id))
        XCTAssertEqual(store.restorationIntent(for: id), claude)
    }

    // MARK: Compatibility

    func testSnapshotWrittenBeforeLaunchContextsStillDecodes() throws {
        let id = UUID()
        let claudeID = UUID()
        let legacy = """
        {"schemaVersion":1,"sessions":[{"id":"\(id.uuidString)","stableTitle":"Terminal 1",
        "workingDirectory":"\(root.path)","createdAt":0,"wasManuallyRenamed":false,
        "activeAgent":{"kind":"claude","sessionID":"\(claudeID.uuidString)"}}],
        "grid":{"columns":[{"panes":["\(id.uuidString)"],"widthFraction":1,"rowFraction":0.5}]},
        "selectedSessionID":"\(id.uuidString)","isSidebarVisible":true,"sessionSequence":1}
        """
        let fileURL = root.appendingPathComponent("workspace-v1.json")
        try Data(legacy.utf8).write(to: fileURL)

        let store = reload(WorkspaceSnapshotStore(fileURL: fileURL))

        XCTAssertEqual(store.restorationIntent(for: id), .claude(sessionID: claudeID))
        XCTAssertNil(store.restorationLaunch(for: id))
    }

    func testLaunchContextRoundTripsThroughTheSnapshot() throws {
        let launch = AgentLaunchContext(
            command: "claude",
            workingDirectory: "/tmp",
            arguments: ["--model", "opus"],
            claudeEffort: "high",
            claudePermissionMode: "plan")
        let encoded = try JSONEncoder().encode(session(UUID(), agent: .claude(sessionID: UUID()), launch: launch))
        XCTAssertEqual(try JSONDecoder().decode(SessionSnapshot.self, from: encoded).agentLaunch, launch)

        let minimal = try JSONDecoder().decode(AgentLaunchContext.self, from: Data(#"{"command":"omp"}"#.utf8))
        XCTAssertEqual(minimal, AgentLaunchContext(command: "omp"))
    }
}

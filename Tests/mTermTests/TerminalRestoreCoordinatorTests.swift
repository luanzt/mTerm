import XCTest
@testable import mTerm

final class TerminalRestoreCoordinatorTests: XCTestCase {
    private let claudeID = UUID(uuidString: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE")!

    /// Ctrl-U clears typed-ahead input, then the command and Return.
    private var claudeInput: [UInt8] {
        [0x15] + Array("claude --resume 'aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee'".utf8) + [0x0D]
    }

    func testNoIntentEmitsNoTerminalInput() {
        let coordinator = TerminalRestoreCommandCoordinator(intent: nil)

        XCTAssertNil(coordinator.shellDidBecomeIdle())
        XCTAssertNil(coordinator.paneVisibilityDidChange(isVisible: true))
        XCTAssertNil(coordinator.remoteClientDidOpen())
    }

    func testVisiblePaneTypesCommandAtFirstIdleExactlyOnce() {
        let coordinator = TerminalRestoreCommandCoordinator(intent: .claude(sessionID: claudeID))

        XCTAssertEqual(coordinator.shellDidBecomeIdle(), claudeInput)
        coordinator.shellDidStartCommand()
        XCTAssertNil(coordinator.shellDidBecomeIdle())
        XCTAssertNil(coordinator.remoteClientDidOpen())
    }

    func testInvalidIntentIsConsumedInsteadOfRetried() {
        let coordinator = TerminalRestoreCommandCoordinator(
            intent: .codex(locator: .name("bad\nname")))

        XCTAssertNil(coordinator.shellDidBecomeIdle())
        XCTAssertNil(coordinator.shellDidBecomeIdle())
        XCTAssertFalse(coordinator.isHoldingCommand)
    }

    func testNewTerminalCoordinatorGetsIndependentOneShotLifetime() {
        let descriptor = AgentResumeDescriptor.codex(locator: .name("Client API"))
        let first = TerminalRestoreCommandCoordinator(intent: descriptor)
        let second = TerminalRestoreCommandCoordinator(intent: descriptor)

        XCTAssertEqual(
            first.shellDidBecomeIdle(),
            [0x15] + Array("codex resume -- 'Client API'".utf8) + [0x0D])
        XCTAssertNil(first.shellDidBecomeIdle())
        XCTAssertNotNil(second.shellDidBecomeIdle())
    }

    func testHiddenPaneHoldsCommandUntilShown() {
        let coordinator = TerminalRestoreCommandCoordinator(
            intent: .claude(sessionID: claudeID),
            isVisible: false)

        XCTAssertNil(coordinator.shellDidBecomeIdle(), "Hidden at first idle: no bytes")
        XCTAssertTrue(coordinator.isHoldingCommand)
        XCTAssertEqual(coordinator.paneVisibilityDidChange(isVisible: true), claudeInput)
        XCTAssertFalse(coordinator.isHoldingCommand)
        XCTAssertNil(coordinator.paneVisibilityDidChange(isVisible: false))
        XCTAssertNil(coordinator.paneVisibilityDidChange(isVisible: true))
    }

    func testHeldCommandWaitsWhileAnotherCommandRuns() {
        let coordinator = TerminalRestoreCommandCoordinator(
            intent: .claude(sessionID: claudeID),
            isVisible: false)
        XCTAssertNil(coordinator.shellDidBecomeIdle())

        coordinator.shellDidStartCommand()
        XCTAssertNil(coordinator.paneVisibilityDidChange(isVisible: true),
                     "Typing into a running command would feed it the resume line")
        XCTAssertTrue(coordinator.isHoldingCommand)
        XCTAssertEqual(coordinator.shellDidBecomeIdle(), claudeInput,
                       "The pane is visible by the time the shell is idle again")
    }

    func testRemoteOpenTypesHeldCommand() {
        let coordinator = TerminalRestoreCommandCoordinator(
            intent: .claude(sessionID: claudeID),
            isVisible: false)
        XCTAssertNil(coordinator.shellDidBecomeIdle())

        XCTAssertEqual(coordinator.remoteClientDidOpen(), claudeInput)
        XCTAssertNil(coordinator.paneVisibilityDidChange(isVisible: true))
    }

    /// Review P3: an iPad `open` that arrives while the restored shell is
    /// still starting (before its first idle prompt) is remembered.
    func testRemoteOpenBeforeFirstIdleTypesAtFirstIdle() {
        let coordinator = TerminalRestoreCommandCoordinator(
            intent: .claude(sessionID: claudeID),
            isVisible: false)
        XCTAssertNil(coordinator.remoteClientDidOpen(), "Nothing before the first idle")

        XCTAssertEqual(coordinator.shellDidBecomeIdle(), claudeInput)
        XCTAssertNil(coordinator.shellDidBecomeIdle())
    }

    func testRemoteOpenWhileACommandRunsTypesAtTheNextIdle() {
        let coordinator = TerminalRestoreCommandCoordinator(
            intent: .claude(sessionID: claudeID),
            isVisible: false)
        XCTAssertNil(coordinator.shellDidBecomeIdle())
        coordinator.shellDidStartCommand()
        XCTAssertNil(coordinator.remoteClientDidOpen())

        XCTAssertEqual(coordinator.shellDidBecomeIdle(), claudeInput)
    }

    /// A held restore reattached from the helper types like a held one:
    /// on show while idle, or at the next idle when the shell is busy.
    func testHeldRestoreReattachedFromTheHelperTypesWhenShown() {
        let idle = TerminalRestoreCommandCoordinator(
            intent: .claude(sessionID: claudeID),
            isVisible: false)
        XCTAssertNil(idle.reattachedWhileHeld(isShellIdle: true))
        XCTAssertEqual(idle.paneVisibilityDidChange(isVisible: true), claudeInput)

        let busy = TerminalRestoreCommandCoordinator(
            intent: .claude(sessionID: claudeID),
            isVisible: true)
        XCTAssertNil(busy.reattachedWhileHeld(isShellIdle: false))
        XCTAssertEqual(busy.shellDidBecomeIdle(), claudeInput)
    }

    func testShownBeforeFirstIdleTypesAtFirstIdle() {
        let coordinator = TerminalRestoreCommandCoordinator(
            intent: .claude(sessionID: claudeID),
            isVisible: false)

        XCTAssertNil(coordinator.paneVisibilityDidChange(isVisible: true))
        XCTAssertEqual(coordinator.shellDidBecomeIdle(), claudeInput)
    }

    @MainActor
    func testHeldRestoreStaysPendingAcrossAnotherQuit() throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory
            .appendingPathComponent("mterm-held-\(UUID().uuidString)", isDirectory: true)
        try manager.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: root) }
        let visibleID = UUID()
        let hiddenID = UUID()
        let snapshotStore = WorkspaceSnapshotStore(fileURL: root.appendingPathComponent("workspace-v1.json"))
        snapshotStore.flush(WorkspaceSnapshot(
            schemaVersion: WorkspaceSnapshot.currentSchemaVersion,
            sessions: [visibleID, hiddenID].map { id in
                SessionSnapshot(
                    id: id,
                    stableTitle: "T",
                    workingDirectory: root.path,
                    workspaceID: nil,
                    createdAt: Date(timeIntervalSince1970: 1),
                    wasManuallyRenamed: false,
                    activeAgent: id == hiddenID ? .claude(sessionID: claudeID) : nil)
            },
            grid: PaneGridSnapshot(columns: [.init(panes: [visibleID], widthFraction: 1, rowFraction: 0.5)]),
            savedGrid: nil,
            selectedSessionID: visibleID,
            isSidebarVisible: true,
            sessionSequence: 2))
        let store = WorkspaceStore(
            defaults: UserDefaults(suiteName: UUID().uuidString)!,
            snapshotStore: snapshotStore)
        let coordinator = TerminalRestoreCommandCoordinator(
            intent: store.restorationIntent(for: hiddenID),
            isVisible: false)

        // First idle of the hidden pane: held, so the store hears only idle.
        XCTAssertNil(coordinator.shellDidBecomeIdle())
        store.setForeground(hiddenID, command: nil)
        store.prepareForTermination(.restorePanes)

        let relaunched = WorkspaceStore(
            defaults: UserDefaults(suiteName: UUID().uuidString)!,
            snapshotStore: snapshotStore)
        XCTAssertEqual(relaunched.restorationIntent(for: hiddenID), .claude(sessionID: claudeID))
    }
}

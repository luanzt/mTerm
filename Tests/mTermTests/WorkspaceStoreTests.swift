import XCTest
@testable import mTerm

@MainActor
final class WorkspaceStoreTests: XCTestCase {
    func testRenameWorkspaceChangesOnlyDisplayNameAndPersists() throws {
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        let folder = WorkspaceFolder(path: "/tmp/example-workspace")
        defaults.set(
            try JSONEncoder().encode([folder]),
            forKey: "edev.workspace.folders")
        let store = WorkspaceStore(defaults: defaults)

        store.renameWorkspace(folder.id, to: "  Client   API  ")

        XCTAssertEqual(store.workspaces[0].name, "Client API")
        XCTAssertEqual(store.workspaces[0].path, "/tmp/example-workspace")

        let reloadedStore = WorkspaceStore(defaults: defaults)
        XCTAssertEqual(reloadedStore.workspaces[0].name, "Client API")
        XCTAssertEqual(reloadedStore.workspaces[0].path, "/tmp/example-workspace")
    }

    func testInvalidWorkspaceRenameLeavesNameUnchanged() throws {
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        let folder = WorkspaceFolder(path: "/tmp/example-workspace")
        defaults.set(
            try JSONEncoder().encode([folder]),
            forKey: "edev.workspace.folders")
        let store = WorkspaceStore(defaults: defaults)

        store.renameWorkspace(folder.id, to: "   \n   ")

        XCTAssertEqual(store.workspaces[0].name, "example-workspace")
    }

    func testRemoveWorkspaceClosesSessions() throws {
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        let folder = WorkspaceFolder(path: "/tmp/example-workspace")
        defaults.set(
            try JSONEncoder().encode([folder]),
            forKey: "edev.workspace.folders")
        let store = WorkspaceStore(defaults: defaults)
        store.createSession(in: folder)
        let session = try XCTUnwrap(store.sessions.last)
        var closedSessionIDs: [SessionRecord.ID] = []
        store.onCloseSession = { closedSessionIDs.append($0) }

        store.removeWorkspace(folder.id)

        XCTAssertTrue(store.workspaces.isEmpty)
        XCTAssertNil(store.session(for: session.id))
        XCTAssertEqual(closedSessionIDs, [session.id])
    }

    func testCreateSessionInSameDirectoryPreservesWorkspaceAndOpensSplit() throws {
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        let folder = WorkspaceFolder(path: "/tmp/example-workspace")
        defaults.set(
            try JSONEncoder().encode([folder]),
            forKey: "edev.workspace.folders")
        let store = WorkspaceStore(defaults: defaults)
        store.createSession(in: folder)
        let source = try XCTUnwrap(store.sessions.last)
        store.setWorkingDirectory(source.id, report: "file:///tmp/example-workspace/Sources")

        store.createSessionInSameDirectory(as: source.id)

        let created = try XCTUnwrap(store.sessions.last)
        XCTAssertNotEqual(created.id, source.id)
        XCTAssertEqual(created.workingDirectory, "/tmp/example-workspace/Sources")
        XCTAssertEqual(created.workspaceID, folder.id)
        XCTAssertTrue(store.grid.paneIDs.contains(source.id))
        XCTAssertTrue(store.grid.paneIDs.contains(created.id))
    }

    func testCloseSelectsRemainingSession() {
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        let store = WorkspaceStore(defaults: defaults)
        let closing = store.sessions[0]
        store.createSession()
        store.close(closing)

        XCTAssertEqual(store.sessions.count, 1)
        XCTAssertEqual(store.selectedSessionID, store.sessions[0].id)
    }

    func testCloseRemovesPaneFromGrid() {
        let store = WorkspaceStore(defaults: UserDefaults(suiteName: UUID().uuidString)!)
        let a = store.sessions[0].id
        store.createSession()
        let b = store.sessions[1].id
        store.openSingle(a)
        store.place(b, onPaneWith: a, zone: .right)
        XCTAssertEqual(store.grid.columns.count, 2)
        store.close(store.session(for: b)!)
        XCTAssertEqual(store.grid.columns.count, 1)
        XCTAssertFalse(store.grid.paneIDs.contains(b))
    }

    func testClosingSelectedKeepsSelectionInsideGrid() {
        let store = WorkspaceStore(defaults: UserDefaults(suiteName: UUID().uuidString)!)
        let a = store.sessions[0].id
        store.createSession()               // b: background session, not in grid
        store.createSession()
        let c = store.sessions[2].id
        store.openSingle(a)
        store.place(c, onPaneWith: a, zone: .right)   // grid [a][c], selected c
        XCTAssertEqual(store.selectedSessionID, c)

        store.close(store.session(for: c)!)           // grid becomes [a]
        // selection must follow a displayed pane, not the background session
        XCTAssertNotNil(store.selectedSessionID)
        XCTAssertTrue(store.grid.paneIDs.contains(store.selectedSessionID!))
        XCTAssertEqual(store.selectedSessionID, a)
    }

    func testOpenInActivePaneReplacesFocusedPaneEvenWhenHoverIsStale() {
        let store = WorkspaceStore(defaults: UserDefaults(suiteName: UUID().uuidString)!)
        let a = store.sessions[0].id
        store.createSession()
        let b = store.sessions[1].id
        store.createSession()
        let c = store.sessions[2].id
        store.createSession()
        let hidden = store.sessions[3].id
        // Build three columns: [a][b][c], then explicitly focus pane 3 while a
        // stale hover value still points at pane 1.
        store.openSingle(a)
        store.place(b, onPaneWith: a, zone: .right)
        store.place(c, onPaneWith: b, zone: .right)
        XCTAssertEqual(store.grid.columns.count, 3)

        store.hoveredSessionID = a
        store.focusGridPane(at: 2)
        store.openInActivePane(hidden)

        XCTAssertEqual(store.grid.columns.count, 3)
        XCTAssertEqual(store.grid.paneIDs, [a, b, hidden])
        XCTAssertFalse(store.grid.paneIDs.contains(c))
        XCTAssertEqual(store.selectedSessionID, hidden)
    }

    func testCreateSessionReplacesFocusedPaneNotStaleHoveredPane() {
        let store = WorkspaceStore(defaults: UserDefaults(suiteName: UUID().uuidString)!)
        let a = store.sessions[0].id
        store.createSession()
        let b = store.sessions[1].id
        store.openSingle(a)
        store.place(b, onPaneWith: a, zone: .right)          // [a][b]
        store.hoveredSessionID = a
        store.focusGridPane(at: 1)

        store.createSession()
        let created = store.selectedSessionID

        XCTAssertEqual(store.grid.columns.count, 2)
        XCTAssertTrue(store.grid.paneIDs.contains(a))
        XCTAssertFalse(store.grid.paneIDs.contains(b))
        XCTAssertEqual(store.grid.columns[1].panes, [created!])
    }

    func testCreateWorkspaceSessionReplacesFocusedThirdPaneNotStaleHoveredPane() {
        let store = WorkspaceStore(defaults: UserDefaults(suiteName: UUID().uuidString)!)
        let folder = WorkspaceFolder(path: "/tmp/example-workspace")
        let a = store.sessions[0].id
        store.createSession(asNewPane: true)
        let b = store.sessions[1].id
        store.createSession(asNewPane: true)
        let c = store.sessions[2].id
        XCTAssertEqual(store.grid.paneIDs, [a, b, c])

        store.hoveredSessionID = a
        store.focusGridPane(at: 2)
        store.createSession(in: folder)

        let created = store.sessions.last!
        XCTAssertEqual(created.workspaceID, folder.id)
        XCTAssertEqual(store.grid.paneIDs, [a, b, created.id])
        XCTAssertFalse(store.grid.paneIDs.contains(c))
        XCTAssertEqual(store.selectedSessionID, created.id)
    }

    func testOpenInActivePaneFocusesAlreadyVisibleSession() {
        let store = WorkspaceStore(defaults: UserDefaults(suiteName: UUID().uuidString)!)
        let a = store.sessions[0].id
        store.createSession()
        let b = store.sessions[1].id
        store.openSingle(a)
        store.place(b, onPaneWith: a, zone: .right)          // [a][b]
        store.hoveredSessionID = a

        store.openInActivePane(b)                            // b already visible

        XCTAssertEqual(store.grid.columns.count, 2)          // unchanged layout
        XCTAssertEqual(store.grid.columns[0].panes, [a])
        XCTAssertEqual(store.grid.columns[1].panes, [b])
        XCTAssertEqual(store.selectedSessionID, b)           // just focused
    }

    func testRenameSessionUpdatesStableAndDisplayedTitle() {
        let store = WorkspaceStore(defaults: UserDefaults(suiteName: UUID().uuidString)!)
        let session = store.sessions[0]

        store.renameSession(session.id, to: "  API   server  ")

        XCTAssertEqual(store.session(for: session.id)?.title, "API server")
        XCTAssertEqual(
            store.session(for: session.id).map(store.displayTitle(for:)),
            "API server")
    }

    func testUserRenameOverridesAgentTitle() {
        let store = WorkspaceStore(defaults: UserDefaults(suiteName: UUID().uuidString)!)
        let session = store.sessions[0]
        store.setForeground(session.id, command: "claude")
        store.setAgentTitle(session.id, title: "Agent conversation")

        store.renameSession(session.id, to: "My terminal")
        store.setAgentTitle(session.id, title: "Later agent title")

        XCTAssertEqual(
            store.session(for: session.id).map(store.displayTitle(for:)),
            "My terminal")
    }

    func testRenameSessionRejectsEmptyAndControlCharacterTitles() {
        let store = WorkspaceStore(defaults: UserDefaults(suiteName: UUID().uuidString)!)
        let session = store.sessions[0]

        store.renameSession(session.id, to: "   ")
        store.renameSession(session.id, to: "bad\ntitle")

        XCTAssertEqual(store.session(for: session.id)?.title, session.title)
    }

    func testOpenInNewPaneAddsHiddenSessionWithoutReplacingVisiblePane() {
        let store = WorkspaceStore(defaults: UserDefaults(suiteName: UUID().uuidString)!)
        let hidden = store.sessions[0].id
        store.createSession()
        let visible = store.sessions[1].id
        XCTAssertEqual(store.grid.paneIDs, [visible])

        store.openInNewPane(hidden)

        XCTAssertEqual(store.grid.paneIDs.count, 2)
        XCTAssertTrue(store.grid.paneIDs.contains(hidden))
        XCTAssertTrue(store.grid.paneIDs.contains(visible))
        XCTAssertEqual(store.selectedSessionID, hidden)
    }

    func testOpenInNewPaneFocusesAlreadyVisibleSessionWithoutChangingLayout() {
        let store = WorkspaceStore(defaults: UserDefaults(suiteName: UUID().uuidString)!)
        let a = store.sessions[0].id
        store.createSession()
        let b = store.sessions[1].id
        store.openInNewPane(a)
        let layout = store.grid
        store.openInActivePane(b)

        store.openInNewPane(a)

        XCTAssertEqual(store.grid, layout)
        XCTAssertEqual(store.selectedSessionID, a)
    }

    func testSessionsAreNotPersistedAcrossStoreInit() {
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        let store1 = WorkspaceStore(defaults: defaults)
        store1.createSession()
        store1.createSession()
        XCTAssertEqual(store1.sessions.count, 3)

        let store2 = WorkspaceStore(defaults: defaults)
        XCTAssertEqual(store2.sessions.count, 1)          // fresh
        XCTAssertEqual(store2.grid.columns.count, 1)
    }

    func testToggleSidebarChangesVisibility() {
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        let store = WorkspaceStore(defaults: defaults)

        XCTAssertTrue(store.isSidebarVisible)
        store.toggleSidebar()
        XCTAssertFalse(store.isSidebarVisible)
    }

    func testWorkspaceSessionStartsInWorkspaceDirectory() {
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        let store = WorkspaceStore(defaults: defaults)
        let workspace = WorkspaceFolder(path: "/tmp/example-repository")

        store.createSession(in: workspace)

        XCTAssertEqual(store.selectedSession?.workingDirectory, workspace.path)
        XCTAssertEqual(store.selectedSession?.workspaceID, workspace.id)
    }

    func testWorkingDirectoryFollowsTerminalOSC7Report() {
        let store = WorkspaceStore(defaults: UserDefaults(suiteName: UUID().uuidString)!)
        let sessionID = store.sessions[0].id

        store.setWorkingDirectory(
            sessionID,
            report: "file:///Users/test/Documents/Folder%20With%20Spaces")

        XCTAssertEqual(
            store.session(for: sessionID)?.workingDirectory,
            "/Users/test/Documents/Folder With Spaces")
    }

    func testWorkingDirectoryIgnoresInvalidTerminalReport() {
        let store = WorkspaceStore(defaults: UserDefaults(suiteName: UUID().uuidString)!)
        let session = store.sessions[0]

        store.setWorkingDirectory(session.id, report: "https://example.com/not-a-directory")
        store.setWorkingDirectory(UUID(), report: "file:///tmp/unrelated-session")

        XCTAssertEqual(store.session(for: session.id)?.workingDirectory, session.workingDirectory)
    }

    func testNewTerminalDoesNotBelongToAWorkspace() {
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        let store = WorkspaceStore(defaults: defaults)

        store.createSession()

        XCTAssertNil(store.selectedSession?.workspaceID)
    }

    func testStoreStartsWithSinglePaneGrid() {
        let store = WorkspaceStore(defaults: UserDefaults(suiteName: UUID().uuidString)!)
        XCTAssertEqual(store.grid.columns.count, 1)
        XCTAssertEqual(store.grid.paneIDs, [store.sessions[0].id])
    }

    func testPlaceRightAddsColumnAndSelectsDragged() {
        let store = WorkspaceStore(defaults: UserDefaults(suiteName: UUID().uuidString)!)
        let first = store.sessions[0].id
        store.createSession()
        let second = store.sessions[1].id
        store.openSingle(first)
        store.place(second, onPaneWith: first, zone: .right)
        XCTAssertEqual(store.grid.columns.count, 2)
        XCTAssertEqual(store.selectedSessionID, second)
    }

    func testAllowedZonesReflectGrid() {
        let store = WorkspaceStore(defaults: UserDefaults(suiteName: UUID().uuidString)!)
        let a = store.sessions[0].id
        XCTAssertEqual(store.allowedZones(forPaneWith: a),
                       [.center, .left, .right, .top, .bottom])
    }

    func testPaneHeaderDragTracksDistinctMoveState() {
        let store = WorkspaceStore(defaults: UserDefaults(suiteName: UUID().uuidString)!)
        let id = store.sessions[0].id

        store.beginDraggingPane(id)
        XCTAssertEqual(store.draggedSessionID, id)
        XCTAssertEqual(store.draggedPaneSessionID, id)

        store.finishDragging()
        XCTAssertNil(store.draggedSessionID)
        XCTAssertNil(store.draggedPaneSessionID)
    }

    func testPaneHeaderDragIsDisabledWhileMaximized() {
        let store = WorkspaceStore(defaults: UserDefaults(suiteName: UUID().uuidString)!)
        let a = store.sessions[0].id
        store.createSession()
        let b = store.sessions[1].id
        store.openSingle(a)
        store.place(b, onPaneWith: a, zone: .right)
        store.toggleMaximize(a)

        store.beginDraggingPane(a)

        XCTAssertNil(store.draggedSessionID)
        XCTAssertNil(store.draggedPaneSessionID)
    }

    func testMovePaneSwapsAndSelectsDraggedPane() {
        let store = WorkspaceStore(defaults: UserDefaults(suiteName: UUID().uuidString)!)
        let a = store.sessions[0].id
        store.createSession()
        let b = store.sessions[1].id
        store.openSingle(a)
        store.place(b, onPaneWith: a, zone: .right)

        store.movePane(a, onPaneWith: b, zone: .center)

        XCTAssertEqual(store.grid.paneIDs, [b, a])
        XCTAssertEqual(store.selectedSessionID, a)
    }

    func testToggleMaximizeCollapsesThenRestoresLayout() {
        let store = WorkspaceStore(defaults: UserDefaults(suiteName: UUID().uuidString)!)
        let a = store.sessions[0].id
        store.createSession()
        let b = store.sessions[1].id
        store.openSingle(a)
        store.place(b, onPaneWith: a, zone: .right)      // grid [a][b]
        let twoColumn = store.grid
        XCTAssertFalse(store.isMaximized)

        store.toggleMaximize(a)                          // maximize a
        XCTAssertTrue(store.isMaximized)
        XCTAssertEqual(store.grid.paneIDs, [a])
        XCTAssertEqual(store.selectedSessionID, a)

        store.toggleMaximize(a)                          // restore
        XCTAssertFalse(store.isMaximized)
        XCTAssertEqual(store.grid, twoColumn)
    }

    func testToggleMaximizeNoOpWithSinglePane() {
        let store = WorkspaceStore(defaults: UserDefaults(suiteName: UUID().uuidString)!)
        let a = store.sessions[0].id
        store.toggleMaximize(a)                          // only one pane → nothing to hide
        XCTAssertFalse(store.isMaximized)
        XCTAssertEqual(store.grid.paneIDs, [a])
    }

    func testToggleFocusedPaneMaximizeCollapsesThenRestoresLayout() {
        let store = WorkspaceStore(defaults: UserDefaults(suiteName: UUID().uuidString)!)
        let a = store.sessions[0].id
        store.createSession()
        let b = store.sessions[1].id
        store.openSingle(a)
        store.place(b, onPaneWith: a, zone: .right)
        store.focusGridPane(at: 1)
        let twoColumn = store.grid

        store.toggleFocusedPaneMaximize()
        XCTAssertTrue(store.isMaximized)
        XCTAssertEqual(store.grid.paneIDs, [b])
        XCTAssertEqual(store.selectedSessionID, b)

        store.toggleFocusedPaneMaximize()
        XCTAssertFalse(store.isMaximized)
        XCTAssertEqual(store.grid, twoColumn)
        XCTAssertEqual(store.selectedSessionID, b)
    }

    // MARK: moveSession

    func testMoveSessionReordersWithinOpenSessions() {
        let store = WorkspaceStore(defaults: UserDefaults(suiteName: UUID().uuidString)!)
        let a = store.sessions[0].id
        store.createSession()
        let b = store.sessions[1].id
        store.createSession()
        let c = store.sessions[2].id

        // Move a to after c: [a,b,c] -> [b,c,a]
        store.moveSession(a, relativeTo: c, insertAfter: true)
        XCTAssertEqual(store.sessions.map(\.id), [b, c, a])
    }

    func testMoveSessionInsertBefore() {
        let store = WorkspaceStore(defaults: UserDefaults(suiteName: UUID().uuidString)!)
        let a = store.sessions[0].id
        store.createSession()
        let b = store.sessions[1].id
        store.createSession()
        let c = store.sessions[2].id

        store.moveSession(c, relativeTo: a, insertAfter: false)   // [a,b,c] -> [c,a,b]
        XCTAssertEqual(store.sessions.map(\.id), [c, a, b])
    }

    func testMoveSessionIgnoredAcrossSections() {
        let store = WorkspaceStore(defaults: UserDefaults(suiteName: UUID().uuidString)!)
        let loose = store.sessions[0].id
        let folder = WorkspaceFolder(path: "/tmp/repo")
        store.createSession(in: folder)
        let inFolder = store.sessions[1].id
        let before = store.sessions.map(\.id)

        // Different workspaceID -> no-op.
        store.moveSession(loose, relativeTo: inFolder, insertAfter: true)
        XCTAssertEqual(store.sessions.map(\.id), before)
    }

    // MARK: focusGridPane

    func testFocusGridPaneSelectsNthVisiblePane() {
        let store = WorkspaceStore(defaults: UserDefaults(suiteName: UUID().uuidString)!)
        let a = store.sessions[0].id
        store.createSession()
        let b = store.sessions[1].id
        store.openSingle(a)
        store.place(b, onPaneWith: a, zone: .right)   // grid [a][b]

        store.focusGridPane(at: 0)
        XCTAssertEqual(store.selectedSessionID, a)
        store.focusGridPane(at: 1)
        XCTAssertEqual(store.selectedSessionID, b)
    }

    func testFocusGridPaneOutOfRangeIsNoOp() {
        let store = WorkspaceStore(defaults: UserDefaults(suiteName: UUID().uuidString)!)
        let a = store.sessions[0].id
        store.focusGridPane(at: 5)                    // only one pane
        XCTAssertEqual(store.selectedSessionID, a)
    }

    func testShortcutNumberMatchesVisualPaneOrder() {
        let store = WorkspaceStore(defaults: UserDefaults(suiteName: UUID().uuidString)!)
        let a = store.sessions[0].id
        store.createSession()
        let b = store.sessions[1].id
        store.createSession()
        let c = store.sessions[2].id

        store.openSingle(a)
        store.place(b, onPaneWith: a, zone: .right)   // [a][b]
        store.place(c, onPaneWith: a, zone: .bottom)  // [a,c][b]

        XCTAssertEqual(store.shortcutNumber(for: a), 1)
        XCTAssertEqual(store.shortcutNumber(for: c), 2)
        XCTAssertEqual(store.shortcutNumber(for: b), 3)
    }

    func testShortcutNumberIsNilForHiddenSession() {
        let store = WorkspaceStore(defaults: UserDefaults(suiteName: UUID().uuidString)!)
        store.createSession()
        let hidden = store.sessions[0].id
        let visible = store.sessions[1].id

        XCTAssertNil(store.shortcutNumber(for: hidden))
        XCTAssertEqual(store.shortcutNumber(for: visible), 1)
    }

    // MARK: terminal creation shortcuts

    func testCommandNCreatesOpenSessionAndReplacesFocusedPaneNotHoveredPane() {
        let store = WorkspaceStore(defaults: UserDefaults(suiteName: UUID().uuidString)!)
        let left = store.sessions[0].id
        store.createSession(asNewPane: true)
        let focused = store.sessions[1].id
        store.hoveredSessionID = left

        store.createOpenSessionFromFocusedPane()

        let created = store.sessions.last!
        XCTAssertNil(created.workspaceID)
        XCTAssertEqual(store.grid.paneIDs.count, 2)
        XCTAssertTrue(store.grid.paneIDs.contains(left))
        XCTAssertTrue(store.grid.paneIDs.contains(created.id))
        XCTAssertFalse(store.grid.paneIDs.contains(focused))
        XCTAssertEqual(store.selectedSessionID, created.id)
    }

    func testShiftCommandNCreatesOpenSessionInAnotherPane() {
        let store = WorkspaceStore(defaults: UserDefaults(suiteName: UUID().uuidString)!)
        let original = store.sessions[0].id

        store.createOpenSessionFromFocusedPane(asNewPane: true)

        let created = store.sessions.last!
        XCTAssertNil(created.workspaceID)
        XCTAssertEqual(store.grid.paneIDs.count, 2)
        XCTAssertTrue(store.grid.paneIDs.contains(original))
        XCTAssertTrue(store.grid.paneIDs.contains(created.id))
        XCTAssertEqual(store.selectedSessionID, created.id)
    }

    func testShiftCommandNReplacesFocusedPaneWhenGridIsFull() {
        let store = WorkspaceStore(defaults: UserDefaults(suiteName: UUID().uuidString)!)
        for _ in 0..<5 {
            store.createSession(asNewPane: true)
        }
        XCTAssertEqual(store.grid.paneIDs.count, 6)

        store.focusGridPane(at: 1)
        let focused = store.selectedSessionID!
        store.hoveredSessionID = store.grid.paneIDs.last
        let panesBefore = Set(store.grid.paneIDs)

        store.createOpenSessionFromFocusedPane(asNewPane: true)

        let created = store.sessions.last!
        var expectedPanes = panesBefore
        expectedPanes.remove(focused)
        expectedPanes.insert(created.id)
        XCTAssertEqual(Set(store.grid.paneIDs), expectedPanes)
        XCTAssertEqual(store.grid.paneIDs.count, 6)
        XCTAssertEqual(store.selectedSessionID, created.id)
    }

    func testCommandTCreatesSessionAtFocusedWorkspaceRootAndReplacesFocusedPane() throws {
        let folder = WorkspaceFolder(path: "/tmp/example-workspace")
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        defaults.set(try JSONEncoder().encode([folder]), forKey: "edev.workspace.folders")
        let store = WorkspaceStore(defaults: defaults)
        let openSession = store.sessions[0].id
        store.createSession(in: folder, asNewPane: true)
        let focused = store.selectedSessionID!
        store.setWorkingDirectory(focused, report: "/tmp/example-workspace/subdirectory")
        store.hoveredSessionID = openSession

        store.createWorkspaceSessionFromFocusedPane()

        let created = store.sessions.last!
        XCTAssertEqual(created.workspaceID, folder.id)
        XCTAssertEqual(created.workingDirectory, folder.path)
        XCTAssertEqual(store.grid.paneIDs.count, 2)
        XCTAssertTrue(store.grid.paneIDs.contains(openSession))
        XCTAssertTrue(store.grid.paneIDs.contains(created.id))
        XCTAssertFalse(store.grid.paneIDs.contains(focused))
        XCTAssertEqual(store.selectedSessionID, created.id)
    }

    func testShiftCommandTCreatesSessionInAnotherPane() throws {
        let folder = WorkspaceFolder(path: "/tmp/example-workspace")
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        defaults.set(try JSONEncoder().encode([folder]), forKey: "edev.workspace.folders")
        let store = WorkspaceStore(defaults: defaults)
        store.createSession(in: folder)
        let original = store.selectedSessionID!

        store.createWorkspaceSessionFromFocusedPane(asNewPane: true)

        let created = store.sessions.last!
        XCTAssertEqual(created.workspaceID, folder.id)
        XCTAssertEqual(store.grid.paneIDs.count, 2)
        XCTAssertTrue(store.grid.paneIDs.contains(original))
        XCTAssertTrue(store.grid.paneIDs.contains(created.id))
        XCTAssertEqual(store.selectedSessionID, created.id)
    }

    func testShiftCommandTReplacesFocusedPaneWhenGridIsFull() throws {
        let folder = WorkspaceFolder(path: "/tmp/example-workspace")
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        defaults.set(try JSONEncoder().encode([folder]), forKey: "edev.workspace.folders")
        let store = WorkspaceStore(defaults: defaults)
        for _ in 0..<5 {
            store.createSession(in: folder, asNewPane: true)
        }
        XCTAssertEqual(store.grid.paneIDs.count, 6)

        store.focusGridPane(at: 2)
        let focused = store.selectedSessionID!
        store.hoveredSessionID = store.grid.paneIDs.last
        let panesBefore = Set(store.grid.paneIDs)

        store.createWorkspaceSessionFromFocusedPane(asNewPane: true)

        let created = store.sessions.last!
        var expectedPanes = panesBefore
        expectedPanes.remove(focused)
        expectedPanes.insert(created.id)
        XCTAssertEqual(created.workspaceID, folder.id)
        XCTAssertEqual(Set(store.grid.paneIDs), expectedPanes)
        XCTAssertEqual(store.grid.paneIDs.count, 6)
        XCTAssertEqual(store.selectedSessionID, created.id)
    }

    func testCommandTIsNoOpWhenFocusedSessionIsNotInAWorkspace() {
        let store = WorkspaceStore(defaults: UserDefaults(suiteName: UUID().uuidString)!)
        let sessionsBefore = store.sessions
        let gridBefore = store.grid

        store.createWorkspaceSessionFromFocusedPane()

        XCTAssertEqual(store.sessions, sessionsBefore)
        XCTAssertEqual(store.grid, gridBefore)
    }

    func testFocusedPaneWorkspaceFollowsFocusedPaneNotHover() throws {
        let folder = WorkspaceFolder(path: "/tmp/example-workspace")
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        defaults.set(try JSONEncoder().encode([folder]), forKey: "edev.workspace.folders")
        let store = WorkspaceStore(defaults: defaults)
        let openSession = store.sessions[0].id
        store.createSession(in: folder, asNewPane: true)
        let workspacePane = store.selectedSessionID!

        store.hoveredSessionID = openSession
        XCTAssertEqual(store.focusedPaneWorkspace, folder)

        store.selectedSessionID = openSession
        store.hoveredSessionID = workspacePane
        XCTAssertNil(store.focusedPaneWorkspace)
    }

    // MARK: setForeground (shell integration icon state)

    func testSetForegroundTracksClaude() {
        let store = WorkspaceStore(defaults: UserDefaults(suiteName: UUID().uuidString)!)
        let a = store.sessions[0].id

        store.setForeground(a, command: "claude")
        XCTAssertTrue(store.claudeSessionIDs.contains(a))

        store.setForeground(a, command: "git")        // other command clears it
        XCTAssertFalse(store.claudeSessionIDs.contains(a))

        store.setForeground(a, command: "claude")
        store.setForeground(a, command: nil)           // idle clears it
        XCTAssertFalse(store.claudeSessionIDs.contains(a))
    }

    func testSetForegroundTracksCodex() {
        let store = WorkspaceStore(defaults: UserDefaults(suiteName: UUID().uuidString)!)
        let id = store.sessions[0].id

        store.setForeground(id, command: "codex")
        XCTAssertTrue(store.codexSessionIDs.contains(id))

        store.setForeground(id, command: "git")
        XCTAssertFalse(store.codexSessionIDs.contains(id))
    }

    func testSetForegroundTracksOMP() {
        let store = WorkspaceStore(defaults: UserDefaults(suiteName: UUID().uuidString)!)
        let id = store.sessions[0].id

        store.setForeground(id, command: "omp")
        XCTAssertTrue(store.ompSessionIDs.contains(id))

        store.setForeground(id, command: "git")
        XCTAssertFalse(store.ompSessionIDs.contains(id))
    }

    func testAgentWorkingStateFollowsSubmissionAndAttention() {
        let store = WorkspaceStore(defaults: UserDefaults(suiteName: UUID().uuidString)!)
        let session = store.sessions[0]

        store.reportAgentInputSubmitted(session.id)
        XCTAssertFalse(store.agentWorkingSessionIDs.contains(session.id))

        store.setForeground(session.id, command: "claude")
        store.reportAgentInputSubmitted(session.id)
        XCTAssertTrue(store.agentWorkingSessionIDs.contains(session.id))

        store.reportClaudeAttention(session.id, kind: .idlePrompt)
        XCTAssertFalse(store.agentWorkingSessionIDs.contains(session.id))

        store.setForeground(session.id, command: "codex")
        store.reportAgentInputSubmitted(session.id)
        XCTAssertFalse(store.agentWorkingSessionIDs.contains(session.id))
        store.setAgentTitle(session.id, title: "codex | Working | Fix auth")
        XCTAssertTrue(store.agentWorkingSessionIDs.contains(session.id))

        store.reportCodexAttention(session.id)
        XCTAssertFalse(store.agentWorkingSessionIDs.contains(session.id))
    }

    func testCodexWorkingStateFollowsAuthoritativeTerminalRunState() {
        let store = WorkspaceStore(defaults: UserDefaults(suiteName: UUID().uuidString)!)
        let session = store.sessions[0]

        store.setForeground(session.id, command: "codex")
        store.setAgentTitle(
            session.id,
            title: "codex | Thinking | Fix authentication flow")
        XCTAssertTrue(store.agentWorkingSessionIDs.contains(session.id))
        XCTAssertEqual(store.displayTitle(for: session), "Fix authentication flow")

        store.setAgentTitle(
            session.id,
            title: "codex | Ready | Fix authentication flow")
        XCTAssertFalse(store.agentWorkingSessionIDs.contains(session.id))
        XCTAssertEqual(store.displayTitle(for: session), "Fix authentication flow")
    }

    func testOMPWorkingStateFollowsAuthoritativeTerminalRunState() {
        let store = WorkspaceStore(defaults: UserDefaults(suiteName: UUID().uuidString)!)
        let session = store.sessions[0]

        store.setForeground(session.id, command: "omp")
        store.setAgentTitle(session.id, title: "π ⠋ Fix authentication flow")
        XCTAssertTrue(store.agentWorkingSessionIDs.contains(session.id))
        XCTAssertEqual(store.displayTitle(for: session), "Fix authentication flow")

        store.setAgentTitle(session.id, title: "π > Fix authentication flow")
        XCTAssertFalse(store.agentWorkingSessionIDs.contains(session.id))
        XCTAssertEqual(store.displayTitle(for: session), "Fix authentication flow")
    }

    func testAgentWorkingStateClearsWhenAgentExitsOrSessionCloses() {
        let store = WorkspaceStore(defaults: UserDefaults(suiteName: UUID().uuidString)!)
        let session = store.sessions[0]

        store.setForeground(session.id, command: "codex")
        store.reportAgentInputSubmitted(session.id)
        store.setForeground(session.id, command: nil)
        XCTAssertFalse(store.agentWorkingSessionIDs.contains(session.id))

        store.setForeground(session.id, command: "claude")
        store.reportAgentInputSubmitted(session.id)
        store.close(session)
        XCTAssertFalse(store.agentWorkingSessionIDs.contains(session.id))
    }

    func testAgentAttentionFlagsOnlyUnfocusedFinishedOrWaitingSessions() {
        let store = WorkspaceStore(defaults: UserDefaults(suiteName: UUID().uuidString)!)
        let background = store.sessions[0]
        store.createSession(asNewPane: true)
        XCTAssertNotEqual(store.selectedSessionID, background.id)

        store.setForeground(background.id, command: "omp")
        store.setAgentTitle(background.id, title: "π ⠋ Fix auth")
        XCTAssertFalse(store.agentAttentionSessionIDs.contains(background.id))
        store.setAgentTitle(background.id, title: "π > Fix auth")
        XCTAssertTrue(store.agentAttentionSessionIDs.contains(background.id))

        store.selectedSessionID = background.id
        XCTAssertFalse(store.agentAttentionSessionIDs.contains(background.id))

        // The focused pane never raises the bell.
        store.setAgentTitle(background.id, title: "π ⠋ Fix auth")
        store.setAgentTitle(background.id, title: "π > Fix auth")
        XCTAssertFalse(store.agentAttentionSessionIDs.contains(background.id))

        // Idle title repeats after dismissal must not raise it again.
        store.selectedSessionID = store.sessions[1].id
        store.setAgentTitle(background.id, title: "π > Fix auth")
        XCTAssertFalse(store.agentAttentionSessionIDs.contains(background.id))

        // An ask/approval prompt waits on the user.
        store.setAgentTitle(background.id, title: "π ! Fix auth")
        XCTAssertTrue(store.agentAttentionSessionIDs.contains(background.id))

        // A new turn replaces the bell with the working spinner.
        store.setAgentTitle(background.id, title: "π ⠋ Fix auth")
        XCTAssertFalse(store.agentAttentionSessionIDs.contains(background.id))
    }

    func testAgentSidebarListsAgentsByWhatNeedsALook() {
        let store = WorkspaceStore(defaults: UserDefaults(suiteName: UUID().uuidString)!)
        let plain = store.sessions[0].id
        var ids: [SessionRecord.ID] = []
        for _ in 0..<4 {
            store.createSession()
            ids.append(store.sessions.last!.id)
        }
        let (idle, working, awaiting, finished) = (ids[0], ids[1], ids[2], ids[3])
        store.selectedSessionID = plain
        for id in ids {
            store.setForeground(id, command: "omp")
        }
        store.setAgentTitle(working, title: "π ⠋ Building")
        store.setAgentTitle(awaiting, title: "π ! Which branch?")
        store.setAgentTitle(finished, title: "π ⠋ Fixing")
        store.setAgentTitle(finished, title: "π > Fixing")

        XCTAssertEqual(store.agentSidebarSessions.map(\.id), [awaiting, working, finished, idle])
        XCTAssertEqual(ids.filter(store.agentNeedsLook), [working, awaiting, finished])

        // Looking at the finished agent makes it an idle one, after the older idle agent.
        store.selectedSessionID = finished
        XCTAssertEqual(store.agentSidebarSessions.map(\.id), [awaiting, working, idle, finished])
        XCTAssertFalse(store.agentNeedsLook(finished))
    }

    func testClaudeAttentionDistinguishesCompletionFromInterruption() {
        let store = WorkspaceStore(defaults: UserDefaults(suiteName: UUID().uuidString)!)
        let background = store.sessions[0]
        store.createSession(asNewPane: true)
        store.setForeground(background.id, command: "claude")

        store.reportAgentInputSubmitted(background.id)
        store.reportAgentWorkInterrupted(background.id)
        store.reportAgentTurnCompleted(background.id)
        XCTAssertFalse(store.agentAttentionSessionIDs.contains(background.id))

        store.reportAgentInputSubmitted(background.id)
        store.reportAgentTurnCompleted(background.id)
        XCTAssertFalse(store.agentWorkingSessionIDs.contains(background.id))
        XCTAssertTrue(store.agentAttentionSessionIDs.contains(background.id))

        store.close(background)
        XCTAssertFalse(store.agentAttentionSessionIDs.contains(background.id))
    }

    func testAgentWorkingStateClearsWhenTurnIsInterrupted() {
        let store = WorkspaceStore(defaults: UserDefaults(suiteName: UUID().uuidString)!)
        let session = store.sessions[0]

        store.reportAgentWorkInterrupted(session.id)
        XCTAssertFalse(store.agentWorkingSessionIDs.contains(session.id))

        store.setForeground(session.id, command: "claude")
        store.reportAgentInputSubmitted(session.id)
        XCTAssertTrue(store.agentWorkingSessionIDs.contains(session.id))

        store.reportAgentWorkInterrupted(session.id)
        XCTAssertFalse(store.agentWorkingSessionIDs.contains(session.id))
    }

    func testAgentTitleTemporarilyOverridesStableSessionTitle() {
        let store = WorkspaceStore(defaults: UserDefaults(suiteName: UUID().uuidString)!)
        let session = store.sessions[0]

        store.setAgentTitle(session.id, title: "Ignored before agent starts")
        XCTAssertEqual(store.displayTitle(for: session), session.title)

        store.setForeground(session.id, command: "claude")
        store.setAgentTitle(session.id, title: "  Refactor   authentication  ")
        XCTAssertEqual(store.displayTitle(for: session), "Refactor authentication")
        XCTAssertEqual(store.session(for: session.id)?.title, session.title)

        store.setForeground(session.id, command: nil)
        XCTAssertEqual(store.displayTitle(for: session), session.title)

        store.setAgentTitle(session.id, title: "Delayed title after exit")
        XCTAssertEqual(store.displayTitle(for: session), session.title)
    }

    func testClaudeTitleOmitsSpinnerDecoration() {
        let store = WorkspaceStore(defaults: UserDefaults(suiteName: UUID().uuidString)!)
        let session = store.sessions[0]

        store.setForeground(session.id, command: "claude")
        store.setAgentTitle(session.id, title: "✳ Refactor authentication")
        XCTAssertEqual(store.displayTitle(for: session), "Refactor authentication")

        store.setAgentTitle(session.id, title: "* Refactor authentication")
        XCTAssertEqual(store.displayTitle(for: session), "Refactor authentication")
    }

    func testAgentTitleUpdatesForResumeAndClearsOnNextCommand() {
        let store = WorkspaceStore(defaults: UserDefaults(suiteName: UUID().uuidString)!)
        let session = store.sessions[0]

        store.setForeground(session.id, command: "codex")
        store.setAgentTitle(session.id, title: "Initial prompt")
        store.setAgentTitle(session.id, title: "Resumed checkout refactor")
        XCTAssertEqual(store.displayTitle(for: session), "Resumed checkout refactor")

        store.setForeground(session.id, command: "git")
        XCTAssertEqual(store.displayTitle(for: session), session.title)
    }

    func testCodexUUIDResolvesAutomaticTitleWithoutDisplayingIdentifier() async {
        let threadID = UUID(uuidString: "019f9217-1cc5-72a2-8569-8f19f2d4f3b8")!
        let store = WorkspaceStore(
            defaults: UserDefaults(suiteName: UUID().uuidString)!,
            codexTitleLookup: { receivedID in
                XCTAssertEqual(receivedID, threadID)
                return "How notifications are currently handled"
            })
        let session = store.sessions[0]

        store.setForeground(session.id, command: "codex")
        store.setAgentTitle(session.id, title: threadID.uuidString.lowercased())
        XCTAssertEqual(store.displayTitle(for: session), session.title)

        for _ in 0..<20 where store.displayTitle(for: session) == session.title {
            await Task.yield()
        }
        XCTAssertEqual(
            store.displayTitle(for: session),
            "How notifications are currently handled")
    }

    func testManualCodexTitleOverridesMetadataLookup() async {
        let threadID = UUID(uuidString: "019f9217-1cc5-72a2-8569-8f19f2d4f3b8")!
        let store = WorkspaceStore(
            defaults: UserDefaults(suiteName: UUID().uuidString)!,
            codexTitleLookup: { _ in
                try? await Task.sleep(nanoseconds: 100_000_000)
                return "Automatic title"
            })
        let session = store.sessions[0]

        store.setForeground(session.id, command: "codex")
        store.setAgentTitle(session.id, title: threadID.uuidString)
        store.setAgentTitle(session.id, title: "Renamed checkout refactor")
        try? await Task.sleep(nanoseconds: 150_000_000)

        XCTAssertEqual(store.displayTitle(for: session), "Renamed checkout refactor")
    }

    func testCloseClearsClaudeState() {
        let store = WorkspaceStore(defaults: UserDefaults(suiteName: UUID().uuidString)!)
        store.createSession()
        let b = store.sessions[1].id
        store.setForeground(b, command: "claude")
        XCTAssertTrue(store.claudeSessionIDs.contains(b))
        store.close(store.session(for: b)!)
        XCTAssertFalse(store.claudeSessionIDs.contains(b))
    }

    func testCloseClearsCodexState() {
        let store = WorkspaceStore(defaults: UserDefaults(suiteName: UUID().uuidString)!)
        let session = store.sessions[0]
        store.setForeground(session.id, command: "codex")
        store.setAgentTitle(session.id, title: "Fix launch crash")
        XCTAssertEqual(store.displayTitle(for: session), "Fix launch crash")

        store.close(session)

        XCTAssertFalse(store.codexSessionIDs.contains(session.id))
        XCTAssertEqual(store.displayTitle(for: session), session.title)
    }

    func testCloseClearsOMPState() {
        let store = WorkspaceStore(defaults: UserDefaults(suiteName: UUID().uuidString)!)
        let session = store.sessions[0]
        store.setForeground(session.id, command: "omp")
        store.setAgentTitle(session.id, title: "π ⠋ Fix launch crash")

        store.close(session)

        XCTAssertFalse(store.ompSessionIDs.contains(session.id))
        XCTAssertFalse(store.agentWorkingSessionIDs.contains(session.id))
        XCTAssertEqual(store.displayTitle(for: session), session.title)
    }

    func testClaudeAttentionResolvesAndForwardsLiveSession() {
        let store = WorkspaceStore(defaults: UserDefaults(suiteName: UUID().uuidString)!)
        let session = store.sessions[0]
        var received: (SessionRecord, ClaudeIntegration.AttentionKind)?
        store.onClaudeAttention = { received = ($0, $1) }

        store.reportClaudeAttention(session.id, kind: .permissionPrompt)

        XCTAssertEqual(received?.0, session)
        XCTAssertEqual(received?.1, .permissionPrompt)

        store.close(session)
        received = nil
        store.reportClaudeAttention(session.id, kind: .idlePrompt)
        XCTAssertNil(received)
    }

    func testCodexAttentionResolvesAndForwardsLiveSession() {
        let store = WorkspaceStore(defaults: UserDefaults(suiteName: UUID().uuidString)!)
        let session = store.sessions[0]
        var received: SessionRecord?
        store.onCodexAttention = { received = $0 }

        store.reportCodexAttention(session.id)

        XCTAssertEqual(received, session)

        store.close(session)
        received = nil
        store.reportCodexAttention(session.id)
        XCTAssertNil(received)
    }

    func testClosingWhileMaximizedEndsMaximizeState() {
        let store = WorkspaceStore(defaults: UserDefaults(suiteName: UUID().uuidString)!)
        let a = store.sessions[0].id
        store.createSession()
        let b = store.sessions[1].id
        store.openSingle(a)
        store.place(b, onPaneWith: a, zone: .right)      // grid [a][b]

        store.toggleMaximize(a)                          // maximize a, remembering [a][b]
        XCTAssertTrue(store.isMaximized)

        // Closing a session drops the remembered layout, so there is nothing to
        // restore to — the ⤢ button reverts to "maximize" and the grid stays [a].
        store.close(store.session(for: b)!)
        XCTAssertFalse(store.isMaximized)
        XCTAssertEqual(store.grid.paneIDs, [a])
    }

    func testShowFindTargetsSelectedSession() {
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        let store = WorkspaceStore(defaults: defaults)
        let selected = store.selectedSessionID

        store.showFind()

        XCTAssertNotNil(selected)
        XCTAssertEqual(store.findSessionID, selected)
    }

    func testCloseFindClearsOnlyMatchingSession() throws {
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        let store = WorkspaceStore(defaults: defaults)
        store.showFind()
        let target = try XCTUnwrap(store.findSessionID)

        store.closeFind(SessionRecord.shell().id)   // some other id
        XCTAssertEqual(store.findSessionID, target)

        store.closeFind(target)
        XCTAssertNil(store.findSessionID)
    }

    func testClosingFindTargetSessionClearsFindSessionID() {
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        let store = WorkspaceStore(defaults: defaults)
        let session = store.sessions[0]
        store.showFind()
        XCTAssertEqual(store.findSessionID, session.id)

        store.close(session)

        XCTAssertNil(store.findSessionID)
    }

    func testHidingFindTargetSessionClearsFindSessionID() {
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        let store = WorkspaceStore(defaults: defaults)
        let session = store.sessions[0]
        store.showFind()

        store.hide(session)

        XCTAssertNil(store.findSessionID)
    }

    func testPaneResizeStateTogglesAndIsIdempotent() {
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        let store = WorkspaceStore(defaults: defaults)

        XCTAssertFalse(store.isResizingPanes)

        // The first drag event primes deferral; subsequent events keep it on so
        // panes only stop deferring the child PTY resize once the drag ends.
        XCTAssertTrue(store.beginPaneResize(), "first begin should report a fresh drag")
        XCTAssertTrue(store.isResizingPanes)
        XCTAssertFalse(store.beginPaneResize(), "subsequent begins are no-ops")
        XCTAssertTrue(store.isResizingPanes)

        store.endPaneResize()
        XCTAssertFalse(store.isResizingPanes)
    }

    func testInjectedSnapshotStoreRestoresDurableWorkspaceState() throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory
            .appendingPathComponent("mterm-workspace-roundtrip-\(UUID().uuidString)",
                                  isDirectory: true)
        let project = root.appendingPathComponent("project", isDirectory: true)
        try manager.createDirectory(at: project, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: root) }

        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        let folder = WorkspaceFolder(path: project.path)
        defaults.set(
            try JSONEncoder().encode([folder]),
            forKey: "edev.workspace.folders")
        let snapshotStore = WorkspaceSnapshotStore(
            fileURL: root.appendingPathComponent("workspace-v1.json"),
            debounceInterval: 60)
        let original = WorkspaceStore(defaults: defaults, snapshotStore: snapshotStore)
        let first = original.sessions[0].id
        original.renameSession(first, to: "Pinned shell")
        original.setWorkingDirectory(first, report: project.path)
        original.createSession(in: folder)
        let second = original.sessions[1].id
        original.createSession()
        let hidden = original.sessions[2].id
        original.openSingle(first)
        original.place(second, onPaneWith: first, zone: .right)
        original.resizeColumn(pairLeadingIndex: 0, leadingFraction: 0.35)
        original.focusGridPane(at: 1)
        original.toggleSidebar()
        original.toggleMaximize(second)

        original.flushSnapshot()
        let restored = WorkspaceStore(defaults: defaults, snapshotStore: snapshotStore)

        XCTAssertEqual(restored.sessions.map(\.id), [first, second, hidden])
        XCTAssertEqual(restored.sessions[0].title, "Pinned shell")
        XCTAssertEqual(restored.sessions[0].workingDirectory, project.path)
        XCTAssertEqual(restored.sessions[1].workspaceID, folder.id)
        XCTAssertEqual(restored.grid.paneIDs, [second])
        XCTAssertEqual(restored.selectedSessionID, second)
        XCTAssertFalse(restored.isSidebarVisible)
        XCTAssertTrue(restored.isMaximized)

        restored.toggleMaximize(second)
        XCTAssertEqual(restored.grid.paneIDs, [first, second])
        XCTAssertEqual(restored.grid.columns[0].widthFraction, 0.35, accuracy: 0.000_001)
        XCTAssertEqual(restored.grid.columns[1].widthFraction, 0.65, accuracy: 0.000_001)
        XCTAssertFalse(restored.grid.paneIDs.contains(hidden))

        restored.setForeground(first, command: "claude")
        restored.setAgentTitle(first, title: "Transient agent title")
        XCTAssertEqual(restored.displayTitle(for: restored.sessions[0]), "Pinned shell")

        restored.createSession()
        XCTAssertEqual(restored.sessions.last?.title, "Terminal 3")
    }

    func testPrepareForTerminationRestorePanesFlushesCurrentState() throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory
            .appendingPathComponent("mterm-quit-restore-\(UUID().uuidString)",
                                  isDirectory: true)
        try manager.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: root) }
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        let snapshotStore = WorkspaceSnapshotStore(
            fileURL: root.appendingPathComponent("workspace-v1.json"),
            debounceInterval: 60)
        let store = WorkspaceStore(defaults: defaults, snapshotStore: snapshotStore)
        store.createSession(asNewPane: true)

        store.prepareForTermination(.restorePanes)

        let restored = WorkspaceStore(defaults: defaults, snapshotStore: snapshotStore)
        XCTAssertEqual(restored.sessions.count, 2)
        XCTAssertEqual(restored.grid.paneIDs.count, 2)
    }

    func testPrepareForTerminationStartCleanKeepsWorkspacesButDiscardsPanes() async throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory
            .appendingPathComponent("mterm-quit-clean-\(UUID().uuidString)",
                                  isDirectory: true)
        try manager.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: root) }
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        let folder = WorkspaceFolder(path: root.path)
        defaults.set(try JSONEncoder().encode([folder]), forKey: "edev.workspace.folders")
        let snapshotStore = WorkspaceSnapshotStore(
            fileURL: root.appendingPathComponent("workspace-v1.json"),
            debounceInterval: 0.01)
        let store = WorkspaceStore(defaults: defaults, snapshotStore: snapshotStore)
        store.createSession(in: folder)
        store.flushSnapshot()
        store.toggleSidebar()

        store.prepareForTermination(.startClean)
        // Late view/PTY callbacks during app teardown must not recreate the
        // snapshot after clean quit has discarded it.
        store.toggleSidebar()

        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertFalse(snapshotStore.containsStoredSnapshot)
        let relaunched = WorkspaceStore(defaults: defaults, snapshotStore: snapshotStore)
        XCTAssertEqual(relaunched.workspaces, [folder])
        XCTAssertEqual(relaunched.sessions.count, 1)
        XCTAssertNil(relaunched.sessions[0].workspaceID)
        XCTAssertEqual(relaunched.grid.paneIDs, [relaunched.sessions[0].id])
    }

    func testDurableMutationSchedulesSnapshotWithoutExplicitFlush() async throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory
            .appendingPathComponent("mterm-workspace-autosave-\(UUID().uuidString)",
                                  isDirectory: true)
        try manager.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: root) }
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        let snapshotStore = WorkspaceSnapshotStore(
            fileURL: root.appendingPathComponent("workspace-v1.json"),
            debounceInterval: 0.01)
        let store = WorkspaceStore(defaults: defaults, snapshotStore: snapshotStore)

        store.toggleSidebar()
        try await Task.sleep(nanoseconds: 50_000_000)

        let restored = WorkspaceStore(defaults: defaults, snapshotStore: snapshotStore)
        XCTAssertFalse(restored.isSidebarVisible)
    }

    func testCorruptSnapshotIsPreservedUntilDurableMutation() throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory
            .appendingPathComponent("mterm-workspace-corrupt-\(UUID().uuidString)",
                                  isDirectory: true)
        try manager.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: root) }
        let fileURL = root.appendingPathComponent("workspace-v1.json")
        let malformed = Data("{ broken snapshot".utf8)
        try malformed.write(to: fileURL)
        let snapshotStore = WorkspaceSnapshotStore(fileURL: fileURL)
        let store = WorkspaceStore(
            defaults: UserDefaults(suiteName: UUID().uuidString)!,
            snapshotStore: snapshotStore)

        XCTAssertEqual(store.sessions.count, 1)
        store.flushSnapshot()
        XCTAssertEqual(try Data(contentsOf: fileURL), malformed)

        store.toggleSidebar()
        store.flushSnapshot()
        let decoded = try JSONDecoder().decode(
            WorkspaceSnapshot.self,
            from: Data(contentsOf: fileURL))
        XCTAssertFalse(decoded.isSidebarVisible)
    }

    func testUnsupportedSnapshotIsPreservedUntilDurableMutation() throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory
            .appendingPathComponent("mterm-workspace-unsupported-\(UUID().uuidString)",
                                  isDirectory: true)
        try manager.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: root) }
        let fileURL = root.appendingPathComponent("workspace-v1.json")
        let id = UUID()
        let unsupported = WorkspaceSnapshot(
            schemaVersion: 99,
            sessions: [sessionSnapshot(id: id, directory: "/tmp")],
            grid: PaneGridSnapshot(columns: [
                .init(panes: [id], widthFraction: 1, rowFraction: 0.5),
            ]),
            savedGrid: nil,
            selectedSessionID: id,
            isSidebarVisible: true,
            sessionSequence: 1)
        let originalData = try JSONEncoder().encode(unsupported)
        try originalData.write(to: fileURL)
        let store = WorkspaceStore(
            defaults: UserDefaults(suiteName: UUID().uuidString)!,
            snapshotStore: WorkspaceSnapshotStore(fileURL: fileURL))

        store.flushSnapshot()

        XCTAssertEqual(try Data(contentsOf: fileURL), originalData)
        XCTAssertEqual(store.sessions.count, 1)
    }

    func testRestoreFallsBackToHomeForMissingDirectoryAndDropsAgentLocator() throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory
            .appendingPathComponent("mterm-workspace-agent-\(UUID().uuidString)",
                                  isDirectory: true)
        try manager.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: root) }
        let fileURL = root.appendingPathComponent("workspace-v1.json")
        let paneID = UUID()
        let claudeID = UUID()
        let snapshot = WorkspaceSnapshot(
            schemaVersion: WorkspaceSnapshot.currentSchemaVersion,
            sessions: [
                SessionSnapshot(
                    id: paneID,
                    stableTitle: "Claude",
                    workingDirectory: root.appendingPathComponent("missing").path,
                    workspaceID: nil,
                    createdAt: Date(timeIntervalSince1970: 1),
                    wasManuallyRenamed: false,
                    activeAgent: .claude(sessionID: claudeID)),
            ],
            grid: PaneGridSnapshot(columns: [
                .init(panes: [paneID], widthFraction: 1, rowFraction: 0.5),
            ]),
            savedGrid: nil,
            selectedSessionID: paneID,
            isSidebarVisible: true,
            sessionSequence: 1)
        let snapshotStore = WorkspaceSnapshotStore(fileURL: fileURL)
        snapshotStore.flush(snapshot)

        let restored = WorkspaceStore(
            defaults: UserDefaults(suiteName: UUID().uuidString)!,
            snapshotStore: snapshotStore)

        XCTAssertEqual(
            restored.sessions[0].workingDirectory,
            manager.homeDirectoryForCurrentUser.path)
        XCTAssertNil(
            restored.restorationIntent(for: paneID),
            "Resuming in the home folder would open the wrong project")

        restored.flushSnapshot()
        XCTAssertNil(snapshotStore.load()?.sessions[0].activeAgent)
    }

    func testFirstShellIdlePreservesPendingRestorationIntent() throws {
        let fixture = try makeRestorationFixture(
            activeAgent: .claude(sessionID: UUID()))
        defer { fixture.remove() }

        fixture.store.setForeground(fixture.paneID, command: nil)

        XCTAssertEqual(
            fixture.store.restorationIntent(for: fixture.paneID),
            fixture.activeAgent)
    }

    func testLaunchedRestorationAcknowledgesAndReplacesClaudeIdentity() throws {
        let oldID = UUID()
        let newID = UUID()
        let fixture = try makeRestorationFixture(
            activeAgent: .claude(sessionID: oldID))
        defer { fixture.remove() }

        fixture.store.reportRestorationLaunched(fixture.paneID)
        fixture.store.setForeground(fixture.paneID, command: "claude")
        fixture.store.reportClaudeSessionIdentity(fixture.paneID, sessionID: newID)

        XCTAssertEqual(
            fixture.store.restorationIntent(for: fixture.paneID),
            .claude(sessionID: newID))
        fixture.store.flushSnapshot()
        XCTAssertEqual(
            fixture.snapshotStore.load()?.sessions[0].activeAgent,
            .claude(sessionID: newID))
    }

    func testLaunchedRestorationReturningToIdleBeforeIdentityClearsLocator() throws {
        let fixture = try makeRestorationFixture(
            activeAgent: .claude(sessionID: UUID()))
        defer { fixture.remove() }

        fixture.store.reportRestorationLaunched(fixture.paneID)
        fixture.store.setForeground(fixture.paneID, command: "claude")
        fixture.store.setForeground(fixture.paneID, command: nil)

        XCTAssertNil(fixture.store.restorationIntent(for: fixture.paneID))
        fixture.store.flushSnapshot()
        XCTAssertNil(fixture.snapshotStore.load()?.sessions[0].activeAgent)
    }

    func testReattachedAgentKeepsItsLocatorUntilItExits() throws {
        let descriptor = AgentResumeDescriptor.claude(sessionID: UUID())
        let fixture = try makeRestorationFixture(activeAgent: descriptor)
        defer { fixture.remove() }

        fixture.store.reportReattached(fixture.paneID, foregroundCommand: "claude")

        XCTAssertEqual(fixture.store.restorationIntent(for: fixture.paneID), descriptor)
        XCTAssertTrue(fixture.store.claudeSessionIDs.contains(fixture.paneID))
        fixture.store.setForeground(fixture.paneID, command: nil)
        XCTAssertNil(fixture.store.restorationIntent(for: fixture.paneID),
                     "the agent ended after the reattach")
    }

    func testReattachedIdleShellDropsTheLocatorOfTheAgentThatEndedWhileDetached() throws {
        let fixture = try makeRestorationFixture(activeAgent: .claude(sessionID: UUID()))
        defer { fixture.remove() }
        XCTAssertNotNil(fixture.store.restorationIntent(for: fixture.paneID),
                        "precondition: the snapshot's locator was restored")

        fixture.store.reportReattached(fixture.paneID, foregroundCommand: nil)

        XCTAssertNil(fixture.store.restorationIntent(for: fixture.paneID))
    }

    func testLastVisiblePaneSizeSurvivesTheSnapshotAndPreloadsParking() throws {
        let fixture = try makeRestorationFixture(activeAgent: nil)
        defer { fixture.remove() }
        let visible = CGRect(x: 6, y: 6, width: 594, height: 388)
        _ = fixture.store.parkedPaneFrames.frame(
            for: fixture.paneID, visible: visible, deckSize: CGSize(width: 1200, height: 800))
        fixture.store.flushSnapshot()
        XCTAssertEqual(fixture.snapshotStore.load()?.sessions[0].lastVisiblePaneSize,
                       PaneSize(width: 594, height: 388))

        let relaunched = WorkspaceStore(
            defaults: UserDefaults(suiteName: UUID().uuidString)!,
            snapshotStore: fixture.snapshotStore)
        let parked = relaunched.parkedPaneFrames.frame(
            for: fixture.paneID, visible: nil, deckSize: CGSize(width: 1200, height: 800))
        XCTAssertEqual(parked.size, visible.size,
                       "a never-shown restored session parks at its saved size, not the deck size")
    }

    /// Review P3: a parseable but absurd saved size from a damaged file must
    /// never size a hidden pane (its grid would trap or exhaust memory).
    func testDamagedLastVisiblePaneSizeIsIgnored() {
        XCTAssertEqual(PaneSize(width: 16_384, height: 1).cgSize, CGSize(width: 16_384, height: 1))
        for size in [
            PaneSize(width: 1e12, height: 400),
            PaneSize(width: 600, height: 16_385),
            PaneSize(width: .infinity, height: 400),
            PaneSize(width: .nan, height: 400),
            PaneSize(width: 0.5, height: 400),
        ] {
            XCTAssertNil(size.cgSize, "\(size)")
        }
    }

    func testAcknowledgedLiveClaudeExitClearsLocator() throws {
        let fixture = try makeRestorationFixture(activeAgent: nil)
        defer { fixture.remove() }
        let claudeID = UUID()

        fixture.store.setForeground(fixture.paneID, command: "claude")
        fixture.store.reportClaudeSessionIdentity(
            fixture.paneID,
            sessionID: claudeID)
        XCTAssertEqual(
            fixture.store.restorationIntent(for: fixture.paneID),
            .claude(sessionID: claudeID))

        fixture.store.setForeground(fixture.paneID, command: nil)
        XCTAssertNil(fixture.store.restorationIntent(for: fixture.paneID))
    }

    func testOMPSessionFilePersistsUntilOMPExits() throws {
        let fixture = try makeRestorationFixture(activeAgent: nil)
        defer { fixture.remove() }

        fixture.store.reportOMPSessionFile(fixture.paneID, path: "/s/a.jsonl")
        XCTAssertNil(fixture.store.restorationIntent(for: fixture.paneID),
                     "Ignored unless OMP owns the pane")

        fixture.store.setForeground(fixture.paneID, command: "omp")
        fixture.store.reportOMPSessionFile(fixture.paneID, path: "/s/a.jsonl")
        fixture.store.reportOMPSessionFile(fixture.paneID, path: "/s/b.jsonl")
        fixture.store.flushSnapshot()
        XCTAssertEqual(
            fixture.snapshotStore.load()?.sessions[0].activeAgent,
            .omp(sessionFile: "/s/b.jsonl"),
            "A /resume switch inside OMP replaces the file")

        fixture.store.setForeground(fixture.paneID, command: nil)
        XCTAssertNil(fixture.store.restorationIntent(for: fixture.paneID))
    }

    func testClaudeIdentityIsIgnoredUnlessClaudeOwnsForeground() throws {
        let fixture = try makeRestorationFixture(activeAgent: nil)
        defer { fixture.remove() }

        fixture.store.reportClaudeSessionIdentity(
            fixture.paneID,
            sessionID: UUID())
        fixture.store.setForeground(fixture.paneID, command: "codex")
        fixture.store.reportClaudeSessionIdentity(
            fixture.paneID,
            sessionID: UUID())

        XCTAssertNil(fixture.store.restorationIntent(for: fixture.paneID))
    }

    func testClosingSessionRemovesPendingRestorationState() throws {
        let fixture = try makeRestorationFixture(
            activeAgent: .codex(locator: .name("Pending thread")))
        defer { fixture.remove() }
        let session = try XCTUnwrap(fixture.store.session(for: fixture.paneID))

        fixture.store.close(session)

        XCTAssertNil(fixture.store.restorationIntent(for: fixture.paneID))
    }

    func testCodexUUIDBecomesStableLocatorBeforeTitleLookupCompletes() async {
        let threadID = UUID()
        let store = WorkspaceStore(
            defaults: UserDefaults(suiteName: UUID().uuidString)!,
            codexTitleLookup: { _ in
                try? await Task.sleep(nanoseconds: 100_000_000)
                return "Automatic title"
            },
            codexThreadIDLookup: { _, _ in nil })
        let paneID = store.sessions[0].id

        store.setForeground(paneID, command: "codex")
        store.setAgentTitle(paneID, title: threadID.uuidString)

        XCTAssertEqual(
            store.restorationIntent(for: paneID),
            .codex(locator: .threadID(threadID)))
    }

    func testCodexRenameCannotEraseKnownThreadUUID() {
        let threadID = UUID()
        let store = WorkspaceStore(
            defaults: UserDefaults(suiteName: UUID().uuidString)!,
            codexTitleLookup: { _ in nil },
            codexThreadIDLookup: { _, _ in nil })
        let paneID = store.sessions[0].id

        store.setForeground(paneID, command: "codex")
        store.setAgentTitle(paneID, title: threadID.uuidString)
        store.setAgentTitle(paneID, title: "Renamed conversation")
        store.renameSession(paneID, to: "Pinned pane")

        XCTAssertEqual(
            store.restorationIntent(for: paneID),
            .codex(locator: .threadID(threadID)))
    }

    func testCodexNameIsStoredExactlyWhileDisplayTitleIsNormalized() async {
        let store = WorkspaceStore(
            defaults: UserDefaults(suiteName: UUID().uuidString)!,
            codexTitleLookup: { _ in nil },
            codexThreadIDLookup: { _, _ in
                try? await Task.sleep(nanoseconds: 100_000_000)
                return nil
            })
        let paneID = store.sessions[0].id

        store.setForeground(paneID, command: "codex")
        store.setAgentTitle(paneID, title: "  Client   API  ")

        XCTAssertEqual(
            store.restorationIntent(for: paneID),
            .codex(locator: .name("  Client   API  ")))
        XCTAssertEqual(
            store.displayTitle(for: store.sessions[0]),
            "Client API")
    }

    func testUniqueCodexNameLookupUpgradesFallbackToThreadUUID() async {
        let threadID = UUID()
        let store = WorkspaceStore(
            defaults: UserDefaults(suiteName: UUID().uuidString)!,
            codexTitleLookup: { _ in nil },
            codexThreadIDLookup: { name, directory in
                guard name == "Client API", !directory.isEmpty else { return nil }
                return threadID
            })
        let paneID = store.sessions[0].id

        store.setForeground(paneID, command: "codex")
        store.setAgentTitle(paneID, title: "Client API")
        try? await Task.sleep(nanoseconds: 50_000_000)

        XCTAssertEqual(
            store.restorationIntent(for: paneID),
            .codex(locator: .threadID(threadID)))
    }

    func testAmbiguousCodexNameLookupKeepsExactNameFallback() async {
        let store = WorkspaceStore(
            defaults: UserDefaults(suiteName: UUID().uuidString)!,
            codexTitleLookup: { _ in nil },
            codexThreadIDLookup: { _, _ in nil })
        let paneID = store.sessions[0].id

        store.setForeground(paneID, command: "codex")
        store.setAgentTitle(paneID, title: "Ambiguous thread")
        try? await Task.sleep(nanoseconds: 50_000_000)

        XCTAssertEqual(
            store.restorationIntent(for: paneID),
            .codex(locator: .name("Ambiguous thread")))
    }

    func testLaterCodexUUIDReplacesPreviousNameLocatorAndClearsOnExit() {
        let threadID = UUID()
        let store = WorkspaceStore(
            defaults: UserDefaults(suiteName: UUID().uuidString)!,
            codexTitleLookup: { _ in nil },
            codexThreadIDLookup: { _, _ in nil })
        let paneID = store.sessions[0].id

        store.setForeground(paneID, command: "codex")
        store.setAgentTitle(paneID, title: "Named thread")
        store.setAgentTitle(paneID, title: threadID.uuidString)
        XCTAssertEqual(
            store.restorationIntent(for: paneID),
            .codex(locator: .threadID(threadID)))

        store.setForeground(paneID, command: nil)
        XCTAssertNil(store.restorationIntent(for: paneID))
    }

    func testCodexTitleOutsideForegroundNeverCreatesResumeLocator() {
        let store = WorkspaceStore(
            defaults: UserDefaults(suiteName: UUID().uuidString)!,
            codexTitleLookup: { _ in nil },
            codexThreadIDLookup: { _, _ in UUID() })
        let paneID = store.sessions[0].id

        store.setAgentTitle(paneID, title: UUID().uuidString)
        store.setAgentTitle(paneID, title: "Named thread")

        XCTAssertNil(store.restorationIntent(for: paneID))
    }

    private func sessionSnapshot(
        id: UUID,
        directory: String,
        activeAgent: AgentResumeDescriptor? = nil
    ) -> SessionSnapshot {
        SessionSnapshot(
            id: id,
            stableTitle: "Terminal 1",
            workingDirectory: directory,
            workspaceID: nil,
            createdAt: Date(timeIntervalSince1970: 0),
            wasManuallyRenamed: false,
            activeAgent: activeAgent)
    }

    private func makeRestorationFixture(
        activeAgent: AgentResumeDescriptor?
    ) throws -> RestorationFixture {
        let manager = FileManager.default
        let root = manager.temporaryDirectory
            .appendingPathComponent("mterm-restoration-state-\(UUID().uuidString)",
                                  isDirectory: true)
        try manager.createDirectory(at: root, withIntermediateDirectories: true)
        let fileURL = root.appendingPathComponent("workspace-v1.json")
        let paneID = UUID()
        let snapshotStore = WorkspaceSnapshotStore(fileURL: fileURL)
        snapshotStore.flush(WorkspaceSnapshot(
            schemaVersion: WorkspaceSnapshot.currentSchemaVersion,
            sessions: [sessionSnapshot(
                id: paneID,
                directory: root.path,
                activeAgent: activeAgent)],
            grid: PaneGridSnapshot(columns: [
                .init(panes: [paneID], widthFraction: 1, rowFraction: 0.5),
            ]),
            savedGrid: nil,
            selectedSessionID: paneID,
            isSidebarVisible: true,
            sessionSequence: 1))
        let store = WorkspaceStore(
            defaults: UserDefaults(suiteName: UUID().uuidString)!,
            snapshotStore: snapshotStore)
        return RestorationFixture(
            root: root,
            paneID: paneID,
            activeAgent: activeAgent,
            store: store,
            snapshotStore: snapshotStore)
    }

    private struct RestorationFixture {
        let root: URL
        let paneID: UUID
        let activeAgent: AgentResumeDescriptor?
        let store: WorkspaceStore
        let snapshotStore: WorkspaceSnapshotStore

        func remove() {
            try? FileManager.default.removeItem(at: root)
        }
    }
}

import AppKit
import SwiftTerm
import XCTest
@testable import mTerm

// MARK: - Cold capture

/// A cold checkpoint is correct when replaying it into a fresh emulator of
/// any width rebuilds the source's logical lines and attributes, and leaves
/// the cursor on the row after the last content row with default attributes,
/// wherever the dead program left its own cursor.
final class TerminalColdCaptureTests: XCTestCase {
    private final class SilentDelegate: TerminalDelegate {
        func send(source: Terminal, data: ArraySlice<UInt8>) {}
    }

    private let delegate = SilentDelegate()

    private func makeTerminal(cols: Int, rows: Int, scrollback: Int = 500) -> Terminal {
        Terminal(delegate: delegate, options: TerminalOptions(cols: cols, rows: rows, scrollback: scrollback))
    }

    private func allLines(_ terminal: Terminal) -> [BufferLine] {
        var row = terminal.buffer.totalLinesTrimmed
        var result: [BufferLine] = []
        while let line = terminal.getScrollInvariantLine(row: row) {
            result.append(line)
            row += 1
        }
        return result
    }

    /// Soft-wrapped rows joined back into the lines the program printed,
    /// trailing blank lines dropped.
    private func logicalLines(_ terminal: Terminal) -> [String] {
        var result: [String] = []
        for line in allLines(terminal) {
            let text = line.translateToString(trimRight: true)
            if line.isWrapped, !result.isEmpty {
                result[result.count - 1] += text
            } else {
                result.append(text)
            }
        }
        while result.last?.isEmpty == true { result.removeLast() }
        return result
    }

    private func replay(_ capture: TerminalCheckpointCapture, cols: Int, rows: Int) -> Terminal {
        let replica = makeTerminal(cols: cols, rows: rows)
        replica.feed(byteArray: [UInt8](capture.ansi) + Array("\u{1B}[0m\r\n".utf8))
        return replica
    }

    private func sourceWithStyledContent() -> Terminal {
        let source = makeTerminal(cols: 40, rows: 12)
        source.feed(text: "plain line\r\n")
        source.feed(text: "\u{1B}[1;31mbold red\u{1B}[0m and \u{1B}[44mblue bg\u{1B}[0m\r\n")
        source.feed(text: "wide 漢字 glyphs\r\n")
        source.feed(text: String(repeating: "w", count: 70) + "\r\n")
        source.feed(text: "last line")
        // A TUI that parked its cursor at home must not move the fresh shell.
        source.feed(text: "\u{1B}[H")
        return source
    }

    private func cell(_ terminal: Terminal, startingWith prefix: String) -> CharData? {
        for line in allLines(terminal) where line.translateToString(trimRight: true).hasPrefix(prefix) {
            return line[0]
        }
        return nil
    }

    func testReplayAtSameNarrowerAndWiderGridKeepsLinesAndAttributes() throws {
        let source = sourceWithStyledContent()
        let capture = try XCTUnwrap(RemoteScreenSnapshot.captureCheckpoint(source, maxLines: 500))
        let expected = logicalLines(source)
        XCTAssertEqual(expected.count, 5)

        for cols in [40, 25, 120] {
            let replica = replay(capture, cols: cols, rows: 12)
            XCTAssertEqual(logicalLines(replica), expected, "cols \(cols)")
            let red = try XCTUnwrap(cell(replica, startingWith: "bold red"), "cols \(cols)")
            XCTAssertTrue(red.attribute.style.contains(.bold))
            XCTAssertEqual(red.attribute.fg, .ansi256(code: 1))
            XCTAssertEqual(replica.currentAttribute, CharData.Null.attribute,
                           "the shell must not inherit a leftover color")
        }
    }

    func testFreshShellStartsBelowLastContentRowNotAtTheDeadCursor() throws {
        let source = sourceWithStyledContent()
        let capture = try XCTUnwrap(RemoteScreenSnapshot.captureCheckpoint(source, maxLines: 500))
        let replica = replay(capture, cols: 40, rows: 12)

        // 4 logical lines plus one 70-column line wrapped onto two rows.
        XCTAssertEqual(capture.lineCount, 6)
        XCTAssertEqual(replica.buffer.y, capture.lineCount)
        XCTAssertEqual(replica.buffer.x, 0)
    }

    func testTrailingBlankRowsAndCursorPositionDoNotChangeTheCheckpoint() throws {
        let parkedAtHome = makeTerminal(cols: 40, rows: 12)
        parkedAtHome.feed(text: "one\r\ntwo\r\nthree\r\n\r\n\r\n   \r\n\u{1B}[H")
        let atEnd = makeTerminal(cols: 40, rows: 12)
        atEnd.feed(text: "one\r\ntwo\r\nthree")

        let first = try XCTUnwrap(RemoteScreenSnapshot.captureCheckpoint(parkedAtHome, maxLines: 500))
        let second = try XCTUnwrap(RemoteScreenSnapshot.captureCheckpoint(atEnd, maxLines: 500))
        XCTAssertEqual(first.lineCount, 3)
        XCTAssertEqual(first.ansi, second.ansi)
        XCTAssertFalse(String(decoding: first.ansi, as: UTF8.self).hasSuffix("\r\n"))
    }

    func testBlankTerminalHasNothingToRestore() {
        XCTAssertNil(RemoteScreenSnapshot.captureCheckpoint(makeTerminal(cols: 40, rows: 12), maxLines: 500))
    }

    func testCheckpointKeepsOnlyTheNewestLinesUpToTheLimit() throws {
        let source = makeTerminal(cols: 40, rows: 10)
        for index in 0..<100 { source.feed(text: "line \(index)\r\n") }

        let capture = try XCTUnwrap(RemoteScreenSnapshot.captureCheckpoint(source, maxLines: 20))
        XCTAssertEqual(capture.lineCount, 20)
        let replica = replay(capture, cols: 40, rows: 10)
        XCTAssertEqual(logicalLines(replica), (80..<100).map { "line \($0)" })
    }

    func testAlternateScreenCapturesOnlyTheStyledNormalBuffer() throws {
        let source = makeTerminal(cols: 40, rows: 10)
        source.feed(text: "\u{1B}[31mbefore vim\u{1B}[0m\r\n$ vim notes\r\n")
        source.feed(text: "\u{1B}[?1049h\u{1B}[HALT SCREEN CONTENT")

        let capture = try XCTUnwrap(RemoteScreenSnapshot.captureCheckpoint(source, maxLines: 500))
        let text = String(decoding: capture.ansi, as: UTF8.self)
        XCTAssertTrue(text.contains("$ vim notes"))
        XCTAssertFalse(text.contains("ALT SCREEN"))
        XCTAssertFalse(text.contains("\u{1B}[?1049h"))
        XCTAssertEqual(capture.lineCount, 2)
        let replica = replay(capture, cols: 40, rows: 10)
        let red = try XCTUnwrap(cell(replica, startingWith: "before vim"))
        XCTAssertEqual(red.attribute.fg, .ansi256(code: 1), "history keeps its colors under a TUI")
    }

    func testLargeCheckpointCaptureStaysFast() throws {
        let source = makeTerminal(cols: 200, rows: 60, scrollback: 10_000)
        let row = "\u{1B}[32m" + String(repeating: "x", count: 60) + "\u{1B}[0m " + String(repeating: "y", count: 80)
        var chunk = ""
        for index in 0..<10_060 {
            chunk += "\(index) \(row)\r\n"
            if index % 500 == 499 {
                source.feed(text: chunk)
                chunk = ""
            }
        }
        source.feed(text: chunk)

        let start = ProcessInfo.processInfo.systemUptime
        let capture = try XCTUnwrap(RemoteScreenSnapshot.captureCheckpoint(source, maxLines: 10_000))
        let elapsed = ProcessInfo.processInfo.systemUptime - start

        XCTAssertEqual(capture.lineCount, 10_000)
        // Release builds take ~20 ms; the bound catches quadratic regressions
        // in a debug build without being timing-flaky.
        XCTAssertLessThan(elapsed, 2.0)
    }
}

// MARK: - History store

final class TerminalHistoryStoreTests: XCTestCase {
    private var root: URL!
    private var store: TerminalHistoryStore!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("mterm-history-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("terminal-history", isDirectory: true)
        store = TerminalHistoryStore(rootURL: root)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root.deletingLastPathComponent())
    }

    static func checkpoint(
        _ id: UUID,
        text: String,
        generation: Int = 1,
        endedAt: Date? = nil
    ) -> TerminalHistoryStore.Checkpoint {
        TerminalHistoryStore.Checkpoint(
            ansi: Data(text.utf8),
            meta: TerminalHistoryStore.Meta(
                schemaVersion: TerminalHistoryStore.Meta.currentSchemaVersion,
                sessionID: id,
                cols: 80,
                rows: 24,
                lineCount: 1,
                cwd: "/tmp",
                startedAt: Date(timeIntervalSince1970: 1),
                checkpointedAt: Date(timeIntervalSince1970: 2),
                reason: .idle,
                generation: generation,
                appVersion: "test",
                endedAt: endedAt))
    }

    private func mode(_ url: URL) throws -> Int {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        return (attributes[.posixPermissions] as? NSNumber)?.intValue ?? -1
    }

    func testWritesPrivateBackupExcludedFiles() throws {
        let id = UUID()
        store.saveSynchronously([Self.checkpoint(id, text: "secret token")])

        let directory = store.directory(for: id)
        XCTAssertEqual(directory.lastPathComponent, id.uuidString.lowercased())
        XCTAssertEqual(try mode(root), 0o700)
        XCTAssertEqual(try mode(directory), 0o700)
        XCTAssertEqual(try mode(directory.appendingPathComponent("meta.json")), 0o600)
        XCTAssertEqual(try mode(directory.appendingPathComponent("checkpoint.ansi")), 0o600)
        XCTAssertEqual(try root.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
        XCTAssertEqual(store.restorableCheckpoint(for: id), Self.checkpoint(id, text: "secret token"))
    }

    func testMetaRecordsNullEndedAtWhileRestorable() throws {
        let id = UUID()
        store.saveSynchronously([Self.checkpoint(id, text: "x")])

        let json = try JSONSerialization.jsonObject(
            with: Data(contentsOf: store.directory(for: id).appendingPathComponent("meta.json"))) as? [String: Any]
        XCTAssertTrue(json?["endedAt"] is NSNull, "The shared contract writes an explicit null")
        XCTAssertEqual(json?["sessionID"] as? String, id.uuidString)
    }

    func testFailedWriteLeavesPreviousCheckpointReadable() throws {
        let id = UUID()
        store.saveSynchronously([Self.checkpoint(id, text: "generation one")])
        let directory = store.directory(for: id)
        let target = directory.appendingPathComponent("checkpoint.ansi")
        // An immutable target makes the final rename fail after the new
        // bytes were written to the temporary file.
        XCTAssertEqual(chflags(target.path, UInt32(UF_IMMUTABLE)), 0)
        defer { chflags(target.path, 0) }

        store.saveSynchronously([Self.checkpoint(id, text: "generation two", generation: 2)])

        XCTAssertEqual(chflags(target.path, 0), 0)
        XCTAssertEqual(store.restorableCheckpoint(for: id)?.ansi, Data("generation one".utf8))
        XCTAssertEqual(store.restorableCheckpoint(for: id)?.meta.generation, 1)
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: directory.path)
            .filter { $0.hasSuffix(".tmp") }
        XCTAssertEqual(leftovers, [])
    }

    func testEndedSessionIsNeverReturnedForSeeding() {
        let id = UUID()
        store.saveSynchronously([Self.checkpoint(id, text: "x", endedAt: Date())])
        XCTAssertNil(store.restorableCheckpoint(for: id))
    }

    func testPruneRemovesOnlyOrphanSessionDirectories() throws {
        let kept = UUID()
        let orphan = UUID()
        store.saveSynchronously([Self.checkpoint(kept, text: "a"), Self.checkpoint(orphan, text: "b")])
        let unrelated = root.appendingPathComponent("notes.txt")
        try Data().write(to: unrelated)

        store.prune(keeping: [kept])
        store.waitUntilIdle()

        XCTAssertNotNil(store.restorableCheckpoint(for: kept))
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.directory(for: orphan).path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: unrelated.path))
    }

    func testDeleteAfterQueuedWriteWins() {
        let id = UUID()
        store.save(Self.checkpoint(id, text: "late write"))
        store.delete(id)
        store.waitUntilIdle()
        XCTAssertNil(store.restorableCheckpoint(for: id))
    }

    /// Review P3: a capture already in flight when its session closed must
    /// not recreate the deleted directory.
    func testSaveAfterDeleteIsDropped() {
        let id = UUID()
        store.saveSynchronously([Self.checkpoint(id, text: "before close")])
        store.delete(id)
        store.save(Self.checkpoint(id, text: "captured after close", generation: 2))
        store.saveSynchronously([Self.checkpoint(id, text: "quit pass", generation: 3)])

        XCTAssertNil(store.restorableCheckpoint(for: id))
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.directory(for: id).path))
    }

    /// Review P3: reattach needs only the generation, so it never reads the
    /// (possibly multi-megabyte) checkpoint itself.
    func testRestorableMetaReadsOnlyMetaJSON() throws {
        let id = UUID()
        store.saveSynchronously([Self.checkpoint(id, text: "large history", generation: 7)])
        let ansi = store.directory(for: id).appendingPathComponent("checkpoint.ansi")
        XCTAssertEqual(chmod(ansi.path, 0), 0)
        defer { chmod(ansi.path, 0o600) }

        XCTAssertEqual(store.restorableMeta(for: id)?.generation, 7)
        XCTAssertNil(store.restorableCheckpoint(for: id), "positive control: the checkpoint is unreadable")

        XCTAssertEqual(chmod(ansi.path, 0o600), 0)
        try Data().write(to: ansi)
        XCTAssertNil(store.restorableMeta(for: id), "an empty checkpoint is not restorable")
        let ended = UUID()
        store.saveSynchronously([Self.checkpoint(ended, text: "x", endedAt: Date())])
        XCTAssertNil(store.restorableMeta(for: ended))
    }

    func testPurgeRemovesEverythingAndWritesRecreateTheRoot() throws {
        let id = UUID()
        store.saveSynchronously([Self.checkpoint(id, text: "x")])
        store.purgeAll()
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))

        store.saveSynchronously([Self.checkpoint(id, text: "y")])
        XCTAssertEqual(try mode(root), 0o700)
        XCTAssertEqual(store.restorableCheckpoint(for: id)?.ansi, Data("y".utf8))
    }
}

// MARK: - Scheduler

@MainActor
final class TerminalCheckpointSchedulerTests: XCTestCase {
    final class FakeSource: TerminalCheckpointSource {
        var text = "content"
        var defersCheckpoint = false
        private(set) var captureCount = 0

        func captureCheckpoint(maxLines: Int) -> TerminalCheckpointCapture? {
            captureCount += 1
            return TerminalCheckpointCapture(ansi: Data(text.utf8), lineCount: 1, cols: 80, rows: 24)
        }
    }

    /// Deterministic clock, timers and run-loop turns.
    final class ManualScheduling {
        struct Timer {
            let deadline: TimeInterval
            let fire: @MainActor () -> Void
            var isCancelled = false
        }

        var now: TimeInterval = 0
        var timers: [Timer] = []
        var turns: [@MainActor () -> Void] = []

        var activeTimerCount: Int { timers.filter { !$0.isCancelled }.count }

        func makeTimer(_ delay: TimeInterval, _ fire: @escaping @MainActor () -> Void) -> () -> Void {
            let index = timers.count
            timers.append(Timer(deadline: now + delay, fire: fire))
            return { [weak self] in self?.timers[index].isCancelled = true }
        }

        @MainActor
        func advance(to time: TimeInterval) {
            now = time
            while let index = timers.indices.first(where: {
                !timers[$0].isCancelled && timers[$0].deadline <= time
            }) {
                timers[index].isCancelled = true
                timers[index].fire()
            }
        }

        /// Runs one queued run-loop turn; returns false when none was queued.
        @MainActor
        @discardableResult
        func runOneTurn() -> Bool {
            guard !turns.isEmpty else { return false }
            turns.removeFirst()()
            return true
        }

        @MainActor
        func runAllTurns() {
            while runOneTurn() {}
        }
    }

    private var root: URL!
    private var history: TerminalHistoryStore!
    private var scheduling: ManualScheduling!
    private var scheduler: TerminalCheckpointScheduler!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("mterm-scheduler-\(UUID().uuidString)", isDirectory: true)
        history = TerminalHistoryStore(rootURL: root)
        let scheduling = ManualScheduling()
        self.scheduling = scheduling
        scheduler = TerminalCheckpointScheduler(
            history: history,
            maxLines: { 3_000 },
            now: { scheduling.now },
            scheduleTimer: { scheduling.makeTimer($0, $1) },
            scheduleTurn: { scheduling.turns.append($0) })
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func saved(_ id: UUID) -> TerminalHistoryStore.Checkpoint? {
        history.waitUntilIdle()
        return history.restorableCheckpoint(for: id)
    }

    /// The scheduler holds sources weakly, like the terminal views it watches.
    private var sources: [FakeSource] = []

    private func register() -> (UUID, FakeSource) {
        let id = UUID()
        let source = FakeSource()
        sources.append(source)
        scheduler.register(source, for: id)
        return (id, source)
    }

    func testCleanPaneIsNeverWrittenAndNeedsNoTimer() {
        let (id, source) = register()

        scheduling.advance(to: 600)
        scheduling.runAllTurns()

        XCTAssertNil(saved(id))
        XCTAssertEqual(source.captureCount, 0)
        XCTAssertEqual(scheduling.activeTimerCount, 0)
    }

    func testShellIdleWritesOneCheckpointAfterThePromptSettles() {
        let (id, _) = register()

        scheduler.shellDidBecomeIdle(id)
        scheduler.noteOutput(id) // the prompt drawn after the marker
        scheduling.advance(to: 0.1)
        scheduling.runAllTurns()
        XCTAssertNil(saved(id))
        scheduling.advance(to: 0.25)
        scheduling.runAllTurns()

        XCTAssertEqual(saved(id)?.meta.generation, 1)
        XCTAssertEqual(saved(id)?.meta.reason, .idle)
        scheduling.advance(to: 60)
        scheduling.runAllTurns()
        XCTAssertEqual(saved(id)?.meta.generation, 1, "The prompt output needs no second write")
        XCTAssertEqual(scheduling.activeTimerCount, 0)
    }

    func testAgentLaunchWritesOnePreAgentCheckpointThenFreezesUntilIdle() {
        let (id, source) = register()
        source.text = "shell history"

        scheduler.agentDidLaunch(id)
        XCTAssertEqual(saved(id)?.meta.reason, .preAgent)

        source.text = "agent transcript"
        for second in 1...90 {
            scheduler.noteOutput(id)
            scheduling.advance(to: TimeInterval(second))
            scheduling.runAllTurns()
        }
        scheduler.checkpointDirtyPanes()
        scheduling.runAllTurns()
        scheduler.writeFinalCheckpoints()

        XCTAssertEqual(saved(id)?.meta.generation, 1)
        XCTAssertEqual(saved(id)?.ansi, Data("shell history".utf8))

        scheduler.shellDidBecomeIdle(id)
        scheduling.advance(to: 91)
        scheduling.runAllTurns()
        XCTAssertEqual(saved(id)?.meta.generation, 2)
        XCTAssertEqual(saved(id)?.meta.reason, .idle)
    }

    func testQuietPeriodTriggersPeriodicCheckpoint() {
        let (id, _) = register()

        scheduler.noteOutput(id)
        scheduling.advance(to: 1.9)
        scheduling.runAllTurns()
        XCTAssertNil(saved(id))

        scheduling.advance(to: 2.0)
        scheduling.runAllTurns()
        XCTAssertEqual(saved(id)?.meta.reason, .periodic)
        XCTAssertEqual(scheduling.activeTimerCount, 0, "The timer exists only while dirty")
    }

    func testStreamingPaneIsCheckpointedAtMostEveryMaximumInterval() {
        let (id, source) = register()
        var captureTimes: [TimeInterval] = []

        for tick in 0...130 {
            let time = TimeInterval(tick) * 0.5
            scheduling.advance(to: time)
            scheduler.noteOutput(id)
            let before = source.captureCount
            scheduling.runAllTurns()
            if source.captureCount > before { captureTimes.append(time) }
        }

        XCTAssertEqual(captureTimes, [30, 60.5], "Output right after a capture starts the next 30 s window")
    }

    func testDirtyPanesAreCapturedOnePerRunLoopTurn() {
        let (first, firstSource) = register()
        let (second, secondSource) = register()
        scheduler.noteOutput(first)
        scheduler.noteOutput(second)

        scheduling.advance(to: 2)
        XCTAssertTrue(scheduling.runOneTurn())
        XCTAssertEqual(firstSource.captureCount + secondSource.captureCount, 1)
        XCTAssertTrue(scheduling.runOneTurn())
        XCTAssertEqual(firstSource.captureCount + secondSource.captureCount, 2)
        XCTAssertNotNil(saved(first))
        XCTAssertNotNil(saved(second))
    }

    func testSynchronizedOutputDefersTheCaptureAndRetries() {
        let (id, source) = register()
        source.defersCheckpoint = true

        scheduler.shellDidBecomeIdle(id)
        scheduling.advance(to: 0.25)
        scheduling.runAllTurns()
        XCTAssertEqual(source.captureCount, 0)

        source.defersCheckpoint = false
        scheduling.advance(to: 0.4)
        scheduling.runAllTurns()
        XCTAssertEqual(saved(id)?.meta.reason, .idle)
    }

    func testBackgroundingCheckpointsDirtyPanesImmediately() {
        let (dirty, _) = register()
        let (clean, cleanSource) = register()
        scheduler.noteOutput(dirty)

        scheduler.checkpointDirtyPanes()
        scheduling.runAllTurns()

        XCTAssertEqual(saved(dirty)?.meta.reason, .background)
        XCTAssertEqual(cleanSource.captureCount, 0)
        XCTAssertNil(saved(clean))
    }

    func testStopPreventsWritesAfterTheFinalCheckpoint() {
        let (id, source) = register()
        scheduler.noteOutput(id)
        scheduler.writeFinalCheckpoints()
        XCTAssertEqual(saved(id)?.meta.reason, .quit)
        scheduler.stop()

        source.text = "killed by SIGTERM"
        scheduler.noteOutput(id)
        scheduler.shellDidExit(id)
        scheduler.shellDidBecomeIdle(id)
        scheduling.advance(to: 60)
        scheduling.runAllTurns()

        XCTAssertEqual(saved(id)?.ansi, Data("content".utf8))
    }

    func testDisablingPurgesSavedScrollbackAndStopsWriting() {
        let (id, _) = register()
        scheduler.noteOutput(id)
        scheduler.writeFinalCheckpoints()
        XCTAssertNotNil(saved(id))

        scheduler.setEnabled(false)
        scheduler.shellDidBecomeIdle(id)
        scheduling.advance(to: 10)
        scheduling.runAllTurns()

        XCTAssertNil(saved(id))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
    }

    func testSeedIsOfferedOnlyOnceAndOnlyForRestoredSessions() {
        let restored = UUID()
        let fresh = UUID()
        history.saveSynchronously([
            TerminalHistoryStoreTests.checkpoint(restored, text: "old"),
            TerminalHistoryStoreTests.checkpoint(fresh, text: "stale"),
        ])
        scheduler.setRestorableSessions([restored])

        XCTAssertEqual(scheduler.takeSeed(for: restored)?.ansi, Data("old".utf8))
        XCTAssertNil(scheduler.takeSeed(for: restored))
        XCTAssertNil(scheduler.takeSeed(for: fresh))
    }

    /// Review P2: SwiftTerm parses a whole output batch in one main-queue
    /// block, so a prompt marker and a typed-ahead agent's `run` marker can
    /// arrive together; they must reach the scheduler in that order.
    func testIdleAndAgentRunMarkersInOneBatchKeepThePaneFrozen() async {
        let (id, source) = register()
        source.text = "shell history"
        let view = LocalProcessTerminalView(frame: CGRect(x: 0, y: 0, width: 600, height: 300))
        let coordinator = TerminalHostView.Coordinator(restorationIntent: nil)
        coordinator.sessionID = id
        coordinator.terminal = view
        coordinator.checkpoints = scheduler
        coordinator.installShellIntegrationHandler(on: view, report: { _, _ in })

        view.feed(text: "\u{1B}]633;idle\u{07}$ claude\r\n\u{1B}]633;run;claude\u{07}")
        // Let the handlers' main-queue work run.
        try? await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(saved(id)?.meta.reason, .preAgent)

        source.text = "agent transcript"
        scheduler.noteOutput(id)
        scheduling.advance(to: 60)
        scheduling.runAllTurns()
        scheduler.writeFinalCheckpoints()

        XCTAssertEqual(saved(id)?.ansi, Data("shell history".utf8))
        XCTAssertEqual(saved(id)?.meta.generation, 1)
    }

    /// Review P3: output in short bursts (a dev server logging every 5 s)
    /// is written at most once per maximum interval, not after every burst.
    func testBurstyOutputIsCheckpointedAtMostEveryMaximumInterval() {
        let (id, source) = register()
        var captureTimes: [TimeInterval] = []

        for tick in 0...240 {
            let time = TimeInterval(tick) * 0.5
            scheduling.advance(to: time)
            if tick % 10 == 0 {
                source.text = "line \(tick)"
                scheduler.noteOutput(id)
            }
            let before = source.captureCount
            scheduling.runAllTurns()
            if source.captureCount > before { captureTimes.append(time) }
        }

        XCTAssertEqual(captureTimes, [2, 32, 62, 92])
        XCTAssertEqual(saved(id)?.meta.generation, 4)
    }

    /// Review P3: a screen that did not change (a full-screen program over an
    /// untouched normal buffer) is not rewritten.
    func testUnchangedCaptureIsNotWrittenAgain() {
        let (id, source) = register()
        scheduler.shellDidBecomeIdle(id)
        scheduling.advance(to: 0.25)
        scheduling.runAllTurns()
        XCTAssertEqual(saved(id)?.meta.generation, 1)

        scheduler.noteOutput(id)
        scheduling.advance(to: 40)
        scheduling.runAllTurns()
        scheduler.checkpointDirtyPanes()
        scheduling.runAllTurns()
        XCTAssertEqual(source.captureCount, 2)
        XCTAssertEqual(saved(id)?.meta.generation, 1, "identical bytes are not written again")
        XCTAssertEqual(scheduling.activeTimerCount, 0, "the pane is clean again")

        source.text = "new output"
        scheduler.noteOutput(id)
        scheduler.writeFinalCheckpoints()
        XCTAssertEqual(saved(id)?.meta.generation, 2)
        XCTAssertEqual(saved(id)?.ansi, Data("new output".utf8))
    }

    /// Review P3: an agent started while saving was off is still frozen once
    /// saving is turned back on, so its transcript is never checkpointed.
    func testAgentStartedWhileSavingIsOffStaysFrozenAfterReenabling() {
        let (id, source) = register()
        scheduler.setEnabled(false)
        scheduler.agentDidLaunch(id)
        scheduler.setEnabled(true)

        source.text = "agent transcript"
        scheduler.noteOutput(id)
        scheduling.advance(to: 60)
        scheduling.runAllTurns()
        scheduler.writeFinalCheckpoints()
        XCTAssertNil(saved(id))
        XCTAssertEqual(source.captureCount, 0)
    }

    /// …and an agent that exited while saving was off unfreezes its pane.
    func testAgentExitedWhileSavingIsOffUnfreezesThePane() {
        let (id, source) = register()
        scheduler.agentDidLaunch(id)
        scheduler.setEnabled(false)
        scheduler.shellDidBecomeIdle(id)
        scheduler.setEnabled(true)

        source.text = "prompt after the agent"
        scheduler.writeFinalCheckpoints()
        XCTAssertEqual(saved(id)?.ansi, Data("prompt after the agent".utf8))
    }

    /// A reattached pane continues its saved checkpoint's generation.
    func testReattachContinuesTheSavedGeneration() {
        let id = UUID()
        history.saveSynchronously([TerminalHistoryStoreTests.checkpoint(id, text: "old", generation: 5)])
        let source = FakeSource()
        sources.append(source)
        scheduler.register(source, for: id)

        scheduler.paneDidReattach(id, agentRunning: false)
        scheduler.shellDidBecomeIdle(id)
        scheduling.advance(to: 0.25)
        scheduling.runAllTurns()

        XCTAssertEqual(saved(id)?.meta.generation, 6)
    }
}

// MARK: - Seeding a real terminal view and the quit path

@MainActor
final class TerminalColdRestoreIntegrationTests: XCTestCase {
    private func text(of view: TerminalView) -> [String] {
        let terminal = view.getTerminal()
        var row = terminal.buffer.totalLinesTrimmed
        var lines: [String] = []
        while let line = terminal.getScrollInvariantLine(row: row) {
            lines.append(line.translateToString(trimRight: true))
            row += 1
        }
        return lines
    }

    func testSeedPrecedesSeparatorAndNewShellIsBornAtTheViewGrid() throws {
        let view = FileDroppableTerminalView(frame: CGRect(x: 0, y: 0, width: 900, height: 500))
        let grid = (cols: view.getTerminal().cols, rows: view.getTerminal().rows)
        let checkpoint = (0..<60).map { "old line \($0)" }.joined(separator: "\r\n")
        let restoredAt = Date(timeIntervalSince1970: 1_800_000_000)

        view.feed(byteArray: TerminalRestoreSeed.bytes(
            checkpoint: Data(checkpoint.utf8),
            restoredAt: restoredAt)[...])
        view.startProcess(
            executable: "/bin/sh",
            args: ["-c", "stty size; printf from-new-shell"],
            environment: ["TERM=xterm-256color"],
            currentDirectory: NSTemporaryDirectory())
        defer { view.terminate() }

        let deadline = Date().addingTimeInterval(10)
        while !text(of: view).contains(where: { $0.contains("from-new-shell") }), Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }

        let lines = text(of: view)
        let lastOld = try XCTUnwrap(lines.lastIndex(of: "old line 59"))
        let separator = try XCTUnwrap(lines.firstIndex { $0.hasPrefix("── restored · ") })
        let size = try XCTUnwrap(lines.firstIndex(of: "\(grid.rows) \(grid.cols)"),
                                 "stty must report the view grid: \(lines.suffix(5))")
        let fresh = try XCTUnwrap(lines.firstIndex { $0.contains("from-new-shell") })
        XCTAssertEqual(separator, lastOld + 1)
        XCTAssertLessThan(separator, size)
        XCTAssertLessThanOrEqual(size, fresh)
        XCTAssertEqual(view.getTerminal().cols, grid.cols)
        XCTAssertEqual(view.getTerminal().rows, grid.rows)
    }

    func testSeparatorIsADimLineAfterTheCheckpoint() {
        let bytes = TerminalRestoreSeed.bytes(checkpoint: Data("old".utf8), restoredAt: Date())
        let text = String(decoding: bytes, as: UTF8.self)
        XCTAssertTrue(text.hasPrefix("old\u{1B}[0m\r\n\u{1B}[2m── restored · "))
        XCTAssertTrue(text.hasSuffix(" ──\u{1B}[0m\r\n"))
    }

    private struct Fixture {
        let root: URL
        let snapshotStore: WorkspaceSnapshotStore
        let history: TerminalHistoryStore
        let defaults: UserDefaults

        @MainActor
        func makeStore() -> WorkspaceStore {
            WorkspaceStore(defaults: defaults, snapshotStore: snapshotStore, history: history)
        }

        @MainActor
        func makeScheduler(for store: WorkspaceStore) -> TerminalCheckpointScheduler {
            let scheduler = TerminalCheckpointScheduler(
                history: history,
                maxLines: { 3_000 },
                scheduleTimer: { _, _ in {} },
                scheduleTurn: { _ in })
            scheduler.setRestorableSessions(store.restoredSessionIDs)
            return scheduler
        }
    }

    private func makeFixture() throws -> Fixture {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("mterm-quit-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return Fixture(
            root: root,
            snapshotStore: WorkspaceSnapshotStore(fileURL: root.appendingPathComponent("workspace-v1.json")),
            history: TerminalHistoryStore(rootURL: root.appendingPathComponent("terminal-history")),
            defaults: UserDefaults(suiteName: UUID().uuidString)!)
    }

    func testQuitWithRestorePanesSeedsSurvivorsButNotClosedSessions() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let store = fixture.makeStore()
        store.createSession(asNewPane: true)
        let survivor = store.sessions[0]
        let closed = store.sessions[1]
        let scheduler = fixture.makeScheduler(for: store)
        let survivorSource = TerminalCheckpointSchedulerTests.FakeSource()
        survivorSource.text = "survivor output"
        let closedSource = TerminalCheckpointSchedulerTests.FakeSource()
        scheduler.register(survivorSource, for: survivor.id)
        scheduler.register(closedSource, for: closed.id)
        scheduler.writeFinalCheckpoints() // e.g. an earlier quit or background pass

        scheduler.unregister(closed.id)
        store.close(closed)
        scheduler.writeFinalCheckpoints()
        scheduler.stop()
        store.prepareForTermination(.restorePanes)

        let relaunched = fixture.makeStore()
        let nextScheduler = fixture.makeScheduler(for: relaunched)
        XCTAssertEqual(relaunched.sessions.map(\.id), [survivor.id])
        XCTAssertEqual(nextScheduler.takeSeed(for: survivor.id)?.ansi, Data("survivor output".utf8))
        XCTAssertNil(fixture.history.restorableCheckpoint(for: closed.id))
    }

    func testCleanQuitRemovesSavedScrollback() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let store = fixture.makeStore()
        let id = store.sessions[0].id
        let scheduler = fixture.makeScheduler(for: store)
        let source = TerminalCheckpointSchedulerTests.FakeSource()
        scheduler.register(source, for: id)
        scheduler.writeFinalCheckpoints()
        XCTAssertNotNil(fixture.history.restorableCheckpoint(for: id))

        store.prepareForTermination(.startClean)

        XCTAssertNil(fixture.history.restorableCheckpoint(for: id))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.history.rootURL.path))
    }

    func testUnreadableSnapshotNeverPrunesSavedScrollback() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let orphan = UUID()
        fixture.history.saveSynchronously([TerminalHistoryStoreTests.checkpoint(orphan, text: "keep")])
        try Data("{not json".utf8).write(to: fixture.root.appendingPathComponent("workspace-v1.json"))

        _ = fixture.makeStore()
        fixture.history.waitUntilIdle()
        XCTAssertNotNil(fixture.history.restorableCheckpoint(for: orphan))

        try FileManager.default.removeItem(at: fixture.root.appendingPathComponent("workspace-v1.json"))
        _ = fixture.makeStore()
        fixture.history.waitUntilIdle()
        XCTAssertNil(fixture.history.restorableCheckpoint(for: orphan),
                     "With a readable (here: absent) snapshot, history it does not name is orphaned")
    }

    func testUpdateRelaunchAlwaysRestoresWhileQuitFollowsTheSetting() {
        XCTAssertEqual(
            TerminationPlan.make(quitBehavior: .startClean, isUpdateRelaunch: true, persistsScrollback: true),
            TerminationPlan(behavior: .restorePanes, writesFinalCheckpoints: true, keepsHostedSessionsRunning: false))
        XCTAssertEqual(
            TerminationPlan.make(quitBehavior: .startClean, isUpdateRelaunch: false, persistsScrollback: true),
            TerminationPlan(behavior: .startClean, writesFinalCheckpoints: false, keepsHostedSessionsRunning: false))
        XCTAssertEqual(
            TerminationPlan.make(quitBehavior: .restorePanes, isUpdateRelaunch: false, persistsScrollback: false),
            TerminationPlan(behavior: .restorePanes, writesFinalCheckpoints: false, keepsHostedSessionsRunning: false))
    }

    func testKeepRunningDetachesOnQuitAndUpdateButNotOnQuitAndCloseAll() {
        let keep = TerminationPlan(behavior: .keepRunning, writesFinalCheckpoints: true, keepsHostedSessionsRunning: true)
        XCTAssertEqual(
            TerminationPlan.make(quitBehavior: .keepRunning, isUpdateRelaunch: false, persistsScrollback: true), keep)
        XCTAssertEqual(
            TerminationPlan.make(quitBehavior: .keepRunning, isUpdateRelaunch: true, persistsScrollback: true), keep)
        XCTAssertEqual(
            TerminationPlan.make(quitBehavior: .keepRunning, isUpdateRelaunch: false, persistsScrollback: true,
                                 closesAllTerminals: true),
            TerminationPlan(behavior: .restorePanes, writesFinalCheckpoints: true, keepsHostedSessionsRunning: false))
        XCTAssertEqual(
            TerminationPlan.make(quitBehavior: .startClean, isUpdateRelaunch: false, persistsScrollback: true,
                                 closesAllTerminals: true),
            TerminationPlan(behavior: .startClean, writesFinalCheckpoints: false, keepsHostedSessionsRunning: false))
    }
}

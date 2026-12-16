import Darwin
import SwiftTerm
import XCTest
@testable import MTermSessionHost

/// The client only talks to a helper in a private directory this user owns,
/// and a snapshot too large for one frame never costs the connection.
final class ClientHardeningTests: SessionHostTestCase {
    private func connectError() async -> SessionHostError? {
        do {
            let client = try await connect()
            client.close()
            return nil
        } catch {
            return error as? SessionHostError
        }
    }

    func testMissingSocketDirectoryMeansNoHelperRuns() async {
        let error = await connectError()
        XCTAssertEqual(error?.code, .notRunning, "the launcher must still start the helper")
    }

    func testSocketDirectoryOthersCanEnterIsRefused() async throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o755])
        let error = await connectError()
        XCTAssertEqual(error?.code, .unauthorized)
    }

    func testSymlinkedSocketDirectoryIsRefused() async throws {
        let real = baseDirectory.appendingPathComponent("elsewhere", isDirectory: true)
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try FileManager.default.createSymbolicLink(at: root, withDestinationURL: real)
        let error = await connectError()
        XCTAssertEqual(error?.code, .unauthorized)
    }

    func testPrivateDirectoryOfARunningHelperIsAccepted() async throws {
        try startServer()
        let error = await connectError()
        XCTAssertNil(error)
    }

    func testOversizedFrameIsRefusedAndTheConnectionSurvives() async throws {
        try startServer()
        let client = try await connect()
        let spawned = try await client.spawn(shellRequest("while :; do sleep 1; done"))
        let id = spawned.info.sessionID
        close(spawned.masterFD)

        let oversized = [UInt8](repeating: 0x78, count: SessionHostProtocol.maxFrameLength + 1)
        do {
            try await client.detach(sessionID: id, snapshot: oversized)
            XCTFail("an oversized frame must be refused before it is sent")
        } catch let error as SessionHostError {
            XCTAssertEqual(error.code, .protocolViolation)
        }
        let sessions = try await client.list()
        XCTAssertEqual(sessions.first?.sessionID, id, "the connection is still usable")
        XCTAssertEqual(sessions.first?.isAttached, true, "the refused detach changed nothing")
        try await client.kill(sessionID: id)
        client.close()
    }

    func testLiveSnapshotDropsOldestHistoryToFitItsByteLimit() {
        let terminal = Terminal(delegate: SilentTerminalDelegate(),
                                options: TerminalOptions(cols: 80, rows: 10, scrollback: 5_000))
        for index in 0..<3_000 {
            // Per-cell truecolor, like half-block image previews.
            var line = "row \(index) "
            for column in 0..<20 {
                line += "\u{1B}[38;2;\(index % 256);\(column);7m█"
            }
            terminal.feed(text: line + "\u{1B}[0m\r\n")
        }
        terminal.feed(text: "PROMPT$ ")
        let unlimited = ANSISnapshotSerializer(maxBytes: .max).snapshot(of: terminal, state: TerminalSnapshotState())
        let limit = 100_000
        XCTAssertGreaterThan(unlimited.count, limit)

        let capped = ANSISnapshotSerializer(maxBytes: limit).snapshot(of: terminal, state: TerminalSnapshotState())
        XCTAssertLessThanOrEqual(capped.count, limit)
        let replica = Terminal(delegate: SilentTerminalDelegate(),
                               options: TerminalOptions(cols: 80, rows: 10, scrollback: 5_000))
        replica.feed(byteArray: capped)
        let text = lines(of: replica).joined(separator: "\n")
        XCTAssertTrue(text.contains("row 2999"), "the newest history is kept")
        XCTAssertTrue(text.contains("PROMPT$"), "the screen is always written")
        XCTAssertFalse(text.contains("row 0 "), "the oldest history is dropped")
    }
}

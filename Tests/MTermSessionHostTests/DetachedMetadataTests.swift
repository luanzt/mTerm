import Darwin
import XCTest
@testable import MTermSessionHost

/// A reattaching app learns the pane's foreground command even when nothing
/// happened while it was away: the detach reports it, and markers that
/// arrive while detached replace it.
final class DetachedMetadataTests: SessionHostTestCase {
    func testDetachReportedStateIsReturnedOnAttach() async throws {
        try startServer()
        let client = try await connect()
        let spawned = try await client.spawn(shellRequest("while :; do sleep 1; done"))
        let id = spawned.info.sessionID
        close(spawned.masterFD)

        try await client.detach(sessionID: id, snapshot: [], shellState: .running(command: "claude"))
        let attached = try await client.attach(sessionID: id)
        close(attached.masterFD)

        XCTAssertEqual(attached.metadata.shellState, .running(command: "claude"))
        client.close()
    }

    func testMarkersWhileDetachedReplaceTheReportedStateAndCarryTheDirectory() async throws {
        let server = try startServer()
        let script = """
        while [ ! -f "$W/go" ]; do sleep 0.02; done
        printf '\\033]633;idle;/tmp/some%%20dir\\007'
        echo MARKED
        while :; do sleep 1; done
        """
        let client = try await connect()
        let spawned = try await client.spawn(shellRequest(script))
        let id = spawned.info.sessionID
        close(spawned.masterFD)
        try await client.detach(sessionID: id, snapshot: [], shellState: .running(command: "omp"))

        touch("go")
        XCTAssertTrue(waitUntil { self.detachedText(server, id)?.contains("MARKED") == true })
        let attached = try await client.attach(sessionID: id)
        close(attached.masterFD)

        XCTAssertEqual(attached.metadata.shellState, .idle)
        XCTAssertEqual(attached.metadata.currentDirectory, "/tmp/some dir")
        client.close()
    }
}

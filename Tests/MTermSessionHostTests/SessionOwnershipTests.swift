import Darwin
import XCTest
@testable import MTermSessionHost

/// Who reads a session's PTY when a connection ends at an awkward moment,
/// what the helper rebuilds the screen from, and that a detached program
/// can never wedge the helper's queue.
final class SessionOwnershipTests: SessionHostTestCase {
    private func attachMessage(_ id: UUID, requestID: UInt64 = 2) -> ControlMessage {
        var attach = ControlMessage(type: .attach, id: requestID)
        attach.sessionID = id
        return attach
    }

    func testAttachWhoseClientClosedBeforeTheReplyKeepsTheLiveEmulator() async throws {
        let server = try startServer()
        let script = """
        while [ ! -f "$W/go" ]; do sleep 0.02; done
        echo after-close
        while [ ! -f "$W/go2" ]; do sleep 0.02; done
        head -c 300000 /dev/zero | tr '\\0' 'y'
        echo
        echo DRAINED
        touch "$W/done"
        while :; do sleep 1; done
        """
        let client = try await connect()
        let spawned = try await client.spawn(shellRequest(script))
        let id = spawned.info.sessionID
        close(spawned.masterFD)
        try await client.detach(sessionID: id, snapshot: Array("live screen marker\r\n".utf8))

        let raw = try RawConnection(path: paths.socketPath)
        raw.send(try helloMessage())
        XCTAssertNil(raw.receive()?.error)
        // Hold the queue so the attach and the close arrive together: the
        // reply then finds the connection gone.
        let gate = DispatchSemaphore(value: 0)
        server.queue.async { gate.wait() }
        raw.send(attachMessage(id))
        raw.close()
        gate.signal()
        XCTAssertTrue(waitUntil { server.connectedClientCount == 1 })

        touch("go")
        XCTAssertTrue(waitUntil { self.detachedText(server, id)?.contains("after-close") == true },
                      "the session must keep draining into an emulator")
        XCTAssertEqual(detachedText(server, id)?.contains("live screen marker"), true,
                       "the live emulator is kept, not a re-seeded copy")
        touch("go2")
        XCTAssertTrue(waitUntil(timeout: 20) { FileManager.default.fileExists(atPath: self.file("done").path) },
                      "the child blocked writing: the helper is not draining")

        let attached = try await client.attach(sessionID: id)
        let snapshot = try XCTUnwrap(attached.snapshot, "the next attach gets a snapshot")
        let replica = PTYEndpoint(fd: attached.masterFD, cols: 80, rows: 24, snapshot: snapshot)
        let text = lines(of: replica.terminal).joined(separator: "\n")
        XCTAssertTrue(text.contains("DRAINED"))
        XCTAssertTrue(text.contains("live screen marker"))
        client.close()
    }

    func testLostClientIsSeededFromTheAttachSnapshotUnlessANewerCheckpointExists() async throws {
        let server = try startServer()
        let id = UUID()
        try writeCheckpoint("old checkpoint", for: id, checkpointedAt: "2020-01-01T00:00:00Z")
        let script = """
        while [ ! -f "$W/go" ]; do sleep 0.02; done
        echo produced while detached
        while :; do sleep 1; done
        """
        let first = try await connect()
        let spawned = try await first.spawn(shellRequest(script, id: id))
        close(spawned.masterFD)
        try await first.detach(sessionID: id, snapshot: Array("app screen\r\n".utf8))
        touch("go")
        XCTAssertTrue(waitUntil { self.detachedText(server, id)?.contains("produced while detached") == true })

        // Attach, then crash before detaching or writing a checkpoint.
        let attached = try await first.attach(sessionID: id)
        XCTAssertNotNil(attached.snapshot)
        close(attached.masterFD)
        first.close()
        XCTAssertTrue(waitUntil { self.detachedText(server, id) != nil })
        let rebuilt = try XCTUnwrap(detachedText(server, id))
        XCTAssertTrue(rebuilt.contains("produced while detached"), "seeded from the handed-out snapshot")
        XCTAssertTrue(rebuilt.contains("app screen"))
        XCTAssertFalse(rebuilt.contains("old checkpoint"), "an older checkpoint loses")

        // A checkpoint the client wrote after its attach wins.
        let second = try await connect()
        let again = try await second.attach(sessionID: id)
        try writeCheckpoint("newer checkpoint", for: id, checkpointedAt: "2099-01-01T00:00:00Z")
        close(again.masterFD)
        second.close()
        XCTAssertTrue(waitUntil { self.detachedText(server, id)?.contains("newer checkpoint") == true })
    }

    func testDetachedProgramFloodingQueriesWithoutReadingDoesNotWedgeTheHelper() async throws {
        let server = try startServer()
        // Raw mode and never reading: replies pile up in the PTY input queue.
        let script = """
        stty raw -echo
        touch "$W/raw"
        while :; do printf '\\033[6n\\033[6n\\033[6n\\033[6n\\033[6n\\033[6n\\033[6n\\033[6n'; done
        """
        let client = try await connect()
        let spawned = try await client.spawn(shellRequest(script))
        let pid = spawned.info.pid
        // Kills the flooding shell however the test ends.
        defer { UnixSessionTerminator.signal(session: pid, SIGKILL) }
        close(spawned.masterFD)
        try await client.detach(sessionID: spawned.info.sessionID, snapshot: [])
        XCTAssertTrue(waitUntil { FileManager.default.fileExists(atPath: self.file("raw").path) })
        // Far more replies than the PTY input queue holds.
        usleep(500_000)

        let sessions: [SessionInfo]
        do {
            let other = try await connect()
            sessions = try await other.list()
            other.close()
        } catch {
            // A wedged queue never runs `stop`; leave that helper behind
            // rather than hang teardown (killing the shell does not wake a
            // write blocked on a PTY master).
            servers.removeAll { $0 === server }
            return XCTFail("the helper's queue is wedged: \(error)")
        }
        XCTAssertEqual(sessions.map(\.pid), [pid])
        XCTAssertEqual(sessions.first?.isAlive, true)
        client.close()
    }

    func testHelperClosedConnectionOrphansSessionsUntilAReattach() async throws {
        let server = try startServer()
        let id = UUID()
        let raw = try RawConnection(path: paths.socketPath)
        raw.send(try helloMessage())
        XCTAssertNil(raw.receive()?.error)
        var spawn = ControlMessage(type: .spawn, id: 2)
        spawn.spawn = shellRequest("while :; do echo tick; sleep 0.05; done", id: id)
        raw.send(spawn)
        XCTAssertEqual(raw.receive()?.session?.sessionID, id)
        // An unknown frame kind: the helper closes the connection, but this
        // process still runs and may still read the PTY.
        raw.send(bytes: [9, 0, 0, 0, 0])
        XCTAssertNil(raw.receive(), "the helper closes the connection")

        XCTAssertTrue(waitUntil { server.isOrphaned(id) })
        usleep(300_000)
        XCTAssertNil(detachedText(server, id), "no reader while the peer may hold the PTY")

        let client = try await connect()
        let listed = try await client.list()
        XCTAssertEqual(listed.first?.isAttached, false)
        XCTAssertEqual(listed.first?.isAlive, true)
        let attached = try await client.attach(sessionID: id)
        XCTAssertNil(attached.snapshot, "the helper never drained it")
        XCTAssertFalse(server.isOrphaned(id))
        let endpoint = PTYEndpoint(fd: attached.masterFD, cols: 80, rows: 24)
        XCTAssertTrue(endpoint.pump(until: { $0.contains("tick") }), "the reattached client is the reader")

        // A peer-closed connection hands the session back to the helper.
        endpoint.closeDescriptor()
        client.close()
        XCTAssertTrue(waitUntil { self.detachedText(server, id)?.contains("tick") == true })
    }

    func testOrphanedSessionsDrainOnceThePeerProcessExits() async throws {
        let perl = URL(fileURLWithPath: "/usr/bin/perl")
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: perl.path))
        let server = try startServer()
        let id = UUID()
        var spawn = ControlMessage(type: .spawn, id: 2)
        spawn.spawn = shellRequest("while :; do echo tick; sleep 0.05; done", id: id)
        let frames = RawConnection.frame(try helloMessage()) + RawConnection.frame(spawn) + [9, 0, 0, 0, 0]
        let framesFile = file("frames")
        try Data(frames).write(to: framesFile)

        // Another process sends hello, spawn and a violation, then keeps
        // running (its socket still holds the passed master) until killed.
        let peer = Process()
        peer.executableURL = perl
        peer.arguments = ["-MIO::Socket::UNIX", "-e", """
            my $s = IO::Socket::UNIX->new(Peer => $ARGV[0]) or die "connect: $!";
            open(my $f, "<", $ARGV[1]) or die; binmode $f; local $/; my $d = <$f>;
            print $s $d; $s->flush; sleep 600;
            """, paths.socketPath, framesFile.path]
        try peer.run()
        defer { if peer.isRunning { peer.terminate() } }

        XCTAssertTrue(waitUntil { server.isOrphaned(id) }, "the helper closed a live peer's connection")
        usleep(300_000)
        XCTAssertNil(detachedText(server, id), "no reader while the peer runs")

        peer.terminate()
        peer.waitUntilExit()
        XCTAssertTrue(waitUntil { self.detachedText(server, id)?.contains("tick") == true },
                      "the peer's exit confirms its descriptors are gone")
        XCTAssertFalse(server.isOrphaned(id))
    }
}

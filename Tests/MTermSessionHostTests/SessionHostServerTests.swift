import Darwin
import SwiftTerm
import XCTest
@testable import MTermSessionHost

final class SessionHostServerTests: SessionHostTestCase {
    // MARK: 1. Authentication and versioning

    func testWrongTokenAndIncompatibleVersionsAreRejected() async throws {
        try startServer()

        let original = try Data(contentsOf: paths.tokenURL)
        var forged = [UInt8](original)
        forged[0] ^= 0xFF
        try Data(forged).write(to: paths.tokenURL)
        do {
            _ = try await connect()
            XCTFail("a wrong token must be rejected")
        } catch let error as SessionHostError {
            XCTAssertEqual(error.code, .unauthorized)
        }
        try original.write(to: paths.tokenURL)

        for (version, minimum) in [(0, 0), (99, 99)] {
            do {
                _ = try await SessionHostClient.connect(paths: paths, historyRoot: nil,
                                                        protocolVersion: version, minCompatible: minimum)
                XCTFail("protocol \(version)/\(minimum) must be rejected")
            } catch let error as SessionHostError {
                XCTAssertEqual(error.code, .incompatibleVersion)
            }
        }

        let client = try await connect()
        XCTAssertEqual(client.host.pid, getpid())
        XCTAssertEqual(client.host.protocolVersion, SessionHostProtocol.version)
        XCTAssertEqual(SessionHostPIDFile.read(paths)?.identity, client.host)
        XCTAssertEqual(SessionHostPIDFile.read(paths)?.isRunning, true)
        client.close()
    }

    func testSecondHelperOnTheSamePathsRefusesToStart() throws {
        try startServer()
        let second = SessionHostServer(configuration: SessionHostServerConfiguration(paths: paths))
        XCTAssertThrowsError(try second.start()) { error in
            XCTAssertEqual((error as? SessionHostError)?.code, .alreadyRunning)
        }
    }

    func testFilesArePrivateAndLongRootsUseTheShortSocketDirectory() async throws {
        root = root.appendingPathComponent(String(repeating: "deep-directory-name/", count: 4), isDirectory: true)
        XCTAssertTrue(paths.usesFallbackSocketDirectory)
        try startServer()

        func mode(_ path: String) -> mode_t {
            var info = stat()
            XCTAssertEqual(lstat(path, &info), 0, path)
            return info.st_mode & 0o777
        }
        XCTAssertEqual(mode(paths.root.path), 0o700)
        XCTAssertEqual(mode(paths.tokenURL.path), 0o600)
        XCTAssertEqual(mode(paths.pidFileURL.path), 0o600)
        XCTAssertEqual(mode(paths.socketPath), 0o600)
        XCTAssertEqual(mode((paths.socketPath as NSString).deletingLastPathComponent), 0o700)
        XCTAssertLessThanOrEqual(paths.socketPath.utf8.count, 103)

        let client = try await connect()
        let sessions = try await client.list()
        XCTAssertEqual(sessions, [])
        client.close()
        servers.forEach { $0.stop() }
        try? FileManager.default.removeItem(atPath: (paths.socketPath as NSString).deletingLastPathComponent)
    }

    func testRequestsBeforeHelloAndUnknownRequestTypesAreRefused() throws {
        try startServer()
        let early = try RawConnection(path: paths.socketPath)
        early.send(json: #"{"type":"list","id":1}"#)
        XCTAssertEqual(early.receive()?.error?.code, .unauthorized)
        XCTAssertNil(early.receive(), "an unauthenticated request closes the connection")

        let token = try paths.readToken().map { String(format: "%02x", $0) }.joined()
        let raw = try RawConnection(path: paths.socketPath)
        raw.send(json: #"{"type":"hello","id":1,"protocolVersion":1,"minCompatible":1,"token":"\#(token)"}"#)
        XCTAssertNil(raw.receive()?.error)
        raw.send(json: #"{"type":"teleport","id":2}"#)
        let refused = raw.receive()
        XCTAssertEqual(refused?.replyTo, 2)
        XCTAssertEqual(refused?.error?.code, .protocolViolation)
        raw.send(json: #"{"type":"list","id":3}"#)
        let listed = raw.receive()
        XCTAssertEqual(listed?.replyTo, 3, "the connection survives a request from a newer client")
        XCTAssertNil(listed?.error)
    }

    func testSpawningAMissingExecutableFails() async throws {
        try startServer()
        let client = try await connect()
        var request = shellRequest("true")
        request.executable = workDirectory.appendingPathComponent("missing-shell").path
        do {
            _ = try await client.spawn(request)
            XCTFail("spawn must fail")
        } catch let error as SessionHostError {
            XCTAssertEqual(error.code, .spawnFailed)
        }
        let sessions = try await client.list()
        XCTAssertEqual(sessions, [])
        client.close()
    }

    // MARK: 2. Abrupt client close, then reattach from another client

    func testAbruptClientCloseKeepsShellAliveAndSecondClientGetsTheEmulatorSnapshot() async throws {
        let server = try startServer()
        let id = UUID()
        let checkpoint = historyRoot.appendingPathComponent(id.uuidString.lowercased(), isDirectory: true)
        try FileManager.default.createDirectory(at: checkpoint, withIntermediateDirectories: true)
        // Tier B layout: no trailing newline; meta.json marks it restorable.
        try Data("checkpoint line A\r\n\u{1B}[32mcheckpoint line B".utf8)
            .write(to: checkpoint.appendingPathComponent("checkpoint.ansi"))
        try Data("""
        {"schemaVersion":1,"sessionID":"\(id.uuidString)","cols":80,"rows":24,"lineCount":2,
         "checkpointedAt":"2026-12-15T10:00:00Z","reason":"idle","generation":3,"endedAt":null}
        """.utf8).write(to: checkpoint.appendingPathComponent("meta.json"))

        let script = """
        trap 'echo hup > "$W/hup"' HUP
        echo ready
        read line; echo "echo:$line"
        while [ ! -f "$W/go" ]; do sleep 0.02; done
        printf '\\033[31mred after crash\\033[0m\\n'
        while :; do sleep 1; done
        """
        let first = try await connect()
        let spawned = try await first.spawn(shellRequest(script, id: id))
        let pid = spawned.info.pid
        XCTAssertEqual(getsid(pid), pid, "the shell must lead its own Unix session")
        let endpoint = PTYEndpoint(fd: spawned.masterFD, cols: 80, rows: 24)
        XCTAssertTrue(endpoint.pump(until: { $0.contains("ready") }))
        endpoint.write("first\n")
        XCTAssertTrue(endpoint.pump(until: { $0.contains("echo:first") }))

        // Crash: no detach, every client descriptor gone.
        first.close()
        endpoint.closeDescriptor()
        XCTAssertTrue(waitUntil { self.detachedText(server, id) != nil })
        usleep(300_000)
        XCTAssertTrue(processExists(pid))
        XCTAssertFalse(FileManager.default.fileExists(atPath: file("hup").path), "shell got SIGHUP")

        touch("go")
        XCTAssertTrue(waitUntil { self.detachedText(server, id)?.contains("red after crash") == true })
        usleep(200_000)
        let expected = try XCTUnwrap(server.withDetachedTerminal(id) { $0.map(cellDescription(of:)) })

        let second = try await connect()
        let attached = try await second.attach(sessionID: id)
        XCTAssertEqual(attached.info.pid, pid)
        XCTAssertTrue(attached.info.isAlive)
        XCTAssertEqual(attached.info.cols, 80)
        XCTAssertEqual(attached.info.rows, 24)
        let snapshot = try XCTUnwrap(attached.snapshot)
        let replica = PTYEndpoint(fd: attached.masterFD, cols: attached.info.cols,
                                  rows: attached.info.rows, snapshot: snapshot)
        XCTAssertEqual(cellDescription(of: replica.terminal), expected)
        let text = lines(of: replica.terminal).joined(separator: "\n")
        XCTAssertTrue(text.contains("checkpoint line B"), "seeded from the history checkpoint")
        let seededLines = lines(of: replica.terminal)
        let seedRow = try XCTUnwrap(seededLines.firstIndex(of: "checkpoint line B"),
                                    "live output must start on its own line after the checkpoint")
        XCTAssertEqual(seededLines[seedRow + 1], "red after crash")
        XCTAssertTrue(text.contains("red after crash"))
        XCTAssertNil(detachedText(server, id), "attached sessions have no helper emulator")
        XCTAssertFalse(FileManager.default.fileExists(atPath: file("hup").path))
        second.close()
        withExtendedLifetime(replica) {}
    }

    func testEndedOrForeignCheckpointsAreNotSeededAfterAClientCrash() async throws {
        let server = try startServer()
        let client = try await connect()
        var ids: [UUID] = []
        for (index, meta) in ["ended", "foreign"].enumerated() {
            let id = UUID()
            ids.append(id)
            let directory = historyRoot.appendingPathComponent(id.uuidString.lowercased(), isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try Data("stale \(meta) checkpoint".utf8).write(to: directory.appendingPathComponent("checkpoint.ansi"))
            let recordedID = index == 1 ? UUID() : id
            let endedAt = index == 0 ? "\"2026-12-15T10:00:00Z\"" : "null"
            try Data("""
            {"schemaVersion":1,"sessionID":"\(recordedID.uuidString)","checkpointedAt":"2026-12-15T09:00:00Z",
             "reason":"exit","generation":1,"endedAt":\(endedAt)}
            """.utf8).write(to: directory.appendingPathComponent("meta.json"))
            let spawned = try await client.spawn(shellRequest("while :; do sleep 1; done", id: id))
            close(spawned.masterFD)
        }
        client.close()
        for id in ids {
            XCTAssertTrue(waitUntil { self.detachedText(server, id) != nil })
            XCTAssertEqual(detachedText(server, id)?.contains("stale"), false)
        }
    }

    // MARK: 3. Ordering across attach

    func testOutputProducedDuringAttachAppearsExactlyOnce() async throws {
        try startServer()
        let script = """
        echo ready
        while [ ! -f "$W/go" ]; do sleep 0.02; done
        i=0
        while [ $i -lt 3000 ]; do
          echo "L$i"; i=$((i+1))
          if [ $((i % 100)) -eq 0 ]; then sleep 0.05; fi
        done
        echo END
        while :; do sleep 1; done
        """
        let client = try await connect()
        let spawned = try await client.spawn(shellRequest(script))
        let id = spawned.info.sessionID
        close(spawned.masterFD)
        try await client.detach(sessionID: id, snapshot: [])

        touch("go")
        usleep(400_000)
        let attached = try await client.attach(sessionID: id)
        let snapshot = try XCTUnwrap(attached.snapshot)
        let snapshotText = String(decoding: snapshot, as: UTF8.self)
        XCTAssertTrue(snapshotText.contains("L0"), "attach should land mid-stream")
        XCTAssertFalse(snapshotText.contains("END"), "attach should land mid-stream")

        let endpoint = PTYEndpoint(fd: attached.masterFD, cols: 80, rows: 24, snapshot: snapshot)
        XCTAssertTrue(endpoint.pump(until: { $0.contains("END") }, timeout: 20))
        let numbers = lines(of: endpoint.terminal).compactMap { line -> Int? in
            guard line.hasPrefix("L") else { return nil }
            return Int(line.dropFirst())
        }
        XCTAssertEqual(numbers, Array(0..<3000))
        client.close()
    }

    // MARK: 4 + 6. Detached draining and query authority

    func testDetachedOutputIsDrainedAndVisibleInTheNextSnapshot() async throws {
        let server = try startServer()
        let script = """
        while [ ! -f "$W/go" ]; do sleep 0.02; done
        head -c 400000 /dev/zero | tr '\\0' 'x'
        echo
        echo DRAINED
        touch "$W/done"
        while :; do sleep 1; done
        """
        let client = try await connect()
        let spawned = try await client.spawn(shellRequest(script))
        let id = spawned.info.sessionID
        close(spawned.masterFD)
        try await client.detach(sessionID: id, snapshot: Array("seeded by the app\r\n".utf8), title: "app title")

        touch("go")
        XCTAssertTrue(waitUntil(timeout: 20) { FileManager.default.fileExists(atPath: self.file("done").path) },
                      "the child blocked writing: the helper is not draining")
        XCTAssertTrue(waitUntil { self.detachedText(server, id)?.contains("DRAINED") == true })

        let attached = try await client.attach(sessionID: id)
        let replica = PTYEndpoint(fd: attached.masterFD, cols: 80, rows: 24, snapshot: attached.snapshot)
        let text = lines(of: replica.terminal).joined(separator: "\n")
        XCTAssertTrue(text.contains("DRAINED"))
        XCTAssertTrue(text.contains("seeded by the app"))
        XCTAssertEqual(attached.metadata.title, "app title")
        client.close()
    }

    func testDA1IsAnsweredExactlyOnceWhileDetachedAndNeverWhileAttached() async throws {
        try startServer()
        // `cat` returns at the first 1 s read timeout, capturing any reply.
        let script = """
        stty -icanon -echo min 0 time 10
        echo ready
        while [ ! -f "$W/go1" ]; do sleep 0.02; done
        printf '\\033[c'; cat > "$W/reply1"; touch "$W/phase1"
        while [ ! -f "$W/go2" ]; do sleep 0.02; done
        printf '\\033[c'; cat > "$W/reply2"; touch "$W/phase2"
        while :; do sleep 1; done
        """
        let client = try await connect()
        let spawned = try await client.spawn(shellRequest(script))
        let id = spawned.info.sessionID
        let endpoint = PTYEndpoint(fd: spawned.masterFD, cols: 80, rows: 24)
        XCTAssertTrue(endpoint.pump(until: { $0.contains("ready") }))

        touch("go1")
        XCTAssertTrue(endpoint.pump(until: { $0.contains("\u{1B}[c") }))
        XCTAssertTrue(waitUntil { FileManager.default.fileExists(atPath: self.file("phase1").path) })
        XCTAssertEqual(try Data(contentsOf: file("reply1")).count, 0, "helper answered while attached")

        // Like the app: everything read so far is in the client's screen.
        endpoint.pump()
        try await client.detach(sessionID: id, snapshot: endpoint.snapshot())
        touch("go2")
        XCTAssertTrue(waitUntil { FileManager.default.fileExists(atPath: self.file("phase2").path) })
        let reply = String(decoding: try Data(contentsOf: file("reply2")), as: UTF8.self)
        XCTAssertEqual(reply.components(separatedBy: "\u{1B}[?").count - 1, 1, "reply: \(reply.debugDescription)")
        XCTAssertTrue(reply.hasSuffix("c"))
        client.close()
        withExtendedLifetime(endpoint) {}
    }

    // MARK: 7. Kill

    func testKillLeavesNoProcessInTheShellsUnixSession() async throws {
        try startServer { $0.killEscalationDelay = 0.3 }
        let script = "trap '' TERM; sleep 1000 & sleep 1000 & while :; do sleep 1; done"
        let client = try await connect()
        let spawned = try await client.spawn(shellRequest(script))
        let id = spawned.info.sessionID
        let pid = spawned.info.pid
        close(spawned.masterFD)
        XCTAssertTrue(waitUntil { UnixSessionTerminator.processes(inSession: pid).count >= 3 })

        var events = client.events.makeAsyncIterator()
        try await client.kill(sessionID: id)
        XCTAssertTrue(waitUntil(timeout: 5) { UnixSessionTerminator.processes(inSession: pid).isEmpty },
                      "left: \(UnixSessionTerminator.processes(inSession: pid))")
        let event = await events.next()
        guard case .exited(let exitedID, let status)? = event else {
            return XCTFail("expected an exit event, got \(String(describing: event))")
        }
        XCTAssertEqual(exitedID, id)
        XCTAssertEqual(status & 0x7f, SIGKILL, "TERM is ignored, so SIGKILL must end it")

        let sessions = try await client.list()
        XCTAssertEqual(sessions.first?.isAlive, false)
        try await client.forget(sessionID: id)
        let remaining = try await client.list()
        XCTAssertEqual(remaining, [])
        client.close()
    }

    // MARK: 8. Idle exit with an injected clock

    func testUnadoptedHelperExitsAfterTheAdoptionTimeout() throws {
        let clock = ManualClock()
        let exited = expectation(description: "idle exit")
        let server = try startServer {
            $0.clock = clock
            $0.adoptionTimeout = 120
        }
        server.onIdleExit = { exited.fulfill() }
        clock.set(119.9)
        XCTAssertFalse(server.evaluateIdle())
        clock.set(120)
        XCTAssertTrue(server.evaluateIdle())
        wait(for: [exited], timeout: 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: paths.socketPath))
        XCTAssertNil(SessionHostPIDFile.read(paths))
    }

    func testHelperStaysWhileAShellLivesAndExitsAfterGraceWhenIdle() async throws {
        let clock = ManualClock()
        let server = try startServer {
            $0.clock = clock
            $0.idleGrace = 2
            $0.killEscalationDelay = 0.1
        }
        let first = try await connect()
        let spawned = try await first.spawn(shellRequest("while :; do sleep 1; done"))
        close(spawned.masterFD)
        first.close()

        clock.set(10_000)
        XCTAssertTrue(waitUntil { self.detachedText(server, spawned.info.sessionID) != nil })
        XCTAssertFalse(server.evaluateIdle(), "a live shell keeps the helper")

        let second = try await connect()
        try await second.kill(sessionID: spawned.info.sessionID)
        var alive = true
        for _ in 0..<200 where alive {
            alive = try await second.list().first?.isAlive ?? false
            if alive { try await Task.sleep(nanoseconds: 20_000_000) }
        }
        XCTAssertFalse(alive)
        XCTAssertFalse(server.evaluateIdle(), "a connected client keeps the helper")
        second.close()
        XCTAssertTrue(waitUntil { server.connectedClientCount == 0 })
        XCTAssertFalse(server.evaluateIdle())
        clock.set(10_001.9)
        XCTAssertFalse(server.evaluateIdle())
        clock.set(10_002)
        XCTAssertTrue(server.evaluateIdle())
    }

    func testRespawnThrottleAllowsFiveLaunchesPerMinute() {
        let clock = ManualClock()
        var throttle = RespawnThrottle()
        for second in 0..<5 {
            clock.set(TimeInterval(second))
            XCTAssertTrue(throttle.recordLaunch(at: clock.now()))
        }
        clock.set(30)
        XCTAssertFalse(throttle.recordLaunch(at: clock.now()))
        clock.set(59.9)
        XCTAssertFalse(throttle.recordLaunch(at: clock.now()))
        clock.set(60)
        XCTAssertTrue(throttle.recordLaunch(at: clock.now()), "the launch at t=0 left the window")
        XCTAssertFalse(throttle.recordLaunch(at: clock.now()))
    }

    // MARK: 5. Descriptor passing

    func testPassedDescriptorSupportsWinsizeForegroundGroupAndWrites() async throws {
        try startServer()
        let script = "echo ready; while read line; do eval \"$line\"; done"
        let client = try await connect()
        let spawned = try await client.spawn(shellRequest(script))
        let id = spawned.info.sessionID
        let endpoint = PTYEndpoint(fd: spawned.masterFD, cols: 80, rows: 24)
        XCTAssertTrue(endpoint.pump(until: { $0.contains("ready") }))

        var size = winsize(ws_row: 33, ws_col: 101, ws_xpixel: 0, ws_ypixel: 0)
        XCTAssertEqual(ioctl(endpoint.fd, TIOCSWINSZ, &size), 0)
        XCTAssertEqual(tcgetpgrp(endpoint.fd), spawned.info.pid)
        endpoint.write("stty size\n")
        XCTAssertTrue(endpoint.pump(until: { $0.contains("33 101") }))

        let listed = try await client.list()
        XCTAssertEqual(listed.first?.cols, 101)
        XCTAssertEqual(listed.first?.rows, 33)
        XCTAssertEqual(listed.first?.isAttached, true)

        endpoint.pump()
        try await client.detach(sessionID: id, snapshot: endpoint.snapshot())
        let other = try await connect()
        let attached = try await other.attach(sessionID: id)
        XCTAssertEqual(attached.info.cols, 101, "attach must not resize the PTY")
        XCTAssertEqual(attached.info.rows, 33)
        let second = PTYEndpoint(fd: attached.masterFD, cols: 101, rows: 33, snapshot: attached.snapshot)
        XCTAssertTrue(lines(of: second.terminal).joined().contains("33 101"))
        second.write("echo reattached-$((40+2))\n")
        XCTAssertTrue(second.pump(until: { $0.contains("reattached-42") }))
        XCTAssertEqual(tcgetpgrp(second.fd), spawned.info.pid)

        // The first client still holds a stale copy; only the holder may detach.
        do {
            try await client.detach(sessionID: id, snapshot: [])
            XCTFail("a client that does not hold the session cannot detach it")
        } catch let error as SessionHostError {
            XCTAssertEqual(error.code, .notAttached)
        }
        do {
            _ = try await client.attach(sessionID: id)
            XCTFail("attach must not steal a held session without force")
        } catch let error as SessionHostError {
            XCTAssertEqual(error.code, .alreadyAttached)
        }
        client.close()
        other.close()
        withExtendedLifetime(endpoint) {}
    }
}

import Darwin
import XCTest
@testable import MTermSessionHost

final class SessionHostLauncherTests: SessionHostTestCase {
    private var helperExecutable: URL {
        Bundle(for: Self.self).bundleURL.deletingLastPathComponent()
            .appendingPathComponent(SessionHostLauncher.executableName)
    }

    override func tearDownWithError() throws {
        // Never leave a launched helper behind, even when a test failed.
        SessionHostPIDFile.read(paths)?.signalIfRunning(SIGKILL)
        try super.tearDownWithError()
    }

    private func launcher(mode: SessionHostLauncher.Mode,
                          throttle: RespawnThrottle = RespawnThrottle()) -> SessionHostLauncher {
        SessionHostLauncher(configuration: .init(paths: paths, historyRoot: historyRoot, clientName: "test",
                                                 mode: mode, launchTimeout: 10),
                            throttle: throttle)
    }

    func testDevelopmentModeLaunchesTheHelperExecutableWhichOutlivesItsClientsUntilIdle() async throws {
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: helperExecutable.path),
                          "helper executable not built at \(helperExecutable.path)")
        guard case .connected(let client) = await launcher(mode: .development(executable: helperExecutable))
            .connectOrLaunch() else {
            return XCTFail("the development helper did not start")
        }
        let helperPID = client.host.pid
        XCTAssertNotEqual(helperPID, getpid())
        XCTAssertEqual(getsid(helperPID), helperPID, "the helper must run in its own session")
        XCTAssertEqual(SessionHostPIDFile.read(paths)?.identity, client.host)

        let spawned = try await client.spawn(shellRequest("echo from-helper; while :; do sleep 1; done"))
        let endpoint = PTYEndpoint(fd: spawned.masterFD, cols: 80, rows: 24)
        XCTAssertTrue(endpoint.pump(until: { $0.contains("from-helper") }))
        endpoint.closeDescriptor()
        client.close()

        // A second connection finds the same helper and the same shell.
        guard case .connected(let again) = await launcher(mode: .none).connectOrLaunch() else {
            return XCTFail("the running helper must be reachable without launching")
        }
        XCTAssertEqual(again.host, client.host)
        let sessions = try await again.list()
        XCTAssertEqual(sessions.map(\.pid), [spawned.info.pid])
        XCTAssertEqual(sessions.first?.isAlive, true)

        let refused = try await again.shutdownIfIdle()
        XCTAssertFalse(refused, "a live shell must keep the helper running")
        try await again.kill(sessionID: spawned.info.sessionID)
        var alive = true
        for _ in 0..<200 where alive {
            alive = try await again.list().first?.isAlive ?? false
            if alive { try await Task.sleep(nanoseconds: 20_000_000) }
        }
        XCTAssertFalse(alive)
        let accepted = try await again.shutdownIfIdle()
        XCTAssertTrue(accepted)
        XCTAssertTrue(waitUntil(timeout: 5) { !processExists(helperPID) }, "helper did not exit")
        XCTAssertFalse(FileManager.default.fileExists(atPath: paths.socketPath))
    }

    func testUnavailableWithoutHelperOrWhenRelaunchingTooOften() async throws {
        if case .connected = await launcher(mode: .none).connectOrLaunch() {
            XCTFail("nothing should be running")
        }
        let exhausted = RespawnThrottle(limit: 0, window: 60)
        guard case .unavailable(let reason) = await launcher(
            mode: .development(executable: helperExecutable), throttle: exhausted).connectOrLaunch() else {
            return XCTFail("a throttled launcher must not start a helper")
        }
        XCTAssertTrue(reason.contains("too often"), reason)
        XCTAssertNil(SessionHostPIDFile.read(paths))
    }

    func testHelperCopiesMustBeCertificateSignedAndMatchTheAppRequirement() throws {
        // A linker-signed (ad-hoc) build has no requirement a copy could meet.
        XCTAssertThrowsError(try HelperCodeSigning.designatedRequirement(ofBundle: helperExecutable))

        let calculator = URL(fileURLWithPath: "/System/Applications/Calculator.app")
        let textEdit = URL(fileURLWithPath: "/System/Applications/TextEdit.app")
        try XCTSkipUnless(FileManager.default.fileExists(atPath: calculator.path)
                          && FileManager.default.fileExists(atPath: textEdit.path))
        let requirement = try HelperCodeSigning.designatedRequirement(ofBundle: calculator)
        XCTAssertNoThrow(try HelperCodeSigning.validate(calculator, against: requirement))
        XCTAssertThrowsError(try HelperCodeSigning.validate(textEdit, against: requirement),
                             "another identifier must fail the requirement")
        XCTAssertEqual(try HelperCodeSigning.cdhash(of: calculator).count, 40)
    }

    func testInstallerClonesStripsQuarantineValidatesAndPrunesStaleCopies() throws {
        // Stand-in for Contents/Helpers/mTerm Sessions.app from a DMG. System
        // apps fail strict validation once copied ("resource envelope is
        // obsolete"), so the signature check is injected here; the real
        // check is covered by the code-signing test above.
        let calculator = URL(fileURLWithPath: "/System/Applications/Calculator.app")
        try XCTSkipUnless(FileManager.default.fileExists(atPath: calculator.path))
        let shipped = workDirectory.appendingPathComponent("Calculator.app")
        try FileManager.default.copyItem(at: calculator, to: shipped)
        let quarantine = "0081;00000000;Safari;"
        XCTAssertEqual(setxattr(shipped.path, "com.apple.quarantine", quarantine, quarantine.utf8.count, 0, 0), 0)
        try paths.prepareDirectories()

        let stale = root.appendingPathComponent(String(repeating: "ab", count: 20), isDirectory: true)
        let staging = root.appendingPathComponent(".staging-leftover", isDirectory: true)
        let unrelated = root.appendingPathComponent("keep-me", isDirectory: true)
        for directory in [stale, staging, unrelated] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }

        var validated: [URL] = []
        let installed = try HelperInstaller.install(helperApp: shipped, root: root) { copy in
            validated.append(copy)
            XCTAssertEqual(getxattr(copy.path, "com.apple.quarantine", nil, 0, 0, XATTR_NOFOLLOW), -1,
                           "quarantine must be stripped before validation")
        }
        XCTAssertEqual(installed.cdhashDirectory.lastPathComponent, try HelperCodeSigning.cdhash(of: calculator))
        XCTAssertEqual(installed.app.deletingLastPathComponent().lastPathComponent, "app.noindex")
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: installed.executable.path))
        XCTAssertEqual(validated.count, 1)
        XCTAssertFalse(validated[0].path.hasPrefix(installed.cdhashDirectory.path),
                       "validation must happen before publishing")

        let again = try HelperInstaller.install(helperApp: shipped, root: root) { validated.append($0) }
        XCTAssertEqual(again.app, installed.app)
        XCTAssertEqual(validated.last, installed.app, "an existing copy is re-validated before reuse")

        HelperInstaller.prune(root: root, keeping: installed.cdhashDirectory)
        XCTAssertFalse(FileManager.default.fileExists(atPath: stale.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: staging.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: unrelated.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: installed.app.path))

        let otherRoot = workDirectory.appendingPathComponent("other", isDirectory: true)
        try FileManager.default.createDirectory(at: otherRoot, withIntermediateDirectories: true)
        XCTAssertThrowsError(try HelperInstaller.install(helperApp: shipped, root: otherRoot) { _ in
            throw SessionHostError(.io, "requirement not met")
        })
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: otherRoot.path), [],
                       "a copy that fails validation must not be published or left behind")
    }

    func testInstalledExecutableComesFromTheShippedBundleWhenNamesDiffer() throws {
        // Like the packaged helper ("mTerm Sessions.app" running
        // Contents/MacOS/mterm-session-host): the bundle and executable
        // names differ. Renaming keeps the signature, so the cdhash holds.
        let calculator = URL(fileURLWithPath: "/System/Applications/Calculator.app")
        try XCTSkipUnless(FileManager.default.fileExists(atPath: calculator.path))
        let shipped = workDirectory.appendingPathComponent(SessionHostLauncher.helperBundleName)
        try FileManager.default.copyItem(at: calculator, to: shipped)
        try paths.prepareDirectories()

        let installed = try HelperInstaller.install(helperApp: shipped, root: root) { _ in }
        XCTAssertEqual(installed.executable.lastPathComponent, "Calculator")
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: installed.executable.path),
                      "a fresh install must return the executable that exists")

        // Another launcher publishes the same cdhash while this one validates.
        let otherRoot = workDirectory.appendingPathComponent("raced", isDirectory: true)
        try FileManager.default.createDirectory(at: otherRoot, withIntermediateDirectories: true)
        let raced = try HelperInstaller.install(helperApp: shipped, root: otherRoot) { copy in
            let staging = copy.deletingLastPathComponent().deletingLastPathComponent()
            let target = otherRoot.appendingPathComponent(installed.cdhashDirectory.lastPathComponent,
                                                          isDirectory: true)
            try FileManager.default.copyItem(at: staging, to: target)
        }
        XCTAssertEqual(raced.executable.lastPathComponent, "Calculator")
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: raced.executable.path))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: otherRoot.path),
                       [installed.cdhashDirectory.lastPathComponent], "the losing staging copy is removed")
    }
}

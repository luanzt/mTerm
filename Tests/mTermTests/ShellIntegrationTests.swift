import XCTest
@testable import mTerm

final class ShellIntegrationTests: XCTestCase {
    private func payload(_ s: String) -> ArraySlice<UInt8> {
        ArraySlice(Array(s.utf8))
    }

    func testParseRunCommand() {
        XCTAssertEqual(ShellIntegration.parse(payload("run;claude")), .run(command: "claude"))
        XCTAssertEqual(ShellIntegration.parse(payload("run;git")), .run(command: "git"))
    }

    func testParseRunCommandIgnoresCase() {
        XCTAssertEqual(ShellIntegration.parse(payload("run;Omp")), .run(command: "omp"))
        XCTAssertEqual(ShellIntegration.parse(payload("run;CLAUDE")), .run(command: "claude"))
    }

    func testParseIdle() {
        XCTAssertEqual(ShellIntegration.parse(payload("idle")), .idle())
    }

    func testRunWithEmptyCommandIsIdle() {
        // preexec on an empty command line still fires; treat it as idle.
        XCTAssertEqual(ShellIntegration.parse(payload("run;")), .idle())
    }

    func testParseIdleCarriesDecodedWorkingDirectory() {
        XCTAssertEqual(
            ShellIntegration.parse(payload("idle;/Users/me/T%C3%A0i%20li%E1%BB%87u/a%3Bb")),
            .idle(workingDirectory: "/Users/me/Tài liệu/a;b"))
    }

    func testMalformedOrOversizedWorkingDirectoryIsDroppedButIdleStillCounts() {
        for field in [
            "relative/path",            // not absolute
            "/bad%ZZescape",            // invalid percent escape
            "/tmp/%0Anewline",          // control character
            "/" + String(repeating: "a", count: ShellIntegration.maximumWorkingDirectoryLength + 1),
        ] {
            XCTAssertEqual(ShellIntegration.parse(payload("idle;\(field)")), .idle(), field)
        }
    }

    func testParseRunCarriesDecodedAgentCommandLine() {
        XCTAssertEqual(
            ShellIntegration.parse(payload("run;claude;claude%20--model%20%27opus%204%27")),
            .run(command: "claude", commandLine: "claude --model 'opus 4'"))
        XCTAssertEqual(
            ShellIntegration.parse(payload("run;claude;claude%0A--model")),
            .run(command: "claude"),
            "A control character in the line drops only the line")
        XCTAssertEqual(
            ShellIntegration.parse(payload(
                "run;claude;" + String(repeating: "a", count: ShellIntegration.maximumCommandLineLength + 1))),
            .run(command: "claude"))
    }

    /// The generated zsh hooks and the Swift parser agree on the encoding,
    /// including bytes the parser would otherwise split on.
    func testGeneratedZshHooksRoundTripDirectoryAndAgentCommandLine() throws {
        XCTAssertTrue(ShellIntegration.writeIntegrationFiles())
        let manager = FileManager.default
        let root = manager.temporaryDirectory
            .appendingPathComponent("mterm hooks \(UUID().uuidString)", isDirectory: true)
        let directory = root.appendingPathComponent("Tài liệu;$x 'q'", isDirectory: true)
        try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: root) }
        let zshrc = ShellIntegration.integrationDirectory.appendingPathComponent(".zshrc").path
        let line = "claude --model 'opus 4' \"fix ; it\""

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = [
            "-f", "-c",
            "source \"$1\"; cd \"$2\" && _mterm_precmd && _mterm_preexec cs \"$3\" \"$3\" && _mterm_preexec 'ls -la' 'ls -la'",
            "zsh", zshrc, directory.path, line,
        ]
        process.environment = [
            "HOME": root.path,
            "LANG": "en_US.UTF-8",
            ShellIntegration.marker: "1",
            "MTERM_USER_ZDOTDIR": root.path,
        ]
        let output = Pipe()
        process.standardOutput = output
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)

        let markers = data.split(separator: 0x07).compactMap { chunk -> ShellIntegration.Event? in
            guard let start = chunk.firstRange(of: Array("\u{1B}]633;".utf8)) else { return nil }
            return ShellIntegration.parse(ArraySlice(chunk[start.upperBound...]))
        }
        XCTAssertEqual(markers, [
            .idle(workingDirectory: directory.path),
            .run(command: "claude", commandLine: line),
            .run(command: "ls"),
        ])
    }

    /// Review P2: zsh's preexec `$2` is size-limited and silently drops
    /// words past ~80 characters; the hook must report the full first line
    /// of the alias-expanded `$3`, bounded in bytes like the Swift parser.
    /// Drives a real interactive zsh so preexec gets zsh's own arguments.
    func testInteractiveZshReportsTheFullAliasExpandedAgentLine() throws {
        XCTAssertTrue(ShellIntegration.writeIntegrationFiles())
        let manager = FileManager.default
        let root = manager.temporaryDirectory
            .appendingPathComponent("mterm-preexec-\(UUID().uuidString)", isDirectory: true)
        try manager.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: root) }
        let zshrc = ShellIntegration.integrationDirectory.appendingPathComponent(".zshrc").path

        let longDirectory = "/Users/someone/Documents/a/really/long/path/to/the/project/that/keeps/going"
        let typedLong = "cs --add-dir \(longDirectory) --effort high fix"
        let expandedLong = "claude --dangerously-skip-permissions --add-dir \(longDirectory) --effort high fix"
        let vietnamese = "claude --model opus \"" + String(repeating: "sửa lỗi giúp tôi ", count: 30) + "\""
        let overByteLimit = "claude \"" + String(repeating: "ạ", count: 700) + "\""
        XCTAssertGreaterThan(expandedLong.count, 80)
        XCTAssertLessThan(overByteLimit.count, ShellIntegration.maximumCommandLineLength)
        XCTAssertGreaterThan(overByteLimit.utf8.count, ShellIntegration.maximumCommandLineLength)
        let script = [
            "source '\(zshrc)'",
            "alias cs='claude --dangerously-skip-permissions'",
            typedLong,
            vietnamese,
            overByteLimit,
            "exit 0",
        ].joined(separator: "\n") + "\n"

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = ["-f", "-i"]
        process.currentDirectoryURL = root
        process.environment = [
            "HOME": root.path,
            "LANG": "en_US.UTF-8",
            "PATH": "/usr/bin:/bin",
            ShellIntegration.marker: "1",
            "MTERM_USER_ZDOTDIR": root.path,
        ]
        let input = Pipe()
        let output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        input.fileHandleForWriting.write(Data(script.utf8))
        try input.fileHandleForWriting.close()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        let payloads = data.split(separator: 0x07).compactMap { chunk -> String? in
            guard let start = chunk.firstRange(of: Array("\u{1B}]633;".utf8)) else { return nil }
            return String(decoding: chunk[start.upperBound...], as: UTF8.self)
        }.filter { $0.hasPrefix("run;claude") }
        XCTAssertEqual(payloads.count, 3, "\(payloads)")
        let events = payloads.map { ShellIntegration.parse(ArraySlice($0.utf8)) }
        XCTAssertEqual(events, [
            .run(command: "claude", commandLine: expandedLong),
            .run(command: "claude", commandLine: vietnamese),
            .run(command: "claude"),
        ])
        XCTAssertEqual(payloads.last, "run;claude",
                       "a line over the byte bound is not encoded at all")
    }

    func testParseRejectsUnknownAndControlChars() {
        XCTAssertNil(ShellIntegration.parse(payload("hello")))
        XCTAssertNil(ShellIntegration.parse(payload("A")))
        XCTAssertNil(ShellIntegration.parse(ArraySlice([0x72, 0x75, 0x6E, 0x3B, 0x07]))) // "run;\a"
    }

    func testTerminalBaseEnvironmentAdvertisesCapabilitiesAndOwnIdentity() {
        let environment = ShellIntegration.terminalBaseEnvironment(
            inherited: [
                "PATH": "/usr/bin",
                "TERM_PROGRAM": "iTerm.app",
                "ITERM_SESSION_ID": "old-session",
                "KITTY_WINDOW_ID": "42",
                "VTE_VERSION": "6000",
                "WT_SESSION": "old-windows-session",
                "CLAUDECODE": "1",
                "CLAUDE_CODE_SESSION_ID": "old-claude-session",
            ],
            appVersion: "1.2.3")

        XCTAssertEqual(environment["TERM"], "xterm-256color")
        XCTAssertEqual(environment["COLORTERM"], "truecolor")
        XCTAssertEqual(environment["TERM_PROGRAM"], "mTerm")
        XCTAssertEqual(environment["TERM_PROGRAM_VERSION"], "1.2.3")
        XCTAssertEqual(environment["LC_TERMINAL"], "mTerm")
        XCTAssertEqual(environment["LC_TERMINAL_VERSION"], "1.2.3")
        XCTAssertEqual(environment["FORCE_HYPERLINK"], "1")
        XCTAssertEqual(environment["PATH"], "/usr/bin")
        XCTAssertNil(environment["ITERM_SESSION_ID"])
        XCTAssertNil(environment["KITTY_WINDOW_ID"])
        XCTAssertNil(environment["VTE_VERSION"])
        XCTAssertNil(environment["WT_SESSION"])
        XCTAssertNil(environment["CLAUDECODE"])
        XCTAssertNil(environment["CLAUDE_CODE_SESSION_ID"])
    }

    func testTerminalBaseEnvironmentPreservesHyperlinkOptOut() {
        let environment = ShellIntegration.terminalBaseEnvironment(
            inherited: ["FORCE_HYPERLINK": "0"],
            appVersion: nil)

        XCTAssertEqual(environment["FORCE_HYPERLINK"], "0")
        XCTAssertEqual(environment["TERM_PROGRAM_VERSION"], "0.0.0")
    }

    func testChildEnvironmentInjectsForZsh() {
        let env = ShellIntegration.childEnvironment(
            shell: "/bin/zsh",
            base: ["HOME": "/Users/test", "PATH": "/usr/bin"])
        let map = dictionary(from: env)

        XCTAssertEqual(map["ZDOTDIR"], ShellIntegration.integrationDirectory.path)
        XCTAssertEqual(map["MTERM_USER_ZDOTDIR"], "/Users/test")
        XCTAssertEqual(map[ShellIntegration.marker], "1")
        XCTAssertEqual(map["MTERM_CLAUDE_SHIM_DIR"], ClaudeIntegration.shimDirectory.path)
        XCTAssertEqual(map["MTERM_CODEX_SHIM_DIR"], CodexIntegration.shimDirectory.path)
        XCTAssertEqual(map["PATH"], "/usr/bin")   // base preserved
    }

    func testChildEnvironmentPrefersExistingZdotdir() {
        let env = ShellIntegration.childEnvironment(
            shell: "/usr/local/bin/zsh",
            base: ["HOME": "/Users/test", "ZDOTDIR": "/Users/test/.config/zsh"])
        XCTAssertEqual(dictionary(from: env)["MTERM_USER_ZDOTDIR"], "/Users/test/.config/zsh")
    }

    func testChildEnvironmentDoesNotInjectForNonZsh() {
        for shell in ["/bin/bash", "/usr/bin/fish", "/bin/sh"] {
            let map = dictionary(from: ShellIntegration.childEnvironment(
                shell: shell, base: ["HOME": "/Users/test"]))
            XCTAssertNil(map["ZDOTDIR"], "\(shell) should not be injected")
            XCTAssertNil(map[ShellIntegration.marker])
        }
    }

    func testWritesFourStartupFilesThatSourceUserConfig() throws {
        XCTAssertTrue(ShellIntegration.writeIntegrationFiles())
        let dir = ShellIntegration.integrationDirectory
        for name in [".zshenv", ".zprofile", ".zlogin", ".zshrc"] {
            let url = dir.appendingPathComponent(name)
            XCTAssertTrue(FileManager.default.fileExists(atPath: url.path), "missing \(name)")
        }
        let zshrc = try String(contentsOf: dir.appendingPathComponent(".zshrc"), encoding: .utf8)
        XCTAssertTrue(zshrc.contains("source"))                 // re-sources user config
        XCTAssertTrue(zshrc.contains("add-zsh-hook preexec"))   // installs hooks
        XCTAssertTrue(zshrc.contains("\(ShellIntegration.oscCode);run;"))
        XCTAssertTrue(zshrc.contains("${${2%% *}:t}")) // expanded alias command
        XCTAssertFalse(zshrc.contains("${${1%% *}:t}"))
        XCTAssertTrue(zshrc.contains("MTERM_CLAUDE_SHIM_DIR"))
        XCTAssertTrue(zshrc.contains("MTERM_CODEX_SHIM_DIR"))
    }

    private func dictionary(from env: [String]) -> [String: String] {
        var map: [String: String] = [:]
        for entry in env {
            guard let eq = entry.firstIndex(of: "=") else { continue }
            map[String(entry[..<eq])] = String(entry[entry.index(after: eq)...])
        }
        return map
    }
}

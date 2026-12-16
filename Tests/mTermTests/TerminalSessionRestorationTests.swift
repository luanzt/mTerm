import XCTest
@testable import mTerm

final class TerminalSessionRestorationTests: XCTestCase {
    func testBuildsExactClaudeResumeCommandFromLowercaseUUID() {
        let id = UUID(uuidString: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE")!

        XCTAssertEqual(
            TerminalSessionRestoration.command(for: .claude(sessionID: id)),
            "claude --resume 'aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee'")
    }

    func testBuildsExactCodexResumeCommandFromThreadUUID() {
        let id = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!

        XCTAssertEqual(
            TerminalSessionRestoration.command(
                for: .codex(locator: .threadID(id))),
            "codex resume '11111111-2222-3333-4444-555555555555'")
    }

    func testShellQuotesCodexNameWithoutExpandingMetacharacters() {
        XCTAssertEqual(
            TerminalSessionRestoration.command(
                for: .codex(locator: .name("Client's $API; `rm -rf`"))),
            "codex resume -- 'Client'\"'\"'s $API; `rm -rf`'")
    }

    func testCodexNameCannotBeParsedAsAResumeOption() {
        XCTAssertEqual(
            TerminalSessionRestoration.command(
                for: .codex(locator: .name("--last"))),
            "codex resume -- '--last'")
    }

    func testRejectsEmptyAndControlCharacterCodexNames() {
        for name in ["", "   ", "bad\nname", "bad\tname", "bad\u{0000}name"] {
            XCTAssertNil(TerminalSessionRestoration.command(
                for: .codex(locator: .name(name))))
        }
    }

    func testBuildsOMPResumeCommandOnlyForAnExistingSessionFile() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("mterm omp \(UUID().uuidString)/sessions/-app's", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory.deletingLastPathComponent().deletingLastPathComponent()) }
        let file = directory.appendingPathComponent("s.jsonl")

        XCTAssertNil(TerminalSessionRestoration.command(for: .omp(sessionFile: file.path)))
        try Data().write(to: file)
        XCTAssertEqual(
            TerminalSessionRestoration.command(for: .omp(sessionFile: file.path)),
            "omp --resume '\(file.path.replacingOccurrences(of: "'", with: "'\"'\"'"))'")
    }

    // MARK: Launch flags (Tier C)

    private let claudeID = UUID(uuidString: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE")!

    func testExtractsOnlyAllowlistedClaudeFlagsAndNeverThePrompt() {
        let flags = AgentLaunchArguments.allowlisted(
            commandLine: #"claude --model 'opus 4' --verbose --effort=high -r abc "fix --model x" --add-dir ~/a --add-dir "/b c" --continue"#,
            for: "claude")

        XCTAssertEqual(flags, [
            "--model", "opus 4",
            "--effort", "high",
            "--add-dir", "/b c",
        ], "An unquoted ~ expands at runtime, so it is not replayed quoted")
    }

    func testRejectsInvalidValuesExpansionsAndTrailingCommands() {
        XCTAssertEqual(AgentLaunchArguments.allowlisted(
            commandLine: "claude --effort turbo --permission-mode 'bad mode' --model $MODEL",
            for: "claude"), [])
        XCTAssertEqual(AgentLaunchArguments.allowlisted(
            commandLine: "claude --model opus && claude --model haiku",
            for: "claude"), ["--model", "opus"])
        XCTAssertEqual(AgentLaunchArguments.allowlisted(
            commandLine: "claude --model 'unterminated",
            for: "claude"), [])
        XCTAssertEqual(AgentLaunchArguments.allowlisted(
            commandLine: "claude -- --model opus",
            for: "claude"), [], "Everything after -- is positional")
    }

    func testCodexAndOMPFlagsUseTheirOwnAllowlists() {
        XCTAssertEqual(AgentLaunchArguments.allowlisted(
            commandLine: "codex -m gpt-5 --sandbox danger-full-access -p work resume --last",
            for: "codex"), ["--model", "gpt-5", "--profile", "work"])
        XCTAssertEqual(AgentLaunchArguments.allowlisted(
            commandLine: "omp --model=opus --thinking=high --resume=old.jsonl --profile work",
            for: "omp"), ["--model", "opus", "--thinking", "high", "--profile", "work"])
    }

    func testClaudeResumeReplaysFlagsEffortAndPermissionModeIncludingBypass() {
        let launch = AgentLaunchContext(
            command: "claude",
            workingDirectory: "/tmp",
            arguments: ["--model", "opus's", "--effort", "low", "--dangerously-skip-permissions"],
            claudeEffort: "xhigh",
            claudePermissionMode: "bypassPermissions")

        XCTAssertEqual(
            TerminalSessionRestoration.command(for: .claude(sessionID: claudeID), launch: launch),
            "claude --model 'opus'\"'\"'s' --effort 'xhigh' --permission-mode 'bypassPermissions' --resume 'aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee'")
    }

    func testStoredArgumentsAreRevalidatedAndForeignContextsIgnored() {
        let tampered = AgentLaunchContext(
            command: "claude",
            arguments: ["--resume", "other", "prompt", "--model", "-x", "--permission-mode", "a;b"])
        XCTAssertEqual(
            TerminalSessionRestoration.command(for: .claude(sessionID: claudeID), launch: tampered),
            "claude --resume 'aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee'")

        let codexContext = AgentLaunchContext(command: "codex", arguments: ["--model", "gpt-5"])
        XCTAssertEqual(
            TerminalSessionRestoration.command(for: .claude(sessionID: claudeID), launch: codexContext),
            "claude --resume 'aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee'")
    }

    func testCodexFlagsPrecedeTheResumeTarget() {
        let launch = AgentLaunchContext(command: "codex", arguments: ["--model", "gpt-5", "--profile", "work"])
        XCTAssertEqual(
            TerminalSessionRestoration.command(for: .codex(locator: .name("--last")), launch: launch),
            "codex resume --model 'gpt-5' --profile 'work' -- '--last'")
    }

    func testOMPFlagsUseEqualsForm() throws {
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("mterm-omp-\(UUID().uuidString).jsonl")
        try Data().write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let launch = AgentLaunchContext(command: "omp", arguments: ["--model", "opus", "--thinking", "high"])

        XCTAssertEqual(
            TerminalSessionRestoration.command(for: .omp(sessionFile: file.path), launch: launch),
            "omp --model='opus' --thinking='high' --resume '\(file.path)'")
    }

    func testLaunchDirectoryPrefersExistingAgentDirectory() throws {
        let manager = FileManager.default
        let agentDirectory = manager.temporaryDirectory
            .appendingPathComponent("mterm-agent-dir-\(UUID().uuidString)", isDirectory: true)
        try manager.createDirectory(at: agentDirectory, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: agentDirectory) }
        let launch = AgentLaunchContext(command: "claude", workingDirectory: agentDirectory.path)

        XCTAssertEqual(
            TerminalSessionRestoration.launchDirectory(paneDirectory: "/tmp", launch: launch),
            agentDirectory.path)
        XCTAssertEqual(
            TerminalSessionRestoration.launchDirectory(
                paneDirectory: "/tmp",
                launch: AgentLaunchContext(command: "claude", workingDirectory: "/no/such/dir")),
            "/tmp")
        XCTAssertEqual(
            TerminalSessionRestoration.launchDirectory(paneDirectory: "/no/such/dir", launch: nil),
            manager.homeDirectoryForCurrentUser.path)
    }
}

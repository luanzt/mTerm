import Foundation

enum AgentRestorationPhase: Equatable {
    case pending
    case launched
    case acknowledged
    case failed
}

enum TerminalSessionRestoration {
    /// The one command typed into a restored pane's new shell. `launch` adds
    /// the agent's allowlisted launch flags and, for Claude, its live effort
    /// level and permission mode (including `bypassPermissions`). Positional
    /// prompts and `--resume`/`--continue` from the original launch are never
    /// replayed.
    static func command(
        for descriptor: AgentResumeDescriptor,
        launch: AgentLaunchContext? = nil
    ) -> String? {
        let agent = descriptor.command
        let context = launch?.command == agent ? launch : nil
        var arguments = AgentLaunchArguments.allowlisted(tokens: context?.arguments ?? [], for: agent)
        if agent == "claude" {
            if let effort = context?.claudeEffort,
               AgentLaunchArguments.isValidClaudeEffort(effort) {
                arguments = AgentLaunchArguments.removing(["--effort"], from: arguments)
                arguments += ["--effort", effort]
            }
            if let mode = context?.claudePermissionMode,
               AgentLaunchArguments.isValidClaudePermissionMode(mode) {
                let wasLaunchedWithBypass = arguments.contains("--dangerously-skip-permissions")
                arguments = AgentLaunchArguments.removing(
                    ["--permission-mode", "--dangerously-skip-permissions"],
                    from: arguments)
                arguments += ["--permission-mode", mode]
                // Claude only lets a session switch into bypass mode later
                // when it was launched with a bypass flag; keep that ability.
                if wasLaunchedWithBypass, mode != "bypassPermissions",
                   !arguments.contains("--allow-dangerously-skip-permissions") {
                    arguments.append("--allow-dangerously-skip-permissions")
                }
            }
        }
        let flags = AgentLaunchArguments.shellWords(arguments, for: agent)
        let prefix = ([agent] + flags).joined(separator: " ")

        switch descriptor {
        case .claude(let sessionID):
            return "\(prefix) --resume \(shellQuote(sessionID.uuidString.lowercased()))"
        case .codex(.threadID(let threadID)):
            return codexResume(flags: flags, target: shellQuote(threadID.uuidString.lowercased()))
        case .codex(.name(let name)):
            guard isValidName(name) else { return nil }
            // End option parsing before an arbitrary user-defined name so a
            // value such as "--last" cannot silently select a different thread.
            return codexResume(flags: flags, target: "-- \(shellQuote(name))")
        case .omp(let sessionFile):
            // A missing file would make OMP open its picker or start fresh
            // instead of the conversation this pane had.
            guard isValidName(sessionFile),
                  FileManager.default.fileExists(atPath: sessionFile) else { return nil }
            return "\(prefix) --resume \(shellQuote(sessionFile))"
        }
    }

    /// Directory the restored shell starts in: the agent's recorded launch
    /// directory when it still exists, otherwise the pane's own directory.
    /// Starting there (rather than typing `cd … && agent …`) keeps the typed
    /// line's first word the agent, which shell integration reports as the
    /// pane's foreground command and identity capture depends on.
    static func launchDirectory(
        paneDirectory: String,
        launch: AgentLaunchContext?,
        fileManager: FileManager = .default
    ) -> String {
        let candidates = [launch?.workingDirectory, paneDirectory].compactMap { $0 }
        for candidate in candidates {
            var isDirectory: ObjCBool = false
            if fileManager.fileExists(atPath: candidate, isDirectory: &isDirectory),
               isDirectory.boolValue {
                return candidate
            }
        }
        return fileManager.homeDirectoryForCurrentUser.path
    }

    private static func codexResume(flags: [String], target: String) -> String {
        (["codex", "resume"] + flags + [target]).joined(separator: " ")
    }

    static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\"'\"'") + "'"
    }

    private static func isValidName(_ value: String) -> Bool {
        guard !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return false
        }
        return !value.unicodeScalars.contains {
            CharacterSet.controlCharacters.contains($0)
        }
    }
}

extension AgentResumeDescriptor {
    /// The agent executable this descriptor resumes.
    var command: String {
        switch self {
        case .claude: "claude"
        case .codex: "codex"
        case .omp: "omp"
        }
    }
}

/// Extracts and replays an allowlist of agent launch flags from the
/// alias-expanded command line shell integration reports.
enum AgentLaunchArguments {
    private struct Flag {
        /// First name is canonical.
        let names: [String]
        let takesValue: Bool
        var isValid: (String) -> Bool = { _ in true }
    }

    static let claudeEfforts: Set<String> = ["low", "medium", "high", "xhigh", "max"]
    static let ompThinkingLevels: Set<String> = [
        "off", "minimal", "low", "medium", "high", "xhigh", "max", "auto",
    ]
    static let maximumValueLength = 256

    private static let allowlist: [String: [Flag]] = [
        "claude": [
            Flag(names: ["--model"], takesValue: true),
            Flag(names: ["--effort"], takesValue: true, isValid: isValidClaudeEffort),
            Flag(names: ["--permission-mode"], takesValue: true, isValid: isValidClaudePermissionMode),
            Flag(names: ["--add-dir"], takesValue: true),
            Flag(names: ["--dangerously-skip-permissions"], takesValue: false),
            Flag(names: ["--allow-dangerously-skip-permissions"], takesValue: false),
        ],
        "codex": [
            Flag(names: ["--model", "-m"], takesValue: true),
            Flag(names: ["--profile", "-p"], takesValue: true),
        ],
        "omp": [
            Flag(names: ["--model"], takesValue: true),
            Flag(names: ["--thinking"], takesValue: true, isValid: { ompThinkingLevels.contains($0) }),
            Flag(names: ["--profile"], takesValue: true),
        ],
    ]

    static func isValidClaudeEffort(_ value: String) -> Bool {
        claudeEfforts.contains(value)
    }

    /// Shape, not Claude's current list, so a mode a newer Claude adds still
    /// round-trips.
    static func isValidClaudePermissionMode(_ value: String) -> Bool {
        (1...32).contains(value.utf8.count)
            && value.unicodeScalars.allSatisfy { ("a"..."z").contains($0) || ("A"..."Z").contains($0) }
    }

    /// Allowlisted flags from an alias-expanded command line such as
    /// `claude --model opus "fix the bug"` → `["--model", "opus"]`.
    static func allowlisted(commandLine: String, for agent: String) -> [String] {
        guard let words = ShellWords.split(commandLine), words.count > 1 else { return [] }
        return allowlisted(words: Array(words.dropFirst()), for: agent)
    }

    /// Re-validates stored canonical tokens; anything unexpected is dropped.
    static func allowlisted(tokens: [String], for agent: String) -> [String] {
        allowlisted(words: tokens.map { ShellWords.Word(text: $0, isLiteral: true) }, for: agent)
    }

    private static func allowlisted(words: [ShellWords.Word], for agent: String) -> [String] {
        guard let flags = allowlist[agent] else { return [] }
        var result: [String] = []
        var index = 0
        while index < words.count {
            let word = words[index]
            index += 1
            // Everything after `--` is positional.
            if word.text == "--" { break }
            guard word.text.hasPrefix("-") else { continue }
            let name: String
            var inlineValue: String?
            if let equals = word.text.firstIndex(of: "="), word.text.hasPrefix("--") {
                name = String(word.text[..<equals])
                inlineValue = String(word.text[word.text.index(after: equals)...])
            } else {
                name = word.text
            }
            guard let flag = flags.first(where: { $0.names.contains(name) }) else { continue }
            let canonical = flag.names[0]
            guard flag.takesValue else {
                if inlineValue == nil, word.isLiteral, !result.contains(canonical) {
                    result.append(canonical)
                }
                continue
            }
            let value: String
            let valueIsLiteral: Bool
            if let inlineValue {
                value = inlineValue
                valueIsLiteral = word.isLiteral
            } else {
                guard index < words.count else { break }
                value = words[index].text
                valueIsLiteral = words[index].isLiteral
                index += 1
            }
            guard valueIsLiteral, isSafeValue(value), flag.isValid(value) else { continue }
            if canonical != "--add-dir" {
                // The last occurrence wins, as in the agents' own parsers.
                result = removing([canonical], from: result)
            }
            result += [canonical, value]
        }
        return result
    }

    /// Removes flags (and their values) from canonical tokens.
    static func removing(_ names: Set<String>, from tokens: [String]) -> [String] {
        var result: [String] = []
        var index = 0
        while index < tokens.count {
            let token = tokens[index]
            if names.contains(token) {
                let takesValue = allowlist.values.joined()
                    .first(where: { $0.names[0] == token })?.takesValue ?? false
                index += takesValue ? 2 : 1
                continue
            }
            result.append(token)
            index += 1
        }
        return result
    }

    /// Shell words for canonical tokens. OMP documents `--flag=value`.
    static func shellWords(_ tokens: [String], for agent: String) -> [String] {
        var words: [String] = []
        var index = 0
        while index < tokens.count {
            let token = tokens[index]
            let takesValue = allowlist[agent]?
                .first(where: { $0.names[0] == token })?.takesValue ?? false
            if takesValue, index + 1 < tokens.count {
                let value = TerminalSessionRestoration.shellQuote(tokens[index + 1])
                words.append(agent == "omp" ? "\(token)=\(value)" : "\(token) \(value)")
                index += 2
            } else {
                words.append(token)
                index += 1
            }
        }
        return words
    }

    private static func isSafeValue(_ value: String) -> Bool {
        !value.isEmpty
            && value.utf8.count <= maximumValueLength
            && !value.hasPrefix("-")
            && !value.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) }
    }
}

/// Minimal POSIX-style word splitting for one simple command: single and
/// double quotes, backslash escapes; stops at an unquoted command separator
/// or redirection. Words whose runtime value differs from their text (an
/// unquoted or double-quoted `$`/backquote expansion, an unquoted leading
/// `~`, an unquoted glob) are marked non-literal and never replayed.
enum ShellWords {
    struct Word: Equatable {
        var text: String
        var isLiteral: Bool
    }

    static func split(_ line: String) -> [Word]? {
        var words: [Word] = []
        var current = ""
        var isLiteral = true
        var hasWord = false
        var iterator = Array(line).makeIterator()

        func finish() {
            if hasWord { words.append(Word(text: current, isLiteral: isLiteral)) }
            current = ""
            isLiteral = true
            hasWord = false
        }

        while let character = iterator.next() {
            switch character {
            case " ", "\t":
                finish()
            case "\n", ";", "&", "|", "<", ">", "(", ")":
                finish()
                return words
            case "\\":
                guard let escaped = iterator.next() else { return nil }
                current.append(escaped)
                hasWord = true
            case "'":
                hasWord = true
                var closed = false
                while let quoted = iterator.next() {
                    if quoted == "'" { closed = true; break }
                    current.append(quoted)
                }
                guard closed else { return nil }
            case "\"":
                hasWord = true
                var closed = false
                while let quoted = iterator.next() {
                    if quoted == "\"" { closed = true; break }
                    if quoted == "\\" {
                        guard let escaped = iterator.next() else { return nil }
                        if "$`\"\\".contains(escaped) {
                            current.append(escaped)
                        } else {
                            current.append("\\")
                            current.append(escaped)
                        }
                        continue
                    }
                    if quoted == "$" || quoted == "`" { isLiteral = false }
                    current.append(quoted)
                }
                guard closed else { return nil }
            default:
                if character == "$" || character == "`" || "*?[".contains(character)
                    || (character == "~" && !hasWord) {
                    isLiteral = false
                }
                current.append(character)
                hasWord = true
            }
        }
        finish()
        return words
    }
}

/// Owns one restored pane's typed resume command for the terminal view's
/// lifetime. The command is typed at the shell's first idle prompt when the
/// pane is visible. A pane that is hidden then holds it, so many restored
/// agents do not boot at once at the parked size, and types it once the pane
/// becomes visible or a remote client opens it (even an open that arrived
/// before the first idle), only while the shell is idle. The store keeps the
/// restore phase `.pending` while the command is held and persists that it
/// is held, so the descriptor survives another quit, and a helper reattach of
/// the idle shell keeps holding it.
final class TerminalRestoreCommandCoordinator {
    private let command: String?
    private var isVisible: Bool
    private var isShellIdle = false
    private var didSeeFirstIdle = false
    private var didConsume = false
    /// A paired remote client opened the session; it counts as shown.
    private var remoteOpened = false

    init(
        intent: AgentResumeDescriptor?,
        launch: AgentLaunchContext? = nil,
        isVisible: Bool = true
    ) {
        command = intent.flatMap { TerminalSessionRestoration.command(for: $0, launch: launch) }
        self.isVisible = isVisible
    }

    /// True while a command waits for the pane to be shown.
    var isHoldingCommand: Bool {
        didSeeFirstIdle && !didConsume && command != nil
    }

    /// OSC 633 `idle`. Returns the bytes to type now, if any.
    func shellDidBecomeIdle() -> [UInt8]? {
        isShellIdle = true
        markFirstIdleSeen()
        return isShown ? take() : nil
    }

    /// OSC 633 `run`: the shell is busy; a held command must wait.
    func shellDidStartCommand() {
        isShellIdle = false
    }

    func paneVisibilityDidChange(isVisible: Bool) -> [UInt8]? {
        self.isVisible = isVisible
        return isVisible ? take() : nil
    }

    /// A paired remote client explicitly opened the session. Remembered, so
    /// an open before the shell's first idle types the command at that idle.
    func remoteClientDidOpen() -> [UInt8]? {
        remoteOpened = true
        return take()
    }

    /// The pane took over a session that never stopped (helper reattach):
    /// the agent is still running, so nothing is ever typed.
    func discard() {
        didSeeFirstIdle = true
        didConsume = true
    }

    /// The pane took over a helper session whose restore was still held: its
    /// shell already printed the first idle prompt (and is idle, or ran
    /// another command since), so the command is typed like a held one.
    func reattachedWhileHeld(isShellIdle: Bool) -> [UInt8]? {
        self.isShellIdle = isShellIdle
        markFirstIdleSeen()
        return isShown ? take() : nil
    }

    private var isShown: Bool { isVisible || remoteOpened }

    private func markFirstIdleSeen() {
        guard !didSeeFirstIdle else { return }
        didSeeFirstIdle = true
        if command == nil { didConsume = true }
    }

    private func take() -> [UInt8]? {
        guard didSeeFirstIdle, isShellIdle, !didConsume, let command else { return nil }
        didConsume = true
        // Ctrl-U first clears anything typed ahead at the prompt.
        return [0x15] + Array(command.utf8) + [0x0D]
    }
}

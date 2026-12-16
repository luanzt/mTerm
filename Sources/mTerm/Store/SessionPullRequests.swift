import Combine
import Foundation

/// The GitHub pull request opened from the branch a session's working
/// directory has checked out, shown beside the session in the sidebar.
struct SessionPullRequest: Equatable {
    enum State: Equatable {
        case open, draft, merged, closed
    }

    let number: Int
    let state: State
    let url: URL

    /// Decodes `gh pr view --json number,state,isDraft,url`.
    static func decode(_ data: Data) -> SessionPullRequest? {
        struct Payload: Decodable {
            let number: Int
            let state: String
            let isDraft: Bool
            let url: String
        }
        guard let payload = try? JSONDecoder().decode(Payload.self, from: data),
              let url = URL(string: payload.url) else { return nil }
        let state: State
        switch payload.state {
        case "OPEN": state = payload.isDraft ? .draft : .open
        case "MERGED": state = .merged
        case "CLOSED": state = .closed
        default: return nil
        }
        return SessionPullRequest(number: payload.number, state: state, url: url)
    }
}

/// The Bookclubz Linear ticket a session's branch is named after
/// (`feature/boo-1835-…`), shown beside the session in the sidebar.
struct SessionLinearIssue: Equatable {
    let identifier: String
    let url: URL

    init?(branch: String) {
        guard let match = branch.firstMatch(of: #/(?i)(?:^|[^a-z0-9])boo-([0-9]+)(?![0-9])/#)
        else { return nil }
        identifier = "BOO-\(match.1)"
        url = URL(string: "https://linear.app/bookclubs/issue/\(identifier)/")!
    }
}

/// Looks up the pull request for a directory's checked-out branch through the
/// user's `gh` CLI. Without `gh` (or its login) the lookup is simply
/// unavailable, so the sidebar shows nothing rather than an error.
enum PullRequestLookup {
    enum Outcome: Equatable {
        case found(SessionPullRequest)
        /// The branch has no pull request, or is not a feature branch.
        case none
        /// `gh` is missing or failed (offline, logged out); keep what is shown.
        case unavailable
    }

    /// Trunk branches collect release pull requests (develop → main) that no
    /// session opened, so they never show one.
    static let trunkBranches: Set<String> = ["main", "master", "develop"]

    private static let toolFolders = [
        "/opt/homebrew/bin",
        "/usr/local/bin",
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".local/bin").path,
    ]

    static func pullRequest(in directory: String) async -> Outcome {
        await perform(on: gitHubQueue) { lookup(in: directory) }
    }

    static func lookup(in directory: String) -> Outcome {
        guard let gh = executable(named: "gh"), let git else { return .unavailable }
        guard featureBranch(in: directory, git: git) != nil else { return .none }
        let result = run(gh, ["pr", "view", "--json", "number,state,isDraft,url"], in: directory)
        if result.status == 0 {
            return SessionPullRequest.decode(result.output).map(Outcome.found) ?? .unavailable
        }
        let error = String(decoding: result.error, as: UTF8.self)
        return error.contains("no pull requests found") ? .none : .unavailable
    }

    /// The checked-out branch, `""` when HEAD is detached or the directory is
    /// not a repository, or nil without git (no badge could change anyway).
    static func currentBranch(in directory: String) async -> String? {
        await perform(on: gitQueue) { () -> String? in
            guard let git else { return nil }
            return headBranch(in: directory, git: git) ?? ""
        }
    }

    /// Lookups block on child processes, so they run one at a time on these
    /// serial queues instead of the Swift concurrency pool: a restore starts
    /// one per session, and blocking every pool thread starves GCD until no
    /// terminal reads its PTY. Branch reads never wait behind a slow `gh`.
    private static let gitQueue = DispatchQueue(label: "mterm.pull-requests.git", qos: .utility)
    private static let gitHubQueue = DispatchQueue(label: "mterm.pull-requests.gh", qos: .utility)

    private static func perform<T: Sendable>(
        on queue: DispatchQueue,
        _ work: @escaping @Sendable () -> T
    ) async -> T {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: work()) }
        }
    }

    /// The checked-out branch, unless HEAD is detached or on a trunk branch.
    static func featureBranch(in directory: String, git: URL) -> String? {
        guard let branch = headBranch(in: directory, git: git),
              !trunkBranches.contains(branch) else { return nil }
        let remoteHead = run(git, ["symbolic-ref", "--quiet", "--short", "refs/remotes/origin/HEAD"],
                             in: directory)
        let defaultBranch = String(decoding: remoteHead.output, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return defaultBranch == "origin/\(branch)" ? nil : branch
    }

    private static func headBranch(in directory: String, git: URL) -> String? {
        let head = run(git, ["symbolic-ref", "--quiet", "--short", "HEAD"], in: directory)
        guard head.status == 0 else { return nil }
        let branch = String(decoding: head.output, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return branch.isEmpty ? nil : branch
    }

    private static func executable(named name: String) -> URL? {
        toolFolders.lazy
            .map { URL(fileURLWithPath: $0).appendingPathComponent(name) }
            .first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    /// A GUI app's PATH lacks Homebrew, so prefer its git; Apple's
    /// /usr/bin/git is used only once the developer tools are installed, so a
    /// Mac without them never reaches its install prompt.
    private static let git: URL? = executable(named: "git") ?? {
        let developerDirectory = run(URL(fileURLWithPath: "/usr/bin/xcode-select"), ["-p"], in: "/")
        return developerDirectory.status == 0 ? URL(fileURLWithPath: "/usr/bin/git") : nil
    }()

    private static func run(
        _ executable: URL,
        _ arguments: [String],
        in directory: String
    ) -> (status: Int32, output: Data, error: Data) {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.currentDirectoryURL = URL(fileURLWithPath: directory, isDirectory: true)
        var environment = ProcessInfo.processInfo.environment
        environment["PATH"] = (toolFolders + [environment["PATH"] ?? "/usr/bin:/bin"])
            .joined(separator: ":")
        environment["GH_PROMPT_DISABLED"] = "1"
        environment["GH_NO_UPDATE_NOTIFIER"] = "1"
        environment["GIT_TERMINAL_PROMPT"] = "0"
        process.environment = environment
        guard let output = temporaryCapture(), let error = temporaryCapture() else {
            return (-1, Data(), Data())
        }
        process.standardOutput = output
        process.standardError = error
        process.standardInput = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            return (-1, Data(), Data())
        }
        let timeout = DispatchWorkItem { process.terminate() }
        DispatchQueue.global().asyncAfter(deadline: .now() + 15, execute: timeout)
        process.waitUntilExit()
        timeout.cancel()
        return (process.terminationStatus, contents(of: output), contents(of: error))
    }

    /// An already-unlinked temporary file for a child's output. Unlike a pipe
    /// it needs no concurrent reader and always reaches its end once the child
    /// exits, even if a shell forked meanwhile inherited it; O_CLOEXEC keeps
    /// terminals from inheriting it in the first place.
    private static func temporaryCapture() -> FileHandle? {
        var template = Array((NSTemporaryDirectory() + "mterm-lookup.XXXXXX").utf8CString)
        let descriptor = mkostemp(&template, O_CLOEXEC)
        guard descriptor >= 0 else { return nil }
        unlink(template)
        return FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    }

    private static func contents(of capture: FileHandle) -> Data {
        try? capture.seek(toOffset: 0)
        return (try? capture.readToEnd()) ?? Data()
    }
}

/// Keeps each session's pull request and Linear ticket current. Lookups run
/// per working directory when a session appears or changes directory, when it
/// is selected, when its agent finishes a turn (the turn may have just opened
/// the PR or switched branches), when a shell command leaves the checkout on
/// another branch, and on a slow timer so a merge shows up without any
/// interaction. The ticket comes from the branch name alone, so it needs only
/// git, not `gh`.
@MainActor
final class SessionPullRequestStore: ObservableObject {
    @Published private(set) var pullRequests: [SessionRecord.ID: SessionPullRequest] = [:]
    @Published private(set) var linearIssues: [SessionRecord.ID: SessionLinearIssue] = [:]

    private static let periodicInterval: TimeInterval = 180
    /// Selecting rows in quick succession must not respawn gh for each click.
    private static let selectionInterval: TimeInterval = 30

    private var directories: [SessionRecord.ID: String] = [:]
    private var inFlight: Set<String> = []
    private var lastChecked: [String: Date] = [:]
    /// Last branch read per directory, so a finished shell command only costs
    /// a `git symbolic-ref` unless it actually switched branches.
    private var branches: [String: String] = [:]
    private var branchChecks: Set<String> = []
    private var cancellables: Set<AnyCancellable> = []
    private var timer: Timer?
    private let lookup: (String) async -> PullRequestLookup.Outcome
    private let currentBranch: (String) async -> String?

    init(
        lookup: @escaping (String) async -> PullRequestLookup.Outcome = PullRequestLookup.pullRequest(in:),
        currentBranch: @escaping (String) async -> String? = PullRequestLookup.currentBranch(in:)
    ) {
        self.lookup = lookup
        self.currentBranch = currentBranch
    }

    func attach(to workspace: WorkspaceStore) {
        workspace.$sessions
            .sink { [weak self] sessions in self?.sessionsChanged(sessions) }
            .store(in: &cancellables)
        workspace.$selectedSessionID
            .compactMap { $0 }
            .sink { [weak self] id in self?.refresh([id], minimumAge: Self.selectionInterval) }
            .store(in: &cancellables)
        workspace.$agentWorkingSessionIDs
            .scan((Set<SessionRecord.ID>(), Set<SessionRecord.ID>())) { ($0.1, $1) }
            .map { previous, current in previous.subtracting(current) }
            .filter { !$0.isEmpty }
            .sink { [weak self] finished in
                self?.refresh(finished)
                for id in finished { self?.checkBranch(of: id) }
            }
            .store(in: &cancellables)
        timer = Timer.scheduledTimer(withTimeInterval: Self.periodicInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.refresh(Set(self.directories.keys))
            }
        }
    }

    func sessionsChanged(_ sessions: [SessionRecord]) {
        let current = Dictionary(uniqueKeysWithValues: sessions.map { ($0.id, $0.workingDirectory) })
        let moved = current.filter { directories[$0.key] != $0.value }.map(\.key)
        directories = current
        for id in pullRequests.keys where current[id] == nil || moved.contains(id) {
            pullRequests[id] = nil
        }
        for id in linearIssues.keys where current[id] == nil || moved.contains(id) {
            linearIssues[id] = nil
        }
        refresh(Set(moved))
        for id in moved { checkBranch(of: id) }
    }

    func refresh<S: Sequence>(_ ids: S, minimumAge: TimeInterval = 0) where S.Element == SessionRecord.ID {
        let now = Date()
        for directory in Set(ids.compactMap { directories[$0] }) {
            guard !inFlight.contains(directory) else { continue }
            if minimumAge > 0, let checked = lastChecked[directory],
               now.timeIntervalSince(checked) < minimumAge {
                continue
            }
            inFlight.insert(directory)
            lastChecked[directory] = now
            Task {
                let outcome = await lookup(directory)
                apply(outcome, to: directory)
            }
        }
    }

    /// Re-reads the session's branch: it names the Linear ticket, and a switch
    /// drops the old branch's PR badge at once, then looks up the new branch's PR.
    func checkBranch(of id: SessionRecord.ID) {
        guard let directory = directories[id], !branchChecks.contains(directory) else { return }
        branchChecks.insert(directory)
        Task {
            let branch = await currentBranch(directory)
            branchChecks.remove(directory)
            guard let branch else { return }
            // Read after the await: sessions may have moved into or out of it.
            let ids = directories.filter { $0.value == directory }.map(\.key)
            let issue = SessionLinearIssue(branch: branch)
            for id in ids where linearIssues[id] != issue { linearIssues[id] = issue }
            // The first reading only learns the branch; the lookup started
            // with it when the session appeared already covers that branch.
            guard let previous = branches.updateValue(branch, forKey: directory),
                  previous != branch else { return }
            for id in ids where pullRequests[id] != nil { pullRequests[id] = nil }
            refresh(ids)
        }
    }

    private func apply(_ outcome: PullRequestLookup.Outcome, to directory: String) {
        inFlight.remove(directory)
        for (id, sessionDirectory) in directories where sessionDirectory == directory {
            switch outcome {
            case .found(let pullRequest):
                if pullRequests[id] != pullRequest { pullRequests[id] = pullRequest }
            case .none:
                if pullRequests[id] != nil { pullRequests[id] = nil }
            case .unavailable:
                break
            }
        }
    }
}

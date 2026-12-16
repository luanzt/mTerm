import XCTest
@testable import mTerm

final class SessionPullRequestTests: XCTestCase {
    func testDecodeMapsGitHubStates() throws {
        func decode(_ state: String, draft: Bool = false) -> SessionPullRequest.State? {
            let json = """
            {"number":3083,"state":"\(state)","isDraft":\(draft),"url":"https://github.com/o/r/pull/3083"}
            """
            return SessionPullRequest.decode(Data(json.utf8))?.state
        }
        XCTAssertEqual(decode("OPEN"), .open)
        XCTAssertEqual(decode("OPEN", draft: true), .draft)
        XCTAssertEqual(decode("MERGED"), .merged)
        XCTAssertEqual(decode("CLOSED"), .closed)
        XCTAssertNil(decode("UNKNOWN"))
    }

    func testFeatureBranchSkipsTrunkDefaultAndDetachedHeads() throws {
        let repo = FileManager.default.temporaryDirectory
            .appendingPathComponent("mterm-pr-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: repo) }
        let gitPath = ["/opt/homebrew/bin/git", "/usr/local/bin/git", "/usr/bin/git"]
            .first { FileManager.default.isExecutableFile(atPath: $0) }!
        let git = URL(fileURLWithPath: gitPath)
        func run(_ arguments: String...) throws {
            let process = Process()
            process.executableURL = git
            process.arguments = ["-C", repo.path, "-c", "user.name=t", "-c", "user.email=t@t"] + arguments
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
            process.waitUntilExit()
            XCTAssertEqual(process.terminationStatus, 0, arguments.joined(separator: " "))
        }
        try run("init", "-q", "-b", "develop")
        try run("commit", "-q", "--allow-empty", "-m", "init")
        XCTAssertNil(PullRequestLookup.featureBranch(in: repo.path, git: git))

        try run("switch", "-q", "-c", "feature/boo-1588")
        XCTAssertEqual(PullRequestLookup.featureBranch(in: repo.path, git: git), "feature/boo-1588")

        // The remote's default branch counts as trunk whatever its name.
        try run("switch", "-q", "-c", "trunk")
        try run("update-ref", "refs/remotes/origin/trunk", "HEAD")
        try run("symbolic-ref", "refs/remotes/origin/HEAD", "refs/remotes/origin/trunk")
        XCTAssertNil(PullRequestLookup.featureBranch(in: repo.path, git: git))

        try run("switch", "-q", "--detach")
        XCTAssertNil(PullRequestLookup.featureBranch(in: repo.path, git: git))
    }

    func testLinearIssueComesFromBooBranchNames() {
        func identifier(_ branch: String) -> String? { SessionLinearIssue(branch: branch)?.identifier }
        XCTAssertEqual(identifier("feature/boo-1835-new-member-fixes"), "BOO-1835")
        XCTAssertEqual(identifier("fix/BOO-12"), "BOO-12")
        XCTAssertEqual(identifier("boo-7_hotfix"), "BOO-7")
        XCTAssertNil(identifier("feature/taboo-12"))
        XCTAssertNil(identifier("feature/boo-"))
        XCTAssertNil(identifier("develop"))
        XCTAssertEqual(SessionLinearIssue(branch: "feature/boo-1835")?.url.absoluteString,
                       "https://linear.app/bookclubs/issue/BOO-1835/")
    }

    /// Restoring a workspace reads every session's branch at once. Those
    /// reads must finish even when they outnumber the CPU cores; blocking the
    /// Swift concurrency pool on them starved GCD, so terminals never read
    /// their PTYs and restored panes stayed blank.
    func testConcurrentBranchReadsOutnumberingCoresComplete() async throws {
        let directory = FileManager.default.currentDirectoryPath
        let count = ProcessInfo.processInfo.activeProcessorCount * 3
        let finished = expectation(description: "branch reads finish")
        Task {
            await withTaskGroup(of: String?.self) { group in
                for _ in 0..<count {
                    group.addTask { await PullRequestLookup.currentBranch(in: directory) }
                }
                for await _ in group {}
            }
            finished.fulfill()
        }
        await fulfillment(of: [finished], timeout: 30)
    }

    @MainActor
    func testStoreKeepsBadgeWhenGitHubIsUnavailableAndDropsItWhenSessionMoves() async throws {
        let pullRequest = SessionPullRequest(
            number: 3083, state: .open, url: URL(string: "https://github.com/o/r/pull/3083")!)
        var outcomes: [String: PullRequestLookup.Outcome] = ["/repo": .found(pullRequest)]
        let store = SessionPullRequestStore(lookup: { outcomes[$0] ?? .none }, currentBranch: { _ in nil })
        var session = SessionRecord.shell(workingDirectory: "/repo")

        store.sessionsChanged([session])
        try await waitUntil { store.pullRequests[session.id] == pullRequest }

        outcomes["/repo"] = .unavailable
        store.refresh([session.id])
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(store.pullRequests[session.id], pullRequest, "Offline keeps the last badge")

        outcomes["/repo"] = .found(SessionPullRequest(number: 3083, state: .merged, url: pullRequest.url))
        store.refresh([session.id])
        try await waitUntil { store.pullRequests[session.id]?.state == .merged }

        session.workingDirectory = "/elsewhere"
        store.sessionsChanged([session])
        XCTAssertNil(store.pullRequests[session.id], "A directory change drops the old branch's PR")

        store.sessionsChanged([])
        XCTAssertTrue(store.pullRequests.isEmpty)
    }

    @MainActor
    func testBranchSwitchReplacesBadgesAndUnchangedBranchSkipsGitHub() async throws {
        let url = URL(string: "https://github.com/o/r/pull/1")!
        let first = SessionPullRequest(number: 1, state: .open, url: url)
        let second = SessionPullRequest(number: 2, state: .draft, url: url)
        var branch = "feature/boo-1588-a"
        var outcome = PullRequestLookup.Outcome.found(first)
        var lookups = 0
        let store = SessionPullRequestStore(
            lookup: { _ in lookups += 1; return outcome },
            currentBranch: { _ in branch })
        let session = SessionRecord.shell(workingDirectory: "/repo")

        store.sessionsChanged([session])
        try await waitUntil {
            store.pullRequests[session.id] == first
                && store.linearIssues[session.id]?.identifier == "BOO-1588"
        }

        store.checkBranch(of: session.id)
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(lookups, 1, "Same branch must not spawn gh")
        XCTAssertEqual(store.pullRequests[session.id], first)

        branch = "feature/b"
        outcome = .unavailable
        store.checkBranch(of: session.id)
        try await waitUntil { lookups == 2 }
        XCTAssertNil(store.pullRequests[session.id], "The old branch's PR is dropped even offline")
        XCTAssertNil(store.linearIssues[session.id], "A branch without a ticket shows none")

        outcome = .found(second)
        branch = "feature/boo-1600-c"
        store.checkBranch(of: session.id)
        try await waitUntil {
            store.pullRequests[session.id] == second
                && store.linearIssues[session.id]?.identifier == "BOO-1600"
        }
    }

    @MainActor
    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<100 where !condition() {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(condition())
    }
}

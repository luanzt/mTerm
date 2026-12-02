import XCTest
@testable import mTerm

final class CursorIntegrationTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("CursorIntegrationTests-\(UUID().uuidString)")
            .resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: root)
    }

    func testNestedDirectoryResolvesToRepositoryRoot() throws {
        let repo = root.appendingPathComponent("repo")
        let nested = repo.appendingPathComponent("Sources/App")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: repo.appendingPathComponent(".git"), withIntermediateDirectories: true)

        XCTAssertEqual(CursorIntegration.repositoryRoot(containing: nested.path), repo.path)
    }

    func testWorktreeGitFileMarksItsOwnRoot() throws {
        let outer = root.appendingPathComponent("repo")
        let worktree = outer.appendingPathComponent("worktrees/feature")
        try FileManager.default.createDirectory(at: outer.appendingPathComponent(".git"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: worktree, withIntermediateDirectories: true)
        try "gitdir: ../../.git/worktrees/feature\n"
            .write(to: worktree.appendingPathComponent(".git"), atomically: true, encoding: .utf8)

        XCTAssertEqual(CursorIntegration.repositoryRoot(containing: worktree.path), worktree.path)
    }

    func testDirectoryOutsideRepositoryHasNoRoot() throws {
        let plain = root.appendingPathComponent("plain")
        try FileManager.default.createDirectory(at: plain, withIntermediateDirectories: true)

        XCTAssertNil(CursorIntegration.repositoryRoot(containing: plain.path))
    }
}

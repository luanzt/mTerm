import XCTest
@testable import mTerm

final class TerminalRestoreCoordinatorTests: XCTestCase {
    private let claudeID = UUID(uuidString: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE")!

    /// Ctrl-U clears typed-ahead input, then the command and Return.
    private var claudeInput: [UInt8] {
        [0x15] + Array("claude --resume 'aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee'".utf8) + [0x0D]
    }

    func testNoIntentEmitsNoTerminalInput() {
        let coordinator = TerminalRestoreCommandCoordinator(intent: nil)

        XCTAssertNil(coordinator.shellDidBecomeIdle())
        XCTAssertNil(coordinator.shellDidBecomeIdle())
    }

    func testCommandIsTypedAtFirstIdleExactlyOnce() {
        let coordinator = TerminalRestoreCommandCoordinator(intent: .claude(sessionID: claudeID))

        XCTAssertEqual(coordinator.shellDidBecomeIdle(), claudeInput)
        XCTAssertNil(coordinator.shellDidBecomeIdle())
    }

    func testInvalidIntentIsConsumedInsteadOfRetried() {
        let coordinator = TerminalRestoreCommandCoordinator(
            intent: .codex(locator: .name("bad\nname")))

        XCTAssertNil(coordinator.shellDidBecomeIdle())
        XCTAssertNil(coordinator.shellDidBecomeIdle())
    }

    func testNewTerminalCoordinatorGetsIndependentOneShotLifetime() {
        let descriptor = AgentResumeDescriptor.codex(locator: .name("Client API"))
        let first = TerminalRestoreCommandCoordinator(intent: descriptor)
        let second = TerminalRestoreCommandCoordinator(intent: descriptor)

        XCTAssertEqual(
            first.shellDidBecomeIdle(),
            [0x15] + Array("codex resume -- 'Client API'".utf8) + [0x0D])
        XCTAssertNil(first.shellDidBecomeIdle())
        XCTAssertNotNil(second.shellDidBecomeIdle())
    }

    func testDiscardedCommandIsNeverTyped() {
        let coordinator = TerminalRestoreCommandCoordinator(intent: .claude(sessionID: claudeID))
        coordinator.discard()

        XCTAssertNil(coordinator.shellDidBecomeIdle())
        XCTAssertNil(coordinator.reattachedUntyped(isShellIdle: true))
    }

    /// A resume a v1.1.66 run left untyped, reattached from the helper: typed
    /// at once when the shell is idle, or at its next idle when it is busy.
    func testUntypedResumeReattachedFromTheHelperIsTypedWhenIdle() {
        let idle = TerminalRestoreCommandCoordinator(intent: .claude(sessionID: claudeID))
        XCTAssertEqual(idle.reattachedUntyped(isShellIdle: true), claudeInput)
        XCTAssertNil(idle.shellDidBecomeIdle())

        let busy = TerminalRestoreCommandCoordinator(intent: .claude(sessionID: claudeID))
        XCTAssertNil(busy.reattachedUntyped(isShellIdle: false),
                     "Typing into a running command would feed it the resume line")
        XCTAssertEqual(busy.shellDidBecomeIdle(), claudeInput)
    }
}

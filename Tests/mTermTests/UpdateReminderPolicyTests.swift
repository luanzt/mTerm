import Sparkle
import XCTest
@testable import mTerm

@MainActor
final class UpdateReminderPolicyTests: XCTestCase {
    private var defaults: UserDefaults!
    private var now = Date(timeIntervalSince1970: 1_800_000_000)

    override func setUp() {
        super.setUp()
        defaults = UserDefaults(suiteName: UUID().uuidString)!
    }

    private func makePolicy() -> UpdateReminderPolicy {
        UpdateReminderPolicy(defaults: defaults, now: { [unowned self] in now })
    }

    func testSkipPausesScheduledChecksForSevenDays() {
        let policy = makePolicy()
        XCTAssertTrue(policy.mayPerform(.updatesInBackground))

        policy.record(.skip)
        now.addTimeInterval(UpdateReminderPolicy.skipQuietPeriod - 60)
        XCTAssertFalse(policy.mayPerform(.updatesInBackground))

        now.addTimeInterval(60)
        XCTAssertTrue(policy.mayPerform(.updatesInBackground))
    }

    func testQuietPeriodSurvivesRelaunch() {
        makePolicy().record(.skip)
        XCTAssertFalse(makePolicy().mayPerform(.updatesInBackground))
    }

    func testUserStartedChecksIgnoreQuietPeriod() {
        let policy = makePolicy()
        policy.record(.skip)
        XCTAssertTrue(policy.mayPerform(.updates))
    }

    func testRemindLaterKeepsDailyRemindersAndInstallEndsQuietPeriod() {
        let policy = makePolicy()
        policy.record(.dismiss)
        XCTAssertTrue(policy.mayPerform(.updatesInBackground))

        policy.record(.skip)
        policy.record(.install)
        XCTAssertTrue(policy.mayPerform(.updatesInBackground))
    }
}

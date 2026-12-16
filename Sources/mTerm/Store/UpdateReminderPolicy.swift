import Foundation
import Sparkle

/// Sparkle delegate that turns "Skip This Version" into a 7-day quiet period.
///
/// Sparkle alone skips only that exact version and offers the next release on
/// the following daily check. While the quiet period lasts, scheduled checks
/// are declined; Sparkle reschedules them on its daily interval, and once the
/// period ends it still skips the skipped version, so only a newer release is
/// offered. Checks the user starts from the menu always run.
@MainActor
final class UpdateReminderPolicy: NSObject, SPUUpdaterDelegate {
    static let skipQuietPeriod: TimeInterval = 7 * 24 * 60 * 60
    static let quietUntilKey = "mterm.updates.skipQuietUntil"

    private let defaults: UserDefaults
    private let now: () -> Date
    /// Set when Sparkle is about to terminate mTerm to relaunch the update;
    /// that quit restores sessions regardless of the quit setting.
    var onWillRelaunch: () -> Void = {}

    init(defaults: UserDefaults = .standard, now: @escaping () -> Date = Date.init) {
        self.defaults = defaults
        self.now = now
    }

    func mayPerform(_ updateCheck: SPUUpdateCheck) -> Bool {
        guard updateCheck == .updatesInBackground,
              let quietUntil = defaults.object(forKey: Self.quietUntilKey) as? Date else { return true }
        return now() >= quietUntil
    }

    func record(_ choice: SPUUserUpdateChoice) {
        switch choice {
        case .skip:
            defaults.set(now().addingTimeInterval(Self.skipQuietPeriod), forKey: Self.quietUntilKey)
        case .install:
            defaults.removeObject(forKey: Self.quietUntilKey)
        case .dismiss:
            break
        @unknown default:
            break
        }
    }

    func updater(_ updater: SPUUpdater, mayPerform updateCheck: SPUUpdateCheck) throws {
        guard !mayPerform(updateCheck) else { return }
        throw NSError(
            domain: "mTerm.UpdateReminderPolicy",
            code: 1,
            userInfo: [NSLocalizedDescriptionKey: "Update reminders are paused after a skipped version."])
    }

    func updater(_ updater: SPUUpdater,
                 userDidMake choice: SPUUserUpdateChoice,
                 forUpdate updateItem: SUAppcastItem,
                 state: SPUUserUpdateState) {
        record(choice)
    }

    func updaterWillRelaunchApplication(_ updater: SPUUpdater) {
        onWillRelaunch()
    }
}

/// Settings-window bridge to Sparkle's own persisted update preferences;
/// Sparkle stores them, so mTerm keeps no second copy.
@MainActor
final class UpdatePreferences: ObservableObject {
    private let updater: SPUUpdater

    init(updater: SPUUpdater) {
        self.updater = updater
    }

    var automaticallyChecksForUpdates: Bool {
        get { updater.automaticallyChecksForUpdates }
        set {
            objectWillChange.send()
            updater.automaticallyChecksForUpdates = newValue
        }
    }

    var automaticallyDownloadsUpdates: Bool {
        get { updater.automaticallyDownloadsUpdates }
        set {
            objectWillChange.send()
            updater.automaticallyDownloadsUpdates = newValue
        }
    }

    /// False while automatic checks are off: downloads need checks to run.
    var allowsAutomaticUpdates: Bool { updater.allowsAutomaticUpdates }
}

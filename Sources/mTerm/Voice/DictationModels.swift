import Foundation

/// One dictation's lifecycle. Every start, drop, and retry bumps `run` so async
/// work from an older run can tell it lost and must not touch the terminal.
enum DictationPhase: Equatable {
    case idle
    /// Permissions, language assets, recognizer, and microphone are coming up.
    case starting
    case listening
    /// Input has ended; the last words are still being transcribed.
    case stopping
    /// The session failed; its recording is kept so it can be retried.
    case error
}

struct DictationSession: Equatable {
    private(set) var phase: DictationPhase = .idle
    private(set) var run = 0

    enum Event {
        case start
        /// A stop while starting finishes (and inserts the words) once listening.
        case stop
        case ready
        /// The session failed: drop it and show the error until retried or dismissed.
        case fail
        /// Transcribe a failed session's kept recording again, already finishing.
        case retry
        /// Drop the live session; words still in flight are never inserted.
        case cancel
        /// Teardown finished.
        case ended
    }

    var canStart: Bool { phase == .idle || phase == .error }
    var isUnderway: Bool { phase == .starting || phase == .listening }
    /// Words can still land in the target terminal.
    var isActive: Bool { isUnderway || phase == .stopping }

    /// Returns whether the event applied.
    @discardableResult
    mutating func apply(_ event: Event) -> Bool {
        let next: DictationPhase
        var bumpsRun = false
        switch event {
        case .start:
            guard canStart else { return false }
            next = .starting
            bumpsRun = true
        case .retry:
            guard phase == .error else { return false }
            next = .stopping
            bumpsRun = true
        case .stop:
            guard isUnderway else { return false }
            next = .stopping
        case .ready:
            guard phase == .starting else { return false }
            next = .listening
        case .fail:
            guard phase != .idle else { return false }
            next = .error
            bumpsRun = true
        case .cancel:
            guard phase != .idle else { return false }
            next = .idle
            bumpsRun = true
        case .ended:
            guard phase == .stopping else { return false }
            next = .idle
            bumpsRun = true
        }
        phase = next
        if bumpsRun { run += 1 }
        return true
    }
}

/// How the dictation shortcut behaves. Auto is Toggle plus hold-to-talk.
enum DictationShortcutMode: String, CaseIterable, Identifiable {
    case auto
    case hold
    case toggle

    var id: String { rawValue }

    var title: String {
        switch self {
        case .auto: "Auto (hold to talk or tap to toggle)"
        case .hold: "Hold to talk"
        case .toggle: "Tap to start and stop"
        }
    }
}

/// Turns shortcut presses into start/stop requests. Time is passed in so the
/// hold threshold is deterministic in tests.
struct DictationShortcutGesture {
    static let autoHoldThreshold: TimeInterval = 0.3

    enum Action: Equatable {
        case start
        case stop
    }

    private struct Press {
        let pressedAt: TimeInterval
        let startedDictation: Bool
    }

    private var press: Press?

    var isPressed: Bool { press != nil }

    mutating func keyDown(
        at time: TimeInterval,
        isRepeat: Bool,
        isUnderway: Bool,
        canStart: Bool
    ) -> Action? {
        guard !isRepeat, press == nil else { return nil }
        if isUnderway {
            // A press while dictating stops it in every mode (in Hold mode the
            // session was started some other way, such as the mic button).
            press = Press(pressedAt: time, startedDictation: false)
            return .stop
        }
        guard canStart else { return nil }
        press = Press(pressedAt: time, startedDictation: true)
        return .start
    }

    /// `time` is when the key (or its modifier) was released.
    mutating func keyUp(at time: TimeInterval, mode: DictationShortcutMode) -> Action? {
        guard let press else { return nil }
        self.press = nil
        guard press.startedDictation else { return nil }
        switch mode {
        case .toggle:
            return nil
        case .hold:
            return .stop
        case .auto:
            return time - press.pressedAt >= Self.autoHoldThreshold ? .stop : nil
        }
    }

    /// The app lost focus mid-press: the key-up will never arrive.
    mutating func interrupt(mode: DictationShortcutMode) -> Action? {
        keyUp(at: .infinity, mode: mode)
    }
}

enum DictationSilenceStop: Int, CaseIterable, Identifiable {
    case off = 0
    case seconds30 = 30
    case seconds60 = 60
    case seconds120 = 120

    var id: Int { rawValue }

    var interval: TimeInterval? { self == .off ? nil : TimeInterval(rawValue) }

    var title: String {
        switch self {
        case .off: "Off"
        case .seconds30: "30 seconds"
        case .seconds60: "1 minute"
        case .seconds120: "2 minutes"
        }
    }
}

/// A word or phrase dictation should spell `term`'s way, optionally replacing
/// what the recognizer hears instead (for example "pool request").
struct DictationTerm: Codable, Equatable, Identifiable {
    var id = UUID()
    var term: String
    var heardAs: String

    init(term: String, heardAs: String = "") {
        self.term = term
        self.heardAs = heardAs
    }

    private enum CodingKeys: String, CodingKey { case term, heardAs }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        term = try container.decode(String.self, forKey: .term)
        heardAs = try container.decodeIfPresent(String.self, forKey: .heardAs) ?? ""
    }

    static let maxCount = 500
    static let maxLength = 100

    /// Trimmed, capped, distinct entries with a non-empty term.
    static func normalized(_ terms: [DictationTerm]) -> [DictationTerm] {
        var seen = Set<String>()
        var result: [DictationTerm] = []
        for entry in terms {
            let term = String(entry.term.trimmingCharacters(in: .whitespacesAndNewlines).prefix(maxLength))
            let heardAs = String(entry.heardAs.trimmingCharacters(in: .whitespacesAndNewlines).prefix(maxLength))
            guard !term.isEmpty, seen.insert("\(term)\u{0}\(heardAs)").inserted else { continue }
            var copy = entry
            copy.term = term
            copy.heardAs = heardAs
            result.append(copy)
            if result.count == maxCount { break }
        }
        return result
    }
}

/// Fires once `silence` passes without speech. Timing runs on the clock, not
/// on audio, so a stalled microphone stream still counts as silence.
struct DictationSilenceWatch {
    let silence: TimeInterval
    private(set) var lastSpeechAt: TimeInterval

    init(silence: TimeInterval, startedAt: TimeInterval) {
        self.silence = silence
        lastSpeechAt = startedAt
    }

    mutating func noteSpeech(at time: TimeInterval) {
        lastSpeechAt = max(lastSpeechAt, time)
    }

    func hasElapsed(at time: TimeInterval) -> Bool {
        time - lastSpeechAt >= silence
    }
}

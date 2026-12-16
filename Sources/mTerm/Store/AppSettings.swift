import AppKit
import Combine
import Foundation

enum NewTerminalPlacement: String, CaseIterable, Identifiable {
    case currentPane
    case newSplit

    var id: String { rawValue }

    var title: String {
        switch self {
        case .currentPane: "Current Pane"
        case .newSplit: "New Split"
        }
    }
}

enum QuitBehavior: String, CaseIterable, Identifiable {
    case restorePanes
    case startClean
    /// Quit detaches terminals hosted by the session helper instead of
    /// stopping them; the next launch reattaches them.
    case keepRunning

    var id: String { rawValue }

    var title: String {
        switch self {
        case .restorePanes: "Restore Panes on Next Launch"
        case .startClean: "Start with a Clean Terminal"
        case .keepRunning: "Keep Terminals Running"
        }
    }
}

/// What `applicationShouldTerminate` does with durable state and processes.
struct TerminationPlan: Equatable {
    /// Applied to the workspace snapshot (and, for `.startClean`, saved
    /// scrollback). `.keepRunning` saves it like `.restorePanes`.
    var behavior: QuitBehavior
    /// Capture every pane's final checkpoint before processes are stopped
    /// or handed back.
    var writesFinalCheckpoints: Bool
    /// Detach helper-hosted sessions instead of killing them.
    var keepsHostedSessionsRunning: Bool

    /// A Sparkle update relaunch always restores, whatever the quit setting:
    /// the user did not ask to end their sessions (with `.keepRunning` they
    /// simply survive). ⌘Q follows the setting. "Quit and Close All
    /// Terminals" stops every process, so `.keepRunning` degrades to
    /// `.restorePanes` for it.
    static func make(
        quitBehavior: QuitBehavior,
        isUpdateRelaunch: Bool,
        persistsScrollback: Bool,
        closesAllTerminals: Bool = false
    ) -> TerminationPlan {
        var behavior = quitBehavior
        if closesAllTerminals, behavior == .keepRunning {
            behavior = .restorePanes
        }
        if isUpdateRelaunch, behavior == .startClean {
            behavior = .restorePanes
        }
        return TerminationPlan(
            behavior: behavior,
            writesFinalCheckpoints: behavior != .startClean && persistsScrollback,
            keepsHostedSessionsRunning: behavior == .keepRunning)
    }
}

@MainActor
final class AppSettings: ObservableObject {
    static let defaultTerminalFontSize = 14.0
    static let defaultSidebarFontSize = 13.0
    static let defaultSidebarWidth = 250.0
    static let terminalFontSizeRange = 9.0...28.0
    static let sidebarFontSizeRange = 10.0...18.0
    static let sidebarWidthRange = 180.0...420.0
    static let defaultScrollbackLines = 3_000
    static let scrollbackLinesRange = 500...10_000

    private enum Key {
        static let terminalFontName = "mterm.settings.terminalFontName"
        static let terminalFontSize = "mterm.settings.terminalFontSize"
        static let sidebarFontSize = "mterm.settings.sidebarFontSize"
        static let sidebarWidth = "mterm.settings.sidebarWidth"
        static let ansiColors = "mterm.settings.ansiColors"
        static let newTerminalPlacement = "mterm.settings.newTerminalPlacement"
        static let quitBehavior = "mterm.settings.quitBehavior"
        static let persistsScrollback = "mterm.settings.persistScrollback"
        static let themeID = "mterm.settings.themeID"
        static let scrollbackLines = "mterm.settings.scrollbackLines"
        static let voiceEnabled = "mterm.settings.voice.enabled"
        static let dictationMode = "mterm.settings.voice.dictationMode"
        static let dictationSilenceStop = "mterm.settings.voice.stopAfterSilence"
        static let dictationLocaleID = "mterm.settings.voice.localeID"
        static let dictationMicrophoneUID = "mterm.settings.voice.microphoneUID"
        static let dictationRemovesFillerWords = "mterm.settings.voice.removeFillerWords"
        static let dictationVocabulary = "mterm.settings.voice.vocabulary"
    }

    static let defaultDictationLocaleID = "vi-VN"

    private let defaults: UserDefaults

    @Published var terminalFontName: String {
        didSet { defaults.set(terminalFontName, forKey: Key.terminalFontName) }
    }

    @Published var terminalFontSize: Double {
        didSet {
            let clamped = min(max(terminalFontSize, Self.terminalFontSizeRange.lowerBound),
                              Self.terminalFontSizeRange.upperBound)
            if clamped != terminalFontSize {
                terminalFontSize = clamped
            } else {
                defaults.set(terminalFontSize, forKey: Key.terminalFontSize)
            }
        }
    }

    @Published var sidebarFontSize: Double {
        didSet {
            let clamped = min(max(sidebarFontSize, Self.sidebarFontSizeRange.lowerBound),
                              Self.sidebarFontSizeRange.upperBound)
            if clamped != sidebarFontSize {
                sidebarFontSize = clamped
            } else {
                defaults.set(sidebarFontSize, forKey: Key.sidebarFontSize)
            }
        }
    }

    @Published var sidebarWidth: Double {
        didSet {
            let clamped = min(max(sidebarWidth, Self.sidebarWidthRange.lowerBound),
                              Self.sidebarWidthRange.upperBound)
            if clamped != sidebarWidth {
                sidebarWidth = clamped
            } else {
                defaults.set(sidebarWidth, forKey: Key.sidebarWidth)
            }
        }
    }

    /// Lines of normal-buffer history each terminal pane keeps.
    @Published var scrollbackLines: Int {
        didSet {
            let clamped = min(max(scrollbackLines, Self.scrollbackLinesRange.lowerBound),
                              Self.scrollbackLinesRange.upperBound)
            if clamped != scrollbackLines {
                scrollbackLines = clamped
            } else {
                defaults.set(scrollbackLines, forKey: Key.scrollbackLines)
            }
        }
    }

    @Published private(set) var ansiColors: [UInt32]

    @Published var newTerminalPlacement: NewTerminalPlacement {
        didSet {
            defaults.set(newTerminalPlacement.rawValue, forKey: Key.newTerminalPlacement)
        }
    }

    @Published var quitBehavior: QuitBehavior {
        didSet {
            defaults.set(quitBehavior.rawValue, forKey: Key.quitBehavior)
        }
    }

    /// Saves each pane's scrollback so it comes back after quit, update or
    /// crash. Turning it off deletes what was saved.
    @Published var persistsScrollback: Bool {
        didSet { defaults.set(persistsScrollback, forKey: Key.persistsScrollback) }
    }

    @Published var themeID: MTermThemeID {
        didSet {
            defaults.set(themeID.rawValue, forKey: Key.themeID)
            MTermTheme.current = themeID.palette
        }
    }

    /// Voice dictation (macOS 26+). Off hides the mic buttons and lets ⌘E through.
    @Published var voiceEnabled: Bool {
        didSet { defaults.set(voiceEnabled, forKey: Key.voiceEnabled) }
    }

    @Published var dictationMode: DictationShortcutMode {
        didSet { defaults.set(dictationMode.rawValue, forKey: Key.dictationMode) }
    }

    @Published var dictationSilenceStop: DictationSilenceStop {
        didSet { defaults.set(dictationSilenceStop.rawValue, forKey: Key.dictationSilenceStop) }
    }

    /// BCP 47 identifier of the dictation language, such as "vi-VN".
    @Published var dictationLocaleID: String {
        didSet { defaults.set(dictationLocaleID, forKey: Key.dictationLocaleID) }
    }

    /// Core Audio UID of the dictation microphone; nil follows the system default.
    @Published var dictationMicrophoneUID: String? {
        didSet { defaults.set(dictationMicrophoneUID, forKey: Key.dictationMicrophoneUID) }
    }

    @Published var dictationRemovesFillerWords: Bool {
        didSet { defaults.set(dictationRemovesFillerWords, forKey: Key.dictationRemovesFillerWords) }
    }

    @Published var dictationVocabulary: [DictationTerm] {
        didSet {
            let normalized = DictationTerm.normalized(dictationVocabulary)
            defaults.set(try? JSONEncoder().encode(normalized), forKey: Key.dictationVocabulary)
        }
    }

    var opensNewTerminalsInSplit: Bool { newTerminalPlacement == .newSplit }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults

        let defaultFontName = Self.defaultTerminalFont.fontName
        let storedFontName = defaults.string(forKey: Key.terminalFontName)
        terminalFontName = storedFontName.flatMap { NSFont(name: $0, size: 14) == nil ? nil : $0 }
            ?? defaultFontName

        terminalFontSize = Self.loadedSize(
            defaults.object(forKey: Key.terminalFontSize),
            fallback: Self.defaultTerminalFontSize,
            range: Self.terminalFontSizeRange)
        sidebarFontSize = Self.loadedSize(
            defaults.object(forKey: Key.sidebarFontSize),
            fallback: Self.defaultSidebarFontSize,
            range: Self.sidebarFontSizeRange)
        sidebarWidth = Self.loadedSize(
            defaults.object(forKey: Key.sidebarWidth),
            fallback: Self.defaultSidebarWidth,
            range: Self.sidebarWidthRange)
        let storedScrollback = (defaults.object(forKey: Key.scrollbackLines) as? NSNumber)?.intValue
        scrollbackLines = storedScrollback.flatMap {
            Self.scrollbackLinesRange.contains($0) ? $0 : nil
        } ?? Self.defaultScrollbackLines

        let storedPalette = defaults.array(forKey: Key.ansiColors) as? [NSNumber]
        if let storedPalette, storedPalette.count == 16 {
            ansiColors = storedPalette.map(\.uint32Value)
        } else {
            ansiColors = MTermTheme.ansiPalette
        }

        newTerminalPlacement = defaults.string(forKey: Key.newTerminalPlacement)
            .flatMap(NewTerminalPlacement.init(rawValue:))
            ?? .currentPane

        quitBehavior = defaults.string(forKey: Key.quitBehavior)
            .flatMap(QuitBehavior.init(rawValue:))
            ?? .restorePanes
        persistsScrollback = defaults.object(forKey: Key.persistsScrollback) as? Bool ?? true

        let storedTheme = defaults.string(forKey: Key.themeID)
            .flatMap(MTermThemeID.init(rawValue:)) ?? .emerald
        themeID = storedTheme
        MTermTheme.current = storedTheme.palette

        voiceEnabled = defaults.object(forKey: Key.voiceEnabled) as? Bool ?? true
        dictationMode = defaults.string(forKey: Key.dictationMode)
            .flatMap(DictationShortcutMode.init(rawValue:)) ?? .auto
        dictationSilenceStop = (defaults.object(forKey: Key.dictationSilenceStop) as? Int)
            .flatMap(DictationSilenceStop.init(rawValue:)) ?? .seconds60
        dictationLocaleID = defaults.string(forKey: Key.dictationLocaleID)
            .flatMap { $0.isEmpty ? nil : $0 } ?? Self.defaultDictationLocaleID
        dictationMicrophoneUID = defaults.string(forKey: Key.dictationMicrophoneUID)
        dictationRemovesFillerWords = defaults.object(
            forKey: Key.dictationRemovesFillerWords) as? Bool ?? true
        dictationVocabulary = defaults.data(forKey: Key.dictationVocabulary)
            .flatMap { try? JSONDecoder().decode([DictationTerm].self, from: $0) }
            .map(DictationTerm.normalized) ?? []
    }

    func terminalFont() -> NSFont {
        NSFont(name: terminalFontName, size: CGFloat(terminalFontSize))
            ?? NSFont.monospacedSystemFont(
                ofSize: CGFloat(terminalFontSize),
                weight: .regular)
    }

    func setANSIColor(_ color: UInt32, at index: Int) {
        guard ansiColors.indices.contains(index) else { return }
        ansiColors[index] = color & 0x00FF_FFFF
        defaults.set(ansiColors.map(NSNumber.init(value:)), forKey: Key.ansiColors)
    }

    func resetANSIColors() {
        ansiColors = MTermTheme.ansiPalette
        defaults.removeObject(forKey: Key.ansiColors)
    }

    func resetTypography() {
        terminalFontName = Self.defaultTerminalFont.fontName
        terminalFontSize = Self.defaultTerminalFontSize
        sidebarFontSize = Self.defaultSidebarFontSize
    }

    private static var defaultTerminalFont: NSFont {
        ["MesloLGS NF", "MesloLGS NF Regular", "MesloLGSNF-Regular"]
            .lazy
            .compactMap { NSFont(name: $0, size: defaultTerminalFontSize) }
            .first
            ?? NSFont.monospacedSystemFont(
                ofSize: defaultTerminalFontSize,
                weight: .regular)
    }

    private static func loadedSize(
        _ storedValue: Any?,
        fallback: Double,
        range: ClosedRange<Double>
    ) -> Double {
        guard let value = (storedValue as? NSNumber)?.doubleValue,
              range.contains(value) else {
            return fallback
        }
        return value
    }
}

struct TerminalFontChoice: Identifiable, Equatable {
    let id: String
    let familyName: String
}

enum TerminalFontCatalog {
    @MainActor
    static let choices: [TerminalFontChoice] = {
        var preferredByFamily: [String: (font: NSFont, score: Int)] = [:]

        let systemMonospaced = NSFont.monospacedSystemFont(ofSize: 14, weight: .regular)
        let systemFamily = systemMonospaced.familyName
            ?? systemMonospaced.displayName
            ?? "System Monospaced"
        preferredByFamily[systemFamily] = (systemMonospaced, 0)

        for fontName in NSFontManager.shared.availableFonts {
            guard let font = NSFont(name: fontName, size: 14), font.isFixedPitch else {
                continue
            }
            let traits = font.fontDescriptor.symbolicTraits
            let score = (traits.contains(.bold) ? 1 : 0)
                + (traits.contains(.italic) ? 1 : 0)
            let family = font.familyName ?? font.displayName ?? font.fontName
            if preferredByFamily[family] == nil || score < preferredByFamily[family]!.score {
                preferredByFamily[family] = (font, score)
            }
        }

        return preferredByFamily
            .map { family, value in
                TerminalFontChoice(id: value.font.fontName, familyName: family)
            }
            .sorted { $0.familyName.localizedCaseInsensitiveCompare($1.familyName) == .orderedAscending }
    }()
}

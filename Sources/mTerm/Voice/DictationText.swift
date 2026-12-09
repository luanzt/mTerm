import Foundation

/// The passes recognized text goes through before it reaches a terminal.
enum DictationText {
    /// Recognized text → terminal-ready text, or "" when nothing is left.
    static func process(
        _ raw: String,
        languageCode: String?,
        removesFillerWords: Bool,
        terms: [DictationTerm]
    ) -> String {
        var text = raw.precomposedStringWithCanonicalMapping
        if removesFillerWords {
            text = removeFillerWords(text, languageCode: languageCode)
        }
        // Terms last, so a filler removed at a sentence start cannot
        // recapitalize a lowercase term such as "pnpm".
        text = applyVocabulary(text, terms: terms)
        return terminalSafe(text)
    }

    // MARK: Terminal safety

    /// Dictation must never run a command or drive a TUI by itself: line breaks,
    /// escape sequences, and other control characters become spaces, then
    /// whitespace runs collapse and the edges are trimmed.
    static func terminalSafe(_ text: String) -> String {
        var result = ""
        result.unicodeScalars.reserveCapacity(text.unicodeScalars.count)
        var pendingSpace = false
        for scalar in text.unicodeScalars {
            let isBreak = CharacterSet.controlCharacters.contains(scalar)
                || CharacterSet.whitespacesAndNewlines.contains(scalar)
                || scalar.properties.generalCategory == .lineSeparator
                || scalar.properties.generalCategory == .paragraphSeparator
            if isBreak {
                pendingSpace = !result.isEmpty
                continue
            }
            if pendingSpace {
                result.unicodeScalars.append(" ")
                pendingSpace = false
            }
            result.unicodeScalars.append(scalar)
        }
        return result
    }

    // MARK: Spacing

    private static let noSpaceBefore = Set(",.;:!?%\u{3002}\u{FF0C}\u{3001}\u{FF01}\u{FF1F}\u{FF1B}\u{FF1A}\u{FF09})]}\u{201D}\u{2019}\u{00BB}")
    private static let noSpaceAfter = Set("([{\u{FF08}\u{300A}\u{300C}\u{300E}\u{201C}\u{2018}\u{00AB}\u{201E}")

    /// Chinese and Japanese neither space words nor follow full-width punctuation
    /// with a space; Korean and Vietnamese space like Latin text.
    private static func isUnspacedScript(_ character: Character) -> Bool {
        character.unicodeScalars.contains { scalar in
            switch scalar.value {
            case 0x3000...0x30FF, 0x3400...0x4DBF, 0x4E00...0x9FFF,
                 0xF900...0xFAFF, 0xFF00...0xFFEF, 0x20000...0x2FFFF:
                true
            default:
                false
            }
        }
    }

    /// The space dictated `next` needs after the previously landed text. A
    /// terminal's input line cannot be read back, so the session's last landed
    /// text stands in for it; the first phrase of a session gets none.
    static func separator(after previous: String, before next: String) -> String {
        guard let last = previous.last, let first = next.first,
              !last.isWhitespace, !first.isWhitespace,
              !isUnspacedScript(last), !isUnspacedScript(first),
              !noSpaceBefore.contains(first), !noSpaceAfter.contains(last) else {
            return ""
        }
        return " "
    }

    // MARK: Filler words

    /// Sounds people make while thinking. Never words with meaning: Vietnamese
    /// "ừ", "ờ", "à" and "ơ" alone are answers or exclamations, so only their
    /// drawn-out or humming forms are fillers.
    private static let fillersByLanguage: [String: String] = [
        "en": "u+m+|u+h+m*|er|e+r+m+|h+m+|m{3,}",
        "vi": "\u{1EEB}+m+|\u{01B0}+m+|\u{1EDD}+m+|h\u{1EEB}+m+|\u{1EEB}{2,}m*|\u{1EDD}{2,}|\u{01A1}{2,}|u+m+|h+m+|m{3,}",
    ]
    /// For other languages: English sounds that are no word elsewhere.
    private static let languageNeutralFillers = "u+h+m*|u+m{2,}|e+r+m+|h+m+|m{3,}"
    private static let wordCharacter = #"[\p{L}\p{N}\p{M}_/'\u2019\-]"#
    private static var fillerRegexCache: [String: NSRegularExpression] = [:]
    private static let fillerCacheLock = NSLock()

    private static func fillerRegex(languageCode: String?) -> NSRegularExpression {
        let fillers = languageCode.flatMap { fillersByLanguage[$0] } ?? languageNeutralFillers
        fillerCacheLock.lock()
        defer { fillerCacheLock.unlock() }
        if let cached = fillerRegexCache[fillers] { return cached }
        // A filler stands alone (nothing joins it to a word, and "hm?" is a
        // question so it stays); the comma or ellipsis after it goes with it.
        let pattern = "(?<!\(wordCharacter)|\(wordCharacter)\\.)(\(fillers))"
            + "(?!\(wordCharacter)|\\.\(wordCharacter))(?![ \\t]*[?\\uFF1F!\\uFF01])"
            + #"(?:\s*(?:[,\uFF0C\u3001\u2026]|\.{3}))?\s*"#
        let regex = try! NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
        fillerRegexCache[fillers] = regex
        return regex
    }

    private static let softPunctuationBeforeEnd = try! NSRegularExpression(
        pattern: #"[\s,\uFF0C\u3001]+([.!?\u3002\uFF01\uFF1F])"#)
    private static let trailingSoftPunctuation = try! NSRegularExpression(
        pattern: #"[\s,\uFF0C\u3001]+$"#)

    /// Drops standalone filler sounds and the pause punctuation after them.
    static func removeFillerWords(_ text: String, languageCode: String?) -> String {
        let regex = fillerRegex(languageCode: languageCode)
        let source = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: source.length))
        guard !matches.isEmpty else { return text }
        let hasLowercase = text != text.uppercased()
        let result = NSMutableString(string: text)
        var removedCapitalizedLead = false
        for match in matches.reversed() {
            let filler = source.substring(with: match.range(at: 1))
            // In mixed-case text an all-caps "UM" or "HMM" is more likely an
            // acronym or a name than a sound.
            if hasLowercase, filler.count > 1, filler == filler.uppercased(),
               filler != filler.lowercased() {
                continue
            }
            if match.range.location == 0, filler.first?.isUppercase == true {
                removedCapitalizedLead = true
            }
            result.replaceCharacters(in: match.range, with: "")
        }
        var cleaned = result as String
        cleaned = softPunctuationBeforeEnd.stringByReplacingMatches(
            in: cleaned, range: NSRange(location: 0, length: (cleaned as NSString).length),
            withTemplate: "$1")
        cleaned = trailingSoftPunctuation.stringByReplacingMatches(
            in: cleaned, range: NSRange(location: 0, length: (cleaned as NSString).length),
            withTemplate: "")
        if removedCapitalizedLead, let first = cleaned.first, first.isLowercase {
            cleaned = first.uppercased() + cleaned.dropFirst()
        }
        return cleaned
    }

    // MARK: Vocabulary

    /// Respells each term its own way, also where the recognizer heard its
    /// `heardAs` alias. Longer phrases win over shorter ones they contain.
    static func applyVocabulary(_ text: String, terms: [DictationTerm]) -> String {
        guard !terms.isEmpty else { return text }
        var replacements: [(phrase: String, term: String)] = []
        for entry in terms where !entry.term.isEmpty {
            replacements.append((entry.term, entry.term))
            if !entry.heardAs.isEmpty {
                replacements.append((entry.heardAs, entry.term))
            }
        }
        replacements.sort { $0.phrase.count > $1.phrase.count }
        var result = text
        for (phrase, term) in replacements {
            let words = phrase.precomposedStringWithCanonicalMapping
                .split(whereSeparator: \.isWhitespace)
                .map { NSRegularExpression.escapedPattern(for: String($0)) }
            guard !words.isEmpty,
                  let regex = try? NSRegularExpression(
                    pattern: #"(?<![\p{L}\p{N}\p{M}_])"# + words.joined(separator: #"\s+"#)
                        + #"(?![\p{L}\p{N}\p{M}_])"#,
                    options: [.caseInsensitive]) else { continue }
            result = regex.stringByReplacingMatches(
                in: result,
                range: NSRange(location: 0, length: (result as NSString).length),
                withTemplate: NSRegularExpression.escapedTemplate(for: term))
        }
        return result
    }

    // MARK: Retry overlap

    /// A retry transcribes the whole kept recording again. When the words that
    /// already landed are its beginning, only the rest is new.
    static func remainder(of retried: String, after landed: String) -> String {
        let landedWords = landed.split(whereSeparator: \.isWhitespace)
            .map(normalizedWord).filter { !$0.isEmpty }
        guard !landedWords.isEmpty else { return retried }
        var matched = 0
        var index = retried.startIndex
        while index < retried.endIndex, matched < landedWords.count {
            guard let wordStart = retried[index...].firstIndex(where: { !$0.isWhitespace }) else { break }
            let wordEnd = retried[wordStart...].firstIndex(where: \.isWhitespace) ?? retried.endIndex
            let word = normalizedWord(retried[wordStart..<wordEnd])
            index = wordEnd
            if word.isEmpty { continue }
            guard word == landedWords[matched] else { return retried }
            matched += 1
        }
        guard matched == landedWords.count else { return retried }
        return retried[index...].trimmingCharacters(in: .whitespaces)
    }

    private static func normalizedWord<S: StringProtocol>(_ word: S) -> String {
        String(word.lowercased().unicodeScalars.filter {
            CharacterSet.alphanumerics.contains($0)
        }.map(Character.init))
    }
}

import Foundation
import SwiftTerm

/// Emulator state the owner of a view tracks through `TerminalDelegate`.
/// SwiftTerm also exposes cursor visibility directly (`Terminal.cursorHidden`);
/// either source hides the cursor in the snapshot.
public struct TerminalSnapshotState: Equatable, Sendable {
    public var isCursorHidden: Bool

    public init(isCursorHidden: Bool = false) {
        self.isCursorHidden = isCursorHidden
    }
}

/// Turns an emulator into bytes that rebuild the same screen when fed to a
/// freshly reset emulator of the same grid. The helper uses it for attach
/// replies, mTerm for detach snapshots.
public protocol TerminalSnapshotSerializer: Sendable {
    func snapshot(of terminal: Terminal, state: TerminalSnapshotState) -> [UInt8]
}

/// Default serializer: `TerminalScreenSerializer.live` with every mode a
/// reattached Mac pane needs (`.full`), small enough for one data frame.
public struct ANSISnapshotSerializer: TerminalSnapshotSerializer {
    public var maxScrollbackLines: Int
    public var maxBytes: Int

    public init(maxScrollbackLines: Int = 10_000, maxBytes: Int = SessionHostProtocol.maxSnapshotBytes) {
        self.maxScrollbackLines = maxScrollbackLines
        self.maxBytes = maxBytes
    }

    public func snapshot(of terminal: Terminal, state: TerminalSnapshotState) -> [UInt8] {
        TerminalScreenSerializer.live(
            terminal,
            isCursorHidden: state.isCursorHidden,
            maxScrollbackLines: maxScrollbackLines,
            maxBytes: maxBytes,
            options: .full)
    }
}

/// What a live snapshot restores beyond lines, cursor, scroll region,
/// DECCKM, bracketed paste, cursor visibility and kitty keyboard flags.
public struct TerminalScreenSnapshotOptions: Equatable, Sendable {
    /// While the alternate screen is active, write the normal buffer with its
    /// attributes instead of plain text.
    public var stylesNormalBufferUnderAlternateScreen: Bool
    /// Mouse tracking mode and encoding, focus reporting, origin mode,
    /// autowrap, insert mode and application keypad.
    public var restoresExtendedModes: Bool

    public init(stylesNormalBufferUnderAlternateScreen: Bool, restoresExtendedModes: Bool) {
        self.stylesNormalBufferUnderAlternateScreen = stylesNormalBufferUnderAlternateScreen
        self.restoresExtendedModes = restoresExtendedModes
    }

    /// A Mac pane that takes the session over (helper attach, app detach).
    public static let full = TerminalScreenSnapshotOptions(
        stylesNormalBufferUnderAlternateScreen: true,
        restoresExtendedModes: true)

    /// The iPad remote's `screen` frame. Its bytes must not change: the iPad
    /// owns no mouse reporting and older clients replay exactly this shape.
    public static let remoteMirror = TerminalScreenSnapshotOptions(
        stylesNormalBufferUnderAlternateScreen: false,
        restoresExtendedModes: false)
}

/// The one ANSI screen writer behind every snapshot: the iPad `screen`
/// frame, the helper's attach reply, mTerm's detach snapshot and the cold
/// scrollback checkpoint.
///
/// Invariants the replay relies on:
/// - Rows are written at most `cols` cells wide. After a column shrink the
///   stored rows can still hold cells past the right edge; replaying those
///   would wrap stale tails into the next row (Orca #22586).
/// - Soft-wrapped rows are written without a line break so the replica keeps
///   them as one logical line.
/// - The attribute is reset before every line break so scrolling never fills
///   new rows with a leftover background color.
public enum TerminalScreenSerializer {
    private static let defaultAttribute = CharData.Null.attribute

    /// Scrollback tail + screen with SGR, then the state that lets a live
    /// program keep drawing: alternate screen, scroll region, cursor, current
    /// attribute and input modes.
    ///
    /// `normalCursor` is the normal-screen cursor when the alternate screen was
    /// entered; `?1049h` saves the same position on the replica so the
    /// program's `?1049l` returns both emulators to the same row. With
    /// `.full` it defaults to the normal buffer's own cursor.
    ///
    /// The result stays within `maxBytes` by dropping the oldest history
    /// lines (the screen itself is always written): a frame over the
    /// helper protocol's limit would cost the whole connection.
    public static func live(
        _ terminal: Terminal,
        isCursorHidden: Bool,
        normalCursor: (x: Int, y: Int)? = nil,
        maxScrollbackLines: Int,
        maxBytes: Int = .max,
        options: TerminalScreenSnapshotOptions
    ) -> [UInt8] {
        var lines = maxScrollbackLines
        var output = render(terminal, isCursorHidden: isCursorHidden, normalCursor: normalCursor,
                            maxScrollbackLines: lines, options: options)
        while output.count > maxBytes, lines > 0 {
            // Shrink in proportion, with margin, and always by at least a line.
            let scaled = Int(Double(lines) * Double(maxBytes) / Double(output.count) * 0.9)
            lines = min(lines - 1, max(scaled, 0))
            output = render(terminal, isCursorHidden: isCursorHidden, normalCursor: normalCursor,
                            maxScrollbackLines: lines, options: options)
        }
        return output
    }

    private static func render(
        _ terminal: Terminal,
        isCursorHidden: Bool,
        normalCursor: (x: Int, y: Int)?,
        maxScrollbackLines: Int,
        options: TerminalScreenSnapshotOptions
    ) -> [UInt8] {
        var writer = Writer(terminal: terminal)
        if terminal.isCurrentBufferAlternate {
            let cursor: (x: Int, y: Int)?
            if options.stylesNormalBufferUnderAlternateScreen {
                writer.writeLines(lines(of: terminal.normalBuffer, in: terminal, maxScrollbackLines: maxScrollbackLines))
                cursor = normalCursor ?? (terminal.normalBuffer.x, terminal.normalBuffer.y)
            } else {
                writer.writePlainNormalBuffer(maxScrollbackLines: maxScrollbackLines)
                cursor = normalCursor
            }
            if let cursor {
                let row = min(max(cursor.y, 0), terminal.rows - 1)
                let column = min(max(cursor.x, 0), terminal.cols - 1)
                writer.output += "\u{1B}[\(row + 1);\(column + 1)H"
            }
            // Saves that cursor and switches to the cleared alternate screen.
            writer.output += "\u{1B}[?1049h\u{1B}[H"
            writer.writeLines((0..<terminal.rows).compactMap { terminal.getLine(row: $0) })
        } else {
            writer.writeLines(lines(of: terminal.buffer, in: terminal, maxScrollbackLines: maxScrollbackLines))
        }
        writer.writeState(
            isCursorHidden: isCursorHidden || (options.restoresExtendedModes && terminal.cursorHidden),
            extendedModes: options.restoresExtendedModes)
        return Array(writer.output.utf8)
    }

    /// Cold-restore checkpoint: the normal buffer only (scrollback tail +
    /// screen, SGR, soft wraps), never the cursor, modes or the alternate
    /// screen, because the program that set them is gone when the checkpoint
    /// is replayed. Trailing blank rows are dropped so the fresh shell starts
    /// below the last content row instead of wherever the dead program left
    /// its cursor. At most `maxLines` lines are kept; the normal buffer keeps
    /// its attributes while the alternate screen is active. Returns nil when
    /// there is nothing worth restoring.
    public static func checkpoint(_ terminal: Terminal, maxLines: Int) -> (ansi: [UInt8], lineCount: Int)? {
        let limit = max(maxLines, 1)
        var writer = Writer(terminal: terminal)
        var lines = lines(of: terminal.normalBuffer, in: terminal, maxScrollbackLines: limit)
        while let last = lines.last, writer.isBlank(last) {
            lines.removeLast()
        }
        let kept = Array(lines.suffix(limit))
        guard !kept.isEmpty else { return nil }
        writer.writeLines(kept)
        return (Array(writer.output.utf8), kept.count)
    }

    /// Scrollback tail plus the screen of `buffer`, oldest first. The screen
    /// is always the last `rows` lines of the buffer.
    private static func lines(of buffer: Buffer, in terminal: Terminal, maxScrollbackLines: Int) -> [BufferLine] {
        let first = buffer.totalLinesTrimmed
        var end = first
        while buffer.getScrollInvariantLine(row: end) != nil {
            end += 1
        }
        let start = max(first, end - terminal.rows - maxScrollbackLines)
        return (start..<end).compactMap { buffer.getScrollInvariantLine(row: $0) }
    }

    private struct Writer {
        let terminal: Terminal
        var output = ""
        /// Attribute most recently emitted; nil means the SGR default.
        private var current: Attribute?

        init(terminal: Terminal) {
            self.terminal = terminal
        }

        /// Plain normal-buffer text (`.remoteMirror` under the alternate screen).
        mutating func writePlainNormalBuffer(maxScrollbackLines: Int) {
            let text = String(decoding: terminal.getBufferAsData(kind: .normal), as: UTF8.self)
            var lines = text.split(separator: "\n", omittingEmptySubsequences: false)
            if lines.last?.isEmpty == true {
                lines.removeLast()
            }
            output += lines.suffix(maxScrollbackLines + terminal.rows)
                .map { String($0.prefix(terminal.cols)) }
                .joined(separator: "\r\n")
        }

        /// A row with nothing visible: only empty or space cells in the
        /// default attribute.
        func isBlank(_ line: BufferLine) -> Bool {
            let limit = min(line.count, terminal.cols)
            for column in 0..<limit where line.hasContent(index: column) {
                let cell = line[column]
                guard cell.attribute == TerminalScreenSerializer.defaultAttribute else { return false }
                let character = terminal.getCharacter(for: cell)
                if character != " " && character != "\u{0}" { return false }
            }
            return true
        }

        mutating func writeLines(_ lines: [BufferLine]) {
            let cols = terminal.cols
            for (index, line) in lines.enumerated() {
                let filled = writeCells(of: line, cols: cols)
                guard index < lines.count - 1 else { break }
                let continues = lines[index + 1].isWrapped && filled == cols
                if !continues {
                    resetAttribute()
                    output += "\r\n"
                }
            }
            resetAttribute()
        }

        /// Returns the number of columns written.
        private mutating func writeCells(of line: BufferLine, cols: Int) -> Int {
            let limit = min(line.count, cols)
            var last = limit - 1
            while last >= 0 && !line.hasContent(index: last) {
                last -= 1
            }
            var column = 0
            while column <= last {
                let cell = line[column]
                let width = Int(cell.width)
                if width == 0 {
                    // Trailing half of a wide glyph; the glyph covered it.
                    column += 1
                    continue
                }
                setAttribute(cell.attribute)
                if width > 1 && column + width > cols {
                    // A wide glyph cut by the right edge cannot be replayed.
                    output += " "
                    column += 1
                    continue
                }
                let character = terminal.getCharacter(for: cell)
                output.append(character == "\u{0}" ? " " : character)
                column += width
            }
            return column
        }

        mutating func writeState(isCursorHidden: Bool, extendedModes: Bool) {
            let buffer = terminal.buffer
            if buffer.scrollTop != 0 || buffer.scrollBottom != terminal.rows - 1 {
                output += "\u{1B}[\(buffer.scrollTop + 1);\(buffer.scrollBottom + 1)r"
            }
            var row = min(max(buffer.y, 0), terminal.rows - 1)
            let column = min(max(buffer.x, 0), terminal.cols - 1)
            if extendedModes && terminal.originMode {
                // Cursor addressing becomes relative to the scroll region.
                output += "\u{1B}[?6h"
                row = max(row - buffer.scrollTop, 0)
            }
            output += "\u{1B}[\(row + 1);\(column + 1)H"
            setAttribute(terminal.currentAttribute)
            if terminal.applicationCursor {
                output += "\u{1B}[?1h"
            }
            if terminal.bracketedPasteMode {
                output += "\u{1B}[?2004h"
            }
            if isCursorHidden {
                output += "\u{1B}[?25l"
            }
            let keyboardFlags = terminal.keyboardEnhancementFlags.rawValue
            if keyboardFlags != 0 {
                // Push (not set) so the application's eventual pop restores
                // the legacy encoding on the replica as well.
                output += "\u{1B}[>\(keyboardFlags)u"
            }
            if extendedModes {
                writeExtendedModes()
            }
        }

        private mutating func writeExtendedModes() {
            if !terminal.wraparound {
                output += "\u{1B}[?7l"
            }
            if terminal.insertMode {
                output += "\u{1B}[4h"
            }
            if terminal.applicationKeypad {
                output += "\u{1B}="
            }
            if terminal.sendFocus {
                output += "\u{1B}[?1004h"
            }
            switch terminal.mouseMode {
            case .off: break
            case .x10: output += "\u{1B}[?9h"
            case .vt200: output += "\u{1B}[?1000h"
            case .buttonEventTracking: output += "\u{1B}[?1002h"
            case .anyEvent: output += "\u{1B}[?1003h"
            }
            switch terminal.mouseProtocol {
            case .x10: break
            case .utf8: output += "\u{1B}[?1005h"
            case .sgr: output += "\u{1B}[?1006h"
            case .urxvt: output += "\u{1B}[?1015h"
            case .sgrPixel: output += "\u{1B}[?1016h"
            }
        }

        private mutating func resetAttribute() {
            guard current != nil else { return }
            output += "\u{1B}[0m"
            current = nil
        }

        private mutating func setAttribute(_ attribute: Attribute) {
            if attribute == TerminalScreenSerializer.defaultAttribute {
                resetAttribute()
                return
            }
            guard attribute != current else { return }
            output += "\u{1B}[\(Self.sgr(attribute))m"
            current = attribute
        }

        static func sgr(_ attribute: Attribute) -> String {
            var parameters = ["0"]
            let style = attribute.style
            if style.contains(.bold) { parameters.append("1") }
            if style.contains(.dim) { parameters.append("2") }
            if style.contains(.italic) { parameters.append("3") }
            if style.contains(.underline) {
                switch attribute.underlineStyle {
                case .none, .single: parameters.append("4")
                case .double: parameters.append("4:2")
                case .curly: parameters.append("4:3")
                case .dotted: parameters.append("4:4")
                case .dashed: parameters.append("4:5")
                }
            }
            if style.contains(.blink) { parameters.append("5") }
            if style.contains(.inverse) { parameters.append("7") }
            if style.contains(.invisible) { parameters.append("8") }
            if style.contains(.crossedOut) { parameters.append("9") }
            parameters += color(attribute.fg, base: 30, brightBase: 90, extended: 38)
            parameters += color(attribute.bg, base: 40, brightBase: 100, extended: 48)
            if let underline = attribute.underlineColor {
                parameters += color(underline, base: nil, brightBase: nil, extended: 58)
            }
            return parameters.joined(separator: ";")
        }

        private static func color(_ color: Attribute.Color, base: Int?, brightBase: Int?, extended: Int) -> [String] {
            switch color {
            case .ansi256(let code):
                if let base, code < 8 { return [String(base + Int(code))] }
                if let brightBase, code < 16 { return [String(brightBase + Int(code) - 8)] }
                return [String(extended), "5", String(code)]
            case .trueColor(let red, let green, let blue):
                return [String(extended), "2", String(red), String(green), String(blue)]
            case .defaultColor, .defaultInvertedColor:
                return []
            }
        }
    }
}

import SwiftTerm
import XCTest
@testable import MTermSessionHost

/// A `.full` snapshot is correct when a reattached pane's fresh emulator
/// behaves like the source: same styled history under a TUI, same input
/// modes (so mouse clicks and focus reports keep working in vim/htop), and
/// the same cursor under origin mode.
final class ScreenSerializerTests: XCTestCase {
    private let delegate = SilentTerminalDelegate()

    private func makeTerminal(cols: Int = 40, rows: Int = 10) -> Terminal {
        Terminal(delegate: delegate, options: TerminalOptions(cols: cols, rows: rows, scrollback: 500))
    }

    private func replay(_ source: Terminal) -> Terminal {
        let replica = makeTerminal(cols: source.cols, rows: source.rows)
        replica.feed(byteArray: ANSISnapshotSerializer().snapshot(of: source, state: TerminalSnapshotState()))
        return replica
    }

    private func firstCell(of buffer: Buffer, startingWith prefix: String) -> CharData? {
        var row = buffer.totalLinesTrimmed
        while let line = buffer.getScrollInvariantLine(row: row) {
            if line.translateToString(trimRight: true).hasPrefix(prefix) { return line[0] }
            row += 1
        }
        return nil
    }

    func testInputModesSurviveTheHandover() {
        let source = makeTerminal()
        source.feed(text: "$ htop\r\n")
        source.feed(text: "\u{1B}[?1002h\u{1B}[?1006h\u{1B}[?1004h\u{1B}=\u{1B}[4h\u{1B}[?7l\u{1B}[?25l")

        let replica = replay(source)

        XCTAssertEqual(replica.mouseMode, .buttonEventTracking)
        XCTAssertEqual(replica.mouseProtocol, .sgr)
        XCTAssertTrue(replica.sendFocus)
        XCTAssertTrue(replica.applicationKeypad)
        XCTAssertTrue(replica.insertMode)
        XCTAssertFalse(replica.wraparound)
        XCTAssertTrue(replica.cursorHidden, "cursor visibility comes from the emulator itself")
    }

    func testDefaultModesWriteNothingExtra() {
        let source = makeTerminal()
        source.feed(text: "$ ls\r\nfile\r\n$ ")
        let text = String(decoding: ANSISnapshotSerializer().snapshot(of: source, state: TerminalSnapshotState()),
                          as: UTF8.self)
        for sequence in ["?1000h", "?1002h", "?1003h", "?1004h", "?1006h", "?7l", "[4h", "\u{1B}=", "?6h", "?25l"] {
            XCTAssertFalse(text.contains(sequence), sequence)
        }
    }

    func testOriginModeKeepsTheCursorOnTheSameScreenRow() {
        let source = makeTerminal(rows: 12)
        source.feed(text: "\u{1B}[3;10r\u{1B}[?6h\u{1B}[4;6Hx")

        let replica = replay(source)

        XCTAssertTrue(replica.originMode)
        XCTAssertEqual(replica.buffer.y, source.buffer.y)
        XCTAssertEqual(replica.buffer.x, source.buffer.x)
        XCTAssertEqual(replica.buffer.scrollTop, 2)
        XCTAssertEqual(replica.buffer.scrollBottom, 9)
    }

    func testNormalBufferKeepsItsColorsUnderTheAlternateScreen() throws {
        let source = makeTerminal()
        source.feed(text: "\u{1B}[1;31mred history\u{1B}[0m\r\n$ vim notes\r\n")
        source.feed(text: "\u{1B}[?1049h\u{1B}[HALT SCREEN")

        let replica = replay(source)

        XCTAssertTrue(replica.isCurrentBufferAlternate)
        let red = try XCTUnwrap(firstCell(of: replica.normalBuffer, startingWith: "red history"))
        XCTAssertEqual(red.attribute.fg, .ansi256(code: 1))
        XCTAssertTrue(red.attribute.style.contains(.bold))
        XCTAssertEqual(lines(of: replica).first, "ALT SCREEN")

        // Leaving the TUI returns both emulators to the same normal row.
        source.feed(text: "\u{1B}[?1049l")
        replica.feed(text: "\u{1B}[?1049l")
        XCTAssertEqual(replica.buffer.y, source.buffer.y)
        XCTAssertEqual(replica.buffer.x, source.buffer.x)
    }

    func testCheckpointKeepsNormalBufferColorsUnderTheAlternateScreen() throws {
        let source = makeTerminal()
        source.feed(text: "\u{1B}[32mgreen\u{1B}[0m\r\n$ less log\r\n")
        source.feed(text: "\u{1B}[?1049h\u{1B}[HPAGER")

        let checkpoint = try XCTUnwrap(TerminalScreenSerializer.checkpoint(source, maxLines: 500))
        let text = String(decoding: checkpoint.ansi, as: UTF8.self)

        XCTAssertEqual(checkpoint.lineCount, 2)
        XCTAssertFalse(text.contains("PAGER"))
        XCTAssertFalse(text.contains("\u{1B}[?1049h"))
        XCTAssertTrue(text.contains("\u{1B}[0;32mgreen"), text)
    }
}

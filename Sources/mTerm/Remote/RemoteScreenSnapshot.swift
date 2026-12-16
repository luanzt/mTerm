import Foundation
import MTermSessionHost
import SwiftTerm

/// mTerm's entry points into the shared `TerminalScreenSerializer`
/// (MTermSessionHost): the remote client's `screen` frame, the detach
/// snapshot handed to the session helper, and the cold-restore checkpoint.
/// Every live snapshot comes from that one writer.
enum RemoteScreenSnapshot {
    static let maxScrollbackLines = 3_000

    /// The iPad `screen` frame. Its bytes are unchanged from earlier releases
    /// (`.remoteMirror`): the normal buffer is plain text under an active
    /// alternate screen and mouse/focus modes stay with the Mac.
    ///
    /// `normalCursor` is the normal-screen cursor saved when the alternate
    /// screen was entered; `?1049h` must save the same position on the client
    /// so the program's `?1049l` returns both emulators to the same row.
    static func capture(
        _ terminal: Terminal,
        isCursorHidden: Bool,
        normalCursor: (x: Int, y: Int)? = nil,
        maxScrollbackLines: Int = Self.maxScrollbackLines
    ) -> Data {
        Data(TerminalScreenSerializer.live(
            terminal,
            isCursorHidden: isCursorHidden,
            normalCursor: normalCursor,
            maxScrollbackLines: maxScrollbackLines,
            options: .remoteMirror))
    }

    /// The screen a reattached Mac pane needs (`.full`): styled history under
    /// an alternate screen plus mouse, focus, origin, autowrap, insert and
    /// keypad modes. Sent to the session helper when a pane detaches, so it
    /// is kept under the helper protocol's frame limit.
    static func captureForHandover(_ terminal: Terminal, maxScrollbackLines: Int) -> [UInt8] {
        TerminalScreenSerializer.live(
            terminal,
            isCursorHidden: terminal.cursorHidden,
            maxScrollbackLines: maxScrollbackLines,
            maxBytes: SessionHostProtocol.maxSnapshotBytes,
            options: .full)
    }

    /// Cold-restore checkpoint: the normal buffer with attributes (also while
    /// the alternate screen is active), never the cursor, modes or the
    /// alternate screen, trailing blank rows dropped. See
    /// `TerminalScreenSerializer.checkpoint`.
    static func captureCheckpoint(_ terminal: Terminal, maxLines: Int) -> TerminalCheckpointCapture? {
        guard let checkpoint = TerminalScreenSerializer.checkpoint(terminal, maxLines: maxLines) else {
            return nil
        }
        return TerminalCheckpointCapture(
            ansi: Data(checkpoint.ansi),
            lineCount: checkpoint.lineCount,
            cols: terminal.cols,
            rows: terminal.rows)
    }
}

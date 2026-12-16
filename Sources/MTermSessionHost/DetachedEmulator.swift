import Foundation
import SwiftTerm

/// Headless emulator that parses a session's PTY output while no client
/// holds it. It is the only query responder in that state (DA, CPR, …), and
/// it records what the app needs to know on reattach.
final class DetachedEmulator: TerminalDelegate {
    private(set) var terminal: Terminal!
    private(set) var metadata: DetachedMetadata
    private(set) var isCursorHidden = false
    private var suppressesReplies = false
    private let reply: ([UInt8]) -> Void

    static let shellIntegrationCode = 633
    static let notifyCode = 777
    static let osc9Code = 9

    init(cols: Int, rows: Int, scrollback: Int, title: String?, reply: @escaping ([UInt8]) -> Void) {
        self.metadata = DetachedMetadata(title: title)
        self.reply = reply
        terminal = Terminal(delegate: self, options: TerminalOptions(
            cols: max(cols, 2), rows: max(rows, 1), scrollback: scrollback))
        terminal.registerOscHandler(code: Self.shellIntegrationCode) { [weak self] payload in
            guard let marker = Self.parseShellIntegration(payload) else { return }
            self?.metadata.shellState = marker.state
            if let directory = marker.workingDirectory {
                self?.metadata.currentDirectory = directory
            }
        }
        terminal.registerOscHandler(code: Self.notifyCode) { [weak self] payload in
            guard let text = Self.printable(payload), text.hasPrefix("notify;") else { return }
            self?.metadata.notifyWhileDetached = true
            self?.metadata.lastNotifyPayload = text
        }
        terminal.registerOscHandler(code: Self.osc9Code) { [weak self] payload in
            guard let text = Self.printable(payload), !text.hasPrefix("4;") else { return }
            self?.metadata.osc9WhileDetached = true
            self?.metadata.lastOSC9Payload = text
        }
    }

    /// Replays a snapshot or checkpoint. Replies it would trigger are dropped
    /// and it does not count as activity while detached.
    func seed(_ bytes: [UInt8]) {
        guard !bytes.isEmpty else { return }
        let title = metadata.title
        suppressesReplies = true
        terminal.feed(byteArray: bytes)
        suppressesReplies = false
        metadata = DetachedMetadata(title: title ?? metadata.title)
    }

    /// The foreground state the detaching client last saw; a marker that
    /// arrives later replaces it.
    func noteShellState(_ state: ShellCommandState?) {
        guard let state, metadata.shellState == nil else { return }
        metadata.shellState = state
    }

    func feed(_ bytes: ArraySlice<UInt8>) {
        terminal.feed(buffer: bytes)
    }

    func resizeIfNeeded(cols: Int, rows: Int) {
        guard cols > 0, rows > 0, cols != terminal.cols || rows != terminal.rows else { return }
        terminal.resize(cols: max(cols, 2), rows: rows)
    }

    var snapshotState: TerminalSnapshotState {
        TerminalSnapshotState(isCursorHidden: isCursorHidden)
    }

    // MARK: TerminalDelegate

    func send(source: Terminal, data: ArraySlice<UInt8>) {
        guard !suppressesReplies else { return }
        reply(Array(data))
    }

    func setTerminalTitle(source: Terminal, title: String) {
        metadata.title = title
    }

    func bell(source: Terminal) {
        guard !suppressesReplies else { return }
        metadata.bellWhileDetached = true
    }

    func showCursor(source: Terminal) {
        isCursorHidden = false
    }

    func hideCursor(source: Terminal) {
        isCursorHidden = true
    }

    func hostCurrentDirectoryUpdated(source: Terminal) {
        metadata.currentDirectory = source.hostCurrentDirectory
    }

    // MARK: Parsing (mirrors mTerm's ShellIntegration.parse)

    static func printable(_ payload: ArraySlice<UInt8>) -> String? {
        guard payload.allSatisfy({ $0 >= 0x20 || $0 == 0x09 }) else { return nil }
        return String(bytes: payload, encoding: .utf8)
    }

    /// mTerm's OSC 633 markers: `run;<cmd>[;<encoded line>]` and
    /// `idle[;<encoded $PWD>]`.
    static func parseShellIntegration(_ payload: ArraySlice<UInt8>)
        -> (state: ShellCommandState, workingDirectory: String?)? {
        guard let text = printable(payload) else { return nil }
        let fields = text.split(separator: ";", omittingEmptySubsequences: false)
        switch fields.first {
        case "idle":
            let directory = fields.count == 2
                ? String(fields[1]).removingPercentEncoding.flatMap { $0.hasPrefix("/") ? $0 : nil }
                : nil
            return (.idle, directory)
        case "run":
            guard fields.count >= 2 else { return nil }
            let command = fields[1].trimmingCharacters(in: .whitespaces).lowercased()
            return (command.isEmpty ? .idle : .running(command: command), nil)
        default:
            return nil
        }
    }
}

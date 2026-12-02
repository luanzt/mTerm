import AppKit

/// Opens a pane's repository in Cursor through the CLI bundled in Cursor.app.
/// `--reuse-window` focuses a window that already shows the folder and
/// otherwise replaces the folder in the last active window; opening the folder
/// as a document would add a new window each time.
@MainActor
enum CursorIntegration {
    static let bundleIdentifier = "com.todesktop.230313mzl4w4u92"

    /// The running copy first, so a second installed copy never starts a
    /// parallel instance; otherwise Launch Services' pick.
    static var applicationURL: URL? {
        NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier)
            .first?.bundleURL
            ?? NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleIdentifier)
    }

    /// Opens the repository containing `directory`, or `directory` itself when
    /// it is not inside one.
    static func open(directory: String) {
        guard let applicationURL else { return }
        let process = Process()
        process.executableURL = applicationURL
            .appendingPathComponent("Contents/Resources/app/bin/cursor")
        process.arguments = ["--reuse-window", repositoryRoot(containing: directory) ?? directory]
        // Not pipes: a Cursor launched by the CLI could inherit them and keep
        // them open for its whole lifetime.
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.terminationHandler = { process in
            let status = process.terminationStatus
            guard status != 0 else { return }
            Task { @MainActor in
                let alert = NSAlert()
                alert.messageText = "Couldn't open the repository in Cursor"
                alert.informativeText = "Cursor's command-line tool exited with status \(status)."
                alert.runModal()
            }
        }
        do {
            try process.run()
        } catch {
            NSAlert(error: error).runModal()
        }
    }

    /// Nearest enclosing folder with a `.git` entry (a directory, or the file
    /// a worktree or submodule uses), like `git rev-parse --show-toplevel`.
    nonisolated static func repositoryRoot(containing directory: String) -> String? {
        var path = (directory as NSString).standardizingPath
        while true {
            if FileManager.default.fileExists(atPath: (path as NSString).appendingPathComponent(".git")) {
                return path
            }
            let parent = (path as NSString).deletingLastPathComponent
            guard !parent.isEmpty, parent != path else { return nil }
            path = parent
        }
    }
}

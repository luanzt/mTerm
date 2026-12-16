import CoreGraphics
import Foundation

struct WorkspaceSnapshot: Codable, Equatable {
    static let currentSchemaVersion = 1

    var schemaVersion: Int
    var sessions: [SessionSnapshot]
    var grid: PaneGridSnapshot
    var savedGrid: PaneGridSnapshot?
    var selectedSessionID: UUID?
    var isSidebarVisible: Bool
    var sessionSequence: Int

    func validated(
        validWorkspaceIDs: Set<UUID>,
        homeDirectory: URL,
        fileManager: FileManager = .default
    ) -> WorkspaceSnapshot? {
        guard schemaVersion == Self.currentSchemaVersion else { return nil }

        var seenSessionIDs = Set<UUID>()
        var repairedSessions: [SessionSnapshot] = []
        for var session in sessions where seenSessionIDs.insert(session.id).inserted {
            if let workspaceID = session.workspaceID,
               !validWorkspaceIDs.contains(workspaceID) {
                session.workspaceID = nil
            }
            let recordedDirectory = session.workingDirectory
            if !Self.isDirectory(recordedDirectory, fileManager: fileManager) {
                session.workingDirectory = homeDirectory.path
            }
            if let activeAgent = session.activeAgent,
               TerminalSessionRestoration.command(for: activeAgent) == nil {
                session.activeAgent = nil
            }
            // Resuming in another folder would open the wrong project, so an
            // agent whose directory vanished stays a plain shell.
            if session.activeAgent != nil {
                let agentDirectory = session.agentLaunch?.workingDirectory ?? recordedDirectory
                if !Self.isDirectory(agentDirectory, fileManager: fileManager) {
                    session.activeAgent = nil
                }
            }
            if session.activeAgent == nil {
                session.agentLaunch = nil
                session.resumeHeld = nil
            }
            repairedSessions.append(session)
        }
        guard !repairedSessions.isEmpty else { return nil }

        let validSessionIDs = repairedSessions.map(\.id)
        let validSessionIDSet = Set(validSessionIDs)
        let fallbackID: UUID
        if let selectedSessionID, validSessionIDSet.contains(selectedSessionID) {
            fallbackID = selectedSessionID
        } else {
            fallbackID = validSessionIDs[0]
        }
        let repairedGrid = grid.repaired(
            validSessionIDs: validSessionIDs,
            fallbackID: fallbackID)
        let repairedSavedGrid: PaneGrid? = savedGrid.map {
            $0.repaired(validSessionIDs: validSessionIDs, fallbackID: nil)
        }.flatMap { candidate -> PaneGrid? in
            guard repairedGrid.paneIDs.count == 1,
                  candidate.paneIDs.count > 1,
                  candidate.paneIDs.contains(repairedGrid.paneIDs[0]) else {
                return nil
            }
            return candidate
        }
        let repairedSelection: UUID?
        if let selectedSessionID,
           repairedGrid.paneIDs.contains(selectedSessionID) {
            repairedSelection = selectedSessionID
        } else {
            repairedSelection = repairedGrid.paneIDs.first
        }

        return WorkspaceSnapshot(
            schemaVersion: schemaVersion,
            sessions: Self.claimingEachAgentOnce(
                repairedSessions,
                preferring: [repairedSelection].compactMap { $0 } + repairedGrid.paneIDs),
            grid: PaneGridSnapshot(repairedGrid),
            savedGrid: repairedSavedGrid.map(PaneGridSnapshot.init),
            selectedSessionID: repairedSelection,
            isSidebarVisible: isSidebarVisible,
            sessionSequence: max(sessionSequence, 0))
    }

    /// Two panes holding the same Claude conversation, Codex thread or OMP
    /// session file would both resume it. Keep one claim per locator: the
    /// selected pane, then a visible pane, then the first in sidebar order.
    private static func claimingEachAgentOnce(
        _ sessions: [SessionSnapshot],
        preferring preferredIDs: [UUID]
    ) -> [SessionSnapshot] {
        func rank(_ id: UUID) -> Int {
            preferredIDs.firstIndex(of: id) ?? preferredIDs.count
        }
        var claimant: [AgentResumeDescriptor: (id: UUID, rank: Int, order: Int)] = [:]
        for (order, session) in sessions.enumerated() {
            guard let agent = session.activeAgent else { continue }
            let candidate = (id: session.id, rank: rank(session.id), order: order)
            if let current = claimant[agent],
               (current.rank, current.order) <= (candidate.rank, candidate.order) {
                continue
            }
            claimant[agent] = candidate
        }
        return sessions.map { session in
            guard let agent = session.activeAgent, claimant[agent]?.id != session.id else {
                return session
            }
            var unclaimed = session
            unclaimed.activeAgent = nil
            unclaimed.agentLaunch = nil
            unclaimed.resumeHeld = nil
            return unclaimed
        }
    }

    private static func isDirectory(_ path: String, fileManager: FileManager) -> Bool {
        var isDirectory: ObjCBool = false
        return fileManager.fileExists(atPath: path, isDirectory: &isDirectory)
            && isDirectory.boolValue
    }
}

struct SessionSnapshot: Codable, Equatable {
    var id: UUID
    var stableTitle: String
    var workingDirectory: String
    var workspaceID: UUID?
    var createdAt: Date
    var wasManuallyRenamed: Bool
    var activeAgent: AgentResumeDescriptor?
    /// How the active agent was launched; replayed with its resume command.
    /// Optional so snapshots written before it existed still decode.
    var agentLaunch: AgentLaunchContext? = nil
    /// The pane's last on-screen size in points, preloaded into
    /// `ParkedPaneFrames` so a hidden session is parked (and its PTY sized)
    /// as it was last shown. Optional so older snapshots still decode.
    var lastVisiblePaneSize: PaneSize? = nil
    /// Read-only compatibility with v1.1.66, which held a hidden pane's
    /// resume until it was shown and wrote `true` while it was still held
    /// (never typed). A helper session reattached at that idle shell then
    /// types the resume at once. Never written now: the store leaves it nil,
    /// and nil optionals are omitted when encoding.
    var resumeHeld: Bool? = nil

    var sessionRecord: SessionRecord {
        SessionRecord(
            id: id,
            title: stableTitle,
            workingDirectory: workingDirectory,
            workspaceID: workspaceID,
            createdAt: createdAt,
            status: .running)
    }
}

/// A pane frame size in points.
struct PaneSize: Codable, Equatable {
    var width: Double
    var height: Double

    init(width: Double, height: Double) {
        self.width = width
        self.height = height
    }

    init(_ size: CGSize) {
        self.init(width: Double(size.width), height: Double(size.height))
    }

    /// Larger than any real deck, small enough that a grid derived from it
    /// stays allocatable.
    static let maximumDimension: Double = 16_384

    /// Nil for a non-finite, empty or absurdly large size from a damaged file.
    var cgSize: CGSize? {
        guard width.isFinite, height.isFinite,
              (1...Self.maximumDimension).contains(width),
              (1...Self.maximumDimension).contains(height) else { return nil }
        return CGSize(width: width, height: height)
    }
}

enum AgentResumeDescriptor: Codable, Hashable {
    case claude(sessionID: UUID)
    case codex(locator: CodexResumeLocator)
    /// OMP resumes by the session file its process holds open for writing.
    case omp(sessionFile: String)

    private enum Kind: String, Codable {
        case claude
        case codex
        case omp
    }

    private enum CodingKeys: String, CodingKey {
        case kind
        case sessionID
        case locator
        case sessionFile
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        switch try container.decode(Kind.self, forKey: .kind) {
        case .claude:
            self = .claude(sessionID: try container.decode(UUID.self, forKey: .sessionID))
        case .codex:
            self = .codex(locator: try container.decode(
                CodexResumeLocator.self,
                forKey: .locator))
        case .omp:
            self = .omp(sessionFile: try container.decode(String.self, forKey: .sessionFile))
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .claude(let sessionID):
            try container.encode(Kind.claude, forKey: .kind)
            try container.encode(sessionID, forKey: .sessionID)
        case .codex(let locator):
            try container.encode(Kind.codex, forKey: .kind)
            try container.encode(locator, forKey: .locator)
        case .omp(let sessionFile):
            try container.encode(Kind.omp, forKey: .kind)
            try container.encode(sessionFile, forKey: .sessionFile)
        }
    }
}

enum CodexResumeLocator: Codable, Hashable {
    case threadID(UUID)
    case name(String)

    private enum Kind: String, Codable {
        case threadID
        case name
    }

    private enum CodingKeys: String, CodingKey {
        case kind
        case threadID
        case name
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        switch try container.decode(Kind.self, forKey: .kind) {
        case .threadID:
            self = .threadID(try container.decode(UUID.self, forKey: .threadID))
        case .name:
            self = .name(try container.decode(String.self, forKey: .name))
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .threadID(let threadID):
            try container.encode(Kind.threadID, forKey: .kind)
            try container.encode(threadID, forKey: .threadID)
        case .name(let name):
            try container.encode(Kind.name, forKey: .kind)
            try container.encode(name, forKey: .name)
        }
    }
}

/// Launch details of a pane's active agent, recorded when shell integration
/// reported the agent starting and refined by Claude's hooks. Every value is
/// re-validated against the allowlist before it is replayed.
struct AgentLaunchContext: Codable, Equatable {
    /// The agent command the context belongs to (`claude`, `codex`, `omp`).
    var command: String
    /// The shell's directory when the agent started.
    var workingDirectory: String?
    /// Allowlisted launch flags, canonical form: `["--model", "opus"]`.
    var arguments: [String] = []
    /// Claude's live effort level, from its hooks.
    var claudeEffort: String?
    /// Claude's live permission mode, from its hooks.
    var claudePermissionMode: String?

    init(
        command: String,
        workingDirectory: String? = nil,
        arguments: [String] = [],
        claudeEffort: String? = nil,
        claudePermissionMode: String? = nil
    ) {
        self.command = command
        self.workingDirectory = workingDirectory
        self.arguments = arguments
        self.claudeEffort = claudeEffort
        self.claudePermissionMode = claudePermissionMode
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        command = try container.decode(String.self, forKey: .command)
        workingDirectory = try container.decodeIfPresent(String.self, forKey: .workingDirectory)
        arguments = try container.decodeIfPresent([String].self, forKey: .arguments) ?? []
        claudeEffort = try container.decodeIfPresent(String.self, forKey: .claudeEffort)
        claudePermissionMode = try container.decodeIfPresent(String.self, forKey: .claudePermissionMode)
    }
}

struct PaneGridSnapshot: Codable, Equatable {
    struct Column: Codable, Equatable {
        var panes: [UUID]
        var widthFraction: Double
        var rowFraction: Double
    }

    var columns: [Column]

    init(columns: [Column]) {
        self.columns = columns
    }

    init(_ grid: PaneGrid) {
        columns = grid.columns.map { column in
            Column(
                panes: column.panes,
                widthFraction: Double(column.widthFraction),
                rowFraction: Double(column.rowFraction))
        }
    }

    func repaired(
        validSessionIDs: [UUID],
        fallbackID: UUID?
    ) -> PaneGrid {
        let validIDs = Set(validSessionIDs)
        var seen = Set<UUID>()
        var repairedColumns: [GridColumn] = []

        for column in columns {
            let panes = column.panes.filter { id in
                validIDs.contains(id) && seen.insert(id).inserted
            }.prefix(2)
            guard !panes.isEmpty else { continue }

            let width = column.widthFraction.isFinite && column.widthFraction > 0
                ? column.widthFraction
                : 1
            let rawRow = column.rowFraction.isFinite ? column.rowFraction : 0.5
            repairedColumns.append(GridColumn(
                panes: Array(panes),
                widthFraction: CGFloat(width),
                rowFraction: CGFloat(min(max(rawRow, 0.2), 0.8))))
            if repairedColumns.count == PaneGrid.maxColumns { break }
        }

        guard !repairedColumns.isEmpty else {
            if let fallbackID, validIDs.contains(fallbackID) {
                return .single(fallbackID)
            }
            return PaneGrid(columns: [])
        }

        // Scale before summing so several individually finite persisted values
        // cannot overflow the accumulator and leave the restored layout at inf.
        let largestWidth = repairedColumns.map(\.widthFraction).max() ?? 1
        let scaledTotal = repairedColumns.reduce(CGFloat.zero) {
            $0 + ($1.widthFraction / largestWidth)
        }
        for index in repairedColumns.indices {
            repairedColumns[index].widthFraction =
                (repairedColumns[index].widthFraction / largestWidth) / scaledTotal
        }
        return PaneGrid(columns: repairedColumns)
    }
}

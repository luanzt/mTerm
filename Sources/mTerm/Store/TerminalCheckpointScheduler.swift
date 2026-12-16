import CryptoKit
import Foundation
import SwiftTerm

/// One cold checkpoint captured from a terminal's normal buffer.
struct TerminalCheckpointCapture: Equatable {
    var ansi: Data
    var lineCount: Int
    var cols: Int
    var rows: Int
}

/// A terminal the scheduler can checkpoint. Captures run on the main thread
/// because SwiftTerm's emulator is not thread-safe.
protocol TerminalCheckpointSource: AnyObject {
    /// True while the program is mid-frame (synchronized output); a capture
    /// then would persist a half-drawn screen.
    @MainActor var defersCheckpoint: Bool { get }
    @MainActor func captureCheckpoint(maxLines: Int) -> TerminalCheckpointCapture?
}

/// Decides when each pane's normal buffer is written to `TerminalHistoryStore`.
///
/// Triggers: the shell returning to its prompt (OSC 633 `idle`), mTerm hiding
/// or resigning active, an agent TUI starting (one `preAgent` checkpoint, then
/// frozen until the shell is idle again, because agents replay their own
/// transcript on resume), a dirty-gated timer (quiet for `quietInterval`, or
/// `maximumInterval` while output keeps streaming, and never sooner than
/// `maximumInterval` after the pane's previous checkpoint, so bursty output
/// costs at most two periodic writes a minute), and a final synchronous pass
/// at quit. A capture identical to the last one written is not written
/// again. The freeze is tracked even while saving is off, so re-enabling it
/// never checkpoints a running agent's transcript. The timer exists only
/// while some pane is dirty. Captures run one pane per main run-loop turn;
/// file I/O runs on the store's serial utility queue.
@MainActor
final class TerminalCheckpointScheduler {
    struct Timing {
        var quietInterval: TimeInterval = 2
        var maximumInterval: TimeInterval = 30
        /// After an idle marker, wait for the prompt to finish drawing so the
        /// prompt's own output does not need a second checkpoint.
        var idleSettle: TimeInterval = 0.25
        /// Retry delay while synchronized output defers a capture.
        var deferredRetry: TimeInterval = 0.1
    }

    /// Schedules `fire` after `delay` seconds and returns its cancellation.
    typealias TimerFactory = (_ delay: TimeInterval, _ fire: @escaping @MainActor () -> Void) -> () -> Void
    /// Runs `work` on a later main run-loop turn.
    typealias TurnScheduler = (_ work: @escaping @MainActor () -> Void) -> Void

    private struct Pane {
        weak var source: (any TerminalCheckpointSource)?
        let startedAt: Date
        var dirtySince: TimeInterval?
        var lastOutput: TimeInterval = 0
        /// Fixed due time (idle settle, deferred retry) that wins over the
        /// quiet/maximum rule.
        var dueAt: TimeInterval?
        var dueReason: TerminalHistoryStore.Reason = .periodic
        var isFrozen = false
        var generation = 0
        var hasCheckpoint = false
        /// When this pane was last checkpointed (or found unchanged).
        var lastCheckpointAt: TimeInterval?
        /// Digest of the last checkpoint written, to skip identical rewrites.
        var lastWrittenDigest: SHA256.Digest?
    }

    private let history: TerminalHistoryStore
    private let timing: Timing
    private let now: () -> TimeInterval
    private let wallClock: () -> Date
    private let scheduleTimer: TimerFactory
    private let scheduleTurn: TurnScheduler

    /// Lines kept per checkpoint (the scrollback setting).
    var maxLines: () -> Int
    /// Session working directory, recorded in `meta.json` for diagnostics.
    var workingDirectory: (UUID) -> String? = { _ in nil }
    var appVersion: String?

    private(set) var isEnabled: Bool
    private var isStopped = false
    private var panes: [UUID: Pane] = [:]
    private var queue: [(id: UUID, reason: TerminalHistoryStore.Reason)] = []
    private var queuedIDs: Set<UUID> = []
    private var isTurnScheduled = false
    private var cancelTimer: (() -> Void)?
    private var timerDeadline: TimeInterval?
    /// Sessions restored from the workspace snapshot whose checkpoint may
    /// still seed their first shell.
    private var restorableSessionIDs: Set<UUID> = []

    init(
        history: TerminalHistoryStore,
        isEnabled: Bool = true,
        maxLines: @escaping () -> Int,
        timing: Timing = Timing(),
        now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        wallClock: @escaping () -> Date = Date.init,
        scheduleTimer: @escaping TimerFactory = TerminalCheckpointScheduler.mainQueueTimer,
        scheduleTurn: @escaping TurnScheduler = { work in
            DispatchQueue.main.async { MainActor.assumeIsolated { work() } }
        }
    ) {
        self.history = history
        self.isEnabled = isEnabled
        self.maxLines = maxLines
        self.timing = timing
        self.now = now
        self.wallClock = wallClock
        self.scheduleTimer = scheduleTimer
        self.scheduleTurn = scheduleTurn
    }

    nonisolated static func mainQueueTimer(
        _ delay: TimeInterval,
        _ fire: @escaping @MainActor () -> Void
    ) -> () -> Void {
        let item = DispatchWorkItem { MainActor.assumeIsolated { fire() } }
        DispatchQueue.main.asyncAfter(deadline: .now() + max(delay, 0), execute: item)
        return { item.cancel() }
    }

    // MARK: Configuration

    func setEnabled(_ enabled: Bool) {
        guard enabled != isEnabled else { return }
        isEnabled = enabled
        if !enabled {
            resetPendingWork()
            history.purgeAll()
            restorableSessionIDs.removeAll()
        }
        // Whatever is on screen now has not been written.
        for id in panes.keys { forgetWrittenCheckpoint(id) }
    }

    /// Deletes every saved checkpoint. Open panes save again at their next
    /// trigger while persistence stays on.
    func clearSavedScrollback() {
        resetPendingWork()
        history.purgeAll()
        restorableSessionIDs.removeAll()
        for id in panes.keys {
            forgetWrittenCheckpoint(id)
            panes[id]?.dirtySince = nil
        }
    }

    private func forgetWrittenCheckpoint(_ id: UUID) {
        panes[id]?.hasCheckpoint = false
        panes[id]?.lastWrittenDigest = nil
        panes[id]?.lastCheckpointAt = nil
    }

    func setRestorableSessions(_ ids: Set<UUID>) {
        restorableSessionIDs = ids
    }

    // MARK: Registration

    func register(_ source: any TerminalCheckpointSource, for id: UUID) {
        panes[id] = Pane(source: source, startedAt: wallClock())
    }

    func unregister(_ id: UUID) {
        panes.removeValue(forKey: id)
        restorableSessionIDs.remove(id)
        if queuedIDs.remove(id) != nil {
            queue.removeAll { $0.id == id }
        }
        rescheduleTimer()
    }

    // MARK: Seeding

    /// The checkpoint to replay before this session's first shell starts.
    /// Only sessions restored from the snapshot qualify, and only once.
    func takeSeed(for id: UUID) -> TerminalHistoryStore.Checkpoint? {
        guard isEnabled, !isStopped,
              restorableSessionIDs.remove(id) != nil,
              let checkpoint = history.restorableCheckpoint(for: id) else { return nil }
        panes[id]?.hasCheckpoint = true
        panes[id]?.generation = checkpoint.meta.generation
        return checkpoint
    }

    /// The pane took over a live session from the session helper instead of
    /// starting a shell: it is never seeded, keeps its saved checkpoint, and
    /// stays frozen while an agent still runs so that checkpoint keeps the
    /// history from before the agent. Reads only `meta.json`.
    func paneDidReattach(_ id: UUID, agentRunning: Bool) {
        restorableSessionIDs.remove(id)
        guard panes[id] != nil else { return }
        if let meta = history.restorableMeta(for: id) {
            panes[id]?.hasCheckpoint = true
            panes[id]?.generation = meta.generation
        }
        panes[id]?.isFrozen = agentRunning
    }

    // MARK: Triggers

    /// Every PTY chunk lands here; keep it cheap.
    func noteOutput(_ id: UUID) {
        guard isEnabled, !isStopped, panes[id]?.isFrozen == false else { return }
        let time = now()
        panes[id]?.lastOutput = time
        if panes[id]?.dirtySince == nil {
            panes[id]?.dirtySince = time
        }
        if cancelTimer == nil {
            rescheduleTimer()
        }
    }

    /// OSC 633 `idle`: the shell is back at its prompt.
    func shellDidBecomeIdle(_ id: UUID) {
        guard panes[id] != nil else { return }
        panes[id]?.isFrozen = false
        guard isEnabled, !isStopped else { return }
        let time = now()
        if panes[id]?.dirtySince == nil {
            panes[id]?.dirtySince = time
        }
        panes[id]?.dueAt = time + timing.idleSettle
        panes[id]?.dueReason = .idle
        rescheduleTimer()
    }

    /// OSC 633 `run` of an agent command. Captures synchronously, before the
    /// agent's own output is parsed, then freezes the pane until idle.
    func agentDidLaunch(_ id: UUID) {
        guard panes[id] != nil else { return }
        let isActive = isEnabled && !isStopped
        if isActive, panes[id]?.isFrozen == false {
            perform(id, reason: .preAgent, honorsDeferral: false)
        }
        panes[id]?.isFrozen = true
        panes[id]?.dirtySince = nil
        panes[id]?.dueAt = nil
        if queuedIDs.remove(id) != nil {
            queue.removeAll { $0.id == id }
        }
        if isActive { rescheduleTimer() }
    }

    /// The pane's shell exited on its own; keep its last screen restorable.
    func shellDidExit(_ id: UUID) {
        guard isEnabled, !isStopped, panes[id]?.isFrozen == false else { return }
        enqueue(id, reason: .exit)
    }

    /// mTerm hid or resigned active: checkpoint every dirty pane soon.
    func checkpointDirtyPanes() {
        guard isEnabled, !isStopped else { return }
        for (id, pane) in panes where pane.dirtySince != nil && !pane.isFrozen {
            enqueue(id, reason: .background)
        }
    }

    /// Final checkpoints while mTerm quits, written before returning. Frozen
    /// agent panes keep their `preAgent` checkpoint.
    func writeFinalCheckpoints() {
        guard isEnabled, !isStopped else { return }
        resetPendingWork()
        var checkpoints: [TerminalHistoryStore.Checkpoint] = []
        for id in panes.keys.sorted(by: { $0.uuidString < $1.uuidString }) {
            guard let pane = panes[id], !pane.isFrozen,
                  pane.dirtySince != nil || !pane.hasCheckpoint,
                  let checkpoint = makeCheckpoint(id, reason: .quit) else { continue }
            checkpoints.append(checkpoint)
        }
        history.saveSynchronously(checkpoints)
        history.waitUntilIdle()
    }

    /// Stops all checkpointing (quit): output produced while processes are
    /// being terminated must not overwrite the final checkpoints.
    func stop() {
        isStopped = true
        resetPendingWork()
    }

    // MARK: Timer and turns

    private func due(_ pane: Pane) -> TimeInterval? {
        guard !pane.isFrozen, let dirtySince = pane.dirtySince else { return nil }
        if let dueAt = pane.dueAt { return dueAt }
        let due = min(pane.lastOutput + timing.quietInterval, dirtySince + timing.maximumInterval)
        guard let lastCheckpointAt = pane.lastCheckpointAt else { return due }
        return max(due, lastCheckpointAt + timing.maximumInterval)
    }

    private func rescheduleTimer() {
        let next = panes
            .filter { !queuedIDs.contains($0.key) }
            .compactMap { due($0.value) }
            .min()
        guard let next, isEnabled, !isStopped else {
            cancelTimer?()
            cancelTimer = nil
            timerDeadline = nil
            return
        }
        if cancelTimer != nil, let timerDeadline, timerDeadline <= next { return }
        cancelTimer?()
        timerDeadline = next
        cancelTimer = scheduleTimer(max(next - now(), 0)) { [weak self] in
            self?.timerFired()
        }
    }

    private func timerFired() {
        cancelTimer = nil
        timerDeadline = nil
        let time = now()
        for (id, pane) in panes.sorted(by: { $0.key.uuidString < $1.key.uuidString }) {
            guard !queuedIDs.contains(id), let due = due(pane), due <= time else { continue }
            enqueue(id, reason: pane.dueAt != nil ? pane.dueReason : .periodic)
        }
        rescheduleTimer()
    }

    private func enqueue(_ id: UUID, reason: TerminalHistoryStore.Reason) {
        guard queuedIDs.insert(id).inserted else { return }
        queue.append((id, reason))
        scheduleTurnIfNeeded()
    }

    private func scheduleTurnIfNeeded() {
        guard !isTurnScheduled, !queue.isEmpty else { return }
        isTurnScheduled = true
        scheduleTurn { [weak self] in
            self?.processNextQueued()
        }
    }

    /// One pane per run-loop turn so many dirty panes never stall the UI.
    private func processNextQueued() {
        isTurnScheduled = false
        guard isEnabled, !isStopped, !queue.isEmpty else { return }
        let next = queue.removeFirst()
        queuedIDs.remove(next.id)
        perform(next.id, reason: next.reason, honorsDeferral: true)
        rescheduleTimer()
        scheduleTurnIfNeeded()
    }

    private func perform(
        _ id: UUID,
        reason: TerminalHistoryStore.Reason,
        honorsDeferral: Bool
    ) {
        guard let pane = panes[id] else { return }
        if pane.isFrozen && reason != .preAgent { return }
        if honorsDeferral, pane.source?.defersCheckpoint == true {
            let time = now()
            panes[id]?.dirtySince = pane.dirtySince ?? time
            panes[id]?.dueAt = time + timing.deferredRetry
            panes[id]?.dueReason = reason
            return
        }
        panes[id]?.dirtySince = nil
        panes[id]?.dueAt = nil
        guard let checkpoint = makeCheckpoint(id, reason: reason) else { return }
        history.save(checkpoint)
    }

    /// Nil when there is nothing to write: no source or capture, or a
    /// capture identical to the last checkpoint written (the pane is then
    /// clean again without a write).
    private func makeCheckpoint(
        _ id: UUID,
        reason: TerminalHistoryStore.Reason
    ) -> TerminalHistoryStore.Checkpoint? {
        guard let pane = panes[id], let source = pane.source,
              let capture = source.captureCheckpoint(maxLines: maxLines()) else { return nil }
        let digest = SHA256.hash(data: capture.ansi)
        panes[id]?.dirtySince = nil
        panes[id]?.dueAt = nil
        panes[id]?.lastCheckpointAt = now()
        if pane.hasCheckpoint, digest == pane.lastWrittenDigest { return nil }
        let generation = pane.generation + 1
        panes[id]?.generation = generation
        panes[id]?.hasCheckpoint = true
        panes[id]?.lastWrittenDigest = digest
        return TerminalHistoryStore.Checkpoint(
            ansi: capture.ansi,
            meta: TerminalHistoryStore.Meta(
                schemaVersion: TerminalHistoryStore.Meta.currentSchemaVersion,
                sessionID: id,
                cols: capture.cols,
                rows: capture.rows,
                lineCount: capture.lineCount,
                cwd: workingDirectory(id),
                startedAt: pane.startedAt,
                checkpointedAt: wallClock(),
                reason: reason,
                generation: generation,
                appVersion: appVersion,
                endedAt: nil))
    }

    private func resetPendingWork() {
        queue.removeAll()
        queuedIDs.removeAll()
        cancelTimer?()
        cancelTimer = nil
        timerDeadline = nil
    }
}

/// Bytes fed into a restored pane before its new shell starts: the saved
/// normal buffer, a line break, then a dim separator naming when it was
/// restored. The fresh shell's output lands below the separator.
enum TerminalRestoreSeed {
    static func bytes(checkpoint: Data, restoredAt date: Date) -> [UInt8] {
        let stamp = date.formatted(date: .abbreviated, time: .shortened)
        var bytes = [UInt8](checkpoint)
        // Trailing blank rows were trimmed, so the last line has content.
        bytes += Array("\u{1B}[0m\r\n".utf8)
        bytes += Array("\u{1B}[2m── restored · \(stamp) ──\u{1B}[0m\r\n".utf8)
        return bytes
    }
}

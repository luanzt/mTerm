import AppKit
import AVFoundation
import Combine
import Foundation

/// A terminal pane that dictated text can land in. The requirements, not the
/// protocol, are main-actor isolated so a conforming terminal coordinator is
/// not inferred onto the main actor as a whole.
protocol DictationTerminalSink: AnyObject {
    /// Sends terminal-safe text to the pane's PTY; false when it cannot land.
    @MainActor func insertDictation(_ text: String) -> Bool
    /// Presses Return in the pane, as the user's queued Enter.
    @MainActor func submitDictationReturn()
}

/// Runtime owner of voice dictation: one session at a time, locked to the pane
/// that was focused when it started. Words land in that pane as each phrase is
/// finalized; volatile words only show in its pill.
@MainActor
final class DictationController: ObservableObject {
    struct Failure: Equatable {
        let message: String
        let canRetry: Bool
        let opensPrivacySettings: Bool
    }

    /// Ten minutes of 16 kHz audio, the most a failed session keeps for retry.
    static let maxKeptSeconds: Double = 600
    static let finishTimeout: Duration = .seconds(60)

    @Published private(set) var session = DictationSession()
    @Published private(set) var targetSessionID: UUID?
    /// Text that already landed in the target pane this session.
    @Published private(set) var landedText = ""
    /// The phrase being heard, not yet final.
    @Published private(set) var pendingText = ""
    /// Separate so only the level meter redraws at the audio buffer rate.
    let meter = DictationMeter()
    /// Download progress of the language's on-device assets while starting.
    @Published private(set) var preparingProgress: Double?
    @Published private(set) var failure: Failure?
    /// Enter was pressed while dictating: Return follows the last words.
    @Published private(set) var isSendQueued = false
    @Published private(set) var usesFallbackMicrophone = false

    private let settings: AppSettings
    private let backend: DictationBackend
    private let now: () -> TimeInterval
    private var sinks: [UUID: WeakSink] = [:]
    private var recognizer: DictationRecognizing?
    private var capture: DictationAudioCapturing?
    private var kept = KeptRecording()
    private var gesture = DictationShortcutGesture()
    private var silenceWatch: DictationSilenceWatch?
    private var silenceTimer: Timer?
    private var finishDeadline: Task<Void, Never>?
    private var textSettings = TextSettings()
    /// While retrying, final text collects here and lands once, minus what
    /// already landed before the failure.
    private var retriedText: String?

    private struct WeakSink {
        weak var sink: DictationTerminalSink?
    }

    private struct TextSettings {
        var languageCode: String?
        var removesFillerWords = true
        var terms: [DictationTerm] = []
    }

    private struct KeptRecording {
        var buffers: [AVAudioPCMBuffer] = []
        var frames: AVAudioFramePosition = 0
        var format: AVAudioFormat?
        var isComplete = true

        var canRetry: Bool { isComplete && !buffers.isEmpty }
    }

    init(
        settings: AppSettings,
        backend: DictationBackend? = nil,
        now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    ) {
        self.settings = settings
        self.backend = backend ?? SystemDictationBackend()
        self.now = now
    }

    var isSupported: Bool { backend.isSupported }

    var isAvailable: Bool { isSupported && settings.voiceEnabled }

    func isDictating(into sessionID: UUID) -> Bool {
        targetSessionID == sessionID && session.isActive
    }

    // MARK: Terminal registry

    func register(_ sink: DictationTerminalSink, for sessionID: UUID) {
        sinks[sessionID] = WeakSink(sink: sink)
    }

    func unregister(_ sink: DictationTerminalSink, for sessionID: UUID) {
        guard sinks[sessionID]?.sink === sink else { return }
        sinks[sessionID] = nil
        if targetSessionID == sessionID { cancel() }
    }

    // MARK: Commands

    /// The mic button and the menu item: start in the pane, or stop.
    func toggle(in sessionID: UUID) {
        if session.isUnderway {
            stop()
        } else {
            start(in: sessionID)
        }
    }

    func start(in sessionID: UUID) {
        // A failed session is replaced; its audio was already torn down.
        guard isAvailable, sinks[sessionID]?.sink != nil, session.apply(.start) else { return }
        targetSessionID = sessionID
        landedText = ""
        pendingText = ""
        failure = nil
        isSendQueued = false
        usesFallbackMicrophone = false
        preparingProgress = nil
        retriedText = nil
        kept = KeptRecording()
        textSettings = TextSettings(
            languageCode: Locale(identifier: settings.dictationLocaleID).language.languageCode?.identifier,
            removesFillerWords: settings.dictationRemovesFillerWords,
            terms: DictationTerm.normalized(settings.dictationVocabulary))
        let run = session.run
        Task { await bringUp(run: run) }
    }

    /// Finish: stop listening and land the last words.
    func stop() {
        let wasListening = session.phase == .listening
        guard session.apply(.stop) else { return }
        // A stop while starting finishes once the recognizer is up.
        if wasListening {
            let run = session.run
            Task { await finish(run: run) }
        }
    }

    /// Drop the session. Words that already landed stay; words in flight never land.
    func cancel() {
        guard session.phase != .idle else { return }
        let recognizer = recognizer
        tearDownAudio()
        session.apply(.cancel)
        resetToIdle()
        Task { await recognizer?.cancel() }
    }

    /// Transcribe a failed session's kept recording again into the same pane.
    func retry() {
        guard kept.canRetry, let format = kept.format, session.apply(.retry) else { return }
        failure = nil
        retriedText = ""
        let run = session.run
        let buffers = kept.buffers
        Task {
            do {
                let recognizer = try await makeRecognizer(run: run)
                guard session.run == run else {
                    await recognizer.cancel()
                    return
                }
                guard recognizer.audioFormat == format else {
                    await recognizer.cancel()
                    throw DictationFailure.retryFormatChanged
                }
                self.recognizer = recognizer
                buffers.forEach(recognizer.feed)
                await finish(run: run)
            } catch {
                fail(error, run: run)
            }
        }
    }

    func dismissFailure() {
        guard session.phase == .error else { return }
        session.apply(.cancel)
        resetToIdle()
    }

    // MARK: Keyboard

    /// The dictation shortcut went down. Returns whether it was consumed.
    func shortcutKeyDown(isRepeat: Bool, targetSessionID: UUID?) -> Bool {
        guard isAvailable else { return false }
        let canStart = session.canStart
            && targetSessionID.map { sinks[$0]?.sink != nil } == true
        switch gesture.keyDown(
            at: now(), isRepeat: isRepeat, isUnderway: session.isUnderway, canStart: canStart) {
        case .start:
            if let targetSessionID { start(in: targetSessionID) }
        case .stop:
            stop()
        case nil:
            break
        }
        return true
    }

    /// The shortcut key or its modifier came up.
    func shortcutKeyUp() {
        guard gesture.isPressed else { return }
        if gesture.keyUp(at: now(), mode: settings.dictationMode) == .stop { stop() }
    }

    func applicationResignedActive() {
        if gesture.interrupt(mode: settings.dictationMode) == .stop { stop() }
    }

    var isShortcutPressed: Bool { gesture.isPressed }

    /// Keys typed into the target pane while dictating: Return finishes and
    /// then submits, Escape cancels. Returns whether the key was consumed.
    func handleTerminalKey(
        keyCode: UInt16,
        modifierFlags: NSEvent.ModifierFlags,
        sessionID: UUID
    ) -> Bool {
        guard isDictating(into: sessionID),
              modifierFlags.intersection([.shift, .command, .control, .option]).isEmpty else {
            return false
        }
        switch keyCode {
        case 53: // Escape
            cancel()
            return true
        case 36, 76: // Return, keypad Enter
            isSendQueued = true
            stop()
            return true
        default:
            return false
        }
    }

    // MARK: Session

    private func bringUp(run: Int) async {
        do {
            guard try await backend.requestMicrophoneAccess() else {
                throw DictationFailure.microphoneDenied
            }
            guard session.run == run else { return }
            let recognizer = try await makeRecognizer(run: run)
            guard session.run == run else {
                await recognizer.cancel()
                return
            }
            preparingProgress = nil
            self.recognizer = recognizer
            kept.format = recognizer.audioFormat
            let capture = backend.makeCapture()
            usesFallbackMicrophone = try capture.start(
                format: recognizer.audioFormat,
                microphoneUID: settings.dictationMicrophoneUID,
                onBuffer: { [weak self, weak recognizer] buffer in
                    recognizer?.feed(buffer)
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated { self?.keep(buffer, run: run) }
                    }
                },
                onLevel: { [weak self] level in
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            guard let self, self.session.run == run else { return }
                            self.meter.level = level
                        }
                    }
                })
            self.capture = capture
            if session.apply(.ready) {
                startSilenceWatch(run: run)
            } else if session.phase == .stopping {
                await finish(run: run)
            }
        } catch {
            fail(error, run: run)
        }
    }

    private func makeRecognizer(run: Int) async throws -> DictationRecognizing {
        try await backend.makeRecognizer(
            localeID: settings.dictationLocaleID,
            contextualStrings: textSettings.terms.map(\.term),
            onProgress: { [weak self] progress in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let self, self.session.run == run else { return }
                        self.preparingProgress = progress < 1 ? progress : nil
                    }
                }
            },
            onUpdate: { [weak self] update in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { self?.receive(update, run: run) }
                }
            })
    }

    private func receive(_ update: DictationRecognizerUpdate, run: Int) {
        guard session.run == run, session.isActive else { return }
        silenceWatch?.noteSpeech(at: now())
        let text = DictationText.process(
            update.text,
            languageCode: textSettings.languageCode,
            removesFillerWords: textSettings.removesFillerWords,
            terms: textSettings.terms)
        guard update.isFinal else {
            pendingText = text
            return
        }
        pendingText = ""
        if let retried = retriedText {
            retriedText = retried + DictationText.separator(after: retried, before: text) + text
        } else {
            land(text)
        }
    }

    private func land(_ text: String) {
        guard !text.isEmpty else { return }
        let spaced = DictationText.separator(after: landedText, before: text) + text
        guard let targetSessionID,
              let sink = sinks[targetSessionID]?.sink,
              sink.insertDictation(spaced) else {
            cancel()
            return
        }
        landedText += spaced
    }

    private func finish(run: Int) async {
        stopSilenceWatch()
        capture?.stop()
        capture = nil
        meter.level = 0
        guard let recognizer else { return }
        finishDeadline?.cancel()
        finishDeadline = Task { [weak self] in
            try? await Task.sleep(for: Self.finishTimeout)
            guard !Task.isCancelled, let self, session.run == run else { return }
            fail(DictationFailure.timedOut, run: run)
        }
        do {
            try await recognizer.finish()
        } catch {
            fail(error, run: run)
            return
        }
        finishDeadline?.cancel()
        finishDeadline = nil
        guard session.run == run else { return }
        self.recognizer = nil
        if let retried = retriedText {
            retriedText = nil
            land(DictationText.remainder(of: retried, after: landedText))
            guard session.run == run else { return }
        }
        if isSendQueued, let targetSessionID {
            sinks[targetSessionID]?.sink?.submitDictationReturn()
        }
        session.apply(.ended)
        resetToIdle()
    }

    private func fail(_ error: Error, run: Int) {
        guard session.run == run, session.phase != .idle else { return }
        let failure = error as? DictationFailure ?? .recognizer(error.localizedDescription)
        let recognizer = recognizer
        tearDownAudio()
        Task { await recognizer?.cancel() }
        session.apply(.fail)
        pendingText = ""
        preparingProgress = nil
        isSendQueued = false
        retriedText = nil
        self.failure = Failure(
            message: failure.errorDescription ?? "Dictation failed.",
            canRetry: failure.allowsRetry && kept.canRetry,
            opensPrivacySettings: failure == .microphoneDenied)
    }

    private func keep(_ buffer: AVAudioPCMBuffer, run: Int) {
        guard session.run == run, kept.isComplete else { return }
        let limit = AVAudioFramePosition(Self.maxKeptSeconds * buffer.format.sampleRate)
        guard kept.frames + AVAudioFramePosition(buffer.frameLength) <= limit else {
            kept.isComplete = false
            kept.buffers = []
            return
        }
        kept.buffers.append(buffer)
        kept.frames += AVAudioFramePosition(buffer.frameLength)
    }

    private func startSilenceWatch(run: Int) {
        stopSilenceWatch()
        guard let silence = settings.dictationSilenceStop.interval else { return }
        silenceWatch = DictationSilenceWatch(silence: silence, startedAt: now())
        silenceTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.session.run == run, self.session.phase == .listening,
                      self.silenceWatch?.hasElapsed(at: self.now()) == true else { return }
                self.stop()
            }
        }
    }

    private func stopSilenceWatch() {
        silenceTimer?.invalidate()
        silenceTimer = nil
        silenceWatch = nil
    }

    private func tearDownAudio() {
        stopSilenceWatch()
        finishDeadline?.cancel()
        finishDeadline = nil
        capture?.stop()
        capture = nil
        recognizer = nil
        meter.level = 0
    }

    private func resetToIdle() {
        tearDownAudio()
        targetSessionID = nil
        landedText = ""
        pendingText = ""
        preparingProgress = nil
        failure = nil
        isSendQueued = false
        usesFallbackMicrophone = false
        retriedText = nil
        kept = KeptRecording()
    }
}

@MainActor
final class DictationMeter: ObservableObject {
    @Published var level: Float = 0
}

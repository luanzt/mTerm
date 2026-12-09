import AVFoundation
import XCTest
@testable import mTerm

final class DictationSessionTests: XCTestCase {
    func testStopWhileStartingFinishesOnceReady() {
        var session = DictationSession()
        XCTAssertTrue(session.apply(.start))
        XCTAssertTrue(session.apply(.stop))
        XCTAssertEqual(session.phase, .stopping)
        XCTAssertFalse(session.apply(.ready), "a stopped session never goes back to listening")
        XCTAssertTrue(session.apply(.ended))
        XCTAssertEqual(session.phase, .idle)
    }

    func testEveryDropBumpsTheRunSoLateResultsAreIgnored() {
        var session = DictationSession()
        session.apply(.start)
        let started = session.run
        session.apply(.ready)
        XCTAssertEqual(session.run, started, "becoming ready keeps the run")
        session.apply(.cancel)
        XCTAssertNotEqual(session.run, started)
        XCTAssertEqual(session.phase, .idle)
    }

    func testFailedSessionCanBeRetriedOrReplaced() {
        var session = DictationSession()
        session.apply(.start)
        session.apply(.ready)
        session.apply(.fail)
        XCTAssertEqual(session.phase, .error)
        XCTAssertTrue(session.canStart)
        XCTAssertTrue(session.apply(.retry))
        XCTAssertEqual(session.phase, .stopping)
        XCTAssertFalse(session.apply(.retry), "only a failed session retries")
    }
}

final class DictationShortcutGestureTests: XCTestCase {
    func testToggleTapsStartThenStop() {
        var gesture = DictationShortcutGesture()
        XCTAssertEqual(gesture.keyDown(at: 0, isRepeat: false, isUnderway: false, canStart: true), .start)
        XCTAssertNil(gesture.keyUp(at: 2, mode: .toggle), "a long press still only toggles")
        XCTAssertEqual(gesture.keyDown(at: 5, isRepeat: false, isUnderway: true, canStart: false), .stop)
        XCTAssertNil(gesture.keyUp(at: 5.1, mode: .toggle))
    }

    func testHoldStopsOnRelease() {
        var gesture = DictationShortcutGesture()
        XCTAssertEqual(gesture.keyDown(at: 0, isRepeat: false, isUnderway: false, canStart: true), .start)
        XCTAssertNil(gesture.keyDown(at: 0.5, isRepeat: true, isUnderway: true, canStart: false))
        XCTAssertEqual(gesture.keyUp(at: 0.1, mode: .hold), .stop)
    }

    func testAutoTapTogglesButLongPressTalks() {
        var tap = DictationShortcutGesture()
        _ = tap.keyDown(at: 0, isRepeat: false, isUnderway: false, canStart: true)
        XCTAssertNil(tap.keyUp(at: 0.2, mode: .auto), "a tap keeps listening")

        var hold = DictationShortcutGesture()
        _ = hold.keyDown(at: 0, isRepeat: false, isUnderway: false, canStart: true)
        XCTAssertEqual(hold.keyUp(at: 0.3, mode: .auto), .stop)
    }

    func testLosingFocusMidHoldStops() {
        var gesture = DictationShortcutGesture()
        _ = gesture.keyDown(at: 0, isRepeat: false, isUnderway: false, canStart: true)
        XCTAssertEqual(gesture.interrupt(mode: .auto), .stop)
        XCTAssertFalse(gesture.isPressed)
    }

    func testPressThatCannotStartIsIgnored() {
        var gesture = DictationShortcutGesture()
        XCTAssertNil(gesture.keyDown(at: 0, isRepeat: false, isUnderway: false, canStart: false))
        XCTAssertFalse(gesture.isPressed)
    }
}

final class DictationTextTests: XCTestCase {
    func testVietnameseFillersGoButAnswersStay() {
        XCTAssertEqual(
            DictationText.removeFillerWords("sau đó hừm chạy lại bài kiểm tra", languageCode: "vi"),
            "sau đó chạy lại bài kiểm tra")
        XCTAssertEqual(
            DictationText.removeFillerWords("Ừm, mở file cấu hình", languageCode: "vi"),
            "Mở file cấu hình")
        XCTAssertEqual(
            DictationText.removeFillerWords("ừ, làm đi", languageCode: "vi"),
            "ừ, làm đi")
    }

    func testEnglishFillersKeepQuestionsFileNamesAndAcronyms() {
        XCTAssertEqual(
            DictationText.removeFillerWords("Please, um, run the tests", languageCode: "en"),
            "Please, run the tests")
        XCTAssertEqual(DictationText.removeFillerWords("open um.txt", languageCode: "en"), "open um.txt")
        XCTAssertEqual(DictationText.removeFillerWords("hm? what", languageCode: "en"), "hm? what")
        XCTAssertEqual(DictationText.removeFillerWords("ask the UM team", languageCode: "en"), "ask the UM team")
        XCTAssertEqual(DictationText.removeFillerWords("ship it, uh.", languageCode: "en"), "ship it.")
    }

    func testVocabularyReplacesAliasesAndRecasesTerms() {
        let terms = [
            DictationTerm(term: "pull request", heardAs: "pool request"),
            DictationTerm(term: "pnpm"),
        ]
        XCTAssertEqual(
            DictationText.applyVocabulary("open the Pool  Request then PNPM install", terms: terms),
            "open the pull request then pnpm install")
        XCTAssertEqual(
            DictationText.applyVocabulary("pnpmx stays", terms: terms),
            "pnpmx stays",
            "only whole words are replaced")
    }

    func testTerminalSafeTextCannotRunCommands() {
        let text = DictationText.terminalSafe("rm -rf build\r\n\u{1B}[A\techo\u{7F} done\u{2028}")
        XCTAssertEqual(text, "rm -rf build [A echo done")
        XCTAssertFalse(text.unicodeScalars.contains { $0.value < 0x20 || $0.value == 0x7F })
    }

    func testSeparatorFollowsTheLastLandedText() {
        XCTAssertEqual(DictationText.separator(after: "", before: "hello"), "")
        XCTAssertEqual(DictationText.separator(after: "mở file", before: "sau đó"), " ")
        XCTAssertEqual(DictationText.separator(after: "done", before: ", then"), "")
        XCTAssertEqual(DictationText.separator(after: "(", before: "note"), "")
        XCTAssertEqual(DictationText.separator(after: "你好", before: "世界"), "")
    }

    func testRetryOnlyLandsWordsAfterWhatAlreadyLanded() {
        XCTAssertEqual(
            DictationText.remainder(of: "Mở file cấu hình, sau đó build", after: "mở file cấu hình"),
            "sau đó build")
        XCTAssertEqual(
            DictationText.remainder(of: "something else", after: "mở file"),
            "something else",
            "unmatched text lands in full rather than losing words")
    }

    func testProcessRunsEveryPass() {
        let text = DictationText.process(
            "chạy ừm lệnh bin\nđi",
            languageCode: "vi",
            removesFillerWords: true,
            terms: [DictationTerm(term: "build", heardAs: "bin")])
        XCTAssertEqual(text, "chạy lệnh build đi")
    }

    func testBracketedPasteWrapsDictationOnlyWhenRequested() {
        XCTAssertEqual(TerminalDictationInput.bytes(for: "hi", bracketedPaste: false), Array("hi".utf8))
        XCTAssertEqual(
            TerminalDictationInput.bytes(for: "hi", bracketedPaste: true),
            Array("\u{1B}[200~hi\u{1B}[201~".utf8))
    }
}

@MainActor
final class DictationControllerTests: XCTestCase {
    private var defaults: UserDefaults!
    private var settings: AppSettings!
    private var backend: FakeDictationBackend!
    private var controller: DictationController!
    private var sink: FakeTerminalSink!
    private let sessionID = UUID()

    override func setUp() async throws {
        defaults = UserDefaults(suiteName: UUID().uuidString)!
        settings = AppSettings(defaults: defaults)
        settings.dictationSilenceStop = .off
        backend = FakeDictationBackend()
        controller = DictationController(settings: settings, backend: backend)
        sink = FakeTerminalSink()
        controller.register(sink, for: sessionID)
    }

    private func startListening() async throws -> FakeRecognizer {
        controller.start(in: sessionID)
        try await waitUntil { self.controller.session.phase == .listening }
        return try XCTUnwrap(backend.recognizers.last)
    }

    func testFinalPhrasesLandSpacedWhileVolatileWordsOnlyShowInThePill() async throws {
        let recognizer = try await startListening()
        recognizer.emit("Mở file", isFinal: false)
        try await waitUntil { self.controller.pendingText == "Mở file" }
        XCTAssertEqual(sink.events, [])

        recognizer.emit("Mở file cấu hình", isFinal: true)
        recognizer.emit(" sau đó ừm build", isFinal: true)
        try await waitUntil { self.sink.events.count == 2 }
        XCTAssertEqual(sink.events, [.insert("Mở file cấu hình"), .insert(" sau đó build")])
        XCTAssertEqual(controller.pendingText, "")
    }

    func testReturnWaitsForTheLastWordsThenSubmits() async throws {
        let recognizer = try await startListening()
        recognizer.finalTextOnFinish = ["chạy test"]

        XCTAssertTrue(controller.handleTerminalKey(keyCode: 36, modifierFlags: [], sessionID: sessionID))
        try await waitUntil { self.controller.session.phase == .idle }
        XCTAssertEqual(sink.events, [.insert("chạy test"), .submit])
    }

    func testShiftReturnAndOtherPanesPassThrough() async throws {
        _ = try await startListening()
        XCTAssertFalse(controller.handleTerminalKey(keyCode: 36, modifierFlags: .shift, sessionID: sessionID))
        XCTAssertFalse(controller.handleTerminalKey(keyCode: 36, modifierFlags: [], sessionID: UUID()))
        XCTAssertEqual(controller.session.phase, .listening)
    }

    func testEscapeCancelsAndDropsWordsInFlight() async throws {
        let recognizer = try await startListening()
        recognizer.emit("đã chèn", isFinal: true)
        try await waitUntil { self.sink.events.count == 1 }

        XCTAssertTrue(controller.handleTerminalKey(keyCode: 53, modifierFlags: [], sessionID: sessionID))
        recognizer.emit("bị bỏ", isFinal: true)
        try await drainMainQueue()
        XCTAssertEqual(sink.events, [.insert("đã chèn")])
        XCTAssertEqual(controller.session.phase, .idle)
        XCTAssertTrue(recognizer.cancelled)
    }

    func testFailedTranscriptionRetriesOnlyTheMissingWords() async throws {
        let recognizer = try await startListening()
        backend.capture?.deliverBuffer()
        recognizer.emit("mở file", isFinal: true)
        try await waitUntil { self.sink.events.count == 1 }
        recognizer.finishError = DictationFailure.recognizer("engine crashed")

        controller.stop()
        try await waitUntil { self.controller.session.phase == .error }
        XCTAssertEqual(controller.failure?.canRetry, true)
        XCTAssertEqual(controller.targetSessionID, sessionID)

        backend.finalTextOnFinish = ["Mở file rồi build"]
        controller.retry()
        try await waitUntil { self.controller.session.phase == .idle }
        XCTAssertEqual(backend.recognizers.count, 2)
        XCTAssertEqual(backend.recognizers[1].fedBuffers, 1, "the kept recording is transcribed again")
        XCTAssertEqual(sink.events, [.insert("mở file"), .insert(" rồi build")])
    }

    func testDeniedMicrophoneFailsWithoutRetry() async throws {
        backend.microphoneAllowed = false
        controller.start(in: sessionID)
        try await waitUntil { self.controller.session.phase == .error }
        XCTAssertEqual(controller.failure?.canRetry, false)
        XCTAssertEqual(controller.failure?.opensPrivacySettings, true)
        controller.dismissFailure()
        XCTAssertEqual(controller.session.phase, .idle)
        XCTAssertNil(controller.targetSessionID)
    }

    func testClosingTheTargetPaneCancels() async throws {
        let recognizer = try await startListening()
        controller.unregister(sink, for: sessionID)
        XCTAssertEqual(controller.session.phase, .idle)
        try await drainMainQueue()
        XCTAssertTrue(recognizer.cancelled)
    }

    func testDisabledVoiceIgnoresTheShortcut() {
        settings.voiceEnabled = false
        XCTAssertFalse(controller.shortcutKeyDown(isRepeat: false, targetSessionID: sessionID))
        XCTAssertEqual(controller.session.phase, .idle)
    }

    func testVoiceSettingsPersist() {
        settings.dictationMode = .hold
        settings.dictationSilenceStop = .seconds120
        settings.dictationLocaleID = "en-US"
        settings.dictationMicrophoneUID = "usb-mic"
        settings.dictationRemovesFillerWords = false
        settings.dictationVocabulary = [DictationTerm(term: " pnpm "), DictationTerm(term: "")]

        let reloaded = AppSettings(defaults: defaults)
        XCTAssertEqual(reloaded.dictationMode, .hold)
        XCTAssertEqual(reloaded.dictationSilenceStop, .seconds120)
        XCTAssertEqual(reloaded.dictationLocaleID, "en-US")
        XCTAssertEqual(reloaded.dictationMicrophoneUID, "usb-mic")
        XCTAssertFalse(reloaded.dictationRemovesFillerWords)
        XCTAssertEqual(reloaded.dictationVocabulary.map(\.term), ["pnpm"])
    }

    func testVoiceDefaultsToVietnameseAuto() {
        let fresh = AppSettings(defaults: UserDefaults(suiteName: UUID().uuidString)!)
        XCTAssertTrue(fresh.voiceEnabled)
        XCTAssertEqual(fresh.dictationLocaleID, "vi-VN")
        XCTAssertEqual(fresh.dictationMode, .auto)
        XCTAssertEqual(fresh.dictationSilenceStop, .seconds60)
        XCTAssertNil(fresh.dictationMicrophoneUID)
    }

    // MARK: Helpers

    private func drainMainQueue() async throws {
        for _ in 0..<3 {
            await withCheckedContinuation { continuation in
                DispatchQueue.main.async { continuation.resume() }
            }
            await Task.yield()
        }
    }

    private func waitUntil(
        _ condition: @escaping () -> Bool,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        for _ in 0..<200 {
            if condition() { return }
            try await drainMainQueue()
        }
        XCTFail("condition never became true", file: file, line: line)
    }
}

@MainActor
private final class FakeTerminalSink: DictationTerminalSink {
    enum Event: Equatable {
        case insert(String)
        case submit
    }

    private(set) var events: [Event] = []

    func insertDictation(_ text: String) -> Bool {
        events.append(.insert(text))
        return true
    }

    func submitDictationReturn() {
        events.append(.submit)
    }
}

@MainActor
private final class FakeDictationBackend: DictationBackend {
    var isSupported = true
    var microphoneAllowed = true
    /// Final text the next recognizer delivers when its input ends.
    var finalTextOnFinish: [String] = []
    private(set) var recognizers: [FakeRecognizer] = []
    private(set) var capture: FakeCapture?

    func requestMicrophoneAccess() async throws -> Bool { microphoneAllowed }

    func makeRecognizer(
        localeID: String,
        contextualStrings: [String],
        onProgress: @escaping @Sendable (Double) -> Void,
        onUpdate: @escaping @Sendable (DictationRecognizerUpdate) -> Void
    ) async throws -> DictationRecognizing {
        let recognizer = FakeRecognizer(onUpdate: onUpdate)
        recognizer.finalTextOnFinish = finalTextOnFinish
        recognizers.append(recognizer)
        return recognizer
    }

    func makeCapture() -> DictationAudioCapturing {
        let capture = FakeCapture()
        self.capture = capture
        return capture
    }
}

private final class FakeRecognizer: DictationRecognizing {
    let audioFormat = AVAudioFormat(
        commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: false)!
    private let onUpdate: @Sendable (DictationRecognizerUpdate) -> Void
    var finalTextOnFinish: [String] = []
    var finishError: Error?
    private(set) var fedBuffers = 0
    private(set) var cancelled = false

    init(onUpdate: @escaping @Sendable (DictationRecognizerUpdate) -> Void) {
        self.onUpdate = onUpdate
    }

    func emit(_ text: String, isFinal: Bool) {
        onUpdate(DictationRecognizerUpdate(text: text, isFinal: isFinal))
    }

    func feed(_ buffer: AVAudioPCMBuffer) {
        fedBuffers += 1
    }

    func finish() async throws {
        finalTextOnFinish.forEach { emit($0, isFinal: true) }
        if let finishError { throw finishError }
    }

    func cancel() async {
        cancelled = true
    }
}

private final class FakeCapture: DictationAudioCapturing {
    private var onBuffer: ((AVAudioPCMBuffer) -> Void)?
    private var format: AVAudioFormat?

    func start(
        format: AVAudioFormat,
        microphoneUID: String?,
        onBuffer: @escaping (AVAudioPCMBuffer) -> Void,
        onLevel: @escaping (Float) -> Void
    ) throws -> Bool {
        self.format = format
        self.onBuffer = onBuffer
        return false
    }

    func stop() {
        onBuffer = nil
    }

    func deliverBuffer() {
        guard let format, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 160) else { return }
        buffer.frameLength = 160
        onBuffer?(buffer)
    }
}

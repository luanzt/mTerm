import AVFoundation
import Foundation
import Speech

enum DictationFailure: LocalizedError, Equatable {
    case unsupportedSystem
    case missingUsageDescription
    case microphoneDenied
    case noMicrophone
    case unsupportedLanguage(String)
    case recognizer(String)
    case timedOut
    case retryFormatChanged

    var errorDescription: String? {
        switch self {
        case .unsupportedSystem:
            "Voice dictation needs macOS 26 or later."
        case .missingUsageDescription:
            "This mTerm build cannot ask for microphone access. Use the packaged mTerm.app."
        case .microphoneDenied:
            "mTerm has no microphone access. Allow it in System Settings ▸ Privacy & Security ▸ Microphone."
        case .noMicrophone:
            "No microphone is available."
        case .unsupportedLanguage(let id):
            "On-device dictation does not support \(id)."
        case .recognizer(let message):
            "Transcription failed: \(message)"
        case .timedOut:
            "Transcription stopped answering."
        case .retryFormatChanged:
            "The recording can no longer be transcribed."
        }
    }

    /// A failure the kept recording can recover from by transcribing it again.
    var allowsRetry: Bool {
        switch self {
        case .recognizer, .timedOut: true
        default: false
        }
    }
}

struct DictationRecognizerUpdate: Sendable {
    let text: String
    let isFinal: Bool
}

/// One transcription: audio in, volatile and final text out.
protocol DictationRecognizing: AnyObject {
    var audioFormat: AVAudioFormat { get }
    /// Thread-safe; called from the audio thread.
    func feed(_ buffer: AVAudioPCMBuffer)
    /// Ends input and returns after the last final result was delivered.
    func finish() async throws
    /// Drops the transcription; no further results are delivered.
    func cancel() async
}

enum DictationAssetStatus: Equatable {
    case unsupported
    case needsDownload
    case downloading
    case installed
}

/// The system services dictation depends on, behind a seam so the controller's
/// session logic can be tested without a microphone or the Speech framework.
@MainActor
protocol DictationBackend: AnyObject {
    var isSupported: Bool { get }
    /// Asks for microphone access the first time; false when it is denied.
    func requestMicrophoneAccess() async throws -> Bool
    /// Installs the language's on-device assets if needed, then starts a recognizer.
    func makeRecognizer(
        localeID: String,
        contextualStrings: [String],
        onProgress: @escaping @Sendable (Double) -> Void,
        onUpdate: @escaping @Sendable (DictationRecognizerUpdate) -> Void
    ) async throws -> DictationRecognizing
    func makeCapture() -> DictationAudioCapturing
}

@MainActor
final class SystemDictationBackend: DictationBackend {
    var isSupported: Bool {
        if #available(macOS 26, *) { return true }
        return false
    }

    func requestMicrophoneAccess() async throws -> Bool {
        // Without a usage description macOS terminates the process on access.
        guard Bundle.main.object(forInfoDictionaryKey: "NSMicrophoneUsageDescription") != nil else {
            throw DictationFailure.missingUsageDescription
        }
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            return true
        case .notDetermined:
            return await AVCaptureDevice.requestAccess(for: .audio)
        default:
            return false
        }
    }

    func makeRecognizer(
        localeID: String,
        contextualStrings: [String],
        onProgress: @escaping @Sendable (Double) -> Void,
        onUpdate: @escaping @Sendable (DictationRecognizerUpdate) -> Void
    ) async throws -> DictationRecognizing {
        guard #available(macOS 26, *) else { throw DictationFailure.unsupportedSystem }
        let transcriber = try await AppleDictationRecognizer.transcriber(localeID: localeID)
        try await AppleDictationRecognizer.installAssets(for: transcriber, onProgress: onProgress)
        return try await AppleDictationRecognizer.start(
            transcriber: transcriber,
            contextualStrings: contextualStrings,
            onUpdate: onUpdate)
    }

    func makeCapture() -> DictationAudioCapturing {
        DictationAudioCapture()
    }
}

@available(macOS 26, *)
final class AppleDictationRecognizer: DictationRecognizing, @unchecked Sendable {
    let audioFormat: AVAudioFormat
    private let analyzer: SpeechAnalyzer
    private let input: AsyncStream<AnalyzerInput>.Continuation
    private let results: Task<Void, Error>

    private init(
        audioFormat: AVAudioFormat,
        analyzer: SpeechAnalyzer,
        input: AsyncStream<AnalyzerInput>.Continuation,
        results: Task<Void, Error>
    ) {
        self.audioFormat = audioFormat
        self.analyzer = analyzer
        self.input = input
        self.results = results
    }

    /// Asset installation and analysis must use the same configuration, so
    /// every transcriber comes from here. Volatile results feed the pill;
    /// frequent finalization lands phrases as the speaker pauses.
    static func transcriber(localeID: String) async throws -> DictationTranscriber {
        guard let locale = await DictationTranscriber.supportedLocale(
            equivalentTo: Locale(identifier: localeID)) else {
            throw DictationFailure.unsupportedLanguage(localeID)
        }
        return DictationTranscriber(
            locale: locale,
            contentHints: [],
            transcriptionOptions: [.punctuation],
            reportingOptions: [.volatileResults, .frequentFinalization],
            attributeOptions: [])
    }

    static func supportedLocaleIDs() async -> [String] {
        await DictationTranscriber.supportedLocales.map { $0.identifier(.bcp47) }
    }

    static func assetStatus(localeID: String) async -> DictationAssetStatus {
        guard let transcriber = try? await transcriber(localeID: localeID) else { return .unsupported }
        switch await AssetInventory.status(forModules: [transcriber]) {
        case .unsupported: return .unsupported
        case .supported: return .needsDownload
        case .downloading: return .downloading
        case .installed: return .installed
        @unknown default: return .unsupported
        }
    }

    static func installAssets(
        localeID: String,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws {
        try await installAssets(for: transcriber(localeID: localeID), onProgress: onProgress)
    }

    static func installAssets(
        for transcriber: DictationTranscriber,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws {
        do {
            guard let request = try await AssetInventory.assetInstallationRequest(
                supporting: [transcriber]) else { return }
            onProgress(request.progress.fractionCompleted)
            let observation = request.progress.observe(\.fractionCompleted) { progress, _ in
                onProgress(progress.fractionCompleted)
            }
            defer { observation.invalidate() }
            try await request.downloadAndInstall()
        } catch let failure as DictationFailure {
            throw failure
        } catch {
            throw DictationFailure.recognizer(error.localizedDescription)
        }
    }

    static func start(
        transcriber: DictationTranscriber,
        contextualStrings: [String],
        onUpdate: @escaping @Sendable (DictationRecognizerUpdate) -> Void
    ) async throws -> AppleDictationRecognizer {
        do {
            guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(
                compatibleWith: [transcriber]) else {
                throw DictationFailure.unsupportedLanguage(
                    transcriber.selectedLocales.first?.identifier(.bcp47) ?? "")
            }
            let analyzer = SpeechAnalyzer(modules: [transcriber])
            if !contextualStrings.isEmpty {
                let context = AnalysisContext()
                context.contextualStrings[.general] = contextualStrings
                try await analyzer.setContext(context)
            }
            try await analyzer.prepareToAnalyze(in: format)
            let (stream, input) = AsyncStream<AnalyzerInput>.makeStream()
            let results = Task {
                for try await result in transcriber.results {
                    onUpdate(DictationRecognizerUpdate(
                        text: String(result.text.characters),
                        isFinal: result.isFinal))
                }
            }
            try await analyzer.start(inputSequence: stream)
            return AppleDictationRecognizer(
                audioFormat: format,
                analyzer: analyzer,
                input: input,
                results: results)
        } catch let failure as DictationFailure {
            throw failure
        } catch {
            throw DictationFailure.recognizer(error.localizedDescription)
        }
    }

    func feed(_ buffer: AVAudioPCMBuffer) {
        input.yield(AnalyzerInput(buffer: buffer))
    }

    func finish() async throws {
        input.finish()
        do {
            try await analyzer.finalizeAndFinishThroughEndOfInput()
            try await results.value
        } catch {
            throw DictationFailure.recognizer(error.localizedDescription)
        }
    }

    func cancel() async {
        input.finish()
        results.cancel()
        await analyzer.cancelAndFinishNow()
    }
}

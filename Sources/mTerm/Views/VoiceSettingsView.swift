import AVFoundation
import SwiftUI

@available(macOS 26, *)
struct VoiceSettingsView: View {
    @EnvironmentObject private var settings: AppSettings
    @StateObject private var languages = DictationLanguageModel()
    @StateObject private var microphoneTest = MicrophoneTestModel()
    @State private var microphones: [MicrophoneDevice] = []

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Toggle("Enable voice dictation", isOn: $settings.voiceEnabled)
                    .font(.headline)

                Text("Dictate into the focused pane with ⌘E or the mic button in its header. Words are transcribed on this Mac and inserted as you pause; Return finishes and sends, Escape cancels.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 14) {
                    GridRow {
                        Text("Shortcut ⌘E")
                        Picker("Shortcut", selection: $settings.dictationMode) {
                            ForEach(DictationShortcutMode.allCases) { mode in
                                Text(mode.title).tag(mode)
                            }
                        }
                        .labelsHidden()
                        .frame(width: 280)
                    }

                    GridRow {
                        Text("Language")
                        Picker("Language", selection: $settings.dictationLocaleID) {
                            ForEach(languages.options(including: settings.dictationLocaleID), id: \.self) { id in
                                Text(DictationLanguage.displayName(id)).tag(id)
                            }
                        }
                        .labelsHidden()
                        .frame(width: 280)
                    }

                    GridRow {
                        Color.clear.frame(width: 1, height: 1)
                        languageStatus
                    }

                    GridRow {
                        Text("Microphone")
                        HStack(spacing: 8) {
                            Picker("Microphone", selection: $settings.dictationMicrophoneUID) {
                                Text("System Default").tag(String?.none)
                                ForEach(microphones) { device in
                                    Text(device.name).tag(Optional(device.uid))
                                }
                            }
                            .labelsHidden()
                            .frame(width: 200)
                            microphoneTestButton
                        }
                    }

                    GridRow {
                        Text("Stop after silence")
                        Picker("Stop after silence", selection: $settings.dictationSilenceStop) {
                            ForEach(DictationSilenceStop.allCases) { choice in
                                Text(choice.title).tag(choice)
                            }
                        }
                        .labelsHidden()
                        .frame(width: 160)
                    }
                }
                .disabled(!settings.voiceEnabled)

                if microphoneTest.phase != .idle || microphoneTest.message != nil
                    || !microphoneTest.transcript.isEmpty {
                    microphoneTestPanel
                }

                Toggle("Remove filler sounds (um, ừm, ờm)", isOn: $settings.dictationRemovesFillerWords)
                    .disabled(!settings.voiceEnabled)

                Divider()

                vocabulary
                    .disabled(!settings.voiceEnabled)
            }
            .padding(8)
        }
        .task { await languages.load() }
        .task(id: settings.dictationLocaleID) {
            await languages.refreshStatus(localeID: settings.dictationLocaleID)
        }
        .onAppear { microphones = MicrophoneDevices.inputDevices() }
        .onDisappear { microphoneTest.cancel() }
    }

    @ViewBuilder
    private var languageStatus: some View {
        HStack(spacing: 8) {
            switch languages.status {
            case nil:
                ProgressView().controlSize(.small)
            case .installed:
                Label("Ready on this Mac", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
            case .unsupported:
                Label("Not available for on-device dictation", systemImage: "xmark.circle")
                    .foregroundStyle(.secondary)
            case .needsDownload, .downloading:
                if let progress = languages.downloadProgress {
                    ProgressView(value: progress).frame(width: 140)
                    Text("\(Int(progress * 100))%").monospacedDigit()
                } else {
                    Text("Downloads on first use")
                        .foregroundStyle(.secondary)
                    Button("Download Now") {
                        Task { await languages.download(localeID: settings.dictationLocaleID) }
                    }
                }
            }
            if let error = languages.error {
                Text(error).foregroundStyle(.red)
            }
        }
        .font(.callout)
    }

    private var microphoneTestButton: some View {
        Group {
            switch microphoneTest.phase {
            case .idle:
                Button("Test") {
                    microphones = MicrophoneDevices.inputDevices()
                    microphoneTest.start(settings: settings)
                }
            case .recording:
                Button("Stop") { microphoneTest.stopRecording() }
            case .starting, .playing:
                Button("Stop") { microphoneTest.cancel() }
            }
        }
    }

    private var microphoneTestPanel: some View {
        HStack(alignment: .top, spacing: 10) {
            switch microphoneTest.phase {
            case .recording:
                DictationLevelMeter(meter: microphoneTest.meter)
            case .starting:
                ProgressView().controlSize(.small)
            case .playing:
                Image(systemName: "speaker.wave.2.fill")
            case .idle:
                Image(systemName: "waveform")
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(microphoneTest.headline)
                    .font(.callout.weight(.semibold))
                if !microphoneTest.transcript.isEmpty {
                    Text(microphoneTest.transcript)
                        .font(.callout)
                        .textSelection(.enabled)
                }
                if let message = microphoneTest.message {
                    Text(message).font(.callout).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.05)))
    }

    private var vocabulary: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Vocabulary")
                .font(.headline)
            Text("Words dictation should spell your way. “Heard as” also replaces what the recognizer writes instead, for example “pool request” → “pull request”.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            ForEach($settings.dictationVocabulary) { $entry in
                HStack(spacing: 8) {
                    TextField("Word or phrase", text: $entry.term)
                    TextField("Heard as (optional)", text: $entry.heardAs)
                    Button {
                        settings.dictationVocabulary.removeAll { $0.id == entry.id }
                    } label: {
                        Image(systemName: "minus.circle")
                    }
                    .buttonStyle(.borderless)
                    .help("Remove")
                }
            }
            Button {
                settings.dictationVocabulary.append(DictationTerm(term: ""))
            } label: {
                Label("Add Word", systemImage: "plus")
            }
            .disabled(settings.dictationVocabulary.count >= DictationTerm.maxCount)
        }
    }
}

@available(macOS 26, *)
@MainActor
final class DictationLanguageModel: ObservableObject {
    @Published private(set) var localeIDs: [String] = []
    @Published private(set) var status: DictationAssetStatus?
    @Published private(set) var downloadProgress: Double?
    @Published private(set) var error: String?

    func load() async {
        let ids = await AppleDictationRecognizer.supportedLocaleIDs()
        localeIDs = Array(Set(ids)).sorted {
            DictationLanguage.displayName($0)
                .localizedCaseInsensitiveCompare(DictationLanguage.displayName($1)) == .orderedAscending
        }
    }

    func options(including selected: String) -> [String] {
        localeIDs.contains(selected) ? localeIDs : [selected] + localeIDs
    }

    func refreshStatus(localeID: String) async {
        status = nil
        error = nil
        downloadProgress = nil
        status = await AppleDictationRecognizer.assetStatus(localeID: localeID)
    }

    func download(localeID: String) async {
        error = nil
        downloadProgress = 0
        do {
            try await AppleDictationRecognizer.installAssets(localeID: localeID) { progress in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { [weak self] in
                        guard let self, self.downloadProgress != nil else { return }
                        self.downloadProgress = progress
                    }
                }
            }
        } catch {
            self.error = error.localizedDescription
        }
        downloadProgress = nil
        status = await AppleDictationRecognizer.assetStatus(localeID: localeID)
    }
}

/// Records up to five seconds with the chosen microphone and language, shows
/// the transcript as it is heard, then plays the recording back.
@available(macOS 26, *)
@MainActor
final class MicrophoneTestModel: ObservableObject {
    enum Phase {
        case idle
        case starting
        case recording
        case playing
    }

    static let maxSeconds: Duration = .seconds(5)

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var transcript = ""
    @Published private(set) var message: String?
    let meter = DictationMeter()

    private let backend = SystemDictationBackend()
    private let player = DictationAudioPlayer()
    private var capture: DictationAudioCapturing?
    private var recognizer: DictationRecognizing?
    private var buffers: [AVAudioPCMBuffer] = []
    private var finalText = ""
    private var run = 0
    private var autoStop: Task<Void, Never>?

    var headline: String {
        switch phase {
        case .idle: "Microphone test"
        case .starting: "Preparing…"
        case .recording: "Speak now…"
        case .playing: "Playing back…"
        }
    }

    func start(settings: AppSettings) {
        cancel()
        run += 1
        let run = run
        phase = .starting
        transcript = ""
        message = nil
        finalText = ""
        buffers = []
        Task { [self] in
            do {
                guard try await backend.requestMicrophoneAccess() else {
                    throw DictationFailure.microphoneDenied
                }
                let recognizer = try await backend.makeRecognizer(
                    localeID: settings.dictationLocaleID,
                    contextualStrings: [],
                    onProgress: { _ in },
                    onUpdate: { [weak self] update in
                        DispatchQueue.main.async {
                            MainActor.assumeIsolated { self?.receive(update, run: run) }
                        }
                    })
                guard self.run == run else {
                    await recognizer.cancel()
                    return
                }
                self.recognizer = recognizer
                let capture = backend.makeCapture()
                let fellBack = try capture.start(
                    format: recognizer.audioFormat,
                    microphoneUID: settings.dictationMicrophoneUID,
                    onBuffer: { [weak self, weak recognizer] buffer in
                        recognizer?.feed(buffer)
                        DispatchQueue.main.async {
                            MainActor.assumeIsolated {
                                guard let self, self.run == run else { return }
                                self.buffers.append(buffer)
                            }
                        }
                    },
                    onLevel: { [weak self] level in
                        DispatchQueue.main.async {
                            MainActor.assumeIsolated {
                                guard let self, self.run == run else { return }
                                self.meter.level = level
                            }
                        }
                    })
                self.capture = capture
                if fellBack {
                    message = "The selected microphone is unavailable; using the system default."
                }
                phase = .recording
                autoStop = Task { [weak self] in
                    try? await Task.sleep(for: Self.maxSeconds)
                    guard !Task.isCancelled, let self, self.run == run else { return }
                    stopRecording()
                }
            } catch {
                guard self.run == run else { return }
                message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                tearDown()
                phase = .idle
            }
        }
    }

    func stopRecording() {
        guard phase == .recording else { return }
        let run = run
        autoStop?.cancel()
        capture?.stop()
        capture = nil
        meter.level = 0
        let recognizer = recognizer
        phase = .playing
        Task { [self] in
            try? await recognizer?.finish()
            guard self.run == run else { return }
            self.recognizer = nil
            if transcript.isEmpty {
                message = message ?? "Nothing was recognized. Check the microphone and language."
            }
            player.play(buffers) { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.run == run else { return }
                    self.phase = .idle
                }
            }
        }
    }

    func cancel() {
        run += 1
        let recognizer = recognizer
        tearDown()
        Task { await recognizer?.cancel() }
        phase = .idle
    }

    private func receive(_ update: DictationRecognizerUpdate, run: Int) {
        guard self.run == run else { return }
        let text = DictationText.terminalSafe(update.text)
        if update.isFinal {
            finalText += DictationText.separator(after: finalText, before: text) + text
            transcript = finalText
        } else {
            transcript = finalText + DictationText.separator(after: finalText, before: text) + text
        }
    }

    private func tearDown() {
        autoStop?.cancel()
        autoStop = nil
        capture?.stop()
        capture = nil
        recognizer = nil
        player.stop()
        meter.level = 0
    }
}

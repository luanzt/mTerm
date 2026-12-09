import AppKit
import SwiftUI

/// Shows the pill over the pane the active dictation lands in.
struct DictationPillHost: View {
    @ObservedObject var dictation: DictationController
    let sessionID: UUID

    var body: some View {
        if dictation.targetSessionID == sessionID, dictation.session.phase != .idle {
            DictationPill(dictation: dictation)
                .padding(.horizontal, 16)
                .padding(.bottom, 12)
        }
    }
}

private struct DictationControllerKey: EnvironmentKey {
    static let defaultValue: DictationController? = nil
}

extension EnvironmentValues {
    /// A plain reference, so reading it never subscribes a view to updates.
    var dictationController: DictationController? {
        get { self[DictationControllerKey.self] }
        set { self[DictationControllerKey.self] = newValue }
    }
}

/// Floats over the bottom of the pane a dictation lands in: what was heard,
/// finish/cancel while listening, and retry/dismiss after a failure.
struct DictationPill: View {
    @ObservedObject var dictation: DictationController

    var body: some View {
        HStack(spacing: 10) {
            leadingIndicator
                .frame(width: 22, height: 18)
            content
                .lineLimit(1)
                .truncationMode(.head)
                .frame(maxWidth: .infinity, alignment: .leading)
            actions
        }
        .font(.system(size: 12, weight: .medium))
        .padding(.leading, 12)
        .padding(.trailing, 6)
        .frame(height: 34)
        .frame(maxWidth: 440)
        .background(Capsule().fill(MTermTheme.header.opacity(0.96)))
        .overlay(Capsule().stroke(strokeColor, lineWidth: 1))
        .shadow(color: Color.black.opacity(0.35), radius: 6, y: 2)
    }

    private var strokeColor: Color {
        dictation.session.phase == .error ? MTermTheme.danger.opacity(0.8) : MTermTheme.accent.opacity(0.6)
    }

    @ViewBuilder
    private var leadingIndicator: some View {
        switch dictation.session.phase {
        case .listening:
            DictationLevelMeter(meter: dictation.meter)
        case .error:
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(MTermTheme.danger)
        default:
            ProgressView().controlSize(.small)
        }
    }

    private var content: Text {
        switch dictation.session.phase {
        case .error:
            return Text(dictation.failure?.message ?? "Dictation failed.")
                .foregroundColor(MTermTheme.text)
        case .starting:
            if let progress = dictation.preparingProgress {
                return Text("Downloading speech model… \(Int(progress * 100))%")
                    .foregroundColor(MTermTheme.dim)
            }
            return Text("Starting microphone…").foregroundColor(MTermTheme.dim)
        case .listening, .stopping:
            let landed = String(dictation.landedText.suffix(160))
            let pending = dictation.pendingText
            if landed.isEmpty, pending.isEmpty {
                let hint = dictation.session.phase == .stopping
                    ? (dictation.isSendQueued ? "Finishing, then sending…" : "Finishing…")
                    : "Listening… Return sends, Esc cancels"
                return Text(hint).foregroundColor(MTermTheme.dim)
                    + fallbackMicrophoneNote
            }
            let separator = landed.isEmpty || pending.isEmpty ? "" : " "
            return Text(landed).foregroundColor(MTermTheme.text)
                + Text(separator + pending).foregroundColor(MTermTheme.dim)
        case .idle:
            return Text("")
        }
    }

    private var fallbackMicrophoneNote: Text {
        dictation.usesFallbackMicrophone
            ? Text(" · using the default microphone").foregroundColor(MTermTheme.dim2)
            : Text("")
    }

    @ViewBuilder
    private var actions: some View {
        switch dictation.session.phase {
        case .error:
            if dictation.failure?.canRetry == true {
                DictationPillButton(icon: "arrow.clockwise", help: "Transcribe the recording again") {
                    dictation.retry()
                }
            }
            if dictation.failure?.opensPrivacySettings == true {
                DictationPillButton(icon: "gearshape", help: "Open Microphone privacy settings") {
                    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
                        NSWorkspace.shared.open(url)
                    }
                }
            }
            DictationPillButton(icon: "xmark", help: "Dismiss") {
                dictation.dismissFailure()
            }
        case .starting, .listening:
            DictationPillButton(icon: "checkmark", help: "Finish dictation (⌘E)") {
                dictation.stop()
            }
            DictationPillButton(icon: "xmark", help: "Cancel dictation (Esc)") {
                dictation.cancel()
            }
        case .stopping:
            DictationPillButton(icon: "xmark", help: "Cancel: words not yet inserted are dropped") {
                dictation.cancel()
            }
        case .idle:
            EmptyView()
        }
    }
}

private struct DictationPillButton: View {
    let icon: String
    let help: String
    let action: () -> Void
    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 11, weight: .bold))
                .foregroundStyle(isHovering ? MTermTheme.accent : MTermTheme.dim)
                .frame(width: 24, height: 24)
                .background(Circle().fill(isHovering ? Color.white.opacity(0.09) : .clear))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
        .help(help)
    }
}

/// Four bars that follow the microphone level.
struct DictationLevelMeter: View {
    @ObservedObject var meter: DictationMeter

    private var level: Float { meter.level }

    private static let weights: [CGFloat] = [0.55, 1, 0.8, 0.45]

    var body: some View {
        HStack(alignment: .center, spacing: 2) {
            ForEach(Self.weights.indices, id: \.self) { index in
                Capsule()
                    .fill(MTermTheme.accent)
                    .frame(width: 3, height: 4 + 14 * CGFloat(level) * Self.weights[index])
            }
        }
        .frame(height: 18)
    }
}

/// The pane header's mic button plus a chevron for microphone and language.
struct PaneDictationButton: View {
    @ObservedObject var dictation: DictationController
    @ObservedObject var settings: AppSettings
    let sessionID: UUID
    let onFocus: () -> Void
    @State private var isHovering = false
    @State private var isChevronHovering = false

    private var isActive: Bool { dictation.isDictating(into: sessionID) }

    var body: some View {
        HStack(spacing: 0) {
            Button {
                onFocus()
                dictation.toggle(in: sessionID)
            } label: {
                Image(systemName: isActive ? "mic.fill" : "mic")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(isActive || isHovering ? MTermTheme.accent : MTermTheme.dim)
                    .frame(width: 22, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .onHover { isHovering = $0 }
            .help(isActive ? "Finish dictation (⌘E)" : "Dictate into this pane (⌘E)")

            Button {
                showOptionsMenu()
            } label: {
                Image(systemName: "chevron.down")
                    .font(.system(size: 8, weight: .bold))
                    .foregroundStyle(isChevronHovering ? MTermTheme.accent : MTermTheme.dim2)
                    .frame(width: 12, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .onHover { isChevronHovering = $0 }
            .help("Microphone and language")
        }
        .padding(.horizontal, 1)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(isHovering || isChevronHovering ? Color.white.opacity(0.09) : .clear))
        .fixedSize()
    }

    /// Built on click so the device list is current and nothing is queried
    /// while the header re-renders.
    private func showOptionsMenu() {
        let menu = NSMenu()

        let microphoneItem = NSMenuItem(title: "Microphone", action: nil, keyEquivalent: "")
        let microphones = NSMenu()
        let selectedUID = settings.dictationMicrophoneUID
        microphones.addItem(ClosureMenuItem(title: "System Default", isOn: selectedUID == nil) {
            settings.dictationMicrophoneUID = nil
        })
        microphones.addItem(.separator())
        for device in MicrophoneDevices.inputDevices() {
            microphones.addItem(ClosureMenuItem(title: device.name, isOn: device.uid == selectedUID) {
                settings.dictationMicrophoneUID = device.uid
            })
        }
        microphoneItem.submenu = microphones
        menu.addItem(microphoneItem)

        let languageItem = NSMenuItem(title: "Language", action: nil, keyEquivalent: "")
        let languages = NSMenu()
        var localeIDs = ["vi-VN", "en-US"]
        if !localeIDs.contains(settings.dictationLocaleID) {
            localeIDs.insert(settings.dictationLocaleID, at: 0)
        }
        for localeID in localeIDs {
            languages.addItem(ClosureMenuItem(
                title: DictationLanguage.displayName(localeID),
                isOn: localeID == settings.dictationLocaleID
            ) {
                settings.dictationLocaleID = localeID
            })
        }
        languageItem.submenu = languages
        menu.addItem(languageItem)

        menu.addItem(.separator())
        menu.addItem(ClosureMenuItem(title: "Voice Settings…", isOn: false) {
            NSApp.sendAction(Selector(("showSettings:")), to: nil, from: nil)
        })
        menu.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
    }
}

enum DictationLanguage {
    static func displayName(_ localeID: String) -> String {
        Locale.current.localizedString(forIdentifier: localeID) ?? localeID
    }
}

final class ClosureMenuItem: NSMenuItem {
    private let handler: () -> Void

    init(title: String, isOn: Bool, handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(invoke), keyEquivalent: "")
        target = self
        state = isOn ? .on : .off
    }

    required init(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    @objc private func invoke() {
        handler()
    }
}

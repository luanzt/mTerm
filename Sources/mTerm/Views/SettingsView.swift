import AppKit
import SwiftUI

struct SettingsView: View {
    @EnvironmentObject private var settings: AppSettings
    @Environment(\.terminalCheckpoints) private var checkpoints
    @State private var didClearScrollback = false

    var body: some View {
        TabView {
            general
                .tabItem { Label("General", systemImage: "gearshape") }
            appearance
                .tabItem { Label("Appearance", systemImage: "paintbrush") }
            typography
                .tabItem { Label("Typography", systemImage: "textformat") }
            ansiColors
                .tabItem { Label("ANSI Colors", systemImage: "paintpalette") }
            RemoteSettingsView()
                .tabItem { Label("Remote", systemImage: "ipad.landscape") }
            if #available(macOS 26, *) {
                VoiceSettingsView()
                    .tabItem { Label("Voice", systemImage: "mic") }
            }
            UpdateSettingsView()
                .tabItem { Label("Updates", systemImage: "arrow.triangle.2.circlepath") }
        }
        .padding(20)
        .frame(width: 540, height: 640)
    }

    private var general: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("Terminal Behavior")
                .font(.headline)

            Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 14) {
                GridRow {
                    Text("Open new terminals in")
                    Picker("Open new terminals in", selection: $settings.newTerminalPlacement) {
                        ForEach(NewTerminalPlacement.allCases) { placement in
                            Text(placement.title).tag(placement)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 180)
                }

                GridRow {
                    Text("Scrollback lines")
                    HStack(spacing: 6) {
                        TextField("Scrollback lines", value: $settings.scrollbackLines, format: .number)
                            .labelsHidden()
                            .multilineTextAlignment(.trailing)
                            .frame(width: 80)
                        Stepper(
                            "Scrollback lines",
                            value: $settings.scrollbackLines,
                            in: AppSettings.scrollbackLinesRange,
                            step: 500)
                            .labelsHidden()
                    }
                }
            }

            Text("Explicit split commands, including ⇧⌘N and ⇧⌘T, always open a split. Scrollback applies to every pane (500–10,000 lines); lowering it drops the oldest history in open panes.")
                .font(.callout)
                .foregroundStyle(.secondary)

            Divider()

            Text("Quit Behavior")
                .font(.headline)

            Picker("When quitting mTerm", selection: $settings.quitBehavior) {
                ForEach(QuitBehavior.allCases) { behavior in
                    Text(behavior.title).tag(behavior)
                }
            }
            .pickerStyle(.radioGroup)

            Text("Restoring and starting clean stop every terminal process; starting clean also removes saved panes but keeps workspace folders and app settings. Keep Terminals Running hands new terminals to a background helper (mTerm Sessions) so their shells and agents keep running after you quit, after a crash and across updates; the next launch reconnects them. It applies to terminals opened after you choose it, and Quit and Close All Terminals (⌥⌘Q) still stops everything. An update relaunch always restores panes.")
                .font(.callout)
                .foregroundStyle(.secondary)

            Toggle("Save terminal scrollback", isOn: $settings.persistsScrollback)

            HStack(spacing: 10) {
                Button("Clear Saved Scrollback") {
                    checkpoints?.clearSavedScrollback()
                    didClearScrollback = true
                }
                .disabled(checkpoints == nil)
                if didClearScrollback {
                    Text("Cleared")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }

            Text("Restored panes show their previous output above a “restored” line, after a quit, an update or a crash. Saved scrollback stays on this Mac, is excluded from backups and is limited to the scrollback length. Clearing removes it from disk; open terminals save again at their next prompt while saving is on.")
                .font(.callout)
                .foregroundStyle(.secondary)

            Spacer()
        }
        .padding(8)
    }

    private var appearance: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Theme")
                .font(.headline)
            Text("Themes change the interface and terminal background/text/cursor colors. ANSI colors are configured separately in the ANSI Colors tab.")
                .font(.callout)
                .foregroundStyle(.secondary)

            ScrollView {
                LazyVGrid(
                    columns: [GridItem(.adaptive(minimum: 150), spacing: 10)],
                    alignment: .leading,
                    spacing: 10
                ) {
                    ForEach(MTermThemeID.allCases) { theme in
                        ThemeSwatchButton(
                            theme: theme,
                            isSelected: settings.themeID == theme,
                            action: { settings.themeID = theme })
                    }
                }
                .padding(.vertical, 4)
            }

            Spacer()
        }
        .padding(8)
    }

    private var typography: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("Terminal")
                .font(.headline)

            Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 14) {
                GridRow {
                    Text("Font family")
                    Picker("Font family", selection: $settings.terminalFontName) {
                        ForEach(TerminalFontCatalog.choices) { choice in
                            Text(choice.familyName).tag(choice.id)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 300)
                }

                GridRow {
                    Text("Pane content size")
                    Stepper(
                        "\(Int(settings.terminalFontSize)) pt",
                        value: $settings.terminalFontSize,
                        in: AppSettings.terminalFontSizeRange,
                        step: 1)
                        .frame(width: 170, alignment: .leading)
                }

                GridRow {
                    Text("Sidebar text size")
                    Stepper(
                        "\(Int(settings.sidebarFontSize)) pt",
                        value: $settings.sidebarFontSize,
                        in: AppSettings.sidebarFontSizeRange,
                        step: 1)
                        .frame(width: 170, alignment: .leading)
                }

                GridRow {
                    Text("Sidebar width")
                    Stepper(
                        "\(Int(settings.sidebarWidth)) pt",
                        value: $settings.sidebarWidth,
                        in: AppSettings.sidebarWidthRange,
                        step: 10)
                        .frame(width: 170, alignment: .leading)
                }
            }

            Divider()

            HStack {
                Text("Changes apply immediately to every terminal pane.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Reset Typography") {
                    settings.resetTypography()
                }
            }

            Spacer()
        }
        .padding(8)
    }

    private var ansiColors: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("ANSI Palette")
                .font(.headline)
            Text("Normal colors are on the left; bright variants are on the right.")
                .font(.callout)
                .foregroundStyle(.secondary)

            LazyVGrid(
                columns: [GridItem(.flexible()), GridItem(.flexible())],
                alignment: .leading,
                spacing: 10
            ) {
                ForEach(Self.ansiEntries) { entry in
                    ColorPicker(
                        entry.name,
                        selection: ansiBinding(at: entry.index),
                        supportsOpacity: false)
                        .padding(.horizontal, 10)
                        .frame(height: 34)
                        .background(Color.primary.opacity(0.05))
                        .clipShape(RoundedRectangle(cornerRadius: 7))
                }
            }

            HStack {
                Text("Colors update live without restarting shell processes.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Reset ANSI Colors") {
                    settings.resetANSIColors()
                }
            }
            .padding(.top, 4)
        }
        .padding(8)
    }

    private func ansiBinding(at index: Int) -> Binding<Color> {
        Binding(
            get: { Color(hex: settings.ansiColors[index]) },
            set: { settings.setANSIColor(Self.rgbHex(from: $0), at: index) })
    }

    private static func rgbHex(from color: Color) -> UInt32 {
        guard let converted = NSColor(color).usingColorSpace(.sRGB) else { return 0 }
        let red = UInt32((converted.redComponent * 255).rounded())
        let green = UInt32((converted.greenComponent * 255).rounded())
        let blue = UInt32((converted.blueComponent * 255).rounded())
        return (red << 16) | (green << 8) | blue
    }

    private struct ANSIEntry: Identifiable {
        let index: Int
        let name: String
        var id: Int { index }
    }

    private static let ansiEntries = [
        ANSIEntry(index: 0, name: "Black"),
        ANSIEntry(index: 8, name: "Bright Black"),
        ANSIEntry(index: 1, name: "Red"),
        ANSIEntry(index: 9, name: "Bright Red"),
        ANSIEntry(index: 2, name: "Green"),
        ANSIEntry(index: 10, name: "Bright Green"),
        ANSIEntry(index: 3, name: "Yellow"),
        ANSIEntry(index: 11, name: "Bright Yellow"),
        ANSIEntry(index: 4, name: "Blue"),
        ANSIEntry(index: 12, name: "Bright Blue"),
        ANSIEntry(index: 5, name: "Magenta"),
        ANSIEntry(index: 13, name: "Bright Magenta"),
        ANSIEntry(index: 6, name: "Cyan"),
        ANSIEntry(index: 14, name: "Bright Cyan"),
        ANSIEntry(index: 7, name: "White"),
        ANSIEntry(index: 15, name: "Bright White"),
    ]
}

private struct UpdateSettingsView: View {
    @EnvironmentObject private var updates: UpdatePreferences

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Software Updates")
                .font(.headline)

            Toggle("Check for updates automatically", isOn: $updates.automaticallyChecksForUpdates)
            Toggle("Download and install updates automatically", isOn: $updates.automaticallyDownloadsUpdates)
                .disabled(!updates.allowsAutomaticUpdates)

            Text("mTerm checks once a day and asks when a new version is available. Automatic updates download in the background and install the next time mTerm quits, so running terminals are not interrupted. Skipping a version pauses reminders for 7 days; after that, only a newer release is offered. Check for Updates… in the mTerm menu always checks right away.")
                .font(.callout)
                .foregroundStyle(.secondary)

            Spacer()
        }
        .padding(8)
    }
}

private struct ThemeSwatchButton: View {
    let theme: MTermThemeID
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        let p = theme.palette
        Button(action: action) {
            HStack(spacing: 9) {
                ZStack {
                    RoundedRectangle(cornerRadius: 6)
                        .fill(p.terminal)
                    VStack(spacing: 3) {
                        RoundedRectangle(cornerRadius: 2)
                            .fill(p.accent)
                            .frame(width: 12, height: 3)
                        Circle()
                            .fill(p.accent)
                            .frame(width: 7, height: 7)
                    }
                }
                .frame(width: 26, height: 26)
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(p.border, lineWidth: 1))

                Text(theme.displayName)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(p.text)
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 9)
            .frame(height: 42)
            .background(
                RoundedRectangle(cornerRadius: 9)
                    .fill(isSelected ? p.accent.opacity(0.14) : p.terminal.opacity(0.4)))
            .overlay(
                RoundedRectangle(cornerRadius: 9)
                    .stroke(isSelected ? p.accent : p.border, lineWidth: 1))
        }
        .buttonStyle(.plain)
    }
}

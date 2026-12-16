# Repository instructions

These instructions apply to the whole mTerm repository. `CLAUDE.md` contains
the deeper architecture notes; keep it synchronized when changing core app,
pane-layout, updater, or release behavior.

## Build and verify

- Use `swift build` for a normal build and `swift test` for the full test suite.
- Treat SourceKit/editor diagnostics as advisory; they are often stale here.
  Confirm Swift failures with the command-line build.
- A distributable build is not complete after `swift build -c release`. Run
  `./scripts/package.sh <version>` and verify the resulting
  `build/mTerm-<version>.dmg`.
- Preserve unrelated user changes in a dirty worktree.

## Architecture invariants

- mTerm is a SwiftPM executable with a manually bootstrapped `NSApplication`,
  not a SwiftUI `App`.
- `WorkspaceStore` is the `@MainActor` source of truth. Route session, grid,
  selection, maximize, and resize mutations through it.
- Preserve `PaneGrid.enforceInvariants()` and its no-empty/no-duplicate-pane
  guarantees.
- Keep every terminal session's SwiftTerm view alive. Hidden sessions are
  parked off-screen so their shell processes keep running.
- Keep terminal pane frames non-animated; intermediate PTY resizes create a
  SIGWINCH/prompt-redraw storm.
- Quitting stops every terminal process (`TerminalProcessRegistry`), helper
  shells included, except under `QuitBehavior.keepRunning`: then shells the
  session helper (`MTermSessionHost`, `mTerm Sessions.app`) hosts are
  untracked, released and detached so they survive ⌘Q, crashes and Sparkle
  updates; in-process shells still stop. The helper is the only detached-PTY
  mechanism; ad-hoc builds and helper failures fall back to in-process PTYs.
- Reattaching a helper session must never resize its PTY: pin the view to the
  PTY grid before adopting the descriptor and keep the pin until the pane is
  shown (`FileDroppableTerminalView.reattachedGrid`); a pane already visible
  is unpinned once, after `didReattach` applied its foreground state.
- Every restored agent pane, visible or hidden, types its resume at the
  shell's first idle prompt; never defer it to when the pane is shown. Keep
  decoding the v1.1.66 `SessionSnapshot.resumeHeld` (never write it): a
  helper session reattached with that flag and an idle or unknown shell
  types its resume at once instead of discarding it.
- All live screen snapshots come from `TerminalScreenSerializer`
  (MTermSessionHost); the iPad `screen` frame uses `.remoteMirror`, whose
  bytes must not change.
- Keep `NSHostingView.sizingOptions = []` and the deck's top-leading alignment.
- Keep mTerm's child-process terminal identity and capability advertisement in
  `ShellIntegration.terminalBaseEnvironment`. OSC 8-capable CLI renderers rely
  on `FORCE_HYPERLINK=1`; preserve the user's explicit `0` opt-out.
- Keep agent attention notifications on official event channels: Claude Code's
  `Notification` hook via allowlisted OSC 777 `terminalSequence`, and Codex
  TUI's built-in notifications via invocation-scoped OSC 9 config. Generated
  shims/plugins must not edit user/project agent settings. Accept Codex OSC 9
  only while `codex` is the pane's foreground command and never copy its raw
  message into Notification Center. Native alerts must remain background-only
  with click-through to the originating session.
- Use `MTermTheme` rather than reintroducing system colors.
- iPad remote: keep `Sources/mTerm/Remote/RemoteProtocol.swift` byte-identical
  with the copy in the `mterm-app` repo's `MTermRemoteKit` package. Only real
  client actions (open, input, claim) may move a session's PTY size to the
  iPad; passive attach/viewport reports must not, and local Mac input hands
  the session back before it is delivered.

## Pane shortcuts

`grid.paneIDs` defines visual shortcut order: left-to-right columns and then
top-to-bottom panes. `WorkspaceStore.focusGridPane(at:)`, the `⌘1…⌘6` Panes
menu, and each header's `⌘N` badge must remain in sync. The badge belongs
immediately to the left of the maximize/restore button and is shown only for a
visible grid pane.

## Dependencies

- Keep the pinned `luanzt/SwiftTerm` fork. It disables buffer reflow to prevent
  duplicated shell prompts during resize, exposes separate resting/highlight
  link colors plus an activation-aware pointing-hand cursor, keeps a manual
  selection alive while output streams with mouse tracking off, erases
  Sixel/iTerm2 image cells that are erased or overwritten, adopts/releases a
  PTY the session helper forked, and exposes the mode/buffer accessors the
  snapshot writer needs; do not silently switch to upstream.
- Sparkle is the in-app updater. Keep the standard updater controller retained
  by `MTermAppDelegate` and keep Check for Updates wired to it.
- Packaging must embed `Sparkle.framework`, add its executable rpath, include
  the Sparkle feed/public-key Info.plist values, preserve nested signatures, and
  verify the completed bundle. It must also assemble
  `Contents/Helpers/mTerm Sessions.app` from `mterm-session-host`, sign it
  first with the app's identity and `--identifier com.luanzt.mterm`, and check
  that its designated requirement equals the app's.

## Releases

Use `.claude/skills/release-app/SKILL.md` for the full release workflow. In
summary:

1. `./scripts/package.sh <version>`
2. `./scripts/generate-appcast.sh <version>`
3. Publish tag and GitHub Release with the generated DMG.
4. After the asset is public, publish `build/appcast.xml` as root
   `appcast.xml`.

Do not publish a tag/release if packaging, appcast generation, EdDSA
verification, or tests fail. The Sparkle private key lives only in the macOS
Keychain account `mterm-ed25519`; never commit or log it. The app is signed with
a stable self-signed identity (`mTerm Self-Signed`, via
`scripts/create-signing-cert.sh`) so macOS keeps granted permissions across
updates; it is not Apple-notarized, so do not describe it as notarized.

When Codex creates a commit in this repository, include:

`Co-authored-by: Codex <codex@openai.com>`

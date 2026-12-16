# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Commands

```bash
swift build                       # build
swift test                        # run all tests
swift run mTerm                   # build & launch the app (macOS GUI window)
.build/debug/mTerm &              # launch an already-built binary in the background

# Build a distributable, Sparkle-enabled app/DMG and prepare its signed feed:
./scripts/package.sh 1.2.3
./scripts/generate-appcast.sh 1.2.3

# Run a single test / suite (XCTest name filter):
swift test --filter WorkspaceStoreTests
swift test --filter WorkspaceStoreTests/testToggleMaximizeCollapsesThenRestoresLayout
```

Editor (SourceKit) diagnostics in this project are frequently **stale/false**
(e.g. "Cannot find MTermTheme in scope" right after adding a file). Trust
`swift build` / `swift test`, not the inline diagnostics.

## Big picture

mTerm is a macOS terminal-multiplexer app: a SwiftPM **executable** (not a SwiftUI
`App`). `main.swift` boots `NSApplication` with an `MTermAppDelegate`
(`mTermApp.swift`) that manually builds the macOS menus and hosts the SwiftUI
`WorkspaceView` in an `NSWindow` via `NSHostingView`.

The manual menu currently owns these app-wide commands:

- mTerm ▸ About mTerm — opens AppKit's standard About panel with only the
  marketing version; the duplicate build-version suffix is intentionally hidden.
- mTerm ▸ Check for Updates… — Sparkle's standard updater UI.
- mTerm ▸ Settings… — ⌘, opens the retained typography/ANSI settings window.
- File ▸ New Terminal — ⌘N creates an ungrouped OPEN SESSIONS terminal in the
  focused pane; ⇧⌘N opens it as another pane, or replaces the focused pane when
  all six slots are occupied.
- File ▸ New Workspace Terminal — ⌘T creates a terminal in the focused
  session's workspace and replaces that pane; ⇧⌘T opens another pane with the
  same six-pane fallback. Both are no-ops when the focused session is ungrouped.
- Edit ▸ Copy / Paste — ⌘C / ⌘V route through the responder chain. There is no
  Select All shortcut.
- View ▸ Toggle Sidebar — ⌘B.
- Panes ▸ Toggle Pane Maximize — ⌥F maximizes the focused pane or restores
  its previous layout.
- Panes ▸ Open Repository in Cursor — ⌘R opens the repository containing the
  focused pane's live directory (nearest `.git` ancestor, else the directory
  itself) through Cursor's bundled CLI with `--reuse-window`: a window already
  showing it is focused, otherwise the last active window switches to it, so
  no window is added. Disabled when Cursor is not installed.
- Panes ▸ Pane 1…6 — ⌘1…⌘6, in the same visual order as `grid.paneIDs`.
- Panes ▸ Start or Finish Dictation — ⌘E (macOS 26+ only, see Voice dictation).

- `hosting.sizingOptions = []` is deliberate: without it, each SwiftTerm view's
  intrinsic width propagates up and AppKit grows the *window* when you add a pane.
- The main window is an `MTermWindow`: its transparent titlebar makes AppKit
  ignore titlebar double-clicks, so `MTermWindow.sendEvent` performs the system
  "Double-click a window's title bar" action itself (zoom when unset), skipping
  the traffic lights and titlebar accessories.

### Application and terminal lifecycle

The main window's close button intentionally does **not** close its
`NSHostingView`: `MTermAppDelegate.windowShouldClose` hides mTerm and returns
`false`. Reopening from the Dock unhides and fronts that same window instance, so
every SwiftTerm view, PTY, process, SSH connection, live command, and scrollback
continues untouched. Settings remains an ordinary closeable retained window.
`applicationShouldTerminateAfterLastWindowClosed` must stay `false`, and the main
window uses the stable `mTerm.mainWindow` frame autosave name.
Notification click-through must unhide the application before fronting the main
window and selecting the originating session.

`⌘Q` has deliberately different semantics. `applicationShouldTerminate` applies
a `TerminationPlan`: the persisted `QuitBehavior`, except that a Sparkle update
relaunch (`UpdateReminderPolicy.updaterWillRelaunchApplication`) always
restores (with `.keepRunning` its sessions simply survive). With
`.restorePanes` and `.keepRunning` it first writes every pane's final
scrollback checkpoint (when scrollback saving is on), stops the checkpoint
scheduler, and synchronously flushes the durable workspace snapshot;
`.startClean` cancels pending writes and removes that snapshot and all saved
scrollback so the next launch starts with one ungrouped shell. Clean quit
preserves workspace folders and app settings. Then event monitors are removed,
helper-hosted sessions are handled (below), `TerminalProcessRegistry
.terminateAll(force: true)` runs, and both hosting views are dismantled. Final
checkpoints must run before `terminateAll` and before the views are dismantled.
Do not route quit through session-close mutations or make process cleanup
conditional: outside `.keepRunning`, quitting must release shells, Node,
Claude, Codex, and other processes still owned by mTerm's terminal Unix
sessions, helper-hosted ones included (the registry tracks those too).

#### Keep Terminals Running (session helper, Tier A)

The only detached-PTY mechanism is the session helper (`MTermSessionHost`
library + `mterm-session-host` executable, shipped as
`mTerm.app/Contents/Helpers/mTerm Sessions.app`). It is used only for shells
started while `QuitBehavior.keepRunning` ("Keep Terminals Running") is
selected; the setting affects shells started afterwards, and in-process
shells never move. `TerminalSessionHosting` (Store/TerminalSessionHosting.swift,
`@MainActor`) owns the connection, is the single reader of
`SessionHostClient.events`, and maps session IDs to panes:

- Launch: `SessionHostLauncher.connectOrLaunch()` runs lazily before the first
  shell starts. The launcher clones the helper bundle (APFS clone) to
  `~/Library/Application Support/mTerm/session-host/<cdhash>/app.noindex/`,
  validates it against the running app's designated requirement, and starts it
  as a non-persistent launchd job; a `swift build` binary uses the executable
  next to it (development mode). Socket, token and pid file live in that 0700
  `session-host` directory (socket `host-v1.sock`, 0600; a short `/tmp`
  fallback for long paths), authenticated by token + peer uid on the helper's
  side; the client refuses a socket directory that is not a 0700,
  non-symlinked directory it owns, or a listener running as another user.
  Snapshots drop their oldest history to fit one frame
  (`SessionHostProtocol.maxSnapshotBytes`), and an oversized frame is refused
  before it is sent instead of costing the connection. Ad-hoc builds,
  launchd failures and crash loops (5 per 60 s) fall back to in-process PTYs
  with one non-modal notice per run (`SessionHostNoticeBanner`).
- Spawn: `TerminalHostView`'s start path asks `route(for:)`; the helper forks
  the exact executable/args/env/cwd of the in-process path at the view's grid
  and pixel size (after the cold seed), and the view adopts the passed master
  fd (`LocalProcessTerminalView.adoptProcess`). Sizing, input, OMP's
  `tcgetpgrp` lookup and the iPad tee all work on that fd unchanged.
- Quit with `.keepRunning`: helper-backed sessions are untracked in the
  registry first, then each pane `releaseProcess`es (data already read reaches
  the view), captures a `.full` live snapshot and `detach`es with its
  foreground state; `applicationShouldTerminate` returns `.terminateLater` for
  at most 3 s. A session whose detach does not complete still survives: the
  helper keeps it when the connection drops and rebuilds its screen from the
  last Tier B checkpoint (also what happens on an app crash). Once the quit
  began, a spawn or attach that lands is not adopted (the helper keeps it),
  nothing new starts, and a pane torn down by the 3 s cap releases its
  descriptor instead of signalling the shell. In-process
  shells are terminated as usual. "Quit and Close All Terminals" (⌥⌘Q, shown
  only with `.keepRunning`) and the other quit settings `kill` + `forget`
  every helper session instead; so do closing a session, removing a workspace
  and iPad `terminate`.
- Next launch: `start(knownSessionIDs:)` lists the helper's sessions even with
  the setting off (survivors are never stranded); live sessions the workspace
  names are reattached, dead ones forgotten (cold restore), unnamed live ones
  killed unless the snapshot was unreadable. A reattaching pane pins its grid
  to the PTY's (`FileDroppableTerminalView.reattachedGrid`) *before* adopting
  the fd; `attach` itself never unpins, so attaching never resizes a PTY (no
  SIGWINCH, no agent replay). A hidden pane keeps the pin until it is shown; a
  pane visible at attach time is unpinned by the coordinator right after
  `didReattach`, so its one resize already has the reattached foreground
  command and reflow in place. It feeds the helper's snapshot, skips the
  cold seed and the resume command (`reportReattached` marks the restore
  acknowledged), and applies `DetachedMetadata`: foreground command (agent
  detection; unknown after a crash = the recorded agent), cwd, agent title and
  Claude/Codex attention that arrived meanwhile. Exception: a v1.1.66
  snapshot whose resume was still held, never typed, when mTerm quit
  (`SessionSnapshot.resumeHeld`, see below) and whose helper shell is idle or
  unknown stays `.pending` with its descriptor; the pane types it at once.
  A pane closed while its spawn or attach was in flight `releaseProcess`es the
  PTY it adopted before the helper session is killed.
- Exit: an adopted process reports `processTerminated` with a nil exit code;
  the helper's `exited` event runs the same idempotent pane handling, then the
  helper record is forgotten.
- Reboot/logout ends the helper; the next launch cold-restores (below).

Not covered by host-side tests: the launchd bootstrap of the cloned bundle,
TCC attribution to the helper, Local Network, Gatekeeper on the copy, and a
Sparkle update replacing the app while the helper runs.

#### Cold scrollback restore

Each pane's normal buffer (scrollback tail + screen, with SGR) is saved by
`TerminalCheckpointScheduler` into `TerminalHistoryStore`:
`~/Library/Application Support/mTerm/terminal-history/<session-uuid>/`
`checkpoint.ansi` + `meta.json` (`endedAt` is `null` while restorable).
Directories are 0700, files 0600 (temp file + rename, modes set explicitly),
the root is excluded from backup, and the session helper's crash recovery reads
the same layout. Every snapshot comes from one writer,
`TerminalScreenSerializer` (MTermSessionHost): `.remoteMirror` for the iPad
`screen` frame (bytes unchanged), `.full` for helper attach/detach (adds mouse
mode + encoding, focus reporting, origin/autowrap/insert/keypad, cursor
visibility, styled history under an alternate screen), and `checkpoint`, which
never writes the cursor, modes or alternate screen, trims trailing blank rows
so the fresh shell starts below the last content row, caps lines at the
scrollback setting, and keeps normal-buffer colors while the alternate screen
is active.

Triggers: OSC 633 `idle` (after a 0.25 s prompt settle), app hide/resign
active, a dirty-gated timer (2 s quiet, at most every 30 s while streaming,
and never sooner than 30 s after the pane's previous checkpoint, so bursty
output costs at most two periodic writes a minute; the timer exists only while
a pane is dirty), a final pass at quit, and a shell that exits on its own. A
capture whose bytes equal the last checkpoint written (SHA-256) is not written
again. The dirty flag comes from
`FileDroppableTerminalView.onOutputActivity`, a hook independent of
`onOutput` (owned by `RemoteControl`). An agent `run` marker takes one
synchronous `preAgent` checkpoint and freezes the pane until the shell is idle
again, because Claude/Codex/OMP replay their own transcript on resume and clear
scrollback on SIGWINCH. Both the `idle` and the `run` marker reach the
scheduler synchronously from the OSC handler (`checkpointShellIdle` /
`checkpointBeforeAgent`), so a prompt and a typed-ahead agent parsed in one
output batch keep their order. The freeze is tracked even while saving is
off. Reattach reads only `meta.json` (`restorableMeta`). Captures run one pane
per main run-loop turn and are skipped while synchronized output is active;
file I/O is serialized on a utility queue. Closing a session unregisters its
pane from the scheduler (`onCloseSession`) before its history is deleted, and
the store drops any later save for a deleted session, so a close always wins
over a queued or in-flight write.

At launch only sessions restored from the snapshot are seeded, once. The
`startShell` closure feeds the checkpoint, CRLF and a dim
`── restored · <date time> ──` line before `startProcess`; the view already has
its real frame, so nothing is resized. History of sessions the snapshot no
longer names is pruned after it loads, never when the snapshot was unreadable.
Settings ▸ General has "Save terminal scrollback" (default on; turning it off
deletes saved scrollback) and "Clear Saved Scrollback".

### State: `WorkspaceStore` (Store/WorkspaceStore.swift)

Single `@MainActor ObservableObject`, the source of truth for everything:
`sessions`, `workspaces` (folders), selection/hover/drag IDs, and the `grid`.
All mutations (create/close/hide/place/maximize/resize) go through it. Workspace
folders remain persisted in UserDefaults. Durable terminal state is separately
written atomically to
`~/Library/Application Support/mTerm/workspace-v1.json` through
`WorkspaceSnapshotStore`: ordered sessions, stable titles/manual-rename flags,
last CWD, workspace IDs, visible and saved/maximized grids, geometry, selection,
sidebar state, terminal sequence, and an exact active-agent locator with its
optional launch context (`agentLaunch`), and each pane's last on-screen size
(`lastVisiblePaneSize`, preloaded into `ParkedPaneFrames`). Writes are
debounced after mutations and synchronously flushed before quit. Snapshot decode
and repair remove orphan/duplicate/over-capacity panes, clamp geometry, detach
missing workspaces, fall back to home for a vanished CWD (dropping that pane's
agent resume), keep one pane per agent locator, and leave malformed or
unsupported files untouched until the user makes a new durable mutation.
PIDs, process status, transient agent titles, working/attention state, hover,
drag, resize, and find UI are runtime-only and must not be added to the schema.
`savedGrid` backs maximize↔restore and is cleared by any structural grid change.
Keyboard creation commands explicitly target `selectedSessionID`. A normal
sidebar session click replaces the focused pane; it must not use the last-hovered
pane because that hover becomes stale after the pointer enters the sidebar.
Command-click adds a hidden session as a split, or focuses it if it is already
visible, retaining the normal six-pane fallback when the grid is full. Sidebar
creation actions also replace the focused pane; stale hover state must not
override an explicit pane selection.
`renameSession` is the only user-title mutation path. A manually renamed stable
title is shared by the sidebar, pane header, and notification subtitle, and takes
precedence over later transient Claude/Codex OSC titles for that session.
Workspace folder rows expose creation in the active pane or a split, Finder and
path actions, and a display-name-only rename. Removing a workspace asks for
confirmation, closes all of its terminal sessions and their process trees, but
never deletes the folder on disk.
Session rows expose active-pane/split opening, a fresh terminal in the same live
directory, Finder/path actions, rename, and close. Double-clicking a session row
renames it inline; Return or focus loss commits, while Escape cancels.
The two open actions are disabled while that session is already visible because
the pane-grid invariant forbids showing the same terminal view more than once.

### Appearance settings: `AppSettings` (Store/AppSettings.swift)

`AppSettings` is the persistent `@MainActor ObservableObject` for terminal font
family, terminal content size, sidebar text size and width, the 16-color ANSI
palette, and the
default new-terminal placement. The placement defaults to the current pane;
normal creation actions honor it, while explicitly split-labelled actions and
⇧⌘N/⇧⌘T always request a split. The app delegate owns one instance and injects
it into both `WorkspaceView` and the
retained Settings window. Values are validated when loaded from UserDefaults;
the defaults remain the Meslo/system-monospace 14 pt terminal, 13 pt sidebar,
and `MTermTheme.ansiPalette`. Font and palette updates must be applied to the
existing SwiftTerm views rather than recreating them or their shell processes.
The sidebar width defaults to 250 pt, is clamped to 180–420 pt, persists, and can
be changed either in Settings or by dragging its trailing divider without animation.
Terminal scrollback (`scrollbackLines`) defaults to 3,000 lines, is clamped to
500–10,000, persists, and falls back to the default for invalid stored values.
Sidebar and pane-header text has no font-family setting: it is always the
system font (`SidebarFont`), with a cascade list to the bundled JetBrainsMono
Nerd Font Mono so the Nerd Font icons OMP puts in session titles render. The
font is a SwiftPM resource registered for the process at launch;
`scripts/package.sh` must copy `mTerm_mTerm.bundle` into `Contents/Resources`.

### Layout model: `PaneGrid` (Models/PaneGrid.swift)

Pure value type: `columns` of `GridColumn`, each column has `widthFraction` and
1–2 panes (`rowFraction` splits a 2-pane column). Max 3 columns. Drag-drop uses
`DropZone` (center/left/right/top/bottom) via `allowedZones` + `place`.
`enforceInvariants()` **self-heals** after every mutation: removes duplicate pane
IDs (a UI drag race can momentarily duplicate one) and empty columns. This
invariant is the subject of `PaneGridTests`, `PaneGridHealTests`, and
`GridInvariantFuzzTests` — preserve it.

`PaneGrid.paneIDs` is also the canonical pane-shortcut order: columns from left
to right, then panes from top to bottom within each column. Both
`WorkspaceStore.focusGridPane(at:)` and `shortcutNumber(for:)` must derive from
that same array. Visible pane headers show the matching `⌘N` badge immediately
to the left of the maximize/restore button; hidden sessions have no shortcut.
Keep the badge and header buttons horizontally fixed so a long agent title can
truncate without collapsing those controls. Pane headers provide maximize and
hide controls. While the pointer is over the hide button, holding Command changes
its minus icon to an x; clicking in that state closes the terminal session rather
than merely hiding its pane. Closing is also available from the sidebar row.

Visible panes can be dragged from anywhere in their header, including its empty
space and controls; ordinary clicks on header controls still perform their
actions. Pane drag is disabled while maximized. A center drop swaps the two
visual slots, while edge drops move the source beside/above/below the target
without hiding a session. Capacity checks run after hypothetically removing the
source, allowing same-column row reorder and reuse of a column freed at the
three-column limit.
Unavailable edges are excluded from hit-testing so the remaining target area
falls back to a stable center swap rather than silently cancelling the drop. New
row moves reset that column to 50/50. Keep this pane-move state distinct from
sidebar session drags, whose center drop retains its open/replace behavior.

### Rendering: `WorkspaceView.swift`

`TerminalDeck` lays panes out by **absolute frame + offset** inside a
`ZStack(alignment: .topLeading)`, from rects computed in `paneFrames(in:)`
(fraction math + a `gutter` inset so panes float with gaps). Critical, non-obvious
constraints learned the hard way:
- Every `SessionRecord` renders a `TerminalPane`; sessions **not** in the grid are
  parked off-screen (opacity 0) so their shell process keeps running. Never
  destroy a hidden session's view to "save resources".
- `ParkedPaneFrames` (owned by `WorkspaceStore`, sizes persisted in the
  snapshot) parks a session at its **last visible size**, not the deck
  size. Resizing on park/unpark sends SIGWINCH, and Claude Code/OMP answer it by
  clearing scrollback (ED3) and replaying the transcript; a scrolled-back
  SwiftTerm viewport stays pinned through that replay and lands at the top.
  Resizes that do reach the PTY (window resize, split, a differently sized
  cell) snap an agent pane to the bottom in `Coordinator.sizeChanged` so the
  replay is followed; plain shells keep their scrolled-back position.
- The deck's outer `.frame(..., alignment: .topLeading)` alignment is **required** —
  `.offset` doesn't contribute to intrinsic size, so a centered frame would shift
  every pane right / overflow.
- A pane's frame must **never animate**. SwiftTerm resizes the PTY on each
  intermediate size, so an animated width change becomes a SIGWINCH storm that
  makes the shell reprint its prompt repeatedly. Do not add `.animation` around
  pane frames.
- A *deliberate* divider/window drag is also a stream of intermediate sizes, so
  the same storm applies. `WorkspaceStore.beginPaneResize`/`endPaneResize` post
  `mtermPaneResizeBegan/Ended`; each terminal defers its child-PTY winsize for the
  drag and flushes the final size once on release (window live-resize does the same
  via `viewWillStartLiveResize`). The local emulator still resizes live, so display
  stays correct — only the child SIGWINCH is coalesced. Drive this through
  NotificationCenter, **not** a `@Published`/`updateNSView` binding: reading resize
  state in a pane body while a drag mutates it trips a SwiftUI AttributeGraph cycle.
- Keep `TerminalPane` explicitly constrained to the `GeometryReader` size and
  keep its conversation title compressible/truncated. Agent titles can be much
  wider than a split pane; allowing either the title or SwiftTerm's intrinsic
  width to win makes the next pane appear to overlap the existing one.
- Agent session rows (Claude Code, Codex, OMP; never plain shells or workspace
  folder rows), visible in a pane or not, show round badges for the branch
  checked out in the session's working directory: the Bookclubz Linear ticket
  the branch names (`boo-<n>` → `linear.app/bookclubs/issue/BOO-<n>/`), then the
  pull request as a PR glyph colored by GitHub state; clicking opens either.
  `SessionPullRequestStore` (Store/SessionPullRequests.swift) runs
  `gh pr view` per directory when a session appears or changes directory, on
  selection (throttled), when an agent turn ends, and every 3 minutes, and
  re-reads the branch (git only, so the ticket works without `gh`) when a
  session appears or moves, an agent turn ends, or a shell command finishes.
  Trunk branches (`main`/`master`/`develop` and `origin/HEAD`) never show a PR.
  Without `gh` or network it keeps the last PR badge instead of clearing it.

### Terminal bridge: `TerminalHostView.swift`

`NSViewRepresentable` around SwiftTerm's `LocalProcessTerminalView`. The shell is
started from a **frame-change observer** (not `updateNSView`) the first time the
view has a real non-zero frame, so the PTY's initial winsize matches the pane and
prompts don't reprint on startup. `TerminalDeck.paneFrames` has a stderr tripwire
that logs `MTERM_GRID_ANOMALY` if a pane is ever duplicated/orphaned/missing a frame.
The bridge's focused-terminal key monitor maps Shift-Return and
Shift-keypad-Enter to LF (the same terminal input as Ctrl-J), so agent TUIs
insert a newline while plain Return keeps its normal CR/submit behavior.
Finder file drops are registered directly on the `FileDroppableTerminalView`
subclass rather than on a surrounding SwiftUI modifier: AppKit routes dragging
sessions to the embedded `NSView`. A drop focuses its pane and sends one escaped
path per file, using bracketed paste when the terminal mode requests it so
image-aware agent TUIs can attach Simulator screenshots. OMP is the sole
exception: image drops use one raw bracketed path without trailing whitespace,
even before bracketed-paste mode is observed. Clipboard bitmap interception and
temporary PNG materialization run for OMP and Codex: SwiftTerm's native paste
forwards only clipboard *text*, so a copied bitmap would otherwise be dropped.
The materialized PNG is routed through the same file-drop channel (raw bracketed
path for OMP, shell-escaped path for Codex). Claude keeps native paste handling
because Claude Code reads the OS clipboard itself.
Standard OSC 7 current-directory reports flow through the process delegate into
`WorkspaceStore`, which updates the folder label shared by the pane header and
sidebar without recreating the persistent terminal view. mTerm's own `precmd`
marker also carries the percent-encoded `$PWD` (`OSC 633;idle;<pwd>`), so the
folder follows `cd` without OSC 7.
The same shell-integration foreground marker (OSC 633 `run`/`idle`) also toggles
`Terminal.reflowOnResize`: on while a foreground program owns the pane so its
normal-buffer output rewraps across width changes (e.g. `yarn start` logs stay
un-clipped after shrink-then-widen), off again at the shell prompt so the prompt
never duplicates. Alt-screen TUIs are unaffected — their buffer has no scrollback,
so reflow stays disabled there regardless.
Sidebar session rows resolve single-click, Command-click, and double-click from
one tap handler. Do not install competing single/double SwiftUI tap gestures:
that defers every pane switch until macOS's double-click interval expires.
Clicking inside a pane's terminal selects that pane from
`FileDroppableTerminalView.mouseDown` (`TerminalHostView.onSelect`), not a
SwiftUI `.onTapGesture`: the gesture could miss a click that AppKit still made
first responder, so typing went to one pane while the highlight stayed on another.
`TerminalHostView.updateNSView` also applies changed font, ANSI, and scrollback
settings to that same persistent view. It caches the last applied values in its
coordinator so unrelated SwiftUI updates do not repeatedly reset fonts, palettes,
scrollback, or PTY size. Scrollback is set in `makeNSView` before the shell starts
(replacing SwiftTerm's 500-line default); lowering it later trims the oldest
normal-buffer history in every open pane, hidden ones included. It never resizes
the PTY.
The standalone SwiftTerm `NSScroller` is hidden to remove the trailing gray bar;
scrollback remains enabled through SwiftTerm's direct wheel/trackpad handling.
`TerminalProcessRegistry` records each PTY shell's Unix session ID, in-process
and helper-hosted alike. Closing a session, removing a workspace, and quitting
mTerm (except helper sessions handed back under "Keep Terminals Running", which
are untracked with `release` first) signal every process still in
the corresponding terminal session, then escalate from SIGTERM to SIGKILL after
a short grace period. Cleanup is app-owned and must not depend only on SwiftUI's
eventual `dismantleNSView`; that hook remains an idempotent fallback and releases
SwiftTerm's PTY resources.

Every restored terminal still starts a normal interactive login shell (`-l`),
never a persisted arbitrary command or `-lc` — except a session reattached
live from the session helper, which starts nothing and types nothing. A
`TerminalRestoreCommandCoordinator` owns one typed restore intent for the
lifetime of that terminal view. After OSC 633 reports the shell's first idle
prompt, in a visible or hidden pane alike, the bridge reports idle to
`WorkspaceStore`, marks restoration launched, then sends Ctrl-U (clearing
typed-ahead input) and exactly one safely shell-quoted command plus CR:
`claude [flags] --resume <uuid>`, `codex resume [flags] <uuid>`,
`codex resume [flags] -- <exact-name>`, or `omp [flags] --resume <session-file>`.
The `--` delimiter prevents a name such as `--last` from becoming a CLI option.
This ordering preserves the first pending locator while allowing a failed
command that returns to idle to clear it and avoid a relaunch loop. Hidden
panes are not deferred: their agent title and icon are runtime-only, so a pane
that waited to be shown sat as a plain "Terminal N" shell until clicked.
Compatibility: v1.1.66 held a hidden pane's command until it was shown and
wrote `resumeHeld: true` while it was held. That field is decode-only
(`WorkspaceStore.wasResumeUntypedAtQuit`, never written back). With "Keep
Terminals Running" such an idle shell survives in the helper; on reattach the
flag tells "never typed" from "agent still running" (also after a crash, when
the helper reports no shell state), so the pane types the resume right away
(or at the next idle if another command runs) instead of discarding it.
Snapshot repair keeps one claim per locator (selected pane, then a visible
pane, then sidebar order) and drops a resume whose directory vanished.

`[flags]` replays an allowlist recorded when the agent started: `preexec`
emits the first line of an agent command's full alias-expanded text (`$3`;
zsh's `$2` is size-limited and drops words past ~80 characters),
percent-encoded and only when it is ≤ 2048 bytes (counted under `LC_ALL=C`,
the unit the parser checks), and `AgentLaunchArguments` keeps only `--model`,
`--effort`, `--permission-mode`, `--add-dir`, `--dangerously-skip-permissions`,
`--allow-dangerously-skip-permissions` for Claude; `-m/--model`,
`-p/--profile` for Codex; `--model`, `--thinking`, `--profile` for OMP.
Positional prompts, `--resume`/`--continue`, values with shell expansions and
anything else are never replayed, and stored values are re-validated before
use. Claude's live effort level and permission mode (from its `Stop` hook)
override the launch flags and are replayed as recorded, `bypassPermissions`
included; a session launched with `--dangerously-skip-permissions` whose
replayed mode is another one gets `--allow-dangerously-skip-permissions`
instead, so it can still switch back into bypass. The launch context
(`SessionSnapshot.agentLaunch`, optional, schema version unchanged) also
records the shell directory at launch; the restored shell starts there
instead of typing `cd … &&`, which would make `cd` the foreground command and
break identity capture.

OMP emits no session identity, so on each OMP run-state title change the bridge
asks `OMPSessionLocator` for the `…/sessions/…/*.jsonl` file the PTY's
foreground process group leader holds open for writing (libproc, shortest path
wins over nested subagent transcripts). That tracks `/new` and `/resume` inside
OMP. A session file that no longer exists is not resumed.

`ShellIntegration.terminalBaseEnvironment` replaces inherited terminal identity
with `TERM_PROGRAM=mTerm`, advertises true color, and defaults
`FORCE_HYPERLINK=1` because SwiftTerm supports OSC 8 but generic
`xterm-256color` detection cannot know that. This lets Claude/Ink-style CLIs emit
compact labels such as `#2761` with the URL embedded instead of printing a
fallback `#2761 (https://…)`. Preserve an explicit `FORCE_HYPERLINK=0` opt-out.

### Agent attention notifications

Agent notifications are event-driven, not inferred from rendered terminal
output or an idle timer.

#### Claude Code

1. `ClaudeIntegration.writeFiles()` creates a local Claude plugin under
   `~/Library/Application Support/mTerm/claude-notifications`.
2. The generated zsh startup file prepends a narrow `claude` executable shim to
   that pane's `PATH`. The shim preserves all CLI arguments and adds only
   `--plugin-dir`; it does not edit `~/.claude/settings.json`, and plugin hooks
   merge with existing user/project hooks.
3. The plugin listens to Claude Code's official `Notification` event for
   `permission_prompt`, `idle_prompt`, `elicitation_dialog`,
   `agent_needs_input`, and `agent_completed`. Its hook returns an allowlisted
   `terminalSequence` containing the private
   `OSC 777;notify;mTerm Claude;<kind>` payload. It never includes prompt/tool
   content.
4. `TerminalHostView` receives that OSC on the originating PTY and forwards it
   with the pane's session ID. `AgentNotificationCoordinator` posts a native
   `UNUserNotificationCenter` alert only while `NSApp` is inactive. Clicking it
   activates mTerm and focuses/reopens the originating session.

The plugin also listens to Claude Code's official `UserPromptSubmit`, `Stop`,
`StopFailure`, `PostCompact`, `SessionStart`, and `SessionEnd` lifecycle events
and emits distinct private
`OSC 777;state;mTerm Claude` `turn_started`/`turn_completed` payloads. Claude
ignores hook output for `StopFailure`, so the executable shim captures the
pane's controlling PTY before launching Claude and that handler writes the same
non-notifying completion sequence to it directly. A manual `PostCompact` clears
the turn because Claude emits no `Stop` for `/compact`; automatic compaction does
not clear it because the same turn continues. `SessionStart` clears stale work
for startup/resume/`/clear`, and `SessionEnd` is the final lifecycle boundary.
These payloads drive only the sidebar spinner; they are never forwarded as
attention notifications and do not inspect prompt, transcript, or assistant
message fields.

For `SessionStart`, the hook also extracts only `session_id` from stdin and
returns the private `OSC 777;session;mTerm Claude;<uuid>` sequence before its
completion sequence. The Swift parser accepts that UUID only while shell
integration says Claude owns the pane. Startup, resume, clear, compact, and fork
therefore replace the stable resume locator without reading a transcript or
modifying user/project Claude settings. For `Stop` (non-subagent only), the hook
extracts only the `effort.level` (one of low/medium/high/xhigh/max) and
`permission_mode` (`^[A-Za-z]{1,32}$`) metadata and returns
`OSC 777;effort;mTerm Claude;<level>` / `OSC 777;mode;mTerm Claude;<mode>`
ahead of its completion sequence; Swift accepts them only while Claude owns the
pane and stores them for resume replay. No hook reads prompt, transcript, tool,
or assistant content.

Authorization is requested in context the first time a supported agent starts,
rather than at app launch. Do not replace the Claude `Notification` hook with
`Stop` (which is not synonymous with "needs attention"), or use output regexes,
process polling, or a quiet-time heuristic. `Stop` is allowed only for the
non-notifying working-state transition above. Keep the OSC parser restricted to
mTerm's marker and known enum/state values so arbitrary terminal programs cannot
forge these events.

Foreground-command markers use zsh `preexec`'s alias-expanded command argument,
so aliases such as `cs='claude --model ...'` still activate Claude's pane icon,
working indicator, title handling, and trusted attention routing. Do not switch
this back to the command line exactly as typed.

`swift run` executes an unbundled binary from `.build`, where
`UNUserNotificationCenter.current()` raises an Objective-C exception because
LaunchServices has no application bundle proxy. The notification coordinator
must remain a safe no-op in that mode; packaged `.app` launches retain native
notification authorization, delivery, and click-through.

#### Codex CLI

`CodexIntegration.writeFiles()` creates a `codex` PATH shim under
`~/Library/Application Support/mTerm/codex-notifications`. The shim keeps the
user's arguments and applies four invocation-only overrides:

- `tui.notifications=true` enables Codex's built-in attention events, including
  completed turns, approval requests, and interactive prompts.
- `tui.notification_method="osc9"` makes the TUI emit its supported OSC 9
  terminal notification instead of BEL.
- `tui.notification_condition="always"` ensures mTerm receives events even
  without terminal focus reporting. `AgentNotificationCoordinator` still
  suppresses native notifications while `NSApp` is active.
- `tui.terminal_title=["app-name","run-state","thread-title"]` gives mTerm a
  scoped, non-animated lifecycle protocol (`Starting`, `Working`, `Thinking`,
  `Waiting`, or `Ready`) followed by Codex's manual thread name or unnamed UUID.

No `~/.codex/config.toml` setting is edited. A later user-supplied `-c` argument
can override these defaults for an individual invocation. Because OSC 9 is a
general terminal notification protocol, `TerminalHostView` accepts it only
while shell integration says `codex` is the pane's foreground command. The
Codex-supplied message is validated but deliberately not copied into
Notification Center: it may contain assistant text, a command, or a file path.
The native alert uses a privacy-safe generic summary and still routes back to
the exact pane when clicked. The same foreground-command state swaps both the
sidebar and pane-header terminal prompt marks for the white OpenAI app mark while
Codex is active. Claude uses its terracotta app mark in those locations, and OMP
uses a white tile with the official gradient Pi mark from `omp.sh/favicon.svg`.
Ordinary terminal sessions use a graphite app tile with a green `>` and white
underscore instead of a status dot; exited sessions dim that prompt motif.

The sidebar alone shows a spinner while an active Claude/Codex/OMP TUI is
processing a response. Claude's official lifecycle hooks own its state. After a
trusted Claude permission, elicitation, or agent-needs-input notification, Return
may also resume work without a new top-level prompt. Codex activity must come only
from the TUI-owned `run-state` title: `Starting`/`Working`/`Thinking`/`Waiting`
set working and `Ready` clears it. OMP's native `tui.titleState` OSC title owns
its state: `π <braille-frame> <session>` is working, `π > <session>` is idle, and
`π ! <session>` needs user attention (an `ask` or approval prompt); that last
state is kept in `agentAwaitingSessionIDs` and sent to the iPad as
`RemoteSession.isAwaitingInput`, which hides the composer's `/` menu. Spinner-frame-only OMP title updates are
deduplicated before reaching SwiftUI. Never infer Codex or OMP activity from
Return; slash commands, menus, approvals, and local interactions make keyboard
inference asymmetric and can strand a spinner. Codex OSC 9 remains an attention
channel and additional clear boundary. Escape/Ctrl-C, returning to the shell, or
closing the session also clears agent state. Keep this indicator out of pane
headers and terminal content.

#### Agent conversation titles

Claude Code publishes its current conversation title through standard OSC 0/2;
the Codex invocation override requests scoped run-state + thread-title segments,
and OMP natively publishes its Pi-prefixed session title and lifecycle separator.
`TerminalHostView` receives those updates through SwiftTerm's process delegate.
Claude titles are briefly debounced to avoid rendering animated decoration;
scoped Codex updates and semantic OMP state transitions are delivered immediately
to preserve event order. `WorkspaceStore` accepts results only while shell
integration reports `claude`, `codex`, or `omp` as the pane's foreground command.
It strips Codex's `codex | <run-state> |` or OMP's `π <separator>` protocol prefix
before display-title handling.

Codex's `thread-title` falls back to a UUID until the user runs `/rename` or
starts with `--name`; never display that identifier. `CodexThreadTitleResolver`
uses the UUID to query only the matching row's `name`/`title` fields in Codex's
local `state_*.sqlite` metadata, with bounded retries for a new chat's first
prompt. It does not read rollout JSONL or prompt/assistant transcript content.
An OSC name from `/rename`, `--name`, or a named `/resume` cancels and overrides
the metadata lookup.

The UUID is also persisted immediately as that pane's exact Codex resume locator,
separately from transient display-title lookup state; cancellation or `/rename`
must never erase a UUID already known for the active thread. When Codex exposes
only a name, mTerm stores the validated exact name as a fallback and queries only
SQLite metadata rows for exact name + standardized CWD. A unique valid result
upgrades the locator to UUID; an absent or ambiguous result keeps the name.
The persisted/resumed name is the raw validated OSC value; display normalization
may collapse whitespace or truncate the sidebar label but must not mutate that
locator. Neither path opens rollout JSONL. Returning to the shell after an
acknowledged agent, or returning to idle after a launched restore without
receiving identity, clears the locator so the next app launch stays at a plain
shell.

Keep the agent title as a separate display-only overlay. Never mutate the
session's stable `Terminal N` title, infer a title from rendered terminal text,
or read an agent's transcript. Clear the overlay when the next
foreground-command marker arrives, including the shell's idle `precmd` marker
after the agent actually exits. A Ctrl-C that only cancels an in-agent turn does
not return to the shell and therefore must not restore `Terminal N`.

### iPad remote control (`Remote/`)

`RemoteControl` (@MainActor, environment object) lets the paired iPad app
(`~/Documents/mterm-app`, separate repo) drive live sessions. The Mac stays the
only host of shells; the iPad runs its own SwiftTerm emulator and UI.

- **Wire contract:** `Remote/RemoteProtocol.swift` must stay byte-identical with
  `mterm-app/Packages/MTermRemoteKit/Sources/MTermRemoteKit/RemoteProtocol.swift`
  (compare with `shasum`). Bump `RemoteProtocol.version` for incompatible
  changes. Transport is WebSocket over TLS 1.2 PSK (`RemoteServer`,
  Network.framework, main queue so frames keep PTY/input order). Clients must
  connect through `RemoteProtocol.endpoint(host:port:)` (a URL endpoint); a
  host/port endpoint aborts the WebSocket handshake. The 32-byte key lives in
  `~/Library/Application Support/mTerm/remote/pairing-key` (0600 in a 0700
  directory, `RemoteKeyStore`), not the login Keychain: a self-signed app has
  no Team ID, so Keychain items were bound to one build's cdhash and asked for
  the login password after every update. A missing file migrates the old
  `com.mterm.remote` Keychain item once. The key travels only in the
  `mterm://pair` link from Settings › Remote. The server is off by default.
- **Size ownership:** `RemoteOwnership` decides the PTY size per session. Real
  client actions (`open`, `input`, `claim`) claim it; passive `attach` and
  `viewport` reports never move ownership (they only refit the current owner).
  Typing, clicking, pasting, or dropping files in the Mac pane — or clicking
  its banner — hands the session back before the input lands.
- **Remote-created terminals:** `create` (client-chosen session ID, optional
  workspace) calls `WorkspaceStore.createBackgroundSession`, which adds the
  session to the sidebar without touching the pane grid. The claim is recorded
  first, so `RemoteControl.register` pins the new view before its shell
  starts: the PTY is born at the client grid and never resizes on attach.
- **Grid pinning:** `FileDroppableTerminalView.pinnedGrid` overrides
  `setFrameSize` so the emulator and child PTY resize synchronously to the
  client grid regardless of pane/parked frames, and restores the last requested
  frame when cleared. Cell size comes from `getOptimalFrameSize()` because
  SwiftTerm keeps it internal. Font changes call `cellSizeDidChange()`.
  Any cols/rows change — including Mac-side pane, window, or font resizes
  while the Mac drives — fires `onGridChange`; `RemoteControl` answers with a
  debounced fresh `screen` so a watching client never renders output at a stale
  width.
- **Streaming:** the view tees PTY bytes after feeding its own emulator
  (`onOutput`), so a `RemoteScreenSnapshot` taken between chunks is exact. Every
  ownership or geometry change sends each subscriber a `screen` frame (reset +
  grid + snapshot) ordered with the output stream. The snapshot clamps rows to
  the current width (stale tails after a shrink would rewrap) and restores
  cursor, scroll region, SGR, DECCKM, bracketed paste, cursor visibility, and
  kitty keyboard flags. Output to a congested client is dropped and replaced by
  a fresh screen once the link drains.
- The Mac emulator answers terminal queries; the iPad mirror drops its own
  replies. Remote input is written with `process.send`, bypassing the Mac view.
- **`/` menu:** a client's `commands` request is answered by
  `RemoteCommandCatalog` for the session's agent and working directory. OMP
  reports its whole menu (built-ins, skills, extension, custom, MCP prompt, and
  file commands, as its TUI lists them) through `get_available_commands` on
  `omp --mode rpc --no-session --no-title`, run in that directory (`~/.bun/bin`,
  Homebrew, `/usr/local/bin`, else the user's interactive login shell); the
  request is the process's whole stdin, so OMP exits after answering. Claude
  Code gets curated built-ins plus skills and commands scanned from project
  `.claude/` folders (working directory up to home), `~/.claude/`, and plugins
  enabled in `enabledPlugins` (`<plugin>:<name>`). The iPad composer sends
  prompts itself (paste, Enter pacing per agent); the host still only writes
  input bytes.
- **Attachments:** an `upload` frame (≤ `RemoteProtocol.maxUploadBytes`, 20 MB)
  is saved by `RemoteAttachmentStore` to
  `~/Library/Caches/mTerm/RemoteAttachments/<upload id>/<safe name>` and
  answered with `uploaded` (path) or `uploadFailed`. Names are reduced to
  ASCII `[A-Za-z0-9._-]` so prompts carry paths unquoted. Starting the server
  removes uploads older than seven days. The iPad keeps each attachment where
  the user put it in the prompt: an image path is pasted alone at that point
  (OMP, Claude, and Codex turn it into `[Image #N]`), any other file is an
  inline `@path` mention.

### Voice dictation (`Voice/`, macOS 26+)

Modeled on Orca's dictation, with Apple's on-device engine. The feature is
gated at runtime (`SystemDictationBackend.isSupported`); the app minimum stays
macOS 14 and older systems show no mic button, menu item, or Voice tab.

- **Engine:** `AppleDictationRecognizer` wraps `SpeechAnalyzer` +
  `DictationTranscriber` (not `SpeechTranscriber`, which has no Vietnamese)
  with volatile results and frequent finalization. Asset install and analysis
  must build the transcriber from the same `transcriber(localeID:)` so the
  installed assets match. Missing assets download on first use (pill shows
  progress) or from Settings ▸ Voice.
- **Controller:** `DictationController` is runtime-only (never persisted) and
  owns one session at a time, locked to the pane focused when it started.
  `DictationSession` bumps `run` on every start/drop/retry; every async
  callback checks its run so late results never reach a terminal. Only final
  phrases land; volatile text shows in the pill. Text goes through
  `DictationText.process` (filler removal, vocabulary, then `terminalSafe`,
  which turns every control character and line break into a space so
  dictation can never execute a command by itself). Phrases are spaced from
  the session's last landed text because a terminal's line cannot be read.
- **Keys:** ⌘E is matched in the app delegate's local monitor (keyDown,
  keyUp, and flagsChanged) because Hold mode needs the release. Auto mode is
  Toggle plus hold-to-talk (≥ 300 ms). While a session targets a pane, its
  key monitor routes plain Return to "finish, then submit" (Return reaches the
  PTY only after the last words, through the same Claude submission check as
  a typed Return) and Escape to cancel. Losing app focus ends a held press.
- **Rendering:** panes read the controller through
  `\.dictationController` without observing it; only `DictationPillHost`,
  `PaneDictationButton`, and the level meter (`DictationMeter`) observe, so
  audio-rate updates do not re-render every pane.
- **Failure/retry:** up to 10 minutes of converted audio is kept in memory;
  a recognizer failure offers Retry, which re-transcribes it and lands only
  the words after what already landed (`DictationText.remainder`).
- **Permissions:** `package.sh` writes `NSMicrophoneUsageDescription` and
  `NSSpeechRecognitionUsageDescription`. An unbundled `swift run` binary has
  neither, so the backend refuses before touching the microphone instead of
  letting TCC kill the process.

### Theme

`Views/Theme.swift` — `MTermTheme` holds the whole "Emerald" dark palette + a
`Color(hex:)` helper. All views read colors from here; don't reintroduce
`Color(nsColor: .windowBackgroundColor)`-style system colors. Terminal
foreground/cursor and ANSI 0–15 intentionally mirror the dark variants in
iTerm2's `plists/DefaultBookmark.plist`; the terminal background remains mTerm's
deck color so the embedded view blends into the pane. Those ANSI values are the
reset defaults; `AppSettings.ansiColors` is the live user-selected palette.

## Dependencies

### SwiftTerm (fork)

The iPad app (`mterm-app`) pins the same fork revision for its mirror emulator;
bump both pins together.

`Package.swift` pins **`luanzt/SwiftTerm`** (a fork), not upstream. The fork carries
these mTerm-specific changes:

- `Buffer.isReflowEnabled → hasScrollback && reflowOnResize`, making rewrap-on-
  resize a per-terminal toggle (`Terminal.reflowOnResize`, default `false`). Reflow
  stays off for shell prompts because zsh/powerlevel10k redraw on SIGWINCH assuming
  xterm no-reflow and otherwise leave duplicated prompt lines. mTerm turns it on
  only while a foreground program owns the pane (see below).
- `LocalProcessTerminalView.defersProcessWindowSizeUpdates` (default `false`) holds
  back intermediate child-PTY winsizes and flushes the final one when cleared, so a
  drag does not storm the shell with SIGWINCH.
- Apple terminal views expose `linkForegroundColor` and `linkHighlightColor`,
  but mTerm leaves both unset so explicit OSC 8 links retain the foreground
  emitted by the terminal application. On ⌘-hover, SwiftTerm keeps that color
  while adding an underline. macOS uses the pointing-hand cursor only while the
  configured link mode allows activation.
- Output clears a manual selection only while the running program has mouse
  tracking enabled (`allowMouseReporting && mouseMode != .off`). Upstream clears
  it on every output chunk whenever `allowMouseReporting` is true (the default),
  so an agent spinner or status-line repaint dismissed a selection mid-drag.
- `Buffer.changeHistorySize` leaves `savedY` alone when trimming. Upstream
  subtracts the trimmed line count, but the saved cursor is screen-relative, so
  lowering scrollback while vim/less/htop held the alternate screen restored the
  shell cursor to row 0 on exit.
- Erasing cells (EL, ED, ECH) or printing over them drops the Sixel/iTerm2 image
  slices covering those cells (`Buffer.clearCellImages`, using
  `TerminalImage.cols`), matching xterm. Upstream only dropped them on `ED 2`, so
  omp's inline SVG figures, which repaint a few rows lower while a reply streams,
  left stale copies behind. Kitty placements still go away only through delete
  commands.
- `LocalProcess.adoptProcess(masterFd:pid:)` / `releaseProcess(completion:)`
  (and `LocalProcessTerminalView` passthroughs) drive a PTY whose process the
  session helper forked: exit is detected with a kqueue source and reported
  with a nil exit code; release hands the PTY back without a signal after
  delivering data already read, and replies the emulator produces while that
  backlog drains are still written before the descriptor closes. Read-only
  accessors for faithful snapshots:
  `mouseProtocol`, `sendFocus`, `cursorHidden`, `originMode`, `insertMode`,
  `wraparound`, `applicationKeypad`, `normalBuffer`/`altBuffer`,
  `Buffer.getScrollInvariantLine(row:)`, `EscapeSequenceParser.isInGroundState`.

`Package.swift` pins the tip of the fork's `mterm` branch, which carries exactly
these changes on top of upstream. (`edev-no-reflow` is the working branch these
were developed on; `mterm` is the stable set mTerm ships against — keep it at the
pinned revision.) The adopt/release and accessor changes are fork commits
`dec7d3d` and `2e6e67d` on `mterm`; both pins reference `2e6e67d`.

To bump SwiftTerm, rebase the fork's `mterm` branch onto the new upstream
revision, re-apply these changes, and update the `revision:` in `Package.swift` —
do not point back at upstream.

### Sparkle

`Package.swift` pins Sparkle exactly. `MTermAppDelegate` retains a lazy
`SPUStandardUpdaterController`; the Check for Updates menu item targets the
controller directly. Do not replace this with a browser-only release checker:
Sparkle downloads the DMG, verifies its EdDSA signature, replaces the installed
app, and relaunches it.

Scheduled checks run daily (`SUEnableAutomaticChecks` true,
`SUScheduledCheckInterval` 86400) and show Sparkle's standard update alert.
Settings ▸ Updates binds "check automatically" and "download and install
automatically" (default off; installs on quit) straight to `SPUUpdater` through
`UpdatePreferences`; Sparkle persists them, so do not mirror them in
`AppSettings`. `UpdateReminderPolicy` is the updater delegate: Skip This Version
stores a 7-day quiet period (`mterm.updates.skipQuietUntil`) during which
background checks are declined (Sparkle reschedules them); user-started checks
always run, Install clears the period, and after it ends Sparkle's own skipped
version still applies, so only a newer release is offered.

SwiftPM's release executable alone is not distributable. `scripts/package.sh`
must continue to:

- copy `Sparkle.framework` into `mTerm.app/Contents/Frameworks`;
- add `@executable_path/../Frameworks` to the executable's rpath;
- write `SUFeedURL`, `SUPublicEDKey`, `SUEnableAutomaticChecks`, and
  `SUScheduledCheckInterval` to Info.plist;
- write `NSMicrophoneUsageDescription` and `NSSpeechRecognitionUsageDescription`
  for voice dictation;
- preserve Sparkle's nested signatures, sign the outer app without
  `codesign --deep`, then verify with `codesign --verify --deep --strict`;
- build `mterm-session-host` and assemble
  `Contents/Helpers/mTerm Sessions.app` (Info.plist `CFBundleIdentifier`
  `com.luanzt.mterm`, `LSUIElement`, `CFBundleExecutable`, version strings),
  sign it **before** the outer app with the same identity and
  `--identifier com.luanzt.mterm`, and fail unless its designated requirement
  equals the app's. An ad-hoc build still ships the helper, but the launcher
  reports it unavailable (an ad-hoc requirement is a cdhash) and terminals stay
  in-process.

The app is signed with a stable self-signed code-signing identity (default CN
`mTerm Self-Signed`, overridable via `MTERM_SIGN_IDENTITY`), created once by
`scripts/create-signing-cert.sh`. A stable identity keeps the app's designated
requirement constant across builds, so macOS TCC grants (Accessibility, Full
Disk Access, approved folders) survive updates instead of re-prompting every
time. If the identity is missing, `package.sh` falls back to ad-hoc signing and
warns; ad-hoc builds get a new identity per release and macOS re-prompts for
permissions after each update. The app is **not notarized** either way: Sparkle's
EdDSA signature authenticates update archives, but it is not Apple notarization.

## Release and update feed

`.claude/skills/release-app/SKILL.md` is the canonical release checklist. The
ordering matters:

1. Package `build/mTerm-<version>.dmg`.
2. Generate and verify `build/appcast.xml` with
   `scripts/generate-appcast.sh`.
3. Tag and publish the GitHub Release with that exact DMG.
4. Only after the release asset exists, copy the prepared feed to the repository
   root as `appcast.xml`, commit it, and push `main`.

The live feed is
`https://raw.githubusercontent.com/luanzt/mTerm/main/appcast.xml`. Never publish
an appcast that points at a missing release asset.

Sparkle signing uses the macOS Keychain account `mterm-ed25519`; the matching
public key embedded by `package.sh` is
`LzG6J9ahpYdZHqj/wzaotCscwjxGcVnN6zfv10dqqsU=`. The private key must never be
committed, printed in logs, or replaced casually: apps already installed with
this public key would reject future updates signed by a different key.

Version 1.1.2 predates the live appcast and is the one-time manual bootstrap.
Users install the first Sparkle-enabled release manually; subsequent releases
can update in place through mTerm ▸ Check for Updates….

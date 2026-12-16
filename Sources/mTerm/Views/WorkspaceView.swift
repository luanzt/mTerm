import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct WorkspaceView: View {
    @EnvironmentObject private var workspace: WorkspaceStore
    @EnvironmentObject private var settings: AppSettings

    var body: some View {
        HStack(spacing: 0) {
            if workspace.isSidebarVisible {
                WorkspaceSidebar()
                    .frame(width: CGFloat(settings.sidebarWidth))
                SidebarResizeHandle()
            }
            TerminalDeck()
        }
        .background(MTermTheme.deck)
    }
}

private struct SidebarResizeHandle: View {
    @EnvironmentObject private var settings: AppSettings
    @State private var dragStartWidth: Double?

    var body: some View {
        ZStack {
            Color.clear
            Rectangle()
                .fill(MTermTheme.sidebarBorder)
                .frame(width: 1)
        }
        .frame(width: 7)
        .contentShape(Rectangle())
        .onHover { inside in
            (inside ? NSCursor.resizeLeftRight : NSCursor.arrow).set()
        }
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { value in
                    let start = dragStartWidth ?? settings.sidebarWidth
                    dragStartWidth = start
                    settings.sidebarWidth = start + Double(value.translation.width)
                }
                .onEnded { _ in
                    dragStartWidth = nil
                }
        )
        .help("Drag to resize sidebar")
    }
}

/// Toggles the sidebar. Lives in the window titlebar (see `MTermApp`), pinned to
/// the trailing edge. ⌘B (View ▸ Toggle Sidebar) does the same thing.
struct SidebarToggleButton: View {
    @EnvironmentObject private var workspace: WorkspaceStore
    @State private var hovering = false

    var body: some View {
        Button {
            workspace.toggleSidebar()
        } label: {
            Image(systemName: "sidebar.left")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(hovering ? MTermTheme.text : MTermTheme.dim)
                .frame(width: 28, height: 28)
                .background(RoundedRectangle(cornerRadius: 7)
                    .fill(hovering ? MTermTheme.rowHover : .clear))
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help("Toggle sidebar (⌘B)")
    }
}

/// Gap between the sidebar edge and its controls. Rows span the full sidebar
/// width so their highlight reaches both edges; their content is inset by
/// `sidebarRowInset` to line up with the controls.
private let sidebarInset: CGFloat = 12
private let sidebarRowInset: CGFloat = sidebarInset + 10

/// What the sidebar lists: every session grouped as on the Mac, or only the
/// agent sessions, ordered by what needs a look.
enum SidebarMode: String {
    case all
    case agents
}

private struct WorkspaceSidebar: View {
    @EnvironmentObject private var workspace: WorkspaceStore
    @EnvironmentObject private var settings: AppSettings
    @AppStorage("mterm.sidebar.mode") private var mode: SidebarMode = .all
    @State private var collapsedFolders: Set<WorkspaceFolder.ID> = []
    @State private var folderDropTarget: FolderDropTarget?
    @State private var sessionDropTarget: SessionDropTarget?

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                // The mode picker is a pinned section header: "New terminal"
                // scrolls away, the picker stays on top of the list.
                LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
                    sidebarAction("New terminal", icon: "plus") {
                        workspace.createSession(asNewPane:
                            settings.opensNewTerminalsInSplit
                                || NSEvent.modifierFlags.contains(.command))
                    }
                    .padding(.bottom, 4)
                    Section {
                        VStack(alignment: .leading, spacing: 18) {
                            sidebarContent
                        }
                        .padding(.top, 10)
                    } header: {
                        modePicker
                            .padding(.vertical, 4)
                            .background(MTermTheme.sidebar)
                    }
                }
                .padding(.top, 8)
                .padding(.bottom, 14)
            }
            // A fresh scroll view per mode: the lazy stack keeps the old
            // offset when a long All list becomes a short Agents list, which
            // scrolled everything, picker included, out of view.
            .id(mode)
        }
        .background(MTermTheme.sidebar)
    }

    @ViewBuilder
    private var sidebarContent: some View {
        switch mode {
        case .all:
            sidebarSection("OPEN SESSIONS") {
                ForEach(workspace.sessions.filter { $0.workspaceID == nil }) { session in
                    SessionSidebarRow(session: session, dropTarget: $sessionDropTarget)
                }
            }
            sidebarSection("WORKSPACES", accessory: {
                SidebarIconButton(
                    systemName: "plus",
                    help: "Add a workspace folder"
                ) {
                    workspace.chooseWorkspace()
                }
            }) {
                ForEach(workspace.workspaces) { folder in
                    let children = workspace.sessions.filter { $0.workspaceID == folder.id }
                    let isExpanded = !collapsedFolders.contains(folder.id)
                    WorkspaceFolderRow(folder: folder,
                                       hasChildren: !children.isEmpty,
                                       isExpanded: isExpanded,
                                       count: children.count,
                                       onToggle: { toggle(folder) },
                                       dropTarget: $folderDropTarget)
                    if isExpanded {
                        ForEach(children) { session in
                            SessionSidebarRow(session: session,
                                              isNested: true,
                                              dropTarget: $sessionDropTarget)
                        }
                    }
                }
            }
        case .agents:
            agentList
        }
    }

    /// Flat, without folder names or directories: which agent needs a look
    /// matters here, not where it lives. Its order is computed, so rows
    /// cannot be reordered; they can still be dragged onto a pane.
    @ViewBuilder
    private var agentList: some View {
        let agents = workspace.agentSidebarSessions
        if agents.isEmpty {
            Text("No agents running")
                .font(SidebarFont.font(size: CGFloat(max(9, settings.sidebarFontSize - 1))))
                .foregroundStyle(MTermTheme.dim2)
                .frame(maxWidth: .infinity)
                .padding(.top, 4)
        } else {
            VStack(alignment: .leading, spacing: 5) {
                ForEach(agents) { session in
                    SessionSidebarRow(session: session,
                                      isNested: true,
                                      allowsReorder: false,
                                      dropTarget: $sessionDropTarget)
                }
            }
        }
    }

    private var modePicker: some View {
        // Idle agents are listed but not counted: the badge is what needs a look.
        let count = workspace.agentSidebarSessions.filter { workspace.agentNeedsLook($0.id) }.count
        return HStack(spacing: 2) {
            modeSegment(.all, title: "All", count: 0)
            modeSegment(.agents, title: "Agents", count: count)
        }
        .padding(2)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(MTermTheme.control)
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .stroke(MTermTheme.controlBorder, lineWidth: 1)))
        .padding(.horizontal, sidebarInset)
    }

    private func modeSegment(_ value: SidebarMode, title: String, count: Int) -> some View {
        let isSelected = mode == value
        let hasUnseen = !workspace.agentAttentionSessionIDs.isEmpty
        return Button {
            mode = value
        } label: {
            HStack(spacing: 6) {
                Text(title)
                    .font(SidebarFont.font(
                        size: CGFloat(max(9, settings.sidebarFontSize - 1)),
                        weight: .semibold))
                if count > 0 {
                    Text("\(count)")
                        .font(.system(
                            size: CGFloat(max(8, settings.sidebarFontSize - 3)),
                            weight: .bold).monospacedDigit())
                        .foregroundStyle(hasUnseen ? MTermTheme.sidebar : MTermTheme.text)
                        .padding(.horizontal, 5)
                        .frame(minWidth: 16, minHeight: 15)
                        .background(
                            Capsule().fill(hasUnseen ? MTermTheme.agentAttention : MTermTheme.controlBorder))
                }
            }
            .foregroundStyle(isSelected ? MTermTheme.text : MTermTheme.dim)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 5)
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(isSelected ? MTermTheme.rowSelected : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private func toggle(_ folder: WorkspaceFolder) {
        if collapsedFolders.contains(folder.id) {
            collapsedFolders.remove(folder.id)
        } else {
            collapsedFolders.insert(folder.id)
        }
    }

    @ViewBuilder
    private func sidebarSection<Content: View, Accessory: View>(
        _ title: String,
        @ViewBuilder accessory: () -> Accessory = { EmptyView() },
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 0) {
                Text(title)
                    .font(SidebarFont.font(
                        size: CGFloat(max(9, settings.sidebarFontSize - 2)),
                        weight: .bold))
                    .tracking(1)
                    .foregroundStyle(MTermTheme.dim2)
                Spacer()
                accessory()
            }
            .padding(.horizontal, sidebarRowInset)
            content()
        }
    }

    private func sidebarAction(_ title: String,
                               icon: String,
                               action: @escaping () -> Void) -> some View {
        Button(action: action, label: {
            HStack(spacing: 8) {
                Image(systemName: icon)
                    .font(.system(
                        size: CGFloat(settings.sidebarFontSize),
                        weight: .semibold))
                    .foregroundStyle(MTermTheme.accent)
                Text(title)
                    .font(SidebarFont.font(
                        size: CGFloat(settings.sidebarFontSize),
                        weight: .bold))
                    .foregroundStyle(MTermTheme.text)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 9)
            .background(
                RoundedRectangle(cornerRadius: 10)
                    .fill(MTermTheme.control)
                    .overlay(
                        RoundedRectangle(cornerRadius: 10)
                            .stroke(MTermTheme.controlBorder, lineWidth: 1))
            )
        })
        .buttonStyle(.plain)
        .padding(.horizontal, sidebarInset)
    }
}

/// Which folder row the cursor is over during a folder drag, and whether the
/// dragged folder would land after it (below) rather than before it (above).
struct FolderDropTarget: Equatable {
    let id: WorkspaceFolder.ID
    let after: Bool
}

private struct WorkspaceFolderRow: View {
    @EnvironmentObject private var workspace: WorkspaceStore
    @EnvironmentObject private var settings: AppSettings
    let folder: WorkspaceFolder
    var hasChildren = false
    var isExpanded = true
    var count = 0
    var onToggle: () -> Void = {}
    @Binding var dropTarget: FolderDropTarget?
    @State private var rowHeight: CGFloat = 34
    @State private var isHovering = false
    @State private var isRenaming = false
    @State private var isConfirmingRemoval = false
    @State private var nameDraft = ""

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "folder")
                .font(.system(
                    size: CGFloat(max(9, settings.sidebarFontSize - 2)),
                    weight: .semibold))
                .foregroundStyle(MTermTheme.dim2)
                .frame(width: 12)
            Text(folder.name)
                .font(SidebarFont.font(
                    size: CGFloat(settings.sidebarFontSize),
                    weight: .semibold))
                .foregroundStyle(MTermTheme.dim)
                .lineLimit(1)
            Spacer(minLength: 6)
            if count > 0 {
                Text("\(count)")
                    .font(SidebarFont.font(
                        size: CGFloat(max(9, settings.sidebarFontSize - 2.5)),
                        weight: .semibold,
                        monospaced: true))
                    .foregroundStyle(MTermTheme.accent)
                    .frame(minWidth: 18, minHeight: 18)
                    .padding(.horizontal, 4)
                    .background(Circle().fill(MTermTheme.accent.opacity(0.16)))
            }
            SidebarIconButton(
                systemName: "plus",
                help: "Open terminal in \(folder.name)"
            ) {
                workspace.createSession(in: folder, asNewPane:
                    settings.opensNewTerminalsInSplit
                        || NSEvent.modifierFlags.contains(.command))
            }
        }
        .padding(.horizontal, sidebarRowInset)
        .padding(.vertical, 7)
        .background(GeometryReader { g in
            Color.clear.onAppear { rowHeight = g.size.height }
        })
        .background(isHovering ? MTermTheme.rowHover : .clear)
        .onHover { isHovering = $0 }
        .opacity(workspace.draggedWorkspaceID == folder.id ? 0.4 : 1)
        .overlay(alignment: .top) { insertionLine(visible: isTarget(after: false)) }
        .overlay(alignment: .bottom) { insertionLine(visible: isTarget(after: true)) }
        .contentShape(Rectangle())
        // The chevron sits in the leading gap so the folder icon keeps its
        // column whether or not the workspace has children.
        .overlay(alignment: .leading) {
            if hasChildren {
                Image(systemName: "chevron.right")
                    .font(.system(
                        size: CGFloat(max(8, settings.sidebarFontSize - 3)),
                        weight: .semibold))
                    .foregroundStyle(MTermTheme.dim2)
                    .rotationEffect(.degrees(isExpanded ? 90 : 0))
                    .frame(width: 12, height: rowHeight)
                    .contentShape(Rectangle())
                    .offset(x: 4)
                    .opacity(workspace.draggedWorkspaceID == folder.id ? 0.4 : 1)
            }
        }
        .onTapGesture {
            if hasChildren { withAnimation(.easeInOut(duration: 0.15)) { onToggle() } }
        }
        .onDrag {
            workspace.beginDraggingWorkspace(folder.id)
            return NSItemProvider(object: folder.id.uuidString as NSString)
        }
        .onDrop(of: [.text], delegate: FolderReorderDropDelegate(
            targetID: folder.id,
            rowHeight: rowHeight,
            dropTarget: $dropTarget,
            workspace: workspace))
        .contextMenu {
            Button("New Terminal Here") {
                workspace.createSession(
                    in: folder,
                    asNewPane: settings.opensNewTerminalsInSplit)
            }
            Button("New Terminal Here in Split") {
                workspace.createSession(in: folder, asNewPane: true)
            }
            Divider()
            Button("Rename Display Name…") {
                nameDraft = folder.name
                isRenaming = true
            }
            Button("Open in Finder") {
                NSWorkspace.shared.open(URL(fileURLWithPath: folder.path))
            }
            Button("Copy Path") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(folder.path, forType: .string)
            }
            Divider()
            Button("Remove Workspace", role: .destructive) {
                isConfirmingRemoval = true
            }
        }
        .alert("Rename Workspace", isPresented: $isRenaming) {
            TextField("Workspace name", text: $nameDraft)
            Button("Cancel", role: .cancel) {}
            Button("Rename") {
                workspace.renameWorkspace(folder.id, to: nameDraft)
            }
        } message: {
            Text("Only the name shown in mTerm changes. The folder on disk is not renamed.")
        }
        .confirmationDialog(
            "Remove \(folder.name)?",
            isPresented: $isConfirmingRemoval,
            titleVisibility: .visible
        ) {
            Button("Remove", role: .destructive) {
                workspace.removeWorkspace(folder.id)
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Closes \(count) terminal\(count == 1 ? "" : "s") and their running processes. The folder on disk is not deleted.")
        }
    }

    private func isTarget(after: Bool) -> Bool {
        dropTarget == FolderDropTarget(id: folder.id, after: after)
    }

    private func insertionLine(visible: Bool) -> some View {
        RoundedRectangle(cornerRadius: 1)
            .fill(MTermTheme.accent)
            .frame(height: 2)
            .padding(.horizontal, sidebarRowInset)
            .opacity(visible ? 1 : 0)
    }
}

private struct FolderReorderDropDelegate: DropDelegate {
    let targetID: WorkspaceFolder.ID
    let rowHeight: CGFloat
    @Binding var dropTarget: FolderDropTarget?
    let workspace: WorkspaceStore

    func validateDrop(info: DropInfo) -> Bool {
        guard let dragged = workspace.draggedWorkspaceID else { return false }
        return dragged != targetID
    }

    func dropEntered(info: DropInfo) { update(info) }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        update(info)
        return DropProposal(operation: dropTarget == nil ? .cancel : .move)
    }

    func dropExited(info: DropInfo) { dropTarget = nil }

    func performDrop(info: DropInfo) -> Bool {
        defer { workspace.finishDragging(); dropTarget = nil }
        guard let dragged = workspace.draggedWorkspaceID, let target = dropTarget else {
            return false
        }
        workspace.moveWorkspace(dragged, relativeTo: target.id, insertAfter: target.after)
        return true
    }

    private func update(_ info: DropInfo) {
        guard let dragged = workspace.draggedWorkspaceID, dragged != targetID else {
            dropTarget = nil
            return
        }
        dropTarget = FolderDropTarget(id: targetID, after: info.location.y > rowHeight / 2)
    }
}

/// Which session row the cursor is over during a session drag, and whether the
/// dragged session would land after it (below) rather than before it (above).
struct SessionDropTarget: Equatable {
    let id: SessionRecord.ID
    let after: Bool
}

enum SessionSidebarClickAction: Equatable {
    case openActivePane
    case openNewPane
    case rename

    static func resolve(
        clickCount: Int,
        modifierFlags: NSEvent.ModifierFlags
    ) -> Self {
        if clickCount >= 2 { return .rename }
        return modifierFlags.contains(.command) ? .openNewPane : .openActivePane
    }
}

private struct SessionSidebarRow: View {
    @EnvironmentObject private var workspace: WorkspaceStore
    @EnvironmentObject private var settings: AppSettings
    @EnvironmentObject private var pullRequests: SessionPullRequestStore
    let session: SessionRecord
    var isNested = false
    /// Off where the order is computed (the Agents view): the row can still
    /// be dragged onto a pane, but never dropped to reorder.
    var allowsReorder = true
    @Binding var dropTarget: SessionDropTarget?
    @State private var rowHeight: CGFloat = 36
    @State private var isRenaming = false
    @State private var titleDraft = ""
    @FocusState private var isTitleFieldFocused: Bool

    private var isSelected: Bool { session.id == workspace.selectedSessionID }
    private var isVisibleInWorkview: Bool { workspace.grid.paneIDs.contains(session.id) }
    private var isAgentSession: Bool {
        workspace.claudeSessionIDs.contains(session.id)
            || workspace.codexSessionIDs.contains(session.id)
            || workspace.ompSessionIDs.contains(session.id)
    }
    private var displayTitle: String { workspace.displayTitle(for: session) }
    /// Loose open sessions sit 10pt in too, so the spinner/bell in the
    /// leading gap stays clear of the sidebar edge.
    private var leadingInset: CGFloat { sidebarRowInset + (isNested ? 12 : 10) }

    var body: some View {
        HStack(spacing: 9) {
            SessionStatusIcon(
                status: session.status,
                isClaude: workspace.claudeSessionIDs.contains(session.id),
                isCodex: workspace.codexSessionIDs.contains(session.id),
                isOMP: workspace.ompSessionIDs.contains(session.id))
            VStack(alignment: .leading, spacing: 2) {
                if isRenaming {
                    TextField("Terminal title", text: $titleDraft)
                        .textFieldStyle(.plain)
                        .font(SidebarFont.font(
                            size: CGFloat(settings.sidebarFontSize),
                            weight: .semibold))
                        .foregroundStyle(MTermTheme.text)
                        .focused($isTitleFieldFocused)
                        .onSubmit { commitRename() }
                        .onExitCommand { cancelRename() }
                } else {
                    Text(displayTitle)
                        .font(SidebarFont.font(size: CGFloat(settings.sidebarFontSize)))
                        .foregroundStyle(MTermTheme.text)
                        .lineLimit(1)
                }
                // Sessions nested under a workspace folder omit the directory
                // subtitle in the sidebar (the folder already names it); loose
                // "open sessions" still show it.
                if !isNested {
                    Text(URL(fileURLWithPath: session.workingDirectory).lastPathComponent)
                        .font(SidebarFont.font(
                            size: CGFloat(max(9, settings.sidebarFontSize - 2)),
                            monospaced: true))
                        .foregroundStyle(MTermTheme.dim2)
                        .lineLimit(1)
                }
            }
            Spacer()
            // Only agent sessions show their ticket and PR; plain shells in the
            // same checkout would otherwise all repeat the same badges.
            if isAgentSession, let issue = pullRequests.linearIssues[session.id] {
                LinearIssueBadge(issue: issue)
            }
            if isAgentSession, let pullRequest = pullRequests.pullRequests[session.id] {
                PullRequestBadge(pullRequest: pullRequest)
            }
            SidebarIconButton(
                systemName: "xmark",
                help: "Close \(displayTitle)",
                hoverColor: MTermTheme.danger
            ) {
                workspace.close(session)
            }
        }
        .padding(.leading, leadingInset)
        .padding(.trailing, sidebarRowInset)
        .padding(.vertical, 8)
        .background(isSelected ? MTermTheme.rowSelected : .clear)
        .overlay(alignment: .leading) {
            // The awaiting question mark, working spinner, and attention bell
            // share the leading gap so the agent icon and title keep their columns.
            Group {
                if workspace.agentAwaitingSessionIDs.contains(session.id) {
                    Image(systemName: "questionmark")
                        .font(.system(
                            size: CGFloat(max(8, settings.sidebarFontSize - 2)),
                            weight: .heavy))
                        .foregroundStyle(MTermTheme.agentAttention)
                        .frame(width: 12)
                        .accessibilityLabel("Agent is asking a question")
                } else if workspace.agentWorkingSessionIDs.contains(session.id) {
                    WanderSpinner(size: 10, color: .white)
                        .frame(width: 12, height: 12)
                        .offset(x: -5)
                        .accessibilityLabel("Agent is working")
                } else if workspace.agentAttentionSessionIDs.contains(session.id) {
                    Image(systemName: "bell.fill")
                        .font(.system(
                            size: CGFloat(max(8, settings.sidebarFontSize - 3)),
                            weight: .semibold))
                        .foregroundStyle(MTermTheme.agentAttention)
                        .frame(width: 12)
                        .accessibilityLabel("Agent needs attention")
                }
            }
            .offset(x: leadingInset - 16)
        }
        .overlay(alignment: .leading) {
            RoundedRectangle(cornerRadius: 1)
                .fill(MTermTheme.accent)
                .frame(width: 2)
                .padding(.vertical, 4)
                .opacity(isSelected ? 1 : 0)
        }
        .background(GeometryReader { g in
            Color.clear.onAppear { rowHeight = g.size.height }
        })
        .overlay(alignment: .top) { insertionLine(visible: isTarget(after: false)) }
        .overlay(alignment: .bottom) { insertionLine(visible: isTarget(after: true)) }
        .opacity(workspace.draggedSessionID == session.id ? 0.4 : 1)
        .contentShape(Rectangle())
        .onTapGesture {
            guard !isRenaming else { return }
            // A separate double-tap gesture makes SwiftUI defer every single
            // click until the system double-click interval expires. Resolve
            // both from the current AppKit event so opening a pane is immediate;
            // the second click of a double-click still enters rename mode.
            switch SessionSidebarClickAction.resolve(
                clickCount: NSApp.currentEvent?.clickCount ?? 1,
                modifierFlags: NSEvent.modifierFlags
            ) {
            case .openActivePane:
                workspace.openInActivePane(session.id)
            case .openNewPane:
                workspace.openInNewPane(session.id)
            case .rename:
                beginRenaming()
            }
        }
        .onDrag {
            workspace.beginDragging(session.id)
            return NSItemProvider(object: session.id.uuidString as NSString)
        }
        .onDrop(of: [.text], delegate: SessionReorderDropDelegate(
            targetID: session.id,
            rowHeight: rowHeight,
            allowsReorder: allowsReorder,
            dropTarget: $dropTarget,
            workspace: workspace))
        .contextMenu {
            Button("Open in Active Pane") {
                workspace.openInActivePane(session.id)
            }
            .disabled(isVisibleInWorkview)
            Button("Open in New Split") {
                workspace.openInNewPane(session.id)
            }
            .disabled(isVisibleInWorkview)
            Button("New Terminal Here in Split") {
                workspace.createSessionInSameDirectory(as: session.id)
            }
            Divider()
            Button("Rename…") {
                beginRenaming()
            }
            Button("Open Working Directory in Finder") {
                NSWorkspace.shared.open(URL(fileURLWithPath: session.workingDirectory))
            }
            Button("Copy Working Directory") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(session.workingDirectory, forType: .string)
            }
            Divider()
            Button("Close Terminal", role: .destructive) {
                workspace.close(session)
            }
        }
        .onChange(of: isTitleFieldFocused) { _, focused in
            if !focused, isRenaming {
                commitRename()
            }
        }
    }

    private func beginRenaming() {
        titleDraft = displayTitle
        isRenaming = true
        DispatchQueue.main.async {
            isTitleFieldFocused = true
        }
    }

    private func commitRename() {
        guard isRenaming else { return }
        workspace.renameSession(session.id, to: titleDraft)
        isRenaming = false
    }

    private func cancelRename() {
        isRenaming = false
        titleDraft = displayTitle
    }

    private func isTarget(after: Bool) -> Bool {
        dropTarget == SessionDropTarget(id: session.id, after: after)
    }

    private func insertionLine(visible: Bool) -> some View {
        RoundedRectangle(cornerRadius: 1)
            .fill(MTermTheme.accent)
            .frame(height: 2)
            .padding(.leading, leadingInset)
            .padding(.trailing, sidebarRowInset)
            .opacity(visible ? 1 : 0)
    }
}

/// Reorders a session relative to another within the same sidebar section. Mirrors
/// `FolderReorderDropDelegate`; the same-section guard lives in
/// `WorkspaceStore.moveSession`, and `validateDrop` also checks it so no insertion
/// line shows for a cross-section drag.
private struct SessionReorderDropDelegate: DropDelegate {
    let targetID: SessionRecord.ID
    let rowHeight: CGFloat
    let allowsReorder: Bool
    @Binding var dropTarget: SessionDropTarget?
    let workspace: WorkspaceStore

    func validateDrop(info: DropInfo) -> Bool {
        guard allowsReorder,
              workspace.draggedPaneSessionID == nil,
              let dragged = workspace.draggedSessionID else { return false }
        return dragged != targetID && sameSection(dragged)
    }

    func dropEntered(info: DropInfo) { update(info) }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        update(info)
        return DropProposal(operation: dropTarget == nil ? .cancel : .move)
    }

    func dropExited(info: DropInfo) { dropTarget = nil }

    func performDrop(info: DropInfo) -> Bool {
        defer { workspace.finishDragging(); dropTarget = nil }
        guard workspace.draggedPaneSessionID == nil,
              let dragged = workspace.draggedSessionID,
              let target = dropTarget else {
            return false
        }
        workspace.moveSession(dragged, relativeTo: target.id, insertAfter: target.after)
        return true
    }

    private func sameSection(_ dragged: SessionRecord.ID) -> Bool {
        workspace.session(for: dragged)?.workspaceID == workspace.session(for: targetID)?.workspaceID
    }

    private func update(_ info: DropInfo) {
        guard allowsReorder,
              workspace.draggedPaneSessionID == nil,
              let dragged = workspace.draggedSessionID,
              dragged != targetID, sameSection(dragged) else {
            dropTarget = nil
            return
        }
        dropTarget = SessionDropTarget(id: targetID, after: info.location.y > rowHeight / 2)
    }
}

/// A session's pull request as the Octocat in the PR's state color on a white
/// disc; clicking opens it.
private struct PullRequestBadge: View {
    let pullRequest: SessionPullRequest

    private var color: Color {
        switch pullRequest.state {
        case .open: MTermTheme.pullRequestOpen
        case .draft: MTermTheme.pullRequestDraft
        case .merged: MTermTheme.pullRequestMerged
        case .closed: MTermTheme.pullRequestClosed
        }
    }

    private var stateName: String {
        switch pullRequest.state {
        case .open: "open"
        case .draft: "draft"
        case .merged: "merged"
        case .closed: "closed"
        }
    }

    var body: some View {
        SessionLinkBadge(
            url: pullRequest.url,
            tile: nil,
            help: "Pull request #\(pullRequest.number) (\(stateName)) — open on GitHub"
        ) { side in
            GitHubOctocat()
                .fill(color)
                .frame(width: side, height: side)
                .background(Circle().fill(MTermTheme.pullRequestBadgeBackground))
        }
    }
}

/// The Linear ticket a session's branch is named after, as the white Linear
/// mark on a black tile; clicking opens it.
private struct LinearIssueBadge: View {
    let issue: SessionLinearIssue

    var body: some View {
        SessionLinkBadge(
            url: issue.url,
            tile: .init(background: MTermTheme.linearBadgeBackground,
                        border: MTermTheme.linearBadgeBorder),
            help: "\(issue.identifier) — open in Linear"
        ) { side in
            LinearLogo()
                .fill(MTermTheme.linearBadgeGlyph)
                .frame(width: side * 0.62, height: side * 0.62)
        }
    }
}

/// A sidebar badge: the glyph either sits on a solid rounded-square `tile`
/// with a thin border, or stands alone (a round mark). It softens on hover;
/// clicking opens the link.
private struct SessionLinkBadge<Glyph: View>: View {
    struct Tile {
        let background: Color
        let border: Color
    }

    @EnvironmentObject private var settings: AppSettings
    let url: URL
    let tile: Tile?
    let help: String
    @ViewBuilder let glyph: (CGFloat) -> Glyph
    @State private var isHovering = false

    var body: some View {
        let side = CGFloat(settings.sidebarFontSize + 6)
        let shape = RoundedRectangle(cornerRadius: side * 0.24, style: .continuous)
        Button {
            NSWorkspace.shared.open(url)
        } label: {
            glyph(side)
                .frame(width: side, height: side)
                .background {
                    if let tile {
                        shape.fill(tile.background)
                            .overlay(shape.strokeBorder(tile.border, lineWidth: 1))
                    }
                }
                .opacity(isHovering ? 0.85 : 1)
                .contentShape(tile == nil ? AnyShape(Circle()) : AnyShape(shape))
        }
        .buttonStyle(.borderless)
        .fixedSize()
        .help(help)
        .onHover { isHovering = $0 }
    }
}

/// Compact sidebar actions share a visible hit target and brighten on hover so
/// dim plus/close glyphs still read as interactive controls.
private struct SidebarIconButton: View {
    let systemName: String
    let help: String
    var hoverColor: Color = MTermTheme.accent
    let action: () -> Void
    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.caption.weight(.semibold))
                .foregroundStyle(isHovering ? hoverColor : MTermTheme.dim2)
                .frame(width: 22, height: 22)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(isHovering ? MTermTheme.rowHover : .clear))
                .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .buttonStyle(.borderless)
        .help(help)
        .onHover { isHovering = $0 }
        .animation(.easeOut(duration: 0.1), value: isHovering)
    }
}

/// The sidebar row and pane header's leading icon:
/// - default terminal: graphite squircle with a green prompt;
/// - Claude: orange tile with the white Claude sunburst;
/// - Codex: white tile with the black OpenAI knot;
/// - PI: white tile with OMP's gradient Pi mark.
private struct SessionStatusIcon: View {
    let status: SessionRecord.Status
    let isClaude: Bool
    let isCodex: Bool
    let isOMP: Bool

    var body: some View {
        ZStack {
            if isClaude {
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(MTermTheme.claude)
                    .frame(width: 17, height: 17)
                ClaudeLogo()
                    .fill(.white)
                    .frame(width: 11, height: 11)
            } else if isCodex {
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(MTermTheme.codexBackground)
                    .frame(width: 17, height: 17)
                OpenAILogo()
                    .fill(MTermTheme.codexMark, style: FillStyle(eoFill: true))
                    .frame(width: 11, height: 11)
            } else if isOMP {
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(MTermTheme.ompBackground)
                    .frame(width: 17, height: 17)
                PILogo()
                    .fill(LinearGradient(
                        colors: [
                            MTermTheme.ompGradientStart,
                            MTermTheme.ompGradientMiddle,
                            MTermTheme.ompGradientEnd,
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing))
                    .frame(width: 12, height: 12)
            } else {
                ZStack {
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(MTermTheme.terminalIconBackground)
                        .frame(width: 17, height: 17)
                    TerminalPromptLogo()
                        .frame(width: 12, height: 12)
                }
                .opacity(status == .running ? 1 : 0.42)
            }
        }
        .frame(width: 18, height: 18)
    }
}

/// The familiar Terminal app prompt motif, redrawn in a 24×24 viewBox so it
/// stays crisp at the compact 17-point size used by sidebar rows and pane headers.
private struct TerminalPromptLogo: View {
    var body: some View {
        ZStack {
            TerminalChevronLogo()
                .fill(MTermTheme.terminalIconChevron)
            TerminalUnderscoreLogo()
                .fill(MTermTheme.terminalIconUnderscore)
        }
    }
}

struct TerminalChevronLogo: Shape {
    static let pathData = "M4 4 L7.5 4 L12.5 12 L7.5 20 L4 20 L9 12 Z"

    func path(in rect: CGRect) -> Path {
        absoluteSVGPath(Self.pathData, in: rect)
    }
}

struct TerminalUnderscoreLogo: Shape {
    static let pathData = "M12 17 L21 17 L21 20 L12 20 Z"

    func path(in rect: CGRect) -> Path {
        absoluteSVGPath(Self.pathData, in: rect)
    }
}

/// OMP's Pi mark from omp.sh/favicon.svg, normalized from its 64×64 source
/// viewBox into the shared 24×24 vector coordinate space.
struct PILogo: Shape {
    static let pathData = "M5.25 6 L18.75 6 L18.75 9 L15 9 L15 21 L12 21 L12 9 L9.75 9 L9.75 17.25 L6.75 17.25 L6.75 9 L5.25 9 Z"

    func path(in rect: CGRect) -> Path {
        absoluteSVGPath(Self.pathData, in: rect)
    }
}

/// The real Claude mark, transcribed from `claude-color.svg` (viewBox 0 0 24 24).
/// The one SVG arc was converted to a cubic bézier so the path is only absolute
/// M/L/C/Z commands — parsed here and scaled to fit the frame (aspect-preserving,
/// centered). No bundled asset needed.
struct ClaudeLogo: Shape {
    // Absolute path, generated from the source SVG.
    static let pathData = "M4.709 15.955 L9.429 13.308 L9.509 13.078 L9.429 12.95 L9.2 12.95 L8.41 12.902 L5.712 12.829 L3.373 12.732 L1.107 12.61 L0.536 12.489 L0 11.784 L0.055 11.432 L0.535 11.111 L1.221 11.171 L2.741 11.274 L5.019 11.432 L6.671 11.529 L9.12 11.784 L9.509 11.784 L9.564 11.627 L9.43 11.529 L9.327 11.432 L6.969 9.836 L4.417 8.148 L3.081 7.176 L2.357 6.685 L1.993 6.223 L1.835 5.215 L2.491 4.493 L3.372 4.553 L3.597 4.614 L4.49 5.3 L6.398 6.776 L8.889 8.609 L9.254 8.913 L9.399 8.81 L9.418 8.737 L9.254 8.463 L7.899 6.017 L6.453 3.527 L5.809 2.495 L5.639 1.876 C5.574 1.638 5.539 1.393 5.535 1.147 L6.283 0.134 L6.696 0 L7.692 0.134 L8.112 0.498 L8.732 1.912 L9.734 4.141 L11.289 7.171 L11.745 8.069 L11.988 8.901 L12.079 9.156 L12.237 9.156 L12.237 9.01 L12.365 7.304 L12.602 5.209 L12.832 2.514 L12.912 1.754 L13.288 0.844 L14.035 0.352 L14.619 0.632 L15.099 1.317 L15.032 1.761 L14.746 3.612 L14.187 6.515 L13.823 8.457 L14.035 8.457 L14.278 8.215 L15.263 6.909 L16.915 4.845 L17.645 4.025 L18.495 3.121 L19.042 2.69 L20.075 2.69 L20.835 3.819 L20.495 4.985 L19.431 6.332 L18.55 7.474 L17.286 9.174 L16.496 10.534 L16.569 10.644 L16.757 10.624 L19.613 10.018 L21.156 9.738 L22.997 9.423 L23.83 9.811 L23.921 10.206 L23.593 11.013 L21.624 11.499 L19.315 11.961 L15.876 12.774 L15.834 12.804 L15.883 12.865 L17.432 13.011 L18.094 13.047 L19.716 13.047 L22.736 13.272 L23.526 13.794 L24 14.432 L23.921 14.917 L22.706 15.537 L21.066 15.148 L17.237 14.238 L15.925 13.909 L15.743 13.909 L15.743 14.019 L16.836 15.087 L18.842 16.897 L21.351 19.227 L21.478 19.805 L21.156 20.26 L20.816 20.211 L18.611 18.554 L17.76 17.807 L15.834 16.187 L15.706 16.187 L15.706 16.357 L16.15 17.006 L18.495 20.527 L18.617 21.607 L18.447 21.96 L17.839 22.173 L17.171 22.051 L15.797 20.126 L14.382 17.959 L13.239 16.016 L13.099 16.096 L12.425 23.35 L12.109 23.72 L11.38 24 L10.773 23.539 L10.451 22.792 L10.773 21.316 L11.162 19.392 L11.477 17.862 L11.763 15.962 L11.933 15.33 L11.921 15.288 L11.781 15.306 L10.347 17.273 L8.167 20.218 L6.441 22.063 L6.027 22.227 L5.31 21.857 L5.377 21.195 L5.778 20.606 L8.166 17.57 L9.606 15.688 L10.536 14.602 L10.53 14.444 L10.475 14.444 L4.132 18.56 L3.002 18.706 L2.515 18.25 L2.576 17.504 L2.807 17.261 L4.715 15.949 L4.709 15.955 Z"

    func path(in rect: CGRect) -> Path {
        absoluteSVGPath(Self.pathData, in: rect)
    }
}

/// The OpenAI mark from `openai.svg` (viewBox 0 0 24 24). Relative SVG
/// commands and arcs are normalized to absolute M/L/C/Z commands so it shares
/// the same lightweight path renderer as `ClaudeLogo`.
struct OpenAILogo: Shape {
    static let pathData = "M9.205 8.658 L9.205 6.398 C9.205 6.208 9.277 6.065 9.443 5.97 L13.986 3.354 C14.605 2.997 15.342 2.831 16.103 2.831 C18.957 2.831 20.765 5.043 20.765 7.397 C20.765 7.564 20.765 7.754 20.741 7.944 L16.031 5.185 C15.7699 5.0188 15.4361 5.0188 15.175 5.185 L9.205 8.658 Z M19.814 17.458 L19.814 12.06 C19.814 11.727 19.671 11.49 19.385 11.323 L13.415 7.85 L15.365 6.732 C15.5094 6.637 15.6966 6.637 15.841 6.732 L20.384 9.349 C21.693 10.109 22.573 11.727 22.573 13.297 C22.573 15.105 21.503 16.77 19.813 17.46 Z M7.802 12.703 L5.852 11.561 C5.685 11.466 5.613 11.323 5.613 11.133 L5.613 5.899 C5.613 3.354 7.563 1.427 10.204 1.427 C11.204 1.427 12.131 1.76 12.916 2.355 L8.23 5.067 C7.945 5.233 7.802 5.471 7.802 5.804 L7.802 12.702 Z M12 15.128 L9.205 13.558 L9.205 10.228 L12 8.658 L14.795 10.228 L14.795 13.558 L12 15.128 Z M13.796 22.358 C12.796 22.358 11.869 22.026 11.084 21.431 L15.77 18.719 C16.055 18.553 16.198 18.315 16.198 17.982 L16.198 11.084 L18.172 12.226 C18.339 12.321 18.41 12.464 18.41 12.654 L18.41 17.887 C18.41 20.432 16.436 22.359 13.796 22.359 Z M8.159 17.055 L3.615 14.438 C2.307 13.677 1.427 12.06 1.427 10.49 C1.4207 8.6652 2.5214 7.0187 4.21 6.327 L4.21 11.75 C4.21 12.083 4.353 12.321 4.638 12.488 L10.585 15.937 L8.635 17.055 C8.4906 17.1503 8.3034 17.1503 8.159 17.055 Z M7.897 20.955 C5.209 20.955 3.235 18.934 3.235 16.436 C3.235 16.246 3.259 16.056 3.282 15.866 L7.968 18.576 C8.254 18.743 8.539 18.743 8.824 18.576 L14.794 15.128 L14.794 17.388 C14.794 17.578 14.724 17.721 14.557 17.816 L10.014 20.432 C9.395 20.789 8.658 20.955 7.897 20.955 Z M13.796 23.785 C16.6215 23.7852 19.0571 21.7973 19.623 19.029 C22.287 18.339 24 15.84 24 13.296 C24 11.631 23.287 10.014 22.002 8.848 C22.121 8.348 22.192 7.849 22.192 7.35 C22.192 3.949 19.433 1.403 16.246 1.403 C15.604 1.403 14.986 1.498 14.366 1.713 C13.256 0.6204 11.7625 0.0056 10.205 0 C7.3792 -0.0001 4.9435 1.9883 4.378 4.757 C1.713 5.447 0 7.945 0 10.49 C0 12.156 0.713 13.773 1.998 14.938 C1.879 15.438 1.808 15.938 1.808 16.437 C1.808 19.838 4.567 22.383 7.754 22.383 C8.396 22.383 9.014 22.288 9.634 22.074 C10.7441 23.167 12.2381 23.7819 13.796 23.787 Z"

    func path(in rect: CGRect) -> Path {
        absoluteSVGPath(Self.pathData, in: rect)
    }
}

/// GitHub's mark (Octicons `mark-github`, viewBox 0 0 16 16), normalized to
/// absolute M/L/C/Z commands in the shared 24×24 space: a filled disc with the
/// Octocat cut out.
struct GitHubMark: Shape {
    static let pathData = "M12 0 C5.37 0 0 5.37 0 12 C0 17.31 3.435 21.795 8.205 23.385 C8.805 23.49 9.03 23.13 9.03 22.815 C9.03 22.53 9.015 21.585 9.015 20.58 C6 21.135 5.22 19.845 4.98 19.17 C4.845 18.825 4.26 17.76 3.75 17.475 C3.33 17.25 2.73 16.695 3.735 16.68 C4.68 16.665 5.355 17.55 5.58 17.91 C6.66 19.725 8.385 19.215 9.075 18.9 C9.18 18.12 9.495 17.595 9.84 17.295 C7.17 16.995 4.38 15.96 4.38 11.37 C4.38 10.065 4.845 8.985 5.61 8.145 C5.49 7.845 5.07 6.615 5.73 4.965 C5.73 4.965 6.735 4.65 9.03 6.195 C9.99 5.925 11.01 5.79 12.03 5.79 C13.05 5.79 14.07 5.925 15.03 6.195 C17.325 4.635 18.33 4.965 18.33 4.965 C18.99 6.615 18.57 7.845 18.45 8.145 C19.215 8.985 19.68 10.05 19.68 11.37 C19.68 15.975 16.875 16.995 14.205 17.295 C14.64 17.67 15.015 18.39 15.015 19.515 C15.015 21.12 15 22.41 15 22.815 C15 23.13 15.225 23.505 15.825 23.385 C20.71 21.736 23.999 17.156 24 12 C24 5.37 18.63 0 12 0 Z"

    func path(in rect: CGRect) -> Path {
        absoluteSVGPath(Self.pathData, in: rect)
    }
}

/// The Octocat alone: the disc of `GitHubMark` minus the mark itself. The disc
/// is inset a hair so anti-aliasing along the mark's rim leaves no sliver.
struct GitHubOctocat: Shape {
    func path(in rect: CGRect) -> Path {
        let side = min(rect.width, rect.height)
        let inset = side * 0.02
        let disc = Path(ellipseIn: CGRect(
            x: rect.midX - side / 2, y: rect.midY - side / 2,
            width: side, height: side).insetBy(dx: inset, dy: inset))
        return disc.subtracting(GitHubMark().path(in: rect))
    }
}

/// The Linear mark from its brand SVG (viewBox 0 0 100 100), normalized to
/// absolute M/L/C/Z commands in the shared 24×24 space.
struct LinearLogo: Shape {
    static let pathData = "M0.294 14.765 C0.241 14.538 0.512 14.394 0.677 14.56 L9.44 23.323 C9.606 23.488 9.462 23.759 9.235 23.706 C4.812 22.669 1.331 19.188 0.294 14.765 Z M0 11.253 C-0.004 11.321 0.022 11.388 0.07 11.436 L12.564 23.93 C12.612 23.978 12.679 24.004 12.747 24 C13.315 23.964 13.873 23.889 14.418 23.777 C14.601 23.74 14.665 23.514 14.532 23.382 L0.618 9.468 C0.486 9.335 0.26 9.399 0.223 9.582 C0.111 10.127 0.036 10.685 0 11.253 Z M1.011 7.129 C0.971 7.219 0.991 7.324 1.06 7.393 L16.607 22.94 C16.676 23.009 16.781 23.029 16.871 22.989 C17.299 22.798 17.715 22.583 18.115 22.345 C18.248 22.267 18.268 22.084 18.159 21.975 L2.025 5.841 C1.916 5.732 1.734 5.752 1.655 5.885 C1.417 6.285 1.202 6.701 1.011 7.129 Z M3.038 4.338 C2.949 4.249 2.944 4.106 3.027 4.013 C5.227 1.55 8.427 0 11.988 0 C18.622 0 24 5.378 24 12.012 C24 15.573 22.45 18.773 19.987 20.973 C19.894 21.056 19.751 21.051 19.662 20.962 L3.038 4.338 Z"

    func path(in rect: CGRect) -> Path {
        absoluteSVGPath(Self.pathData, in: rect)
    }
}

/// Render absolute SVG M/L/C/Z path data defined in a 24×24 viewBox.
private func absoluteSVGPath(_ pathData: String, in rect: CGRect) -> Path {
    // Leading command letters are glued to the first number (e.g. "M4.709");
    // split those apart before consuming the coordinate stream.
    var tokens: [Substring] = []
    for token in pathData.split(separator: " ") {
        if let first = token.first, first.isLetter {
            tokens.append(token.prefix(1))
            let rest = token.dropFirst()
            if !rest.isEmpty { tokens.append(rest) }
        } else {
            tokens.append(token)
        }
    }

    let scale = min(rect.width, rect.height) / 24
    let originX = rect.midX - 12 * scale
    let originY = rect.midY - 12 * scale
    func point(_ x: Substring, _ y: Substring) -> CGPoint {
        CGPoint(x: originX + CGFloat(Double(x) ?? 0) * scale,
                y: originY + CGFloat(Double(y) ?? 0) * scale)
    }

    var path = Path()
    var i = 0
    while i < tokens.count {
        let command = tokens[i].first
        i += 1
        switch command {
        case "M": path.move(to: point(tokens[i], tokens[i + 1])); i += 2
        case "L": path.addLine(to: point(tokens[i], tokens[i + 1])); i += 2
        case "C":
            path.addCurve(to: point(tokens[i + 4], tokens[i + 5]),
                          control1: point(tokens[i], tokens[i + 1]),
                          control2: point(tokens[i + 2], tokens[i + 3]))
            i += 6
        case "Z": path.closeSubpath()
        default: break
        }
    }
    return path
}

/// Lays out sessions that are not in the grid off-screen at their last
/// on-screen pane size. Parking at any other size resizes the PTY, and agent
/// TUIs (Claude Code, OMP) answer SIGWINCH by clearing scrollback (ED3) and
/// replaying the transcript. SwiftTerm keeps a scrolled-back viewport pinned
/// through that replay, so the session reappeared at the top of its history.
///
/// Owned by `WorkspaceStore`, which preloads the sizes saved in the workspace
/// snapshot so a restored or reattached session parks (and is born) at the
/// size it last had on screen, not at the deck size.
final class ParkedPaneFrames {
    private var sizes: [SessionRecord.ID: CGSize]

    init(sizes: [SessionRecord.ID: CGSize] = [:]) {
        self.sizes = sizes
    }

    /// Returns `visible` (remembering its size) for a grid pane; otherwise an
    /// off-screen rect at the session's last visible size, or the deck size if
    /// it has never been on screen.
    func frame(for id: SessionRecord.ID, visible: CGRect?, deckSize: CGSize) -> CGRect {
        if let visible {
            sizes[id] = visible.size
            return visible
        }
        let size = sizes[id] ?? deckSize
        return CGRect(x: -size.width - 10, y: 0,
                      width: max(size.width, 1), height: max(size.height, 1))
    }

    /// The session's last on-screen size, if it was ever visible.
    func lastVisibleSize(of id: SessionRecord.ID) -> CGSize? {
        sizes[id]
    }

    func forget(_ id: SessionRecord.ID) {
        sizes.removeValue(forKey: id)
    }
}

private struct TerminalDeck: View {
    @EnvironmentObject private var workspace: WorkspaceStore
    @EnvironmentObject private var settings: AppSettings
    private var parkedFrames: ParkedPaneFrames { workspace.parkedPaneFrames }
    @Environment(\.terminalSessionHosting) private var hosting

    /// Breathing room between panes (and around the deck edge). Panes are inset
    /// by half of this on every side so adjacent panes are separated by a full
    /// gutter while the outer edge keeps a half-gutter margin.
    private let gutter: CGFloat = 12

    var body: some View {
        GeometryReader { proxy in
            let frames = paneFrames(in: proxy.size)
            ZStack(alignment: .topLeading) {
                ForEach(workspace.sessions) { session in
                    let rect = frames[session.id]
                    let frame = parkedFrames.frame(
                        for: session.id, visible: rect, deckSize: proxy.size)
                    TerminalPane(session: session, isVisible: rect != nil)
                        .frame(width: frame.width, height: frame.height)
                        .offset(x: frame.minX, y: frame.minY)
                        .opacity(rect == nil ? 0 : 1)
                        .allowsHitTesting(rect != nil)
                }
                columnDividers(in: proxy.size)
                rowDividers(in: proxy.size)
                if workspace.grid.isEmpty {
                    emptyState
                        .frame(width: proxy.size.width, height: proxy.size.height)
                }
            }
            // Pin to top-leading: panes are placed with `.offset`, which does not
            // contribute to the ZStack's intrinsic size, so without an explicit
            // alignment this frame would center the (narrow) content block and
            // shift every pane right. Top-leading keeps offsets measured from x0.
            .frame(width: proxy.size.width, height: proxy.size.height, alignment: .topLeading)
            .coordinateSpace(name: "deck")
        }
        .background(MTermTheme.deck)
        .overlay(alignment: .top) {
            if let hosting {
                SessionHostNoticeBanner(hosting: hosting)
                    .padding(.top, 10)
            }
        }
    }

    private var emptyState: some View {
        VStack(spacing: 14) {
            Image(systemName: "terminal")
                .font(.system(size: 40, weight: .regular))
                .foregroundStyle(MTermTheme.dim2)
            Text("No terminals open")
                .font(.headline)
                .foregroundStyle(MTermTheme.dim)
            Button {
                workspace.createSession(asNewPane: settings.opensNewTerminalsInSplit)
            } label: {
                Label("New terminal", systemImage: "plus")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(Color(hex: 0x08120D))
                    .padding(.horizontal, 16)
                    .padding(.vertical, 9)
                    .background(RoundedRectangle(cornerRadius: 10).fill(MTermTheme.accent))
            }
            .buttonStyle(.plain)
        }
    }

    private func paneFrames(in size: CGSize) -> [SessionRecord.ID: CGRect] {
        var result: [SessionRecord.ID: CGRect] = [:]
        var x: CGFloat = 0
        for column in workspace.grid.columns {
            let w = column.widthFraction * size.width
            if column.panes.count == 1 {
                result[column.panes[0]] = CGRect(x: x, y: 0, width: w, height: size.height)
            } else if column.panes.count == 2 {
                let topH = column.rowFraction * size.height
                result[column.panes[0]] = CGRect(x: x, y: 0, width: w, height: topH)
                result[column.panes[1]] = CGRect(x: x, y: topH, width: w, height: size.height - topH)
            }
            x += w
        }
        // Inset every pane so panes float on the deck with a gutter between them
        // instead of tiling edge-to-edge. Grid math above is unchanged — the
        // gutter is purely visual and the resize handles sit on the full-tile
        // boundaries (see column/row dividers).
        for (id, rect) in result {
            result[id] = rect.insetBy(dx: gutter / 2, dy: gutter / 2)
        }
        // Tripwire: the grid self-heals duplicates/empty columns on every
        // mutation, so a pane that is duplicated, orphaned, or missing a frame at
        // render time means a code path bypassed that. Log it (rare) to catch the
        // trigger; the layout still renders because paneFrames covers every slot.
        let ids = workspace.grid.paneIDs
        let sessionIDs = Set(workspace.sessions.map(\.id))
        let duplicated = ids.count != Set(ids).count
        let orphaned = ids.contains { !sessionIDs.contains($0) }
        let missingFrame = ids.contains { result[$0] == nil }
        if duplicated || orphaned || missingFrame {
            let cols = workspace.grid.columns
                .map { "[\($0.panes.count)p]" }.joined(separator: " ")
            FileHandle.standardError.write(Data(
                "MTERM_GRID_ANOMALY cols=\(cols) dup=\(duplicated) orphan=\(orphaned) missingFrame=\(missingFrame) gridPanes=\(ids.count) unique=\(Set(ids).count) sessions=\(sessionIDs.count)\n".utf8))
        }
        return result
    }

    @ViewBuilder
    private func columnDividers(in size: CGSize) -> some View {
        let columns = workspace.grid.columns
        ForEach(0..<max(columns.count - 1, 0), id: \.self) { i in
            let x = cumulativeWidth(upTo: i + 1, in: size)
            ResizeHandle(orientation: .vertical, inset: gutter / 2)
                .frame(width: gutter, height: size.height)
                .offset(x: x - gutter / 2)
                .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .named("deck"))
                    .onChanged { value in
                        // Prime deferral on the first drag event and skip its resize,
                        // so panes start deferring the child PTY winsize before any
                        // frame changes (no leaked intermediate SIGWINCH).
                        if workspace.beginPaneResize() { return }
                        let pairStart = cumulativeWidth(upTo: i, in: size)
                        let pairWidth = (columns[i].widthFraction + columns[i + 1].widthFraction) * size.width
                        guard pairWidth > 0 else { return }
                        workspace.resizeColumn(pairLeadingIndex: i,
                                               leadingFraction: (value.location.x - pairStart) / pairWidth)
                    }
                    .onEnded { _ in workspace.endPaneResize() })
        }
    }

    @ViewBuilder
    private func rowDividers(in size: CGSize) -> some View {
        let columns = workspace.grid.columns
        ForEach(Array(columns.enumerated()), id: \.offset) { i, column in
            if column.panes.count == 2 {
                let x = cumulativeWidth(upTo: i, in: size)
                let w = column.widthFraction * size.width
                let y = column.rowFraction * size.height
                ResizeHandle(orientation: .horizontal, inset: gutter / 2)
                    .frame(width: w, height: gutter)
                    .offset(x: x, y: y - gutter / 2)
                    .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .named("deck"))
                        .onChanged { value in
                            if workspace.beginPaneResize() { return }
                            guard size.height > 0 else { return }
                            workspace.resizeRow(columnIndex: i, topFraction: value.location.y / size.height)
                        }
                        .onEnded { _ in workspace.endPaneResize() })
            }
        }
    }

    private func cumulativeWidth(upTo index: Int, in size: CGSize) -> CGFloat {
        workspace.grid.columns.prefix(index).reduce(0) { $0 + $1.widthFraction * size.width }
    }
}

/// One-time, non-modal notice that "Keep Terminals Running" fell back to
/// in-process terminals for this run. Click to dismiss.
private struct SessionHostNoticeBanner: View {
    @ObservedObject var hosting: TerminalSessionHosting

    var body: some View {
        if let notice = hosting.notice {
            Button {
                hosting.dismissNotice()
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle")
                    Text(notice)
                        .lineLimit(2)
                    Image(systemName: "xmark")
                        .foregroundStyle(MTermTheme.dim)
                }
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(MTermTheme.text)
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(Capsule().fill(MTermTheme.header.opacity(0.94)))
                .overlay(Capsule().stroke(MTermTheme.accent.opacity(0.6), lineWidth: 1))
            }
            .buttonStyle(.plain)
            .frame(maxWidth: 640)
        }
    }
}

/// A transparent drag strip that sits in the gutter between two panes. It shows
/// a thin accent line only while hovered, and swaps in the resize cursor, so the
/// deck reads as clean spacing until the user reaches for a divider.
private struct ResizeHandle: View {
    enum Orientation { case vertical, horizontal }
    let orientation: Orientation
    let inset: CGFloat
    @State private var hovering = false

    var body: some View {
        ZStack {
            Color.clear
            RoundedRectangle(cornerRadius: 1)
                .fill(MTermTheme.accent)
                .opacity(hovering ? 0.85 : 0)
                .frame(width: orientation == .vertical ? 2 : nil,
                       height: orientation == .horizontal ? 2 : nil)
                .padding(orientation == .vertical ? .vertical : .horizontal, inset)
                .animation(.easeOut(duration: 0.12), value: hovering)
        }
        .contentShape(Rectangle())
        .onHover { inside in
            hovering = inside
            if inside {
                (orientation == .vertical ? NSCursor.resizeLeftRight : NSCursor.resizeUpDown).push()
            } else {
                NSCursor.pop()
            }
        }
    }
}

private struct TerminalPane: View {
    @EnvironmentObject private var workspace: WorkspaceStore
    @EnvironmentObject private var settings: AppSettings
    @EnvironmentObject private var terminalProcesses: TerminalProcessRegistry
    @EnvironmentObject private var remoteControl: RemoteControl
    @EnvironmentObject private var pullRequests: SessionPullRequestStore
    /// Not observed here: each pane would re-render on every dictation update.
    /// The pill host and mic button observe it themselves.
    @Environment(\.dictationController) private var dictation
    @Environment(\.terminalCheckpoints) private var checkpoints
    @Environment(\.terminalSessionHosting) private var hosting
    let session: SessionRecord
    let isVisible: Bool
    @State private var dropZone: DropZone?
    @StateObject private var searchController = TerminalSearchController()

    var body: some View {
        GeometryReader { proxy in
            VStack(spacing: 0) {
                // 2px accent bar marks the focused pane (transparent otherwise).
                Rectangle()
                    .fill(showsFocusMarker ? MTermTheme.accent : Color.clear)
                    .frame(height: 2)
                header
                TerminalHostView(session: session,
                                 isVisible: isVisible,
                                 isFocused: session.id == workspace.selectedSessionID,
                                 searchController: searchController,
                                 remoteControl: remoteControl,
                                 dictation: dictation,
                                 isFindBarOpen: workspace.findSessionID == session.id,
                                 fontName: settings.terminalFontName,
                                 fontSize: settings.terminalFontSize,
                                 ansiColors: settings.ansiColors,
                                 scrollbackLines: settings.scrollbackLines,
                                 themeID: settings.themeID,
                                 restorationIntent: workspace.restorationIntent(
                                     for: session.id),
                                 restorationLaunch: workspace.restorationLaunch(
                                     for: session.id),
                                 resumeUntypedAtQuit: workspace.wasResumeUntypedAtQuit(session.id),
                                 checkpoints: checkpoints,
                                 onForeground: {
                                     workspace.setForeground(session.id, command: $0, commandLine: $1)
                                     // A finished command may have switched
                                     // branches (git switch, gh pr checkout).
                                     if $0 == nil { pullRequests.checkBranch(of: session.id) }
                                 },
                                 onTitleChange: {
                                     workspace.setAgentTitle(session.id, title: $0)
                                 },
                                 onWorkingDirectoryChange: {
                                     workspace.setWorkingDirectory(session.id, report: $0)
                                 },
                                 onClaudeAttention: {
                                     workspace.reportClaudeAttention(session.id, kind: $0)
                                 },
                                 onCodexAttention: {
                                     workspace.reportCodexAttention(session.id)
                                 },
                                 onAgentInputSubmitted: {
                                     workspace.reportAgentInputSubmitted(session.id)
                                 },
                                 onAgentWorkInterrupted: {
                                     workspace.reportAgentWorkInterrupted(session.id)
                                 },
                                 onAgentTurnCompleted: {
                                     workspace.reportAgentTurnCompleted(session.id)
                                 },
                                 onRestorationLaunched: {
                                     workspace.reportRestorationLaunched(session.id)
                                 },
                                 onClaudeSessionIdentity: {
                                     workspace.reportClaudeSessionIdentity(
                                         session.id,
                                         sessionID: $0)
                                 },
                                 onOMPSessionFile: {
                                     workspace.reportOMPSessionFile(session.id, path: $0)
                                 },
                                 onClaudeSettings: {
                                     workspace.reportClaudeSettings(session.id, $0)
                                 },
                                 onSelect: {
                                     workspace.selectedSessionID = session.id
                                 },
                                 onProcessStarted: {
                                     terminalProcesses.register(session.id, shellPID: $0)
                                 },
                                 onProcessTeardown: {
                                     terminalProcesses.terminate(session.id)
                                 },
                                 hosting: hosting,
                                 onReattached: {
                                     workspace.reportReattached(session.id, foregroundCommand: $0)
                                 })
                    .padding(10)
                    .overlay(alignment: .topTrailing) {
                        if workspace.findSessionID == session.id {
                            TerminalFindBar(controller: searchController) {
                                searchController.clear()
                                workspace.closeFind(session.id)
                            }
                            .padding(.top, 8)
                            .padding(.trailing, 14)
                        }
                    }
                    .overlay(alignment: .bottom) {
                        if let driver = remoteControl.remoteDrivers[session.id] {
                            RemoteDriverBanner(deviceName: driver) {
                                remoteControl.reclaim(session.id)
                            }
                            .padding(.bottom, 14)
                        }
                    }
                    .overlay(alignment: .bottom) {
                        if let dictation {
                            DictationPillHost(dictation: dictation, sessionID: session.id)
                        }
                    }
            }
            // Header titles and AppKit-backed terminal views may both advertise
            // a wide intrinsic size. Keep the pane locked to the non-animated
            // rect assigned by TerminalDeck so a new split cannot overlap it.
            .frame(width: proxy.size.width, height: proxy.size.height)
            .background(MTermTheme.terminal)
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .overlay(
                RoundedRectangle(cornerRadius: 10)
                    .stroke(showsFocusMarker ? MTermTheme.accent : MTermTheme.border, lineWidth: 1)
            )
            .shadow(color: showsFocusMarker ? MTermTheme.glow : Color.black.opacity(0.45),
                    radius: showsFocusMarker ? 5 : 2,
                    y: showsFocusMarker ? 3 : 1)
            .opacity(isFocused ? 1 : MTermTheme.inactivePaneOpacity)
            .overlay {
                // Do not leave a SwiftUI drop destination above SwiftTerm during
                // external Finder drags. `allowsHitTesting(false)` only governs
                // normal pointer events; the registered drop destination can
                // still prevent AppKit from routing `.fileURL` to the terminal
                // NSView underneath. Mount this overlay only for our internal
                // session drag, which is the sole reason it exists.
                if workspace.draggedSessionID != nil {
                    ZStack {
                        Color.clear
                        if let dropZone {
                            TerminalDropPreview(
                                zone: dropZone,
                                size: proxy.size,
                                isPaneMove: workspace.draggedPaneSessionID != nil)
                        }
                    }
                    .contentShape(Rectangle())
                    .onDrop(of: [.text], delegate: TerminalPaneDropDelegate(
                        targetSessionID: session.id,
                        size: proxy.size,
                        dropZone: $dropZone,
                        workspace: workspace))
                }
            }
            .onChange(of: workspace.grid) { dropZone = nil }
            .onChange(of: workspace.draggedSessionID) {
                if workspace.draggedSessionID == nil { dropZone = nil }
            }
            .onHover { hovering in
                if hovering { workspace.hoveredSessionID = session.id }
            }
        }
    }

    @ViewBuilder
    private var header: some View {
        if workspace.isMaximized {
            headerContent
        } else {
            headerContent
                .onDrag {
                    workspace.beginDraggingPane(session.id)
                    return NSItemProvider(object: session.id.uuidString as NSString)
                }
        }
    }

    private var headerContent: some View {
        HStack(spacing: 8) {
            paneIdentity
                .layoutPriority(1)
            Spacer(minLength: 6)
            if let dictation, dictation.isAvailable {
                PaneDictationButton(
                    dictation: dictation,
                    settings: settings,
                    sessionID: session.id,
                    onFocus: { workspace.selectedSessionID = session.id })
            }
            if let shortcutNumber = workspace.shortcutNumber(for: session.id) {
                PaneShortcutBadge(number: shortcutNumber)
            }
            PaneHeaderButton(icon: workspace.isMaximized
                                ? "arrow.down.right.and.arrow.up.left"
                                : "arrow.up.left.and.arrow.down.right",
                             help: workspace.isMaximized
                                ? "Restore previous layout"
                                : "Maximize this pane") {
                workspace.toggleMaximize(session.id)
            }
            PaneVisibilityButton(
                onHide: { workspace.hide(session) },
                onClose: { workspace.close(session) })
        }
        .padding(.leading, 11)
        .padding(.trailing, 8)
        .frame(height: 34)
        .background(showsFocusMarker ? MTermTheme.headerActive : Color.clear)
        .background(MTermTheme.header)
        .overlay(alignment: .bottom) {
            Rectangle().fill(MTermTheme.border).frame(height: 1)
        }
    }

    private var paneIdentity: some View {
        HStack(spacing: 8) {
            SessionStatusIcon(
                status: session.status,
                isClaude: workspace.claudeSessionIDs.contains(session.id),
                isCodex: workspace.codexSessionIDs.contains(session.id),
                isOMP: workspace.ompSessionIDs.contains(session.id))
            Text(workspace.displayTitle(for: session))
                .font(SidebarFont.font(size: 12, weight: .semibold))
                .foregroundStyle(MTermTheme.text)
                .lineLimit(1)
                .truncationMode(.tail)
            Text(URL(fileURLWithPath: session.workingDirectory).lastPathComponent)
                .font(SidebarFont.font(size: 10.5, monospaced: true))
                .foregroundStyle(MTermTheme.dim2)
                .lineLimit(1)
                .truncationMode(.tail)
                .layoutPriority(-1)
        }
        .contentShape(Rectangle())
        .help(workspace.isMaximized ? "Restore the layout to move this pane" : "Drag to move this pane")
    }

    private var isFocused: Bool {
        session.id == workspace.selectedSessionID
    }

    // A focus accent only makes sense when more than one pane is on screen.
    private var showsFocusMarker: Bool {
        isFocused && workspace.grid.paneIDs.count > 1
    }
}

private struct PaneShortcutBadge: View {
    let number: Int

    var body: some View {
        Text("⌘\(number)")
            .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
            .foregroundStyle(MTermTheme.dim)
            .padding(.horizontal, 6)
            .frame(height: 20)
            .background(MTermTheme.control)
            .clipShape(RoundedRectangle(cornerRadius: 5))
            .overlay {
                RoundedRectangle(cornerRadius: 5)
                    .stroke(MTermTheme.controlBorder, lineWidth: 1)
            }
            .fixedSize(horizontal: true, vertical: false)
            .help("Switch to this pane (⌘\(number))")
    }
}

enum PaneVisibilityAction: Equatable {
    case hide
    case close

    static func resolve(
        isHovering: Bool,
        modifierFlags: NSEvent.ModifierFlags
    ) -> Self {
        isHovering && modifierFlags.contains(.command) ? .close : .hide
    }
}

private struct PaneVisibilityButton: View {
    let onHide: () -> Void
    let onClose: () -> Void
    @State private var isHovering = false
    @State private var modifierFlags = NSEvent.modifierFlags

    private var action: PaneVisibilityAction {
        PaneVisibilityAction.resolve(
            isHovering: isHovering,
            modifierFlags: modifierFlags)
    }

    var body: some View {
        PaneHeaderButton(
            icon: action == .close ? "xmark" : "minus",
            help: action == .close
                ? "Close this pane and end the session"
                : "Hide this pane (keep the session)"
        ) {
            switch PaneVisibilityAction.resolve(
                isHovering: isHovering,
                modifierFlags: NSEvent.modifierFlags
            ) {
            case .hide:
                onHide()
            case .close:
                onClose()
            }
        }
        .onHover { hovering in
            isHovering = hovering
            modifierFlags = NSEvent.modifierFlags
        }
        .background {
            ModifierFlagsObserver { flags in
                modifierFlags = flags
            }
        }
    }
}

private struct ModifierFlagsObserver: NSViewRepresentable {
    let onChange: (NSEvent.ModifierFlags) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onChange: onChange)
    }

    func makeNSView(context: Context) -> NSView {
        context.coordinator.startMonitoring()
        return NSView(frame: .zero)
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.onChange = onChange
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        coordinator.stopMonitoring()
    }

    final class Coordinator {
        var onChange: (NSEvent.ModifierFlags) -> Void
        private var monitor: Any?

        init(onChange: @escaping (NSEvent.ModifierFlags) -> Void) {
            self.onChange = onChange
        }

        func startMonitoring() {
            guard monitor == nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) {
                [weak self] event in
                self?.onChange(event.modifierFlags)
                return event
            }
        }

        func stopMonitoring() {
            if let monitor {
                NSEvent.removeMonitor(monitor)
                self.monitor = nil
            }
        }

        deinit {
            stopMonitoring()
        }
    }
}

private struct PaneHeaderButton: View {
    let icon: String
    let help: String
    let action: () -> Void
    @State private var isHovering = false

    private var tint: Color {
        guard isHovering else { return MTermTheme.dim }
        return MTermTheme.accent
    }

    private var fill: Color {
        guard isHovering else { return .clear }
        return Color.white.opacity(0.09)
    }

    var body: some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: 24, height: 24)
                .background(fill)
                .clipShape(RoundedRectangle(cornerRadius: 6))
                .contentShape(RoundedRectangle(cornerRadius: 6))
        }
        .buttonStyle(.borderless)
        .fixedSize(horizontal: true, vertical: false)
        .onHover { isHovering = $0 }
        .help(help)
    }
}

private struct TerminalDropPreview: View {
    let zone: DropZone
    let size: CGSize
    let isPaneMove: Bool

    var body: some View {
        let rect = previewRect
        ZStack {
            RoundedRectangle(cornerRadius: 10).fill(.ultraThinMaterial)
            RoundedRectangle(cornerRadius: 10).fill(.black.opacity(0.38))
            RoundedRectangle(cornerRadius: 10).stroke(MTermTheme.accent, lineWidth: 2)
            badge(previewTitle)
        }
        .frame(width: rect.width, height: rect.height)
        .position(x: rect.midX, y: rect.midY)
        .allowsHitTesting(false)
    }

    private var previewTitle: String {
        guard isPaneMove else { return zone == .center ? "Open here" : "Split" }
        switch zone {
        case .center: return "Swap"
        case .left: return "Move left"
        case .right: return "Move right"
        case .top: return "Move above"
        case .bottom: return "Move below"
        }
    }

    private var previewRect: CGRect {
        let inset: CGFloat = 6, gap: CGFloat = 3
        switch zone {
        case .left:
            return CGRect(x: inset, y: inset,
                          width: max(0, size.width / 2 - inset - gap),
                          height: max(0, size.height - inset * 2))
        case .right:
            return CGRect(x: size.width / 2 + gap, y: inset,
                          width: max(0, size.width / 2 - inset - gap),
                          height: max(0, size.height - inset * 2))
        case .top:
            return CGRect(x: inset, y: inset,
                          width: max(0, size.width - inset * 2),
                          height: max(0, size.height / 2 - inset - gap))
        case .bottom:
            return CGRect(x: inset, y: size.height / 2 + gap,
                          width: max(0, size.width - inset * 2),
                          height: max(0, size.height / 2 - inset - gap))
        case .center:
            return CGRect(x: inset, y: inset,
                          width: max(0, size.width - inset * 2),
                          height: max(0, size.height - inset * 2))
        }
    }

    private func badge(_ title: String) -> some View {
        Text(title)
            .font(.subheadline.weight(.medium))
            .foregroundStyle(Color(hex: 0x08120D))
            .padding(.horizontal, 14).padding(.vertical, 8)
            .background(MTermTheme.accent)
            .clipShape(Capsule())
            .shadow(color: .black.opacity(0.35), radius: 10, y: 3)
    }
}

private struct TerminalPaneDropDelegate: DropDelegate {
    let targetSessionID: SessionRecord.ID
    let size: CGSize
    @Binding var dropZone: DropZone?
    let workspace: WorkspaceStore

    func dropEntered(info: DropInfo) { update(info) }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        update(info)
        let operation: DropOperation = workspace.draggedPaneSessionID == nil ? .copy : .move
        return DropProposal(operation: dropZone == nil ? .cancel : operation)
    }

    func dropExited(info: DropInfo) { dropZone = nil }

    func performDrop(info: DropInfo) -> Bool {
        defer { workspace.finishDragging() }
        guard let dragged = workspace.draggedSessionID, let zone = dropZone else {
            dropZone = nil
            return false
        }
        if workspace.draggedPaneSessionID == dragged {
            workspace.movePane(dragged, onPaneWith: targetSessionID, zone: zone)
        } else {
            workspace.place(dragged, onPaneWith: targetSessionID, zone: zone)
        }
        dropZone = nil
        return true
    }

    private func update(_ info: DropInfo) {
        guard let dragged = workspace.draggedSessionID else { dropZone = nil; return }
        // Dropping a pane's own session back onto that pane is a no-op in every
        // zone (guarded in PaneGrid.place), so never show a preview for it.
        guard dragged != targetSessionID else { dropZone = nil; return }
        let allowed = workspace.draggedPaneSessionID == dragged
            ? workspace.allowedZonesForMovingPane(dragged, onPaneWith: targetSessionID)
            : workspace.allowedZones(forPaneWith: targetSessionID)
        dropZone = PaneDropZoneResolver.resolve(
            point: info.location,
            size: size,
            allowed: allowed,
            // Pane moves must not inherit dead areas from edges that the
            // current grid capacity cannot accept. Sidebar drops retain their
            // existing edge-selection and center-fallback behavior.
            prioritizingAllowedEdges: workspace.draggedPaneSessionID == dragged)
    }
}

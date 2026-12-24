import BrainNotesKit
import SwiftUI

/// Home: Needs attention, All Notes, Inbox, Folders, Notes.
struct FoldersView: View {
    @Environment(AppModel.self) private var app
    @Environment(Router.self) private var router
    @State private var query = LaunchOptions.current.screen == "search" ? "books" : ""
    @State private var namingFolder = false
    @State private var movingNotePath: String?
    @State private var sharingPayload: NoteSharePayload?

    var body: some View {
        Group {
            if router.usesStack, !query.isEmpty {
                SearchResultsView(query: query)
            } else {
                list
            }
        }
        .navigationTitle("Folders")
        .modifier(PhoneFolderSearchableModifier(enabled: router.usesStack, query: $query))
        .toolbar {
            ToolbarItem(placement: .statusIcon) {
                SyncStatusButton()
            }
            .sharedBackgroundVisibility(.hidden)
            ToolbarItem(placement: .trailingAction) {
                Button {
                    router.open(.settings)
                } label: {
                    Label("Settings", systemImage: "gearshape")
                }
                .accessibilityIdentifier("settings.button")
            }
            #if os(macOS)
            if router.usesStack || router.content == nil {
                ToolbarItem(placement: .trailingAction) {
                    Button {
                        router.open(.compose(folder: nil, id: UUID()))
                    } label: {
                        Label("New note", systemImage: "square.and.pencil")
                    }
                    .keyboardShortcut("n", modifiers: .command)
                    .accessibilityIdentifier("compose.button")
                }
            }
            #endif
            ToolbarItem(placement: .trailingAction) {
                Button {
                    namingFolder = true
                } label: {
                    Label("New Folder", systemImage: "folder.badge.plus")
                }
                .accessibilityIdentifier("folder.new")
            }
            #if os(iOS)
            if !router.usesStack, router.content == nil {
                ToolbarItem(placement: .trailingAction) {
                    Button {
                        router.open(.compose(folder: nil, id: UUID()))
                    } label: {
                        Label("New note", systemImage: "square.and.pencil")
                    }
                    .accessibilityIdentifier("compose.button")
                }
            }
            if router.usesStack {
                DefaultToolbarItem(kind: .search, placement: .bottomBar)
                ToolbarSpacer(.flexible, placement: .bottomBar)
                ToolbarItem(placement: .bottomBar) {
                    Button {
                        router.open(.compose(folder: nil, id: UUID()))
                    } label: {
                        Label("New note", systemImage: "square.and.pencil")
                    }
                    .keyboardShortcut("n", modifiers: .command)
                    .accessibilityIdentifier("compose.button")
                }
            }
            #endif
        }
        .newFolderPrompt(isPresented: $namingFolder, parent: "")
        .noteContextSheets(movingNotePath: $movingNotePath, sharingPayload: $sharingPayload)
        .environment(\.bnRequestMoveNote, { path in movingNotePath = path })
        .environment(\.bnRequestShareNote, { payload in sharingPayload = payload })
    }

    @ViewBuilder
    private var list: some View {
        #if os(macOS)
        if !router.usesStack {
            macSidebarList
        } else {
            phoneList
        }
        #else
        phoneList
        #endif
    }

    #if os(macOS)
    private var macSidebarList: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 2) {
                if app.snapshot.attention > 0 {
                    RouteLink(.attention, contextRowID: nil, inList: false) {
                        CountRow(
                            title: String(localized: "Needs attention"),
                            systemImage: "exclamationmark.circle.fill",
                            tint: .red,
                            count: app.snapshot.attention,
                            leadingChevronSpace: true
                        )
                    }
                    .accessibilityIdentifier("home.attention")
                    .padding(.bottom, 6)
                }

                MacSidebarSectionHeader(title: "Notes")

                MacSidebarSmartRow(
                    route: .allNotes,
                    rowID: "smart:allNotes",
                    title: String(localized: "All Notes"),
                    systemImage: "folder",
                    count: app.noteCount,
                    accessibilityID: "home.allNotes",
                    onNewFolder: { namingFolder = true }
                )

                MacSidebarSmartRow(
                    route: .inbox,
                    rowID: "smart:inbox",
                    title: String(localized: "Inbox"),
                    systemImage: "tray",
                    count: app.inboxCount,
                    accessibilityID: "home.inbox",
                    onNewFolder: { namingFolder = true }
                )
                .brainFolderDropTarget(destinationFolder: PathPolicy.inboxFolder, allowsFolderDrop: false)

                MacSidebarSmartRow(
                    route: .rootNotes,
                    rowID: "smart:rootNotes",
                    title: String(localized: "Notes"),
                    systemImage: "note.text",
                    count: app.rootNotes.count,
                    accessibilityID: "home.rootNotes",
                    onNewFolder: { namingFolder = true }
                )
                .brainFolderDropTarget(destinationFolder: "", allowsFolderDrop: true)

                if !app.folders.isEmpty {
                    MacSidebarSectionHeader(title: "Folders")
                        .padding(.top, 10)
                    ForEach(app.folders) { node in
                        FolderRow(node: node, depth: 0)
                    }
                }

                if !app.trashedNotes.isEmpty {
                    RouteLink(.trash, contextRowID: "smart:trash", inList: false) {
                        CountRow(
                            title: String(localized: "Recently Deleted"),
                            systemImage: "trash",
                            tint: .secondary,
                            count: app.trashedNotes.count,
                            leadingChevronSpace: true
                        )
                    }
                    .accessibilityIdentifier("home.trash")
                    .padding(.top, 10)
                }

                if app.noteCount == 0, !app.snapshot.state.isBusy {
                    VStack(alignment: .leading, spacing: 10) {
                        Label("Write your first note", systemImage: "square.and.pencil")
                            .font(.headline)
                        Text("Your private notes space is empty and ready. Write a note here and Brain Notes will save it to GitHub.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                        Button("Write First Note") {
                            router.open(.compose(folder: nil, id: UUID()))
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .accessibilityIdentifier("home.firstNote")
                    }
                    .padding(12)
                    .padding(.top, 8)
                }
            }
            .padding(.horizontal, 10)
            .padding(.top, 6)
            .padding(.bottom, 16)
        }
        .brainSurface(.sidebar)
        .overlay {
            if app.folders.isEmpty, app.rootNotes.isEmpty, app.inboxCount == 0, app.snapshot.state.isBusy {
                ProgressView("Getting your notes")
            }
        }
        .accessibilityIdentifier("home.list")
    }
    #endif

    private var phoneList: some View {
        List {
            if app.snapshot.attention > 0 {
                Section {
                    RouteLink(.attention) {
                        CountRow(title: String(localized: "Needs attention"), systemImage: "exclamationmark.circle.fill", tint: .red, count: app.snapshot.attention)
                    }
                    .accessibilityIdentifier("home.attention")
                }
            }
            Section {
                if !app.listPreferences.homeInboxCollapsed {
                    RouteLink(.allNotes) {
                        CountRow(title: String(localized: "All Notes"), systemImage: "folder", count: app.noteCount)
                    }
                    .accessibilityIdentifier("home.allNotes")

                    RouteLink(.inbox) {
                        CountRow(title: String(localized: "Inbox"), systemImage: "tray", count: app.inboxCount)
                    }
                    .accessibilityIdentifier("home.inbox")
                    .brainFolderDropTarget(destinationFolder: PathPolicy.inboxFolder, allowsFolderDrop: false)

                    if !router.usesStack {
                        RouteLink(.rootNotes) {
                            CountRow(title: String(localized: "Notes"), systemImage: "note.text", count: app.rootNotes.count)
                        }
                        .accessibilityIdentifier("home.rootNotes")
                        .brainFolderDropTarget(destinationFolder: "", allowsFolderDrop: true)
                    }
                }
            } header: {
                HomeSectionHeader(
                    title: router.usesStack ? LocalizedStringKey("Inbox") : LocalizedStringKey("Notes"),
                    collapsed: app.listPreferences.homeInboxCollapsed,
                    accessibilityID: "home.inboxSection.toggle"
                ) {
                    app.updateListPreferences { $0.homeInboxCollapsed.toggle() }
                }
            }
            if router.usesStack {
                let pinnedRoot = app.rootNotes.filter(\.isPinned)
                if !pinnedRoot.isEmpty {
                    Section("Pinned") {
                        ForEach(pinnedRoot) { note in
                            NoteLinkRow(note: note)
                        }
                    }
                }
            }
            if !app.folders.isEmpty {
                Section {
                    if !app.listPreferences.homeFoldersCollapsed {
                        ForEach(app.folders) { FolderRow(node: $0) }
                    }
                } header: {
                    HomeSectionHeader(
                        title: LocalizedStringKey("Folders"),
                        collapsed: app.listPreferences.homeFoldersCollapsed,
                        accessibilityID: "home.foldersSection.toggle"
                    ) {
                        app.updateListPreferences { $0.homeFoldersCollapsed.toggle() }
                    }
                }
            }
            if !app.trashedNotes.isEmpty {
                Section {
                    RouteLink(.trash) {
                        CountRow(
                            title: String(localized: "Recently Deleted"),
                            systemImage: "trash",
                            tint: .secondary,
                            count: app.trashedNotes.count
                        )
                    }
                    .accessibilityIdentifier("home.trash")
                }
            }
            if router.usesStack {
                let unpinnedRoot = app.rootNotes.filter { !$0.isPinned }
                if !unpinnedRoot.isEmpty {
                    Section {
                        if !app.listPreferences.homeNotesCollapsed {
                            ForEach(unpinnedRoot) { note in
                                NoteLinkRow(note: note)
                            }
                        }
                    } header: {
                        HomeSectionHeader(
                            title: LocalizedStringKey("Notes"),
                            collapsed: app.listPreferences.homeNotesCollapsed,
                            accessibilityID: "home.notesSection.toggle"
                        ) {
                            app.updateListPreferences { $0.homeNotesCollapsed.toggle() }
                        }
                    }
                }
            }
            if app.noteCount == 0, !app.snapshot.state.isBusy {
                Section {
                    VStack(alignment: .leading, spacing: 10) {
                        Label("Write your first note", systemImage: "square.and.pencil")
                            .font(.headline)
                        Text("Your private notes space is empty and ready. Write a note here and Brain Notes will save it to GitHub.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                        Button("Write First Note") {
                            router.open(.compose(folder: nil, id: UUID()))
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .accessibilityIdentifier("home.firstNote")
                    }
                    .padding(.vertical, 6)
                }
            }
        }
        .animation(.snappy(duration: 0.28, extraBounce: 0.02), value: app.rootNotes.map { "\($0.path):\($0.isPinned)" })
        .platformGroupedList()
        .overlay {
            if app.folders.isEmpty, app.rootNotes.isEmpty, app.inboxCount == 0, app.snapshot.state.isBusy {
                ProgressView("Getting your notes")
            }
        }
        .accessibilityIdentifier("home.list")
    }
}

private struct PhoneFolderSearchableModifier: ViewModifier {
    let enabled: Bool
    @Binding var query: String

    func body(content: Content) -> some View {
        if enabled {
            content.searchable(text: $query, prompt: "Search")
        } else {
            content
        }
    }
}

extension View {
    /// Apple-Notes-style grouped cards on iPhone; the sidebar look in the Mac's first column.
    func platformGroupedList() -> some View {
        #if os(iOS)
        return listStyle(.insetGrouped).brainBlackList()
        #else
        return listStyle(.sidebar)
            .brainSurface(.sidebar)
        #endif
    }
}

struct CountRow: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.bnRowSelectionState) private var selectionState
    let title: String
    let systemImage: String
    var tint: Color = .accentColor
    let count: Int
    var leadingChevronSpace: Bool = false
    /// The icon column grows with the text, so titles stay lined up at large sizes.
    @ScaledMetric private var iconWidth: CGFloat = 22

    private var activeSelected: Bool {
        selectionState == .activeAccent
    }

    private var titleInk: Color {
        if activeSelected { return .white }
        return scheme == .dark ? Color.white.opacity(0.93) : Color.primary
    }

    private var countInk: Color {
        if activeSelected { return Color.white.opacity(0.9) }
        return scheme == .dark ? Color.white.opacity(0.58) : Color.secondary
    }

    var body: some View {
        HStack(spacing: 6) {
            if leadingChevronSpace {
                Spacer().frame(width: 12)
            }
            // The title says it: VoiceOver would otherwise read "tray, Inbox" or "folder, Projects".
            Image(systemName: systemImage)
                .foregroundStyle(activeSelected ? Color.white : tint)
                .frame(width: iconWidth)
                .accessibilityHidden(true)
            Text(title)
                .fontWeight(activeSelected ? .medium : .regular)
                .foregroundStyle(titleInk)
                .lineLimit(1)
            Spacer(minLength: 4)
            Text(count, format: .number)
                .foregroundStyle(countInk)
                .monospacedDigit()
        }
        .accessibilityElement(children: .combine)
    }
}

/// Tappable home-section header (iPhone): title plus collapse chevron, mirroring the Pinned header in the note list.
/// Collapse state lives in `ListPreferences` (`ui-prefs.json`, per repository, wiped on sign-out).
private struct HomeSectionHeader: View {
    let title: LocalizedStringKey
    let collapsed: Bool
    let accessibilityID: String
    let toggle: () -> Void

    var body: some View {
        Button {
            withAnimation(.snappy(duration: 0.22)) {
                toggle()
            }
        } label: {
            HStack(spacing: 5) {
                Text(title)
                Spacer()
                Image(systemName: collapsed ? "chevron.forward" : "chevron.down")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(accessibilityID)
    }
}

#if os(macOS)
private struct MacSidebarSectionHeader: View {
    @Environment(\.colorScheme) private var scheme
    let title: LocalizedStringKey

    var body: some View {
        Text(title)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(scheme == .dark ? Color.white.opacity(0.45) : Color.secondary)
            .padding(.horizontal, 10)
            .padding(.top, 6)
            .padding(.bottom, 3)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Reusable macOS sidebar row with optional disclosure chevron, hover-revealed `•••` action menu,
/// focus-aware continuous pill fill, and exact inner-border context-menu highlight.
private struct MacSidebarRow<MenuContent: View>: View {
    @Environment(AppModel.self) private var app
    @Environment(Router.self) private var router
    @Environment(\.colorScheme) private var scheme

    let route: Route
    let rowID: String
    let title: String
    let systemImage: String
    var tint: Color = .accentColor
    let count: Int
    var depth: Int = 0
    var hasChildren: Bool = false
    var isExpanded: Bool = false
    var onToggleExpand: (() -> Void)? = nil
    let rowAccessibilityIdentifier: String
    let moreButtonIdentifier: String
    @ViewBuilder let menuContent: () -> MenuContent

    @State private var isHovered = false
    @ScaledMetric private var iconWidth: CGFloat = 20

    private var isSelected: Bool {
        router.content == route || router.detail == route
    }

    private var selectionState: RowSelectionState {
        guard isSelected else { return .none }
        return app.activePane == .sidebar ? .activeAccent : .inactiveNeutral
    }

    private var activeSelected: Bool {
        selectionState == .activeAccent
    }

    private var showsMoreButton: Bool {
        isHovered || MacContextMenuTracker.shared.activeMoreMenuRowID == rowID
    }

    private var titleInk: Color {
        if activeSelected { return .white }
        return scheme == .dark ? Color.white.opacity(0.93) : Color.primary
    }

    private var countInk: Color {
        if activeSelected { return Color.white.opacity(0.9) }
        return scheme == .dark ? Color.white.opacity(0.55) : Color.secondary
    }

    private var activePillBlue: Color {
        scheme == .dark ? Color(red: 0.25, green: 0.46, blue: 0.82) : Color.accentColor
    }

    var body: some View {
        HStack(spacing: 4) {
            if depth > 0 {
                Spacer().frame(width: CGFloat(depth) * 14)
            }

            if hasChildren, let onToggleExpand {
                Button {
                    withAnimation(.snappy(duration: 0.18)) {
                        onToggleExpand()
                    }
                } label: {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.forward")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(activeSelected ? Color.white.opacity(0.9) : (scheme == .dark ? Color.white.opacity(0.5) : Color.secondary))
                        .frame(width: 14, height: 18)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(isExpanded ? String(localized: "Collapse \(title)") : String(localized: "Expand \(title)"))
            } else {
                Spacer().frame(width: 14)
            }

            Button {
                selectRow()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: systemImage)
                        .foregroundStyle(activeSelected ? Color.white : tint)
                        .frame(width: iconWidth)
                        .accessibilityHidden(true)
                    Text(title)
                        .fontWeight(activeSelected ? .medium : .regular)
                        .foregroundStyle(titleInk)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(title), \(count)")
            .accessibilityAddTraits(isSelected ? .isSelected : [])
            .accessibilityIdentifier(rowAccessibilityIdentifier)

            ZStack(alignment: .trailing) {
                if showsMoreButton {
                    Menu {
                        menuContent()
                    } label: {
                        moreIcon
                            .frame(width: 20, height: 18)
                            .contentShape(Circle())
                    }
                    .menuStyle(.button)
                    .buttonStyle(.plain)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .accessibilityLabel(String(localized: "Actions for \(title)"))
                    .accessibilityIdentifier(moreButtonIdentifier)
                } else {
                    Text(count, format: .number)
                        .font(.subheadline)
                        .foregroundStyle(countInk)
                        .monospacedDigit()
                        .frame(height: 18)
                        .onTapGesture { selectRow() }
                }
            }
            .frame(minWidth: 20, alignment: .trailing)
        }
        .modifier(MacSelectionPillModifier(
            selectionState: selectionState,
            isSidebar: true,
            contextRowID: rowID,
            inList: false
        ))
        .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .onHover { hovering in
            isHovered = hovering
            if hovering {
                MacContextMenuTracker.shared.hoveredSidebarRowID = rowID
            } else if MacContextMenuTracker.shared.hoveredSidebarRowID == rowID {
                MacContextMenuTracker.shared.hoveredSidebarRowID = nil
            }
        }
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    @ViewBuilder
    private var moreIcon: some View {
        if activeSelected {
            ZStack {
                Circle()
                    .fill(Color.white)
                    .frame(width: 15, height: 15)
                Image(systemName: "ellipsis")
                    .font(.system(size: 8.5, weight: .bold))
                    .foregroundStyle(activePillBlue)
            }
        } else {
            Image(systemName: "ellipsis.circle")
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(scheme == .dark ? Color.white.opacity(0.68) : Color.secondary)
        }
    }

    private func selectRow() {
        app.activePane = .sidebar
        app.macSearchQuery = ""
        router.open(route)
    }
}

private struct MacSidebarSmartRow: View {
    @Environment(AppModel.self) private var app
    @Environment(Router.self) private var router

    let route: Route
    let rowID: String
    let title: String
    let systemImage: String
    let count: Int
    let accessibilityID: String
    let onNewFolder: () -> Void

    var body: some View {
        MacSidebarRow(
            route: route,
            rowID: rowID,
            title: title,
            systemImage: systemImage,
            count: count,
            rowAccessibilityIdentifier: accessibilityID,
            moreButtonIdentifier: "sidebar.more.\(rowID)"
        ) {
            smartMenuItems
        }
        .contextMenu {
            smartMenuItems
        }
    }

    @ViewBuilder
    private var smartMenuItems: some View {
        Button {
            app.clearNoteSelection()
            app.activePane = .editor
            router.open(.compose(folder: nil, id: UUID()))
        } label: {
            Label("New Note", systemImage: "square.and.pencil")
        }

        Divider()

        NoteListSortAndGroupMenus()

        Divider()

        Button {
            onNewFolder()
        } label: {
            Label("New Folder…", systemImage: "folder.badge.plus")
        }
    }
}
#endif

/// A folder, with its subfolders in a disclosure group (iOS) or custom expandable tree row (macOS).
struct FolderRow: View {
    @Environment(AppModel.self) private var app
    @Environment(Router.self) private var router
    let node: FolderNode
    var depth: Int = 0
    @State private var confirmDelete = false
    @State private var namingSubfolder = false
    @State private var renamingFolder = false
    @State private var renameInput = ""
    @State private var folderProblem: String?
    /// Loaded for the peek only — the preview itself never touches AppModel.
    @State private var peekNotes: [IndexedNote] = []

    private var currentParent: String {
        SearchIndex.folder(of: node.path)
    }

    private var isExpandedOnMac: Bool {
        app.expandedSidebarFolders.contains(node.path)
    }

    var body: some View {
        Group {
            #if os(macOS)
            if !router.usesStack {
                macFolderBranch
            } else {
                phoneFolderBranch
            }
            #else
            phoneFolderBranch
            #endif
        }
        .newFolderPrompt(isPresented: $namingSubfolder, parent: node.path)
        .alert("Rename Folder", isPresented: $renamingFolder) {
            TextField("Folder Name", text: $renameInput)
            Button("Rename") {
                let typed = renameInput
                Task {
                    switch await app.renameFolder(path: node.path, to: typed) {
                    case .success:
                        break
                    case .failure(.noName):
                        folderProblem = String(localized: "A folder needs a name.")
                    case .failure(.alreadyExists):
                        folderProblem = String(localized: "There is already a folder with that name here.")
                    case .failure(.notAllowed):
                        folderProblem = String(localized: "That name can't sync to GitHub. Names can't start with a dot or an underscore, end in .md, or be private.")
                    case .failure(.containsOtherFiles):
                        folderProblem = String(localized: "This folder contains files Brain Notes doesn't sync (like images, PDFs, or notes over 1 MB). Rename or move it on GitHub so those files stay together.")
                    }
                }
            }
            Button("Cancel", role: .cancel) {}
        }
        .alert(
            node.totalCount == 0
                ? String(localized: "Delete empty folder “\(node.name)”?")
                : String(localized: "Delete \(node.totalCount) notes in \(node.name)?"),
            isPresented: $confirmDelete
        ) {
            Button("Delete", role: .destructive) {
                Task { await app.requestDeleteFolder(path: node.path) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            if node.totalCount > 0 {
                Text("You can Undo for a few seconds after.")
            }
        }
        .alert("Can't Update Folder", isPresented: Binding(get: { folderProblem != nil }, set: { if !$0 { folderProblem = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(folderProblem ?? "")
        }
        .task(id: node.path) { await loadPeekNotes() }
    }

    #if os(macOS)
    @ViewBuilder
    private var macFolderBranch: some View {
        MacSidebarRow(
            route: .folder(node.path),
            rowID: "folder:\(node.path)",
            title: node.name,
            systemImage: "folder",
            count: node.totalCount,
            depth: depth,
            hasChildren: !node.children.isEmpty,
            isExpanded: isExpandedOnMac,
            onToggleExpand: {
                if app.expandedSidebarFolders.contains(node.path) {
                    app.expandedSidebarFolders.remove(node.path)
                } else {
                    app.expandedSidebarFolders.insert(node.path)
                }
            },
            rowAccessibilityIdentifier: "folder.\(node.path)",
            moreButtonIdentifier: "folder.more.\(node.path)"
        ) {
            folderMenuItems
        }
        .contextMenu {
            folderMenuItems
        } preview: {
            FolderPeekPreview(node: node, notes: peekNotes)
        }
        .draggable(BrainDragPayload.folder(node.path))
        .brainFolderDropTarget(destinationFolder: node.path, allowsFolderDrop: true)

        if isExpandedOnMac, !node.children.isEmpty {
            ForEach(node.children) { child in
                FolderRow(node: child, depth: depth + 1)
            }
        }
    }
    #endif

    @ViewBuilder
    private var phoneFolderBranch: some View {
        if node.children.isEmpty {
            link
        } else {
            DisclosureGroup {
                ForEach(node.children) { FolderRow(node: $0, depth: depth + 1) }
            } label: {
                link
            }
        }
    }

    @ViewBuilder
    private var folderMenuItems: some View {
        Button {
            app.clearNoteSelection()
            app.activePane = .editor
            router.open(.compose(folder: node.path, id: UUID()))
        } label: {
            Label("New Note", systemImage: "square.and.pencil")
        }

        Button {
            namingSubfolder = true
        } label: {
            Label("New Subfolder…", systemImage: "folder.badge.plus")
        }

        Divider()

        Button {
            renameInput = node.name
            renamingFolder = true
        } label: {
            Label("Rename Folder…", systemImage: "pencil")
        }

        Menu {
            Button {
                Task { await performMoveFolder(into: "") }
            } label: {
                Label("Top Level", systemImage: "folder")
            }
            .disabled(currentParent.isEmpty)

            if !app.folders.isEmpty {
                Divider()
                FolderMoveSubmenuItems(
                    nodes: app.folders,
                    movingFolderPath: node.path,
                    currentParent: currentParent
                ) { dest in
                    Task { await performMoveFolder(into: dest) }
                }
            }
        } label: {
            Label("Move Folder to", systemImage: "folder")
        }

        Divider()

        Button(role: .destructive) {
            confirmDelete = true
        } label: {
            Label("Delete Folder", systemImage: "trash")
        }
    }

    private var link: some View {
        // Menu+preview on the row content inside the link — not on DisclosureGroup / RouteLink.
        RouteLink(.folder(node.path)) {
            CountRow(title: node.name, systemImage: "folder", count: node.totalCount)
                .contextMenu {
                    folderMenuItems
                } preview: {
                    FolderPeekPreview(node: node, notes: peekNotes)
                }
        }
        .accessibilityIdentifier("folder.\(node.path)")
        .draggable(BrainDragPayload.folder(node.path))
        .brainFolderDropTarget(destinationFolder: node.path, allowsFolderDrop: true)
    }

    private func performMoveFolder(into parent: String) async {
        switch await app.moveFolderResult(path: node.path, into: parent) {
        case .success:
            break
        case .failure(.containsOtherFiles):
            folderProblem = String(localized: "This folder contains files Brain Notes doesn't sync (like images, PDFs, or notes over 1 MB). Rename or move it on GitHub so those files stay together.")
        case .failure(.alreadyExists):
            folderProblem = String(localized: "There is already a folder with that name there.")
        case .failure(.noName), .failure(.notAllowed):
            folderProblem = String(localized: "This folder can't be moved there.")
        }
    }

    private func loadPeekNotes() async {
        guard let s = app.session else {
            peekNotes = []
            return
        }
        peekNotes = await s.store.index.notes(inFolder: node.path)
    }
}

private struct FolderMoveSubmenuItems: View {
    let nodes: [FolderNode]
    let movingFolderPath: String
    let currentParent: String
    let onSelect: (String) -> Void

    var body: some View {
        ForEach(nodes) { candidate in
            let isSelfOrInside = sameBytes(candidate.path, movingFolderPath) || candidate.path.hasPrefix(movingFolderPath + "/")
            if !isSelfOrInside {
                if candidate.children.isEmpty {
                    Button {
                        onSelect(candidate.path)
                    } label: {
                        Label(candidate.name, systemImage: "folder")
                    }
                    .disabled(sameBytes(candidate.path, currentParent))
                } else {
                    Menu {
                        Button {
                            onSelect(candidate.path)
                        } label: {
                            Label("Move into “\(candidate.name)”", systemImage: "folder")
                        }
                        .disabled(sameBytes(candidate.path, currentParent))
                        Divider()
                        FolderMoveSubmenuItems(
                            nodes: candidate.children,
                            movingFolderPath: movingFolderPath,
                            currentParent: currentParent,
                            onSelect: onSelect
                        )
                    } label: {
                        Label(candidate.name, systemImage: "folder")
                    }
                }
            }
        }
    }
}

/// The whole device's sync state as an icon. A tap says what it means and offers what can be done about it.
struct SyncStatusButton: View {
    @Environment(AppModel.self) private var app
    @Environment(Router.self) private var router

    var body: some View {
        StatusIconButton(badge: .sync(app.snapshot, now: Date()), identifier: "sync.pill", action: action) {
            EmptyView()
        }
    }

    private var action: StatusAction? {
        switch app.snapshot.state {
        case .signedOut:
            StatusAction(title: String(localized: "Sign In Again")) { app.showSignIn = true }
        case .needsAttention:
            StatusAction(title: String(localized: "Open Needs Attention")) { router.open(.attention) }
        case .offline, .retrying, .idle:
            StatusAction(title: String(localized: "Sync Now")) { Task { await app.syncNow() } }
        case .paused, .accessLost, .publicRepo, .repoTooLarge:
            StatusAction(title: String(localized: "Open Settings")) { router.open(.settings) }
        default:
            nil
        }
    }
}

/// New Folder: asks for a name, makes the folder, and opens it so the first note is one tap away.
private struct NewFolderPrompt: ViewModifier {
    @Environment(AppModel.self) private var app
    @Environment(Router.self) private var router
    @Binding var isPresented: Bool
    let parent: String
    @State private var name = ""
    @State private var problem: String?

    func body(content: Content) -> some View {
        content
            .alert("New Folder", isPresented: $isPresented) {
                TextField("Name", text: $name)
                    .accessibilityIdentifier("folder.new.name")
                Button("Create", action: create)
                    .accessibilityIdentifier("folder.new.create")
                Button("Cancel", role: .cancel) { name = "" }
            } message: {
                Text("Synced directly to your GitHub repository.")
            }
            .alert("Can't Create This Folder", isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(problem ?? "")
            }
    }

    private func create() {
        let typed = name
        name = ""
        Task {
            switch await app.createFolder(named: typed, in: parent) {
            case let .success(path):
                router.open(.folder(path))
            case .failure(.noName):
                problem = String(localized: "A folder needs a name.")
            case .failure(.alreadyExists):
                problem = String(localized: "There is already a folder with that name here.")
            case .failure(.notAllowed), .failure(.containsOtherFiles):
                problem = String(localized: "That name can't sync to GitHub. Names can't start with a dot or an underscore, end in .md, or be private.")
            }
        }
    }
}

extension View {
    func newFolderPrompt(isPresented: Binding<Bool>, parent: String) -> some View {
        modifier(NewFolderPrompt(isPresented: isPresented, parent: parent))
    }
}

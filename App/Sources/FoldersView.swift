import BrainNotesKit
import SwiftUI
#if os(iOS)
import UIKit
#else
import AppKit
#endif

enum FolderDialog: Equatable {
    case create(parent: String, section: Bool)
    case rename(path: String, name: String, section: Bool)
    case delete(path: String, name: String, totalCount: Int, section: Bool)
    case problem(String)
}

/// Folder dialogs live outside the reusable list rows. A row can disappear or be recreated while a context menu
/// closes; when its `@State` owned the alert, iOS sometimes tore the alert down with it.
@MainActor @Observable
final class FolderDialogCenter {
    var active: FolderDialog?
    var input = ""

    func presentCreateFolder(parent: String) {
        input = ""
        active = .create(parent: parent, section: false)
    }

    func presentCreateSection() {
        input = ""
        active = .create(parent: "", section: true)
    }

    func presentRename(_ node: FolderNode, section: Bool = false) {
        input = section ? PathPolicy.displayName(forFolder: node.path) : node.name
        active = .rename(path: node.path, name: node.name, section: section)
    }

    func presentDelete(_ node: FolderNode, section: Bool = false) {
        let displayName = section ? PathPolicy.displayName(forFolder: node.path) : node.name
        active = .delete(path: node.path, name: displayName, totalCount: node.totalCount, section: section)
    }

    func presentProblem(_ message: String) {
        active = .problem(message)
    }

    func dismiss() {
        active = nil
        input = ""
    }
}

private struct FolderDialogHost: ViewModifier {
    @Environment(AppModel.self) private var app
    @Environment(Router.self) private var router
    let center: FolderDialogCenter

    private var title: String {
        switch center.active {
        case .create(_, let section):
            return section ? String(localized: "New Section") : String(localized: "New Folder")
        case .rename(_, _, let section):
            return section ? String(localized: "Rename Section") : String(localized: "Rename Folder")
        case .delete(_, let name, let totalCount, let section):
            if totalCount == 0 {
                return section
                    ? String(localized: "Delete empty section “\(name)”?")
                    : String(localized: "Delete empty folder “\(name)”?")
            }
            return section
                ? String(localized: "Delete \(totalCount) notes in section \(name)?")
                : String(localized: "Delete \(totalCount) notes in \(name)?")
        case .problem:
            return String(localized: "Can't Update Folder")
        case nil:
            return ""
        }
    }

    func body(content: Content) -> some View {
        @Bindable var center = center
        content
            .environment(center)
            .alert(Text(title), isPresented: Binding(
                get: { center.active != nil },
                set: { if !$0 { center.dismiss() } }
            )) {
                if let active = center.active {
                    switch active {
                    case .create(let parent, let section):
                        TextField("Name", text: $center.input)
                            .accessibilityIdentifier("folder.new.name")
                        Button("Create") {
                            create(parent: parent, section: section)
                        }
                        .accessibilityIdentifier("folder.new.create")
                        Button("Cancel", role: .cancel) {}
                    case .rename(let path, _, let section):
                        TextField("Name", text: $center.input)
                        Button("Rename") {
                            rename(path: path, section: section)
                        }
                        Button("Cancel", role: .cancel) {}
                    case .delete(let path, _, _, _):
                        Button("Delete", role: .destructive) {
                            Task { @MainActor in
                                await app.requestDeleteFolder(path: path)
                            }
                        }
                        .accessibilityIdentifier("folder.delete.confirm")
                        Button("Cancel", role: .cancel) {}
                    case .problem:
                        Button("OK", role: .cancel) {}
                    }
                }
            } message: {
                if let active = center.active {
                    switch active {
                    case .create:
                        Text("Synced directly to your GitHub repository.")
                    case .delete(_, _, let totalCount, _) where totalCount > 0:
                        Text("You can Undo for a few seconds after.")
                    case .problem(let message):
                        Text(message)
                    default:
                        EmptyView()
                    }
                }
            }
    }

    private func create(parent: String, section _: Bool) {
        let typed = center.input
        center.input = ""
        Task { @MainActor in
            switch await app.createFolder(named: typed, in: parent) {
            case .success(let path):
                // For New Section this is the ordinary folder that becomes a section once its first subfolder
                // exists; opening it makes that next step discoverable.
                router.open(.folder(path))
            case .failure(let problem):
                center.presentProblem(createProblemText(problem))
            }
        }
    }

    private func rename(path: String, section _: Bool) {
        let typed = center.input
        center.input = ""
        Task { @MainActor in
            switch await app.renameFolder(path: path, to: typed) {
            case .success:
                break
            case .failure(let problem):
                center.presentProblem(renameProblemText(problem))
            }
        }
    }

    private func createProblemText(_ problem: NoteStore.FolderProblem) -> String {
        switch problem {
        case .noName:
            return String(localized: "A folder needs a name.")
        case .alreadyExists:
            return String(localized: "There is already a folder with that name here.")
        case .notAllowed, .containsOtherFiles:
            return String(localized: "That name can't sync to GitHub. Names can't start with a dot, end in .md, or use a reserved folder.")
        }
    }

    private func renameProblemText(_ problem: NoteStore.FolderProblem) -> String {
        switch problem {
        case .noName:
            return String(localized: "A folder needs a name.")
        case .alreadyExists:
            return String(localized: "There is already a folder with that name here.")
        case .notAllowed:
            return String(localized: "That name can't sync to GitHub. Names can't start with a dot, end in .md, or use a reserved folder.")
        case .containsOtherFiles:
            return String(localized: "This folder contains files Brain Notes doesn't sync (like images, PDFs, or notes over 1 MB). Rename or move it on GitHub so those files stay together.")
        }
    }
}

extension View {
    func folderDialogHost(_ center: FolderDialogCenter) -> some View {
        modifier(FolderDialogHost(center: center))
    }
}

private func homeSectionsInOrder(_ folders: [FolderNode], preferences: ListPreferences) -> [FolderNode] {
    let sections = folders.filter(\.isTopLevelSection)
    let originalPositions = Dictionary(uniqueKeysWithValues: sections.enumerated().map { ($0.element.path, $0.offset) })
    let savedPositions = Dictionary(uniqueKeysWithValues: preferences.homeSectionOrder.enumerated().map { ($0.element, $0.offset) })
    return sections.sorted { lhs, rhs in
        switch (savedPositions[lhs.path], savedPositions[rhs.path]) {
        case let (l?, r?):
            if l != r { return l < r }
        case (_?, nil):
            return true
        case (nil, _?):
            return false
        default:
            break
        }
        return (originalPositions[lhs.path] ?? 0) < (originalPositions[rhs.path] ?? 0)
    }
}

private func homeFoldersInOrder(_ folders: [FolderNode], preferences: ListPreferences) -> [FolderNode] {
    let savedPositions = Dictionary(uniqueKeysWithValues: preferences.homeFolderOrder.enumerated().map { ($0.element, $0.offset) })
    let originalPositions = Dictionary(uniqueKeysWithValues: folders.enumerated().map { ($0.element.path, $0.offset) })
    return folders.sorted { lhs, rhs in
        switch (savedPositions[lhs.path], savedPositions[rhs.path]) {
        case let (l?, r?):
            if l != r { return l < r }
        case (_?, nil):
            return true
        case (nil, _?):
            return false
        default:
            break
        }
        return (originalPositions[lhs.path] ?? 0) < (originalPositions[rhs.path] ?? 0)
    }
}

/// Home: Needs attention, Inbox, then the same collapsible sections and folders on iPhone and Mac.
struct FoldersView: View {
    @Environment(AppModel.self) private var app
    @Environment(Router.self) private var router
    @Environment(FolderDialogCenter.self) private var folderDialogs
    @State private var query = LaunchOptions.current.screen == "search" ? "books" : ""
    @State private var movingNotePath: String?
    @State private var sharingPayload: NoteSharePayload?
    @State private var isEditingHome = false

    var body: some View {
        Group {
            if router.usesStack, !query.isEmpty, !isEditingHome {
                SearchResultsView(query: query)
            } else {
                list
            }
        }
        .toolbarTitleDisplayMode(.inline)
        .modifier(PhoneFolderSearchableModifier(enabled: router.usesStack, query: $query))
        .toolbar {
            #if os(iOS)
            if router.usesStack, isEditingHome {
                ToolbarItem(placement: .confirmationAction) {
                    homeEditDoneButton
                }
            .sharedBackgroundVisibility(.visible)
            } else {
                homeToolbarContent
            }
            #else
            homeToolbarContent
            #endif
        }
        .onAppear {
            if let requested = app.requestedHomeSearchQuery {
                query = requested
                app.requestedHomeSearchQuery = nil
            }
        }
        .onChange(of: app.requestedHomeSearchQuery) { _, requested in
            if let requested {
                query = requested
                app.requestedHomeSearchQuery = nil
            }
        }
        .noteContextSheets(movingNotePath: $movingNotePath, sharingPayload: $sharingPayload)
        .environment(\.bnRequestMoveNote, { path in movingNotePath = path })
        .environment(\.bnRequestShareNote, { payload in sharingPayload = payload })
    }

    @ToolbarContentBuilder
    private var homeToolbarContent: some ToolbarContent {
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
                Menu {
                    if orderedHomeSections.isEmpty {
                        Button {
                            folderDialogs.presentCreateFolder(parent: "")
                        } label: {
                            Label("New Folder", systemImage: "folder")
                        }
                        .accessibilityIdentifier("folder.new.folder")
                    } else {
                        Menu {
                            Button {
                                folderDialogs.presentCreateFolder(parent: "")
                            } label: {
                                Label("Top Level", systemImage: "folder")
                            }
                            .accessibilityIdentifier("folder.new.folder.topLevel")

                            Divider()
                            ForEach(orderedHomeSections) { section in
                                Button {
                                    folderDialogs.presentCreateFolder(parent: section.path)
                                } label: {
                                    Label(PathPolicy.displayName(forFolder: section.path), systemImage: "folder")
                                }
                                .accessibilityIdentifier("folder.new.folder.destination.\(section.path)")
                            }
                        } label: {
                            Label("New Folder", systemImage: "folder")
                        }
                        .accessibilityIdentifier("folder.new.folder")
                    }

                    Button {
                        folderDialogs.presentCreateSection()
                    } label: {
                        Label("New Section", systemImage: "rectangle.3.group")
                    }
                    .accessibilityIdentifier("folder.new.section")
                    #if os(iOS)
                    if router.usesStack, !orderedHomeSections.isEmpty || !topLevelFolders.isEmpty {
                        Divider()
                        Button {
                            withAnimation(.snappy(duration: 0.25)) {
                                isEditingHome = true
                            }
                        } label: {
                            Label("Edit", systemImage: "arrow.up.arrow.down")
                        }
                        .accessibilityIdentifier("home.edit")
                    }
                    #endif
                } label: {
                    #if os(iOS)
                    Label("More", systemImage: "ellipsis")
                    #else
                    Label("New Folder or Section", systemImage: "folder.badge.plus")
                    #endif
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

    #if os(iOS)
    private var homeEditDoneButton: some View {
        Button {
            withAnimation(.snappy(duration: 0.25)) {
                isEditingHome = false
            }
        } label: {
            Label("Done", systemImage: "checkmark")
        }
        .buttonStyle(.glassProminent)
        .tint(Color.accentColor)
        .accessibilityIdentifier("home.edit.done")
    }
    #endif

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
        let sections = orderedHomeSections
        return ScrollView {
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

                MacSidebarSmartRow(
                    route: .inbox,
                    rowID: "smart:inbox",
                    title: String(localized: "Inbox"),
                    systemImage: "tray",
                    count: app.inboxCount,
                    accessibilityID: "home.inbox",
                    composeFolder: nil,
                    onNewFolder: { folderDialogs.presentCreateFolder(parent: "") }
                )
                .brainFolderDropTarget(destinationFolder: PathPolicy.inboxFolder, allowsFolderDrop: false)

                if !app.rootNotes.isEmpty {
                    MacSidebarSmartRow(
                        route: .rootNotes,
                        rowID: "smart:rootNotes",
                        title: String(localized: "Notes"),
                        systemImage: "doc.text",
                        count: app.rootNotes.count,
                        accessibilityID: "home.rootNotes",
                        composeFolder: "",
                        onNewFolder: { folderDialogs.presentCreateFolder(parent: "") }
                    )
                }

                ForEach(sections) { node in
                    MacSidebarHomeSectionHeader(
                        node: node,
                        collapsed: isHomeSectionCollapsed(node),
                        canMoveUp: (sections.firstIndex(of: node) ?? 0) > 0,
                        canMoveDown: (sections.firstIndex(of: node) ?? 0) < sections.count - 1,
                        toggle: { toggleHomeSection(node) },
                        moveUp: { moveHomeSection(node, by: -1) },
                        moveDown: { moveHomeSection(node, by: 1) }
                    )

                    if !isHomeSectionCollapsed(node) {
                        if node.ownCount > 0 {
                            SectionRootNotesRow(node: node)
                        }
                        ForEach(orderedHomeChildren(node)) { child in
                            FolderRow(node: child, depth: 0)
                        }
                    }
                }

                if !topLevelFolders.isEmpty {
                    MacSidebarSectionHeader(
                        title: LocalizedStringKey("Folders"),
                        collapsed: app.listPreferences.homeFoldersCollapsed,
                        accessibilityID: "home.foldersSection.toggle"
                    ) {
                        app.updateListPreferences { $0.homeFoldersCollapsed.toggle() }
                    }
                    .padding(.top, 10)
                    if !app.listPreferences.homeFoldersCollapsed {
                        ForEach(topLevelFolders) { node in
                            FolderRow(node: node, depth: 0)
                        }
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

    private var homeEditList: some View {
        List {
            if app.snapshot.attention > 0 {
                Section {
                    HomeEditStaticRow(title: String(localized: "Needs attention"), systemImage: "exclamationmark.circle.fill")
                        .accessibilityIdentifier("home.edit.attention")
                }
            }
            Section {
                HomeEditStaticRow(title: String(localized: "Inbox"), systemImage: "tray")
                    .accessibilityIdentifier("home.edit.inbox")
                if !app.rootNotes.isEmpty {
                    HomeEditStaticRow(title: String(localized: "Notes"), systemImage: "doc.text")
                        .accessibilityIdentifier("home.edit.rootNotes")
                }
            }
            ForEach(orderedHomeSections) { section in
                let children = orderedHomeChildren(section)
                if !children.isEmpty {
                    Section {
                        ForEach(children) { child in
                            FolderRow(node: child, isHomeEditing: true)
                        }
                        .onMove { source, destination in
                            moveHomeFolders(in: section.path, from: source, to: destination)
                        }
                    } header: {
                        Text(PathPolicy.displayName(forFolder: section.path))
                    }
                }
            }
            if !topLevelFolders.isEmpty {
                Section {
                    ForEach(topLevelFolders) { node in
                        FolderRow(node: node, isHomeEditing: true)
                    }
                    .onMove(perform: moveTopLevelHomeFolders)
                } header: {
                    Text("Folders")
                }
            }
            if !app.trashedNotes.isEmpty {
                Section {
                    HomeEditStaticRow(title: String(localized: "Recently Deleted"), systemImage: "trash")
                        .accessibilityIdentifier("home.edit.trash")
                }
            }
        }
        .modifier(HomeEditModeModifier())
        .platformGroupedList()
        .modifier(CompactHomeSectionSpacing())
        .accessibilityIdentifier("home.edit.list")
    }

    private func moveHomeFolders(in parent: String, from source: IndexSet, to destination: Int) {
        var ordered = parent.isEmpty ? topLevelFolders : (orderedHomeSections.first { $0.path == parent }.map(orderedHomeChildren) ?? [])
        ordered.move(fromOffsets: source, toOffset: destination)
        persistHomeFolderOrder(ordered, in: parent)
    }

    private func moveTopLevelHomeFolders(from source: IndexSet, to destination: Int) {
        moveHomeFolders(in: "", from: source, to: destination)
    }

    private func persistHomeFolderOrder(_ ordered: [FolderNode], in parent: String) {
        var all: [String] = []
        for section in orderedHomeSections {
            all.append(contentsOf: (section.path == parent ? ordered : orderedHomeChildren(section)).map(\.path))
        }
        if parent.isEmpty {
            all.append(contentsOf: ordered.map(\.path))
        } else {
            all.append(contentsOf: topLevelFolders.map(\.path))
        }
        app.updateListPreferences { $0.homeFolderOrder = all }
    }

    private var orderedHomeSections: [FolderNode] {
        homeSectionsInOrder(app.folders, preferences: app.listPreferences)
    }

    private func orderedHomeChildren(_ node: FolderNode) -> [FolderNode] {
        homeFoldersInOrder(node.children, preferences: app.listPreferences)
    }

    private func homeSectionExpansionBinding(for node: FolderNode) -> Binding<Bool> {
        Binding(
            get: { !isHomeSectionCollapsed(node) },
            set: { setHomeSection(node, expanded: $0) }
        )
    }

    private func isHomeSectionCollapsed(_ node: FolderNode) -> Bool {
        app.listPreferences.collapsedHomeSections.contains(node.path)
    }

    private func toggleHomeSection(_ node: FolderNode) {
        let shouldExpand = isHomeSectionCollapsed(node)
        setHomeSection(node, expanded: shouldExpand)
    }

    private func setHomeSection(_ node: FolderNode, expanded: Bool) {
        app.updateListPreferences { prefs in
            if let index = prefs.collapsedHomeSections.firstIndex(of: node.path) {
                if expanded { prefs.collapsedHomeSections.remove(at: index) }
            } else if !expanded {
                prefs.collapsedHomeSections.append(node.path)
            }
        }
    }

    private func moveHomeSection(_ node: FolderNode, by offset: Int) {
        var paths = orderedHomeSections.map(\.path)
        guard let index = paths.firstIndex(of: node.path) else { return }
        let target = index + offset
        guard paths.indices.contains(index), paths.indices.contains(target) else { return }
        paths.swapAt(index, target)
        app.updateListPreferences { $0.homeSectionOrder = paths }
    }

    private var topLevelFolders: [FolderNode] {
        homeFoldersInOrder(app.folders.filter { !$0.isTopLevelSection }, preferences: app.listPreferences)
    }

    private func homeSectionHeaderRow(_ node: FolderNode) -> some View {
        let index = orderedHomeSections.firstIndex(of: node) ?? 0
        return HomeSectionHeader(
            node: node,
            collapsed: isHomeSectionCollapsed(node),
            canMoveUp: index > 0,
            canMoveDown: index < orderedHomeSections.count - 1,
            toggle: { toggleHomeSection(node) },
            moveUp: { moveHomeSection(node, by: -1) },
            moveDown: { moveHomeSection(node, by: 1) }
        )
    }

    @ViewBuilder
    private var phoneList: some View {
        if isEditingHome {
            homeEditList
        } else {
            homeDisplayList
        }
    }

    private var homeDisplayList: some View {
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
                RouteLink(.inbox) {
                    CountRow(title: String(localized: "Inbox"), systemImage: "tray", count: app.inboxCount)
                }
                .accessibilityIdentifier("home.inbox")
                .brainFolderDropTarget(destinationFolder: PathPolicy.inboxFolder, allowsFolderDrop: false)
                if !app.rootNotes.isEmpty {
                    RouteLink(.rootNotes) {
                        CountRow(title: String(localized: "Notes"), systemImage: "doc.text", count: app.rootNotes.count)
                    }
                    .accessibilityIdentifier("home.rootNotes")
                }
            }
            ForEach(orderedHomeSections) { node in
                Section(isExpanded: homeSectionExpansionBinding(for: node)) {
                    if node.ownCount > 0 {
                        SectionRootNotesRow(node: node)
                    }
                    ForEach(orderedHomeChildren(node)) { FolderRow(node: $0) }
                } header: {
                    homeSectionHeaderRow(node)
                }
            }
            if !topLevelFolders.isEmpty {
                Section {
                    ForEach(topLevelFolders) { FolderRow(node: $0) }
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
        .modifier(CompactHomeSectionSpacing())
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

/// A route to notes stored directly in a section root. Sections normally hold folders, but a repository can
/// already contain `Section/note.md`; those notes stay visible in search and must remain reachable from Home.
private struct SectionRootNotesRow: View {
    let node: FolderNode
    var depth: Int = 0

    var body: some View {
        RouteLink(.folder(node.path), contextRowID: nil, inList: false) {
            HStack(spacing: 0) {
                if depth > 0 {
                    Spacer().frame(width: CGFloat(depth) * 14)
                }
                CountRow(
                    title: String(localized: "Notes"),
                    systemImage: "note.text",
                    count: node.ownCount,
                    leadingChevronSpace: true
                )
            }
        }
        .accessibilityIdentifier("section.notes.\(node.path)")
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

private struct HomeEditModeModifier: ViewModifier {
    func body(content: Content) -> some View {
        #if os(iOS)
        content.environment(\.editMode, .constant(.active))
        #else
        content
        #endif
    }
}

private struct CompactHomeSectionSpacing: ViewModifier {
    func body(content: Content) -> some View {
        #if os(iOS)
        content.listSectionSpacing(.compact)
        #else
        content
        #endif
    }
}

private struct HomeEditStaticRow: View {
    let title: String
    let systemImage: String

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: systemImage)
                .accessibilityHidden(true)
            Text(title)
                .lineLimit(1)
            Spacer(minLength: 4)
        }
        .foregroundStyle(.tertiary)
    }
}

private struct HomeSectionHeader: View {
    @Environment(FolderDialogCenter.self) private var folderDialogs
    @State private var contextMenuPresented = false
    let node: FolderNode
    let collapsed: Bool
    let canMoveUp: Bool
    let canMoveDown: Bool
    let toggle: () -> Void
    let moveUp: () -> Void
    let moveDown: () -> Void

    private var labelContent: some View {
        HStack(spacing: 6) {
            Text(PathPolicy.displayName(forFolder: node.path))
                .font(.headline)
                .foregroundStyle(Color.secondary)
                .lineLimit(1)
            Spacer(minLength: 4)
            Image(systemName: collapsed ? "chevron.forward" : "chevron.down")
                .font(.caption.weight(.semibold))
                .foregroundStyle(Color.secondary)
        }
    }

    var body: some View {
        labelContent
            .opacity(contextMenuPresented ? 0 : 1)
            .frame(maxWidth: .infinity)
            .overlay {
                SectionHeaderInteractionOverlay(
                    canMoveUp: canMoveUp,
                    canMoveDown: canMoveDown,
                    toggle: toggle,
                    rename: { folderDialogs.presentRename(node, section: true) },
                    moveUp: moveUp,
                    moveDown: moveDown,
                    delete: { folderDialogs.presentDelete(node, section: true) },
                    setMenuPresented: { contextMenuPresented = $0 },
                    preview: AnyView(
                        labelContent
                            .padding(.horizontal, 20)
                            .frame(minHeight: 44)
                            .frame(idealWidth: 320)
                    )
                )
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(PathPolicy.displayName(forFolder: node.path))
            .accessibilityHint(collapsed ? String(localized: "Expand Section") : String(localized: "Collapse Section"))
            .accessibilityAddTraits(.isButton)
            .accessibilityIdentifier("section.toggle.\(node.path)")
            .brainFolderDropTarget(destinationFolder: node.path, allowsNoteDrop: false, allowsFolderDrop: true, allowsExternalFileDrop: false)
    }
}

private struct SectionHeaderInteractionOverlay: View {
    let canMoveUp: Bool
    let canMoveDown: Bool
    let toggle: () -> Void
    let rename: () -> Void
    let moveUp: () -> Void
    let moveDown: () -> Void
    let delete: () -> Void
    let setMenuPresented: (Bool) -> Void
    let preview: AnyView

    var body: some View {
        #if os(iOS)
        SectionHeaderInteractionBridge(
            canMoveUp: canMoveUp,
            canMoveDown: canMoveDown,
            toggle: toggle,
            rename: rename,
            moveUp: moveUp,
            moveDown: moveDown,
            delete: delete,
            setMenuPresented: setMenuPresented,
            preview: preview
        )
        #else
        EmptyView()
        #endif
    }
}

#if os(iOS)
private struct SectionHeaderInteractionBridge: UIViewRepresentable {
    let canMoveUp: Bool
    let canMoveDown: Bool
    let toggle: () -> Void
    let rename: () -> Void
    let moveUp: () -> Void
    let moveDown: () -> Void
    let delete: () -> Void
    let setMenuPresented: (Bool) -> Void
    let preview: AnyView

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.backgroundColor = .clear
        view.isOpaque = false
        view.isAccessibilityElement = false
        view.addGestureRecognizer(UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.didTap)))
        view.addInteraction(UIContextMenuInteraction(delegate: context.coordinator))
        context.coordinator.update(self)
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        context.coordinator.update(self)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UIView, context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? 1, height: proposal.height ?? 1)
    }

    final class Coordinator: NSObject, UIContextMenuInteractionDelegate {
        private var canMoveUp = false
        private var canMoveDown = false
        private var toggle: () -> Void = {}
        private var rename: () -> Void = {}
        private var moveUp: () -> Void = {}
        private var moveDown: () -> Void = {}
        private var delete: () -> Void = {}
        private var setMenuPresented: (Bool) -> Void = { _ in }
        private var preview = AnyView(EmptyView())

        func update(_ bridge: SectionHeaderInteractionBridge) {
            canMoveUp = bridge.canMoveUp
            canMoveDown = bridge.canMoveDown
            toggle = bridge.toggle
            rename = bridge.rename
            moveUp = bridge.moveUp
            moveDown = bridge.moveDown
            delete = bridge.delete
            setMenuPresented = bridge.setMenuPresented
            preview = bridge.preview
        }

        @objc func didTap() {
            toggle()
        }

        func contextMenuInteraction(_ interaction: UIContextMenuInteraction, willDisplayMenuFor configuration: UIContextMenuConfiguration, animator: UIContextMenuInteractionAnimating?) {
            setMenuPresented(true)
        }

        func contextMenuInteraction(_ interaction: UIContextMenuInteraction, willEndFor configuration: UIContextMenuConfiguration, animator: UIContextMenuInteractionAnimating?) {
            guard let animator else {
                setMenuPresented(false)
                return
            }
            let updateMenuPresented = setMenuPresented
            animator.addCompletion {
                updateMenuPresented(false)
            }
        }

        func contextMenuInteraction(_ interaction: UIContextMenuInteraction, configurationForMenuAtLocation location: CGPoint) -> UIContextMenuConfiguration? {
            let preview = preview
            return UIContextMenuConfiguration(identifier: nil, previewProvider: {
                let controller = UIHostingController(rootView: preview)
                controller.view.backgroundColor = .clear
                controller.preferredContentSize = CGSize(width: 320, height: 44)
                return controller
            }, actionProvider: { [weak self] _ in
                self?.menu()
            })
        }

        private func menu() -> UIMenu {
            let renameAction = action(title: String(localized: "Rename Section…"), systemImage: "pencil", handler: rename)
            let moveUpAction = action(title: String(localized: "Move Up"), systemImage: "arrow.up", attributes: canMoveUp ? [] : .disabled, handler: moveUp)
            let moveDownAction = action(title: String(localized: "Move Down"), systemImage: "arrow.down", attributes: canMoveDown ? [] : .disabled, handler: moveDown)
            let deleteAction = action(title: String(localized: "Delete Section"), systemImage: "trash", attributes: .destructive, handler: delete)
            let destructiveGroup = UIMenu(options: .displayInline, children: [deleteAction])
            return UIMenu(children: [renameAction, moveUpAction, moveDownAction, destructiveGroup])
        }

        private func action(title: String, systemImage: String, attributes: UIAction.Attributes = [], handler: @escaping () -> Void) -> UIAction {
            UIAction(title: title, image: UIImage(systemName: systemImage), attributes: attributes) { _ in
                handler()
            }
        }
    }
}
#endif

#if os(macOS)
private struct MacSidebarSectionHeader: View {
    @Environment(\.colorScheme) private var scheme
    let title: Text
    let collapsed: Bool
    let accessibilityID: String
    let toggle: () -> Void

    init(title: LocalizedStringKey, collapsed: Bool, accessibilityID: String, toggle: @escaping () -> Void) {
        self.title = Text(title)
        self.collapsed = collapsed
        self.accessibilityID = accessibilityID
        self.toggle = toggle
    }

    init(title: String, collapsed: Bool, accessibilityID: String, toggle: @escaping () -> Void) {
        self.title = Text(title)
        self.collapsed = collapsed
        self.accessibilityID = accessibilityID
        self.toggle = toggle
    }

    var body: some View {
        Button {
            withAnimation(.snappy(duration: 0.22)) {
                toggle()
            }
        } label: {
            HStack(spacing: 5) {
                title
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(scheme == .dark ? Color.white.opacity(0.45) : Color.secondary)
                Spacer(minLength: 4)
                Image(systemName: collapsed ? "chevron.forward" : "chevron.down")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(scheme == .dark ? Color.white.opacity(0.42) : Color.secondary)
            }
            .padding(.horizontal, 10)
            .padding(.top, 6)
            .padding(.bottom, 3)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(accessibilityID)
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
    var opensRoute: Bool = true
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

    private var activePillFill: Color {
        scheme == .dark ? Color(white: 0.32) : Color.accentColor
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
                    .foregroundStyle(activePillFill)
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
        if opensRoute {
            router.open(route)
        } else {
            onToggleExpand?()
        }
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
    let composeFolder: String?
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
            router.open(.compose(folder: composeFolder, id: UUID()))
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

/// A user section header as a peer of the macOS `Folders` header: same small grey label, same right-aligned
/// chevron, with the section's folders directly underneath instead of a nested grid-icon disclosure row.
private struct MacSidebarHomeSectionHeader: View {
    @Environment(FolderDialogCenter.self) private var folderDialogs
    let node: FolderNode
    let collapsed: Bool
    let canMoveUp: Bool
    let canMoveDown: Bool
    let toggle: () -> Void
    let moveUp: () -> Void
    let moveDown: () -> Void

    var body: some View {
        MacSidebarSectionHeader(
            title: PathPolicy.displayName(forFolder: node.path),
            collapsed: collapsed,
            accessibilityID: "section.toggle.\(node.path)"
        ) {
            toggle()
        }
        .contextMenu {
            sectionMenuItems
        }
        .brainFolderDropTarget(
            destinationFolder: node.path,
            allowsNoteDrop: false,
            allowsFolderDrop: true,
            allowsExternalFileDrop: false
        )
        .padding(.top, 10)
    }

    @ViewBuilder
    private var sectionMenuItems: some View {
        Button {
            folderDialogs.presentCreateFolder(parent: node.path)
        } label: {
            Label("New Folder…", systemImage: "folder.badge.plus")
        }

        Button {
            folderDialogs.presentCreateSection()
        } label: {
            Label("New Section…", systemImage: "tray.full")
        }

        Divider()

        Button {
            folderDialogs.presentRename(node, section: true)
        } label: {
            Label("Rename Section…", systemImage: "pencil")
        }

        Button {
            moveUp()
        } label: {
            Label("Move Up", systemImage: "arrow.up")
        }
        .disabled(!canMoveUp)

        Button {
            moveDown()
        } label: {
            Label("Move Down", systemImage: "arrow.down")
        }
        .disabled(!canMoveDown)

        Divider()

        Button(role: .destructive) {
            folderDialogs.presentDelete(node, section: true)
        } label: {
            Label("Delete Section", systemImage: "trash")
        }
    }
}
#endif

extension View {
    @ViewBuilder
    fileprivate func brainFolderDrag(_ path: String, enabled: Bool) -> some View {
        if enabled {
            self.draggable(BrainDragPayload.folder(path))
        } else {
            self
        }
    }
}

/// A folder, with its subfolders in a disclosure group (iOS) or custom expandable tree row (macOS).
struct FolderRow: View {
    @Environment(AppModel.self) private var app
    @Environment(Router.self) private var router
    @Environment(FolderDialogCenter.self) private var folderDialogs
    let node: FolderNode
    var depth: Int = 0
    var isHomeEditing = false
    /// Loaded for the peek only — the preview itself never touches AppModel.
    @State private var peekNotes: [IndexedNote] = []

    private var currentParent: String {
        SearchIndex.folder(of: node.path)
    }

    private var sectionMoveDestinations: [FolderNode] {
        homeSectionsInOrder(app.folders, preferences: app.listPreferences)
    }

    private var isExpandedOnMac: Bool {
        if isTopLevelSection {
            return !app.listPreferences.collapsedHomeSections.contains(node.path)
        }
        return app.expandedSidebarFolders.contains(node.path)
    }

    private func toggleExpandedOnMac() {
        if isTopLevelSection {
            app.updateListPreferences { prefs in
                if let index = prefs.collapsedHomeSections.firstIndex(of: node.path) {
                    prefs.collapsedHomeSections.remove(at: index)
                } else {
                    prefs.collapsedHomeSections.append(node.path)
                }
            }
            return
        }
        if app.expandedSidebarFolders.contains(node.path) {
            app.expandedSidebarFolders.remove(node.path)
        } else {
            app.expandedSidebarFolders.insert(node.path)
        }
    }

    private var isTopLevelSection: Bool {
        depth == 0 && node.isTopLevelSection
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
        .task(id: node.path) { await loadPeekNotes() }
    }

    #if os(macOS)
    @ViewBuilder
    private var macFolderBranch: some View {
        MacSidebarRow(
            route: .folder(node.path),
            rowID: "folder:\(node.path)",
            title: PathPolicy.displayName(forFolder: node.path),
            systemImage: isTopLevelSection ? "rectangle.3.group" : "folder",
            count: node.totalCount,
            depth: depth,
            opensRoute: !isTopLevelSection,
            hasChildren: !node.children.isEmpty || node.ownCount > 0,
            isExpanded: isExpandedOnMac,
            onToggleExpand: { toggleExpandedOnMac() },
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
        .brainFolderDrag(node.path, enabled: !isTopLevelSection)
        .brainFolderDropTarget(
            destinationFolder: node.path,
            allowsNoteDrop: !isTopLevelSection,
            allowsFolderDrop: true,
            allowsExternalFileDrop: !isTopLevelSection
        )

        if isExpandedOnMac, !node.children.isEmpty || node.ownCount > 0 {
            if node.ownCount > 0 {
                SectionRootNotesRow(node: node, depth: depth + 1)
            }
            ForEach(node.children) { child in
                FolderRow(node: child, depth: depth + 1)
            }
        }
    }
    #endif

    @ViewBuilder
    private var phoneFolderBranch: some View {
        if isHomeEditing {
            HStack(spacing: 8) {
                CountRow(title: PathPolicy.displayName(forFolder: node.path), systemImage: "folder", count: node.totalCount)
                Menu {
                    folderMenuItems
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .foregroundStyle(.tint)
                }
                .accessibilityLabel(Text("Folder Actions"))
                .accessibilityIdentifier("home.edit.folder.menu.\(node.path)")
            }
            .accessibilityIdentifier("home.edit.folder.\(node.path)")
        } else if node.children.isEmpty {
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
        if isTopLevelSection {
            sectionMenuItems
        } else {
            regularFolderMenuItems
        }
    }

    @ViewBuilder
    private var sectionMenuItems: some View {
        Button {
            folderDialogs.presentCreateFolder(parent: node.path)
        } label: {
            Label("New Folder…", systemImage: "folder.badge.plus")
        }

        Button {
            folderDialogs.presentCreateSection()
        } label: {
            Label("New Section…", systemImage: "tray.full")
        }

        Divider()

        Button {
            folderDialogs.presentRename(node, section: true)
        } label: {
            Label("Rename Section…", systemImage: "pencil")
        }

        Divider()

        Button(role: .destructive) {
            folderDialogs.presentDelete(node, section: true)
        } label: {
            Label("Delete Section", systemImage: "trash")
        }
    }

    @ViewBuilder
    private var regularFolderMenuItems: some View {
        Button {
            app.clearNoteSelection()
            app.activePane = .editor
            router.open(.compose(folder: node.path, id: UUID()))
        } label: {
            Label("New Note", systemImage: "square.and.pencil")
        }

        Button {
            folderDialogs.presentCreateFolder(parent: node.path)
        } label: {
            Label("New Subfolder…", systemImage: "folder.badge.plus")
        }

        Button {
            folderDialogs.presentCreateSection()
        } label: {
            Label("New Section…", systemImage: "tray.full")
        }

        Divider()

        Button {
            folderDialogs.presentRename(node)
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

        if !sectionMoveDestinations.isEmpty {
            Menu {
                ForEach(sectionMoveDestinations) { section in
                    Button {
                        Task { await performMoveFolder(into: section.path) }
                    } label: {
                        Label(PathPolicy.displayName(forFolder: section.path), systemImage: "rectangle.3.group")
                    }
                    .disabled(sameBytes(section.path, currentParent))
                    .accessibilityIdentifier("folder.move.section.destination.\(section.path)")
                }
            } label: {
                Label("Move to Section", systemImage: "rectangle.3.group")
            }
            .accessibilityIdentifier("folder.move.section")
        }

        Divider()

        Button(role: .destructive) {
            folderDialogs.presentDelete(node)
        } label: {
            Label("Delete Folder", systemImage: "trash")
        }
    }

    private var link: some View {
        // Menu+preview on the row content inside the link — not on DisclosureGroup / RouteLink.
        RouteLink(.folder(node.path)) {
            CountRow(title: PathPolicy.displayName(forFolder: node.path), systemImage: "folder", count: node.totalCount)
                .contextMenu {
                    folderMenuItems
                } preview: {
                    FolderPeekPreview(node: node, notes: peekNotes)
                }
        }
        .accessibilityIdentifier("folder.\(node.path)")
        // The same delete the long-press menu offers, a swipe away — the confirmation alert still stands between
        // the gesture and the notes inside.
        .swipeActions(edge: .trailing) {
            Button {
                folderDialogs.presentDelete(node)
            } label: {
                Label("Delete", systemImage: "trash")
            }
            .tint(.red)
        }
        .draggable(BrainDragPayload.folder(node.path))
        .brainFolderDropTarget(destinationFolder: node.path, allowsFolderDrop: true)
    }

    private func performMoveFolder(into parent: String) async {
        switch await app.moveFolderResult(path: node.path, into: parent) {
        case .success:
            break
        case .failure(.containsOtherFiles):
            folderDialogs.presentProblem(String(localized: "This folder contains files Brain Notes doesn't sync (like images, PDFs, or notes over 1 MB). Rename or move it on GitHub so those files stay together."))
        case .failure(.alreadyExists):
            folderDialogs.presentProblem(String(localized: "There is already a folder with that name there."))
        case .failure(.noName), .failure(.notAllowed):
            folderDialogs.presentProblem(String(localized: "This folder can't be moved there."))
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
                        Label(PathPolicy.displayName(forFolder: candidate.path), systemImage: "folder")
                    }
                    .disabled(sameBytes(candidate.path, currentParent))
                } else {
                    Menu {
                        Button {
                            onSelect(candidate.path)
                        } label: {
                            Label("Move into “\(PathPolicy.displayName(forFolder: candidate.path))”", systemImage: "folder")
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
                        Label(PathPolicy.displayName(forFolder: candidate.path), systemImage: "folder")
                    }
                }
            }
        }
    }
}

/// The whole device's sync state as an icon. A tap says what it means and offers what can be done about it.
/// A healthy sync is only a short confirmation after pending local changes reach GitHub, not permanent chrome.
struct SyncStatusButton: View {
    @Environment(AppModel.self) private var app
    @Environment(Router.self) private var router

    var body: some View {
        let snapshot = app.snapshot
        let badge = StatusBadge.sync(snapshot, now: Date())
        let showsStatus = badge.symbol != "checkmark.circle" || app.showsSyncedConfirmation

        Group {
            if showsStatus {
                StatusIconButton(badge: badge, identifier: "sync.pill", action: action) {
                    EmptyView()
                }
                .transition(.opacity)
            } else {
                InkwellWordmark()
                    .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.18), value: showsStatus)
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

private struct InkwellWordmark: View {
    var body: some View {
        Text(verbatim: "Inkwell")
            .font(InkwellTypography.wordmark(size: 24))
            .foregroundStyle(.primary)
            .fixedSize()
            .frame(minHeight: 30)
            .accessibilityIdentifier("inkwell.wordmark")
    }
}

private enum InkwellTypography {
    static func wordmark(size: CGFloat) -> Font {
        #if os(iOS)
        if UIFont(name: "LibreCaslonText-Regular", size: size) != nil {
            return .custom("LibreCaslonText-Regular", size: size)
        }
        #else
        if NSFont(name: "LibreCaslonText-Regular", size: size) != nil {
            return .custom("LibreCaslonText-Regular", size: size)
        }
        #endif
        return .system(size: size, design: .serif)
    }
}

/// New Folder: asks for a name, makes the folder, and opens it so the first note is one tap away.
/// At the top level the folder is a home section of its own, so the prompt can say that instead.
private struct NewFolderPrompt: ViewModifier {
    @Environment(AppModel.self) private var app
    @Environment(Router.self) private var router
    @Binding var isPresented: Bool
    let parent: String
    var title: LocalizedStringKey = "New Folder"
    @State private var name = ""
    @State private var problem: String?

    func body(content: Content) -> some View {
        content
            .alert(title, isPresented: $isPresented) {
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
                problem = String(localized: "That name can't sync to GitHub. Names can't start with a dot, end in .md, or use a reserved folder.")
            }
        }
    }
}

extension View {
    func newFolderPrompt(isPresented: Binding<Bool>, parent: String, title: LocalizedStringKey = "New Folder") -> some View {
        modifier(NewFolderPrompt(isPresented: isPresented, parent: parent, title: title))
    }
}

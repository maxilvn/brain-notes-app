import BrainNotesKit
import SwiftUI
import UniformTypeIdentifiers
import os

#if os(iOS)
import UIKit
#else
import AppKit
#endif

/// Exportable `.md` file wrapper for sharing raw Markdown from the More menu.
struct MarkdownNoteDocument: Transferable {
    var filename: String
    var content: String

    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(exportedContentType: .plainText) { doc in
            Data(doc.content.utf8)
        }
        .suggestedFileName { doc in
            doc.filename.hasSuffix(".md") ? doc.filename : doc.filename + ".md"
        }
    }
}

/// One open note: what is on screen, what was last saved, and the autosave.
@MainActor @Observable
final class NoteEditorModel {
    private(set) var path: String?
    private(set) var newNoteFolder: String?
    /// Frontmatter is never shown in the body editor; it is put back in front of the body on every save.
    private(set) var prefix = ""
    private(set) var body = ""
    /// The whole text this editing session is based on: the merge base if a sync moves the note meanwhile.
    private(set) var base: String?
    /// A cell tapped in a preview: the editor opens with the focus there.
    var startCell: TableCellAddress?
    /// Bumps when the text changed from outside the editor (a sync), so the text view reloads it.
    private(set) var externalRevision = 0
    private(set) var missing = false
    private(set) var loaded = false
    /// The last save failed (disk full). The text stays on screen and the next save tries again.
    private(set) var saveFailed = false
    /// Set right before deleting this open note so `.onDisappear -> finish()` never resurrects unsaved text
    /// or triggers a premature background sync during the 5-second Undo window.
    private(set) var isDeleted = false
    private var pending: Task<Void, Never>?
    /// The save running now. A new save waits for it: two saves running together could finish out of
    /// order and leave older text on disk, or create a new note twice.
    private var saving: Task<Void, Never>?
    private var hasUnsaved = false
    /// Counts keystrokes, so a disk read that started before one can tell it is out of date.
    private var edits = 0
    private let log = Logger(subsystem: "com.itamargendelman.brainnotes", category: "editor")

    var isPinned: Bool {
        NoteText.isPinned(prefix + body)
    }

    var isHidden: Bool {
        NoteText.isHidden(prefix + body)
    }

    var shareTitle: String {
        NoteText.title(of: prefix + body, path: path ?? "Note.md")
    }

    var cleanShareText: String {
        let cleaned = NoteText.cleanShareText(prefix + body)
        return cleaned.isEmpty ? shareTitle : cleaned
    }

    nonisolated static func hasNoMeaningfulContent(_ body: String) -> Bool {
        let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty || trimmed == "#"
    }

    init(path: String?, newNoteFolder: String?, isEditing: Bool = true) {
        _ = isEditing
        self.path = path
        self.newNoteFolder = newNoteFolder
        if path == nil {
            // New notes start line 1 in Title mode (`# `), matching Apple Notes on iPhone and Mac.
            self.body = "# "
        }
    }

    private func decode(_ text: String) {
        let (fm, rest) = NoteText.split(text)
        prefix = fm
        body = rest
    }

    func load(_ app: AppModel) async {
        guard let s = app.session else { return }
        defer { loaded = true }
        guard let path else { return }
        let text = await Task.detached { (try? s.store.read(path)) ?? nil }.value
        guard let text else {
            missing = true
            return
        }
        decode(text)
        base = text
    }

    /// Toggles `pinned: true` in invisible frontmatter without disturbing body cursor or undo history.
    func togglePinned(app: AppModel) async {
        let updated = NoteText.settingPinned(!isPinned, in: prefix + body)
        let (fm, _) = NoteText.split(updated)
        prefix = fm
        hasUnsaved = true
        edits += 1
        await saveNow(app)
        app.syncImmediatelyIfReady()
    }

    /// Toggles `hidden: true` in invisible frontmatter, same undisturbed save path as `togglePinned`.
    func toggleHidden(app: AppModel) async {
        let updated = NoteText.settingHidden(!isHidden, in: prefix + body)
        let (fm, _) = NoteText.split(updated)
        prefix = fm
        hasUnsaved = true
        edits += 1
        await saveNow(app)
        app.syncImmediatelyIfReady()
    }

    /// The user typed. Saves after a short pause.
    func userEdited(_ newBody: String, app: AppModel) {
        guard !sameBytes(newBody, body) else { return }
        body = newBody
        hasUnsaved = true
        edits += 1
        pending?.cancel()
        pending = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(400))
            if Task.isCancelled { return }
            await self?.saveNow(app)
        }
    }

    /// The durable step, off the main thread. Saves run one after the other, each with the newest text.
    func saveNow(_ app: AppModel) async {
        pending?.cancel()
        pending = nil
        let previous = saving
        let task = Task { [weak self] in
            await previous?.value
            await self?.performSave(app)
        }
        saving = task
        await task.value
    }

    private func performSave(_ app: AppModel) async {
        guard hasUnsaved, let s = app.session else { return }
        hasUnsaved = false
        let text = prefix + body
        let currentPath = path
        let folder = newNoteFolder
        let editingFrom = base
        do {
            let saved: String? = try await Task.detached { () -> String? in
                if let currentPath {
                    return try s.store.save(path: currentPath, text: text, editingFrom: editingFrom)
                }
                // A new note starts existing with its first non-empty text (an untouched `# ` Title line is still empty).
                if NoteEditorModel.hasNoMeaningfulContent(text) { return nil }
                return try s.store.createNote(folder: folder, text: text)
            }.value
            if let saved {
                if let currentPath, !sameBytes(currentPath, saved) {
                    app.moveFoldState(from: currentPath, to: saved)
                }
                path = saved
                base = text
            }
            saveFailed = false
            let changed = [currentPath, saved].compactMap { $0 }
            await app.noteSaved(savedPath: saved ?? currentPath, changedPaths: changed)
        } catch {
            hasUnsaved = true
            saveFailed = true
            log.error("save failed")
        }
    }

    /// Marks this open editor deleted so unmounting never writes stale text back on top of the deletion or fires `leftNote`.
    func discardForDelete() {
        pending?.cancel()
        pending = nil
        hasUnsaved = false
        isDeleted = true
    }

    /// Leaving the note: everything typed is saved first.
    func finish(_ app: AppModel) async {
        guard !isDeleted else { return }
        await saveNow(app)
        // A new note left empty never existed; an emptied existing note stays as it is.
        app.leftNote()
    }

    /// A sync changed this note on disk. An unedited note refreshes in place; with text being typed the
    /// disk version waits, and the next save merges against the text this session started from.
    func syncChangedNote(_ app: AppModel) async {
        // A save on its way to disk: reading now would bring older text back into the editor.
        await saving?.value
        guard let s = app.session, let path, !hasUnsaved else { return }
        let before = edits
        let text = await Task.detached { (try? s.store.read(path)) ?? nil }.value
        // Typing started during the read: this text is the disk's, not the editor's. The next save merges.
        guard edits == before, !hasUnsaved else { return }
        guard let text else {
            missing = true
            return
        }
        missing = false
        if !sameBytes(text, prefix + body) {
            decode(text)
            externalRevision += 1
        }
        base = text
    }

    func moved(to newPath: String) {
        path = newPath
    }

    func folderRelocated(from oldFolder: String, to newFolder: String) {
        if let folder = newNoteFolder {
            if PathPolicy.sameLocation(folder, oldFolder) {
                newNoteFolder = newFolder
            } else if PathPolicy.isInsideFolder(folder, folder: oldFolder) {
                newNoteFolder = PathPolicy.rebasePath(folder, from: oldFolder, to: newFolder)
            }
        }
    }
}

/// The note screen: direct Apple Notes–style WYSIWYG editor (no separate pencil mode), Share sheet, Pin, status icon, conflict banner.
struct NoteScreen: View {
    @Environment(AppModel.self) private var app
    @Environment(Router.self) private var router
    #if os(macOS)
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismissWindow) private var dismissWindow
    #endif
    @State private var model: NoteEditorModel
    @State private var bridge = EditorBridge()
    @State private var showingMoveSheet = false
    @State private var showingNoteInfo = false
    @State private var backlinksExpanded = false
    private let autofocusOnOpen: Bool
    private let isDetachedWindow: Bool

    init(
        path: String,
        startEditing: Bool = LaunchOptions.current.screen == "edit" || LaunchOptions.current.screen == "live" || LaunchOptions.current.screen == "table" || LaunchOptions.current.isEditorSpike,
        isDetachedWindow: Bool = false
    ) {
        _model = State(initialValue: NoteEditorModel(path: path, newNoteFolder: nil))
        self.autofocusOnOpen = startEditing
        self.isDetachedWindow = isDetachedWindow
    }

    init(newNoteIn folder: String?) {
        _model = State(initialValue: NoteEditorModel(path: nil, newNoteFolder: folder))
        self.autofocusOnOpen = true
        self.isDetachedWindow = false
    }

    private var editedDate: Date {
        if let path = model.path {
            return app.session?.store.index.note(path: path)?.modified
                ?? app.session?.store.journal.file(path)?.modified
                ?? Date()
        }
        return Date()
    }

    private var createdDate: Date {
        if let path = model.path {
            return app.session?.store.index.note(path: path)?.created ?? editedDate
        }
        return editedDate
    }

    var body: some View {
        VStack(spacing: 0) {
            saveProblem
            #if DEBUG
            if LaunchOptions.current.isEditorSpike { StyleTimingLine() }
            #endif
            if let path = model.path { NoteBanner(path: path) }
            if !model.loaded {
                // Never an empty editor over a note that hasn't loaded: typing there would replace it.
                Spacer()
            } else if model.missing {
                ContentUnavailableView("This note is gone", systemImage: "note.text.badge.plus",
                                       description: Text("It was deleted or moved. Anything unsynced was kept in Inbox."))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                #if os(macOS)
                noteTimestampHeader
                #endif
                MarkdownTextView(
                    text: model.body,
                    externalRevision: model.externalRevision,
                    startCell: model.startCell,
                    bridge: bridge,
                    autofocus: autofocusOnOpen,
                    zoomScale: app.editorZoomScale,
                    onZoomChange: { app.setEditorZoomScale($0) },
                    initialCollapsedHeadings: model.path.map(app.collapsedHeadings(for:)) ?? [],
                    onCollapsedHeadingsChange: { keys in
                        if let path = model.path {
                            app.setCollapsedHeadings(keys, for: path)
                        }
                    },
                    autoSortCheckedTasks: app.listPreferences.autoSortCheckedTasks,
                    onEdit: { model.userEdited($0, app: app) }
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .accessibilityIdentifier("note.editor")
                #if os(iOS)
                // On under the keyboard and its bar, or their glass has only black behind it and no note to show. The
                // text view makes room for them itself: `Coordinator.keyboardMoved`.
                .ignoresSafeArea(.keyboard, edges: .bottom)
                // Edge to edge under the navigation bar and the bottom bar: the system bars stay glass, the note
                // scrolls beneath them and the automatic iOS scroll edge effect fades it out — no hard black cuts.
                // `contentInsetAdjustmentBehavior` is `.automatic`, so the text view insets the content itself.
                .ignoresSafeArea(.container, edges: [.top, .bottom])
                #endif
                if let path = model.path {
                    #if os(iOS)
                    if !bridge.isKeyboardActive {
                        BacklinksFooterView(
                            mentions: app.backlinks(for: path),
                            isExpanded: $backlinksExpanded,
                            onSelect: { source in
                                Task { await app.openLinkedNote(path: source, router: router) }
                            }
                        )
                    }
                    #else
                    BacklinksFooterView(
                        mentions: app.backlinks(for: path),
                        isExpanded: $backlinksExpanded,
                        onSelect: { source in
                            Task { await app.openLinkedNote(path: source, router: router) }
                        }
                    )
                    #endif
                }
            }
        }
        .onChange(of: model.path) { _, _ in
            backlinksExpanded = false
        }
        .navigationTitle(model.path == nil ? String(localized: "New note") : "")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $bridge.showFormatPopover) {
            PhoneFormatSheetView(bridge: bridge) { action in
                bridge.applyAction?(action)
            }
            .presentationDetents([.height(240)])
            .presentationBackgroundInteraction(.enabled(upThrough: .height(240)))
            .presentationDragIndicator(.hidden)
            .presentationCornerRadius(32)
            .preferredColorScheme(app.appearance.colorScheme)
            .sheetPrivacyCover()
            .onDisappear {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                    bridge.restoreKeyboardIfNeeded?()
                }
            }
        }
        #endif
        .sheet(item: $bridge.linkDraft) { draft in
            LinkEditorSheet(
                draft: draft,
                currentNotePath: model.path,
                onApply: { destination, title, isWiki, replacing in
                    bridge.applyLink?(destination, title, isWiki, replacing)
                },
                onRemove: { range in
                    bridge.removeLink?(range)
                }
            )
            #if os(iOS)
            .presentationDetents([.height(310), .large])
            .presentationDragIndicator(.visible)
            .presentationCornerRadius(32)
            .preferredColorScheme(app.appearance.colorScheme)
            .onDisappear {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                    bridge.restoreKeyboardIfNeeded?()
                }
            }
            #endif
            .sheetPrivacyCover()
        }
        .sheet(isPresented: $showingMoveSheet) {
            if let path = model.path {
                MoveNoteSheet(currentPath: path) { newFolder in
                    if let movedPath = await app.moveNote(path: path, toFolder: newFolder) {
                        model.moved(to: movedPath)
                    }
                }
                #if os(iOS)
                .preferredColorScheme(app.appearance.colorScheme)
                #endif
                .sheetPrivacyCover()
            }
        }
        #if os(iOS)
        .sheet(isPresented: $showingNoteInfo) {
            NoteInfoInspectorView(
                title: model.shareTitle,
                stats: NoteText.stats(of: model.prefix + model.body),
                created: createdDate,
                edited: editedDate,
                path: model.path,
                statusBadge: statusBadge
            )
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
            .sheetPrivacyCover()
        }
        #endif
        .toolbar { toolbar }
        .brainSurface(.editor)
        .focusedSceneValue(\.editorIsOpen, model.loaded && !model.missing)
        .focusedSceneValue(\.editorOpenLink, { bridge.presentLinkEditor() })
        .focusedSceneValue(\.editorPrint, {
            NotePDFExporter.printNote(markdown: model.prefix + model.body, title: model.shareTitle)
        })
        .focusedSceneValue(\.editorPresentFind, {
            bridge.presentFindAndReplace?()
        })
        #if os(macOS)
        .focusedSceneValue(\.editorExportPDF, {
            NotePDFExporter.exportPDF(markdown: model.prefix + model.body, title: model.shareTitle)
        })
        .onChange(of: model.isDeleted) { _, deleted in
            if isDetachedWindow && deleted {
                dismissWindow()
            }
        }
        #endif
        .task {
            bridge.onOpenLinkDestination = { match in
                Task { await openLink(match) }
            }
            bridge.onEditorFocused = {
                app.activePane = .editor
                app.registerActiveEditorBridge(bridge)
                app.editorAppeared(model)
            }
            bridge.onUndoStateChanged = {
                app.syncActiveEditorUndoState(from: bridge)
            }
            bridge.onQuickOpen = {
                bridge.restoreKeyboardAfterSheet = false
                bridge.showFormatPopover = false
                bridge.dismissKeyboard?()
                app.presentQuickSwitcher()
            }
            app.registerActiveEditorBridge(bridge)
            await model.load(app)
        }
        .onAppear {
            bridge.onOpenLinkDestination = { match in
                Task { await openLink(match) }
            }
            bridge.onEditorFocused = {
                app.activePane = .editor
                app.registerActiveEditorBridge(bridge)
                app.editorAppeared(model)
            }
            bridge.onUndoStateChanged = {
                app.syncActiveEditorUndoState(from: bridge)
            }
            bridge.onQuickOpen = {
                bridge.restoreKeyboardAfterSheet = false
                bridge.showFormatPopover = false
                bridge.dismissKeyboard?()
                app.presentQuickSwitcher()
            }
            app.registerActiveEditorBridge(bridge)
            app.editorAppeared(model)
        }
        .onChange(of: app.changeTick) { _, _ in
            if let m = app.moved, let path = model.path, sameBytes(m.from, path) {
                model.moved(to: m.to)
            }
            if let path = model.path, app.changedPaths.contains(where: { sameBytes($0, path) }) {
                Task { await model.syncChangedNote(app) }
            }
        }
        .onDisappear {
            app.unregisterActiveEditorBridge(bridge)
            app.editorDisappeared(model)
            Task { await model.finish(app) }
        }
    }

    /// Resolves internal Brain Note links safely or opens allowlisted external URLs (`http`, `https`, `mailto`).
    private func openLink(_ match: MarkdownEdits.LinkMatch) async {
        if let store = app.session?.store {
            let paths = await store.index.allPaths()
            let resolver = LinkResolver(paths: paths)
            if match.isWiki {
                let targetName = WikiLinks.parse("[[\(match.destination)]]").first?.name ?? match.destination
                if let resolved = resolver.resolve(targetName, from: model.path),
                   PathPolicy.isVisible(resolved),
                   !FolderPlaceholder.isPlaceholder(resolved) {
                    router.open(.note(resolved))
                }
                return
            }
            if let resolvedNote = resolver.resolveMarkdownLink(match.destination, from: model.path) {
                router.open(.note(resolvedNote))
                return
            }
        }
        guard let safeURL = PathPolicy.safeExternalURL(match.destination) else { return }
        #if os(iOS)
        await UIApplication.shared.open(safeURL)
        #else
        NSWorkspace.shared.open(safeURL)
        #endif
    }

    /// A failed save stays in words as well: it asks the user to do something.
    @ViewBuilder private var saveProblem: some View {
        if model.saveFailed {
            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.red)
                    .accessibilityHidden(true)
                Text("Couldn't save on this device. Keep this screen open and free up some space.")
                Spacer(minLength: 0)
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 16)
            .padding(.vertical, 6)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("note.saveProblem")
        }
    }

    private var noteTimestampHeader: some View {
        Button {
            #if os(iOS)
            bridge.restoreKeyboardAfterSheet = false
            bridge.showFormatPopover = false
            bridge.dismissKeyboard?()
            #endif
            showingNoteInfo = true
        } label: {
            Text(AppleNotesDateFormat.editorHeaderString(for: editedDate))
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .center)
                .padding(.top, 6)
                .padding(.bottom, 2)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(String(localized: "Note Info"))
        .accessibilityIdentifier("note.timestamp")
        #if os(macOS)
        .popover(isPresented: $showingNoteInfo, arrowEdge: .bottom) {
            NoteInfoInspectorView(
                title: model.shareTitle,
                stats: NoteText.stats(of: model.prefix + model.body),
                created: createdDate,
                edited: editedDate,
                path: model.path,
                statusBadge: statusBadge
            )
        }
        #endif
    }

    private var statusBadge: StatusBadge {
        var offline = false
        if case .offline = app.snapshot.state { offline = true }
        return .note(status: model.path.map(app.status(of:)) ?? .synced, offline: offline, saveFailed: model.saveFailed, isNew: model.path == nil)
    }

    private var statusButtonView: some View {
        StatusIconButton(badge: statusBadge, identifier: "note.status") {
            if let path = model.path, let date = app.session?.store.journal.file(path)?.modified {
                Text("Changed \(Text(date, format: .relative(presentation: .named)))")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
    }

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        #if os(iOS)
        ToolbarItem(placement: .statusIcon) {
            statusButtonView
        }
        .sharedBackgroundVisibility(.hidden)
        if model.loaded, !model.missing {
            // The date rides in the bar itself: the note scrolls edge to edge beneath the glass, so the fixed
            // header row it replaces would have cut the text off hard.
            ToolbarItem(placement: .principal) {
                Button {
                    bridge.restoreKeyboardAfterSheet = false
                    bridge.showFormatPopover = false
                    bridge.dismissKeyboard?()
                    showingNoteInfo = true
                } label: {
                    Text(AppleNotesDateFormat.editorHeaderString(for: editedDate))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(String(localized: "Note Info"))
                .accessibilityIdentifier("note.timestamp")
            }
            .sharedBackgroundVisibility(.hidden)
        }
        #else
        ToolbarItem(placement: .automatic) {
            statusButtonView
        }
        .sharedBackgroundVisibility(.hidden)
        #endif
        #if os(macOS)
        if model.loaded, !model.missing {
            ToolbarItemGroup(placement: .automatic) {
                Button {
                    bridge.undo?()
                } label: {
                    Label("Undo", systemImage: "arrow.uturn.backward")
                }
                .disabled(!bridge.canUndo)
                .help("Undo (⌘Z)")
                .accessibilityIdentifier("note.undo")

                Button {
                    bridge.redo?()
                } label: {
                    Label("Redo", systemImage: "arrow.uturn.forward")
                }
                .disabled(!bridge.canRedo)
                .help("Redo (⇧⌘Z)")
                .accessibilityIdentifier("note.redo")
            }
            ToolbarSpacer(.fixed)
            ToolbarItemGroup(placement: .automatic) {
                EditorToolbarButtons(bridge: bridge, perform: applyFormat)
            }
            ToolbarSpacer(.fixed)
        }
        #endif
        #if os(iOS)
        if model.loaded, !model.missing, bridge.isKeyboardActive || bridge.showFormatPopover || bridge.canUndo || bridge.canRedo {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button {
                    bridge.undo?()
                } label: {
                    Label("Undo", systemImage: "arrow.uturn.backward")
                }
                .disabled(!bridge.canUndo)
                .accessibilityIdentifier("note.undo")

                Button {
                    bridge.redo?()
                } label: {
                    Label("Redo", systemImage: "arrow.uturn.forward")
                }
                .disabled(!bridge.canRedo)
                .accessibilityIdentifier("note.redo")
            }
            ToolbarSpacer(.fixed, placement: .topBarTrailing)
        }
        #endif
        if model.loaded, !model.missing {
            ToolbarItemGroup(placement: .trailingAction) {
                ShareLink(
                    item: model.cleanShareText,
                    subject: Text(model.shareTitle),
                    preview: SharePreview(model.shareTitle, icon: Image("BrainMark"))
                ) {
                    Label("Share", systemImage: "square.and.arrow.up")
                }
                .disabled(NoteEditorModel.hasNoMeaningfulContent(model.body) && model.path == nil)
                .accessibilityIdentifier("note.share")

                Menu {
                    if model.path != nil || !NoteEditorModel.hasNoMeaningfulContent(model.body) {
                        Button {
                            Task {
                                if let path = model.path {
                                    await app.togglePin(path: path)
                                } else {
                                    await model.togglePinned(app: app)
                                }
                            }
                        } label: {
                            Label(model.isPinned ? LocalizedStringKey("Unpin Note") : LocalizedStringKey("Pin Note"), systemImage: model.isPinned ? "pin.slash" : "pin")
                        }
                        .accessibilityIdentifier("note.pin")
                    }

                    Button {
                        bridge.presentFindAndReplace?()
                    } label: {
                        Label("Find & Replace", systemImage: "magnifyingglass")
                    }
                    .accessibilityIdentifier("note.find")

                    Button {
                        #if os(iOS)
                        bridge.restoreKeyboardAfterSheet = false
                        bridge.showFormatPopover = false
                        bridge.dismissKeyboard?()
                        #endif
                        showingNoteInfo = true
                    } label: {
                        Label("Note Info", systemImage: "info.circle")
                    }
                    .accessibilityIdentifier("note.info")

                    let taskCounts = MarkdownEdits.checklistCounts(in: model.body)
                    if taskCounts.total > 0 {
                        Menu {
                            Button {
                                bridge.moveCheckedTasksToBottom?()
                            } label: {
                                Label("Move Checked to Bottom", systemImage: "arrow.down.to.line")
                            }
                            .disabled(taskCounts.checked == 0)
                            .accessibilityIdentifier("note.checklist.moveChecked")

                            Button {
                                bridge.uncheckAllTasks?()
                            } label: {
                                Label("Uncheck All", systemImage: "checklist.unchecked")
                            }
                            .disabled(taskCounts.checked == 0)
                            .accessibilityIdentifier("note.checklist.uncheckAll")

                            Button(role: .destructive) {
                                bridge.deleteCheckedTasks?()
                            } label: {
                                Label("Delete Checked", systemImage: "trash")
                            }
                            .disabled(taskCounts.checked == 0)
                            .accessibilityIdentifier("note.checklist.deleteChecked")

                            Divider()

                            Toggle(
                                isOn: Binding(
                                    get: { app.listPreferences.autoSortCheckedTasks },
                                    set: { newValue in app.updateListPreferences { $0.autoSortCheckedTasks = newValue } }
                                )
                            ) {
                                Text("Auto-Sort Checked Items")
                            }
                            .accessibilityIdentifier("note.checklist.autoSort")
                        } label: {
                            Label("Checklist", systemImage: "checklist")
                        }
                        .accessibilityIdentifier("note.checklist.menu")
                    }

                    Button {
                        bridge.restoreKeyboardAfterSheet = false
                        bridge.showFormatPopover = false
                        bridge.dismissKeyboard?()
                        app.presentQuickSwitcher()
                    } label: {
                        Label("Quick Open…", systemImage: "sparkle.magnifyingglass")
                    }
                    .accessibilityIdentifier("note.quickOpen")

                    if bridge.hasFoldableHeadings {
                        if bridge.hasCollapsedHeadings {
                            Button {
                                bridge.expandAllSections?()
                            } label: {
                                Label("Expand All Sections", systemImage: "rectangle.expand.vertical")
                            }
                            .accessibilityIdentifier("note.expandAllSections")
                        }
                        if bridge.hasExpandedFoldableHeadings {
                            Button {
                                bridge.collapseAllSections?()
                            } label: {
                                Label("Collapse All Sections", systemImage: "rectangle.compress.vertical")
                            }
                            .accessibilityIdentifier("note.collapseAllSections")
                        }
                    }

                    Menu {
                        Button {
                            app.zoomInEditor()
                        } label: {
                            Label("Zoom In", systemImage: "plus.magnifyingglass")
                        }
                        .disabled(!app.canZoomInEditor)
                        .accessibilityIdentifier("note.zoomIn")

                        Button {
                            app.zoomOutEditor()
                        } label: {
                            Label("Zoom Out", systemImage: "minus.magnifyingglass")
                        }
                        .disabled(!app.canZoomOutEditor)
                        .accessibilityIdentifier("note.zoomOut")

                        Button {
                            app.resetEditorZoom()
                        } label: {
                            Label("Actual Size", systemImage: "1.magnifyingglass")
                        }
                        .disabled(!app.canResetEditorZoom)
                        .accessibilityIdentifier("note.zoomReset")
                    } label: {
                        Label("Text Size", systemImage: "textformat.size")
                    }
                    .accessibilityIdentifier("note.textSize")

                    if model.path != nil {
                        Button {
                            bridge.restoreKeyboardAfterSheet = false
                            bridge.showFormatPopover = false
                            bridge.dismissKeyboard?()
                            showingMoveSheet = true
                        } label: {
                            Label("Move Note…", systemImage: "folder")
                        }
                        .accessibilityIdentifier("note.move")
                    }

                    if let path = model.path {
                        Button {
                            Task {
                                let copies = await app.duplicateNotes(paths: [path])
                                if let first = copies.first {
                                    if router.usesStack {
                                        router.replaceTop(with: .note(first))
                                    } else {
                                        app.selectSingleNote(first, router: router)
                                    }
                                }
                            }
                        } label: {
                            Label("Duplicate Note", systemImage: "plus.square.on.square")
                        }
                        .accessibilityIdentifier("note.duplicate")
                    }

                    Button {
                        bridge.presentLinkEditor()
                    } label: {
                        Label("Add Link…", systemImage: "link")
                    }
                    .accessibilityIdentifier("note.addLink")

                    if let path = model.path, NoteDeepLink.url(forPath: path) != nil {
                        Button {
                            app.copyNoteLink(for: path)
                        } label: {
                            Label("Copy Note Link", systemImage: "link.badge.plus")
                        }
                        .accessibilityIdentifier("note.copyLink")
                    }

                    #if os(macOS)
                    if !isDetachedWindow, let path = model.path {
                        Button {
                            openWindow(id: "note-window", value: NoteWindowPayload(path: path))
                        } label: {
                            Label("Open in New Window", systemImage: "macwindow.badge.plus")
                        }
                        .accessibilityIdentifier("note.openInNewWindow")
                    }
                    #endif

                    if !NoteEditorModel.hasNoMeaningfulContent(model.body) || model.path != nil {
                        ShareLink(
                            item: MarkdownNoteDocument(filename: PathPolicy.fileName(fromFirstLine: model.shareTitle), content: model.prefix + model.body),
                            preview: SharePreview(model.shareTitle + ".md", icon: Image("BrainMark"))
                        ) {
                            Label("Export Markdown (.md)…", systemImage: "doc.plaintext")
                        }

                        #if os(macOS)
                        Button {
                            NotePDFExporter.exportPDF(markdown: model.prefix + model.body, title: model.shareTitle)
                        } label: {
                            Label("Export PDF…", systemImage: "doc.richtext")
                        }
                        .accessibilityIdentifier("note.exportPDF")
                        #else
                        ShareLink(
                            item: PDFNoteDocument(title: model.shareTitle, content: model.prefix + model.body),
                            preview: SharePreview(model.shareTitle + ".pdf", icon: Image("BrainMark"))
                        ) {
                            Label("Export PDF…", systemImage: "doc.richtext")
                        }
                        .accessibilityIdentifier("note.exportPDF")
                        #endif

                        Button {
                            #if os(iOS)
                            bridge.restoreKeyboardAfterSheet = false
                            bridge.showFormatPopover = false
                            bridge.dismissKeyboard?()
                            #endif
                            NotePDFExporter.printNote(markdown: model.prefix + model.body, title: model.shareTitle)
                        } label: {
                            Label("Print…", systemImage: "printer")
                        }
                        .accessibilityIdentifier("note.print")
                    }

                    if let path = model.path {
                        Divider()
                        Button(role: .destructive) {
                            Task {
                                await app.requestDelete(paths: [path])
                                router.replaceTop(with: nil)
                            }
                        } label: {
                            Label("Delete", systemImage: "trash")
                        }
                        .accessibilityIdentifier("note.delete")
                    }
                } label: {
                    Label("More", systemImage: "ellipsis")
                }
                .menuIndicator(.hidden)
                .accessibilityIdentifier("note.more")
            }
        }
        #if os(iOS)
        if bridge.isKeyboardActive || bridge.showFormatPopover {
            ToolbarSpacer(.fixed, placement: .topBarTrailing)
            ToolbarItem(placement: .confirmationAction) {
                Button {
                    bridge.restoreKeyboardAfterSheet = false
                    bridge.showFormatPopover = false
                    bridge.dismissKeyboard?()
                    Task {
                        await model.saveNow(app)
                        app.syncImmediatelyIfReady()
                    }
                } label: {
                    Label("Done", systemImage: "checkmark")
                }
                .buttonStyle(.glassProminent)
                .tint(Color.accentColor)
                .accessibilityIdentifier("note.done")
            }
        } else if model.loaded, !model.missing {
            ToolbarItemGroup(placement: .bottomBar) {
                Button {
                    bridge.focusEditorAndApply?(.checklist)
                } label: {
                    Label("Checklist", systemImage: "checklist")
                }
                .accessibilityIdentifier("note.bottom.checklist")

                Button {
                    bridge.focusEditorAndApply?(.table)
                } label: {
                    Label("Table", systemImage: "tablecells")
                }
                .accessibilityIdentifier("note.bottom.table")

                Button {
                    bridge.presentLinkEditor()
                } label: {
                    Label("Add Link", systemImage: "link")
                }
                .accessibilityIdentifier("note.bottom.link")
            }

            ToolbarSpacer(.flexible, placement: .bottomBar)

            ToolbarItem(placement: .bottomBar) {
                Button {
                    let currentFolder: String? = {
                        guard let path = model.path else { return model.newNoteFolder }
                        let f = SearchIndex.folder(of: path)
                        if f.isEmpty || PathPolicy.isInbox(f) { return nil }
                        return f
                    }()
                    router.open(.compose(folder: currentFolder, id: UUID()))
                } label: {
                    Label("New Note", systemImage: "square.and.pencil")
                }
                .accessibilityIdentifier("note.bottom.compose")
            }
        }
        #endif
    }

    #if os(macOS)
    private func applyFormat(_ action: EditorAction) {
        if let apply = bridge.applyAction {
            apply(action)
        } else {
            EditorActionSender.send(action)
        }
    }
    #endif
}

/// What the note's open Needs attention items mean, right where it matters.
struct NoteBanner: View {
    @Environment(AppModel.self) private var app
    @Environment(Router.self) private var router
    let path: String
    @State private var items: [AttentionItem] = []

    var body: some View {
        VStack(spacing: 0) {
            ForEach(items) { item in
                Button {
                    router.open(.attentionItem(item.id))
                } label: {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Image(systemName: "doc.on.doc").foregroundStyle(.tint)
                            .accessibilityHidden(true)
                        Text(item.bannerText)
                            .multilineTextAlignment(.leading)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Text("Compare").foregroundStyle(.tint)
                    }
                    .font(.footnote)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .background(.tint.opacity(0.1))
                .accessibilityIdentifier("note.banner")
            }
        }
        .task(id: app.revision) {
            guard let s = app.session else { return }
            let journal = s.store.journal
            let path = self.path
            items = await Task.detached { journal.attention(forPath: path) }.value
        }
    }
}

extension AttentionItem {
    var bannerText: String {
        switch reason {
        case "conflict-copy":
            if detail == "deleted-remotely" { return String(localized: "Deleted elsewhere. Your text was saved in Inbox.") }
            return String(localized: "Merged. Your version of a section was saved as a copy in Inbox.")
        case "delete-skipped":
            return String(localized: "Not deleted: this note changed on GitHub.")
        case "case-clash":
            return String(localized: "Another note has almost the same name, and this device can't hold both side by side.")
        case "unstorable":
            return String(localized: "This note's name is too long for this device. It stays on GitHub.")
        case "too-large":
            return String(localized: "This note is over 1 MiB, too large to open here. It stays on GitHub.")
        case "rejected", "push-failed":
            return String(localized: "This note hasn't reached GitHub yet.")
        default:
            if reason.hasPrefix("blocked:secret") { return String(localized: "Not synced: this note contains what looks like a secret.") }
            if reason.hasPrefix("blocked:too-large") { return String(localized: "Not synced: this note is over 1 MiB.") }
            if reason.hasPrefix("blocked:") { return String(localized: "Not synced: this name or folder can't go to GitHub.") }
            return String(localized: "This note needs a look.")
        }
    }
}

/// Apple Notes–style folder picker for moving an existing note to any folder, Inbox, or the top-level Notes root.
struct MoveNoteSheet: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss

    let currentPath: String
    var noteCount: Int = 1
    let onMove: (String) async -> Void

    @State private var namingFolder = false
    @State private var isMoving = false

    private struct FolderOption: Identifiable {
        var id: String { path.isEmpty ? "__root__" : path }
        var title: String
        var path: String
        var systemImage: String
        var depth: Int
    }

    private var currentFolder: String {
        let f = SearchIndex.folder(of: currentPath)
        return PathPolicy.isInbox(f) ? PathPolicy.inboxFolder : f
    }

    private var destinations: [FolderOption] {
        var out: [FolderOption] = [
            FolderOption(title: String(localized: "Notes"), path: "", systemImage: "note.text", depth: 0),
            FolderOption(title: String(localized: "Inbox"), path: PathPolicy.inboxFolder, systemImage: "tray", depth: 0),
        ]
        func appendNodes(_ nodes: [FolderNode], depth: Int) {
            for node in nodes {
                out.append(FolderOption(title: node.name, path: node.path, systemImage: "folder", depth: depth))
                appendNodes(node.children, depth: depth + 1)
            }
        }
        appendNodes(app.folders, depth: 0)
        return out
    }

    var body: some View {
        NavigationStack {
            List {
                Section("Choose a Folder") {
                    ForEach(destinations) { option in
                        let isCurrent = noteCount == 1 && (PathPolicy.sameLocation(option.path, currentFolder) ||
                            (PathPolicy.isInbox(option.path) && PathPolicy.isInbox(currentFolder)))
                        Button {
                            guard !isCurrent, !isMoving else { return }
                            isMoving = true
                            Task {
                                await onMove(option.path)
                                dismiss()
                            }
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: option.systemImage)
                                    .foregroundStyle(.tint)
                                    .frame(width: 22)
                                Text(option.title)
                                    .foregroundStyle(.primary)
                                Spacer()
                                if isCurrent {
                                    Image(systemName: "checkmark")
                                        .font(.footnote.weight(.bold))
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .padding(.leading, CGFloat(option.depth) * 16)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(isCurrent || isMoving)
                        .accessibilityIdentifier("move.dest.\(option.id)")
                    }
                }
            }
            #if os(iOS)
            .listStyle(.insetGrouped)
            .brainBlackList()
            .navigationBarTitleDisplayMode(.inline)
            #else
            .frame(minWidth: 340, minHeight: 320)
            #endif
            .navigationTitle(noteCount > 1 ? String(localized: "Move \(noteCount) Notes") : String(localized: "Move Note"))
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .accessibilityIdentifier("move.cancel")
                }
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        namingFolder = true
                    } label: {
                        Label("New Folder", systemImage: "folder.badge.plus")
                    }
                    .accessibilityIdentifier("move.newFolder")
                }
            }
            .newFolderPrompt(isPresented: $namingFolder, parent: "")
        }
    }
}

/// Quiet, collapsed-by-default backlinks disclosure anchored beneath the editor whenever other notes link here.
struct BacklinksFooterView: View {
    let mentions: [AppModel.BacklinkItem]
    @Binding var isExpanded: Bool
    let onSelect: (String) -> Void

    private var headerTitle: String {
        if mentions.count == 1 {
            return String(localized: "1 Linked Mention")
        }
        return String(localized: "\(mentions.count) Linked Mentions")
    }

    var body: some View {
        if !mentions.isEmpty {
            VStack(spacing: 0) {
                Divider()
                    .opacity(0.6)

                Button {
                    withAnimation(.snappy(duration: 0.2)) {
                        isExpanded.toggle()
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "chevron.forward")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .rotationEffect(.degrees(isExpanded ? 90 : 0))
                            .frame(width: 12)
                        Text(headerTitle)
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("note.backlinks.toggle")

                if isExpanded {
                    ScrollView {
                        LazyVStack(spacing: 6) {
                            ForEach(mentions) { item in
                                Button {
                                    onSelect(item.source)
                                } label: {
                                    VStack(alignment: .leading, spacing: 3) {
                                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                                            Text(item.title)
                                                .font(.footnote.weight(.semibold))
                                                .foregroundStyle(.primary)
                                                .lineLimit(1)
                                            Spacer(minLength: 4)
                                            if !item.folder.isEmpty {
                                                Text(item.folder + "/")
                                                    .font(.caption2.monospaced())
                                                    .foregroundStyle(.secondary)
                                                    .lineLimit(1)
                                            }
                                        }
                                        if !item.context.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                            Text(Self.highlightedContext(for: item))
                                                .font(.caption)
                                                .lineLimit(1)
                                                .truncationMode(.tail)
                                        }
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 8)
                                    .background(
                                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                                            .fill(Color.primary.opacity(0.05))
                                    )
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityIdentifier("note.backlink.\(item.source)")
                            }
                        }
                        .padding(.horizontal, 14)
                        .padding(.bottom, 10)
                    }
                    .frame(maxHeight: 210)
                    .transition(.opacity.combined(with: .move(edge: .bottom)))
                }
            }
            .accessibilityIdentifier("note.backlinks")
        }
    }

    /// Formats a source line cleanly, replacing raw `[[target|alias]]` marks with readable labels and accenting the matching mention.
    static func highlightedContext(for item: AppModel.BacklinkItem) -> AttributedString {
        let trimmed = item.context.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return AttributedString("") }
        let rawLine = boundedContextWindow(trimmed, around: item.link.name, maxCharacters: 240)
        let links = WikiLinks.parse(rawLine)
        guard !links.isEmpty else {
            var plain = AttributedString(rawLine)
            plain.foregroundColor = .secondary
            return plain
        }
        let bytes = Array(rawLine.utf8)
        var result = AttributedString()
        var cursor = 0
        for link in links {
            let start = max(cursor, min(link.range.lowerBound, bytes.count))
            let end = max(start, min(link.range.upperBound, bytes.count))
            if start > cursor {
                var chunk = AttributedString(String(decoding: bytes[cursor..<start], as: UTF8.self))
                chunk.foregroundColor = .secondary
                result.append(chunk)
            }
            let display: String
            if let alias = link.alias, !alias.isEmpty {
                display = alias
            } else if let last = link.name.split(separator: "/").last, !last.isEmpty {
                display = String(last)
            } else {
                display = link.name
            }
            var linkChunk = AttributedString(display)
            if PathPolicy.sameLocation(link.name, item.link.name) {
                linkChunk.foregroundColor = .accentColor
                linkChunk.font = .caption.weight(.semibold)
            } else {
                linkChunk.foregroundColor = .secondary
            }
            result.append(linkChunk)
            cursor = end
        }
        if cursor < bytes.count {
            var tail = AttributedString(String(decoding: bytes[cursor..<bytes.count], as: UTF8.self))
            tail.foregroundColor = .secondary
            result.append(tail)
        }
        return result
    }

    private static func boundedContextWindow(_ line: String, around linkName: String, maxCharacters: Int) -> String {
        guard line.count > maxCharacters else { return line }
        let needle = "[[\(linkName)"
        guard let hit = line.range(of: needle, options: .caseInsensitive)
                ?? line.range(of: linkName, options: .caseInsensitive) else {
            return String(line.prefix(maxCharacters)) + "…"
        }
        let hitOffset = line.distance(from: line.startIndex, to: hit.lowerBound)
        let half = maxCharacters / 2
        let startOffset = max(0, min(hitOffset - half, line.count - maxCharacters))
        let start = line.index(line.startIndex, offsetBy: startOffset)
        let end = line.index(start, offsetBy: min(maxCharacters, line.count - startOffset))
        var slice = String(line[start..<end])
        if startOffset > 0 { slice = "…" + slice }
        if end < line.endIndex { slice += "…" }
        return slice
    }
}

/// Compact Apple Notes–style Note Info inspector showing word/character/reading-time metrics, dates, repo path, and sync status.
struct NoteInfoInspectorView: View {
    @Environment(\.dismiss) private var dismiss

    let title: String
    let stats: NoteStats
    let created: Date
    let edited: Date
    let path: String?
    let statusBadge: StatusBadge

    private var readingTimeText: String {
        if stats.words == 0 {
            return String(localized: "0 min")
        }
        if stats.words < 200 {
            return String(localized: "< 1 min")
        }
        return String(localized: "\(stats.readingTimeMinutes) min")
    }

    var body: some View {
        #if os(macOS)
        VStack(alignment: .leading, spacing: 14) {
            Text(title)
                .font(.headline)
                .lineLimit(2)

            metricsGrid

            Divider()

            VStack(alignment: .leading, spacing: 8) {
                infoRow(label: String(localized: "Edited"), value: edited.formatted(date: .abbreviated, time: .shortened))
                infoRow(label: String(localized: "Created"), value: created.formatted(date: .abbreviated, time: .shortened))
                if stats.checklistTotal > 0 {
                    infoRow(
                        label: String(localized: "Checklist"),
                        value: String(localized: "\(stats.checklistChecked) of \(stats.checklistTotal) completed")
                    )
                }
                infoRow(
                    label: String(localized: "Path"),
                    value: path ?? String(localized: "Unsaved draft"),
                    monospaced: path != nil
                )
                infoRow(label: String(localized: "Sync Status"), value: statusBadge.title)
            }
        }
        .padding(16)
        .frame(width: 320)
        .accessibilityIdentifier("note.info.view")
        #else
        NavigationStack {
            List {
                Section {
                    metricsGrid
                        .listRowInsets(EdgeInsets(top: 10, leading: 12, bottom: 10, trailing: 12))
                }
                Section {
                    LabeledContent(String(localized: "Edited"), value: edited.formatted(date: .abbreviated, time: .shortened))
                    LabeledContent(String(localized: "Created"), value: created.formatted(date: .abbreviated, time: .shortened))
                    if stats.checklistTotal > 0 {
                        LabeledContent(
                            String(localized: "Checklist"),
                            value: String(localized: "\(stats.checklistChecked) of \(stats.checklistTotal) completed")
                        )
                    }
                    LabeledContent(String(localized: "Path")) {
                        Text(path ?? String(localized: "Unsaved draft"))
                            .font(path != nil ? .footnote.monospaced() : .subheadline)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.trailing)
                            .textSelection(.enabled)
                    }
                    LabeledContent(String(localized: "Sync Status"), value: statusBadge.title)
                }
            }
            .listStyle(.insetGrouped)
            .brainBlackList()
            .navigationTitle("Note Info")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                        .accessibilityIdentifier("note.info.done")
                }
            }
        }
        .accessibilityIdentifier("note.info.view")
        #endif
    }

    private var metricsGrid: some View {
        HStack(spacing: 10) {
            metricTile(value: stats.words.formatted(), label: String(localized: "Words"))
            metricTile(value: stats.characters.formatted(), label: String(localized: "Characters"))
            metricTile(value: readingTimeText, label: String(localized: "Read Time"))
        }
    }

    private func metricTile(value: String, label: String) -> some View {
        VStack(spacing: 3) {
            Text(value)
                .font(.headline.monospacedDigit())
                .foregroundStyle(.primary)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
            Text(label)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 8)
        .padding(.horizontal, 6)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color.primary.opacity(0.06))
        )
    }

    private func infoRow(label: String, value: String, monospaced: Bool = false) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer(minLength: 8)
            Text(value)
                .font(monospaced ? .caption.monospaced() : .caption)
                .foregroundStyle(.primary)
                .multilineTextAlignment(.trailing)
                .textSelection(.enabled)
        }
    }
}

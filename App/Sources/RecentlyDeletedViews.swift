import BrainNotesKit
import SwiftUI

/// Browses notes in `_trash/` read-only so users can restore accidentally deleted notes or empty the trash permanently.
struct RecentlyDeletedListView: View {
    @Environment(AppModel.self) private var app
    @Environment(Router.self) private var router

    @State private var confirmEmpty = false
    @State private var pendingPermanentDelete: NoteStore.TrashedNote?

    var body: some View {
        Group {
            if app.trashedNotes.isEmpty {
                ContentUnavailableView(
                    "No Recently Deleted Notes",
                    systemImage: "trash",
                    description: Text("Deleted notes appear here after syncing to _trash/ in your repo.")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List {
                    Section {
                        ForEach(app.trashedNotes) { item in
                            RouteLink(.trashedNote(item.path), pane: .list, contextRowID: "trash:\(item.path)") {
                                rowContent(for: item)
                            }
                            .accessibilityIdentifier("trash.row.\(item.path)")
                            .swipeActions(edge: .leading, allowsFullSwipe: true) {
                                Button {
                                    Task { await restore(item) }
                                } label: {
                                    Label("Restore", systemImage: "arrow.uturn.backward")
                                }
                                .tint(.accentColor)
                            }
                            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                Button(role: .destructive) {
                                    pendingPermanentDelete = item
                                } label: {
                                    Label("Delete Permanently", systemImage: "trash")
                                }
                            }
                            .contextMenu {
                                Button {
                                    Task { await restore(item) }
                                } label: {
                                    Label("Restore Note", systemImage: "arrow.uturn.backward")
                                }
                                Divider()
                                Button(role: .destructive) {
                                    pendingPermanentDelete = item
                                } label: {
                                    Label("Delete Permanently", systemImage: "trash")
                                }
                            }
                        }
                    } header: {
                        Text("Deleted notes are stored in _trash/ in your GitHub repo until permanently deleted.")
                            .font(.footnote)
                            .textCase(nil)
                    }
                }
                #if os(iOS)
                .listStyle(.insetGrouped)
                .brainBlackList()
                #else
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
                .brainSurface(.list)
                #endif
            }
        }
        .navigationTitle("Recently Deleted")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.large)
        #endif
        .toolbar {
            if !app.trashedNotes.isEmpty {
                ToolbarItem(placement: .trailingAction) {
                    Button(role: .destructive) {
                        confirmEmpty = true
                    } label: {
                        Text("Empty")
                    }
                    .accessibilityIdentifier("trash.empty")
                }
            }
        }
        .alert(
            String(localized: "Delete \(app.trashedNotes.count) notes permanently?"),
            isPresented: $confirmEmpty
        ) {
            Button("Delete Permanently", role: .destructive) {
                Task { await app.emptyTrash(router: router) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This removes them from _trash/ in your GitHub repo and can’t be undone.")
        }
        .alert(
            String(localized: "Delete “\(pendingPermanentDelete?.title ?? "")” permanently?"),
            isPresented: Binding(
                get: { pendingPermanentDelete != nil },
                set: { if !$0 { pendingPermanentDelete = nil } }
            )
        ) {
            if let item = pendingPermanentDelete {
                Button("Delete Permanently", role: .destructive) {
                    pendingPermanentDelete = nil
                    Task { await app.deletePermanentlyFromTrash(path: item.path, router: router) }
                }
            }
            Button("Cancel", role: .cancel) { pendingPermanentDelete = nil }
        } message: {
            Text("This removes the note from _trash/ in your GitHub repo and can’t be undone.")
        }
        .accessibilityIdentifier("trash.list")
    }

    private func rowContent(for item: NoteStore.TrashedNote) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(item.title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.primary)
                .lineLimit(1)
            HStack(spacing: 6) {
                if let deletedAt = item.deletedAt {
                    Text(deletedAt, format: .relative(presentation: .named))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                if !item.snippet.isEmpty {
                    Text(item.snippet)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            Text(item.originalFolder.isEmpty ? String(localized: "Notes") : item.originalFolder)
                .font(.caption2.monospaced())
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .padding(.vertical, 2)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func restore(_ item: NoteStore.TrashedNote) async {
        _ = await app.restoreFromTrash(path: item.path, router: router)
    }
}

/// Read-only preview of a trashed note with Restore and Delete Permanently actions.
struct TrashedNoteDetailView: View {
    @Environment(AppModel.self) private var app
    @Environment(Router.self) private var router

    let path: String
    @State private var text: String?
    @State private var loaded = false
    @State private var confirmDelete = false

    private var item: NoteStore.TrashedNote? {
        app.trashedNotes.first { sameBytes($0.path, path) }
    }

    private var displayTitle: String {
        if let item { return item.title }
        if let text { return NoteText.title(of: text, path: path) }
        return String(localized: "Deleted Note")
    }

    private var originalLocationLabel: String {
        let folder = item?.originalFolder ?? SearchIndex.folder(of: PathPolicy.originalPathFromTrash(path) ?? path)
        return folder.isEmpty ? String(localized: "Notes") : folder
    }

    var body: some View {
        Group {
            if !loaded {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let text {
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        HStack(spacing: 8) {
                            Image(systemName: "trash")
                                .foregroundStyle(.secondary)
                                .accessibilityHidden(true)
                            Text("Deleted note from \(originalLocationLabel). Restore it to edit.")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                            Spacer(minLength: 0)
                        }
                        .padding(12)
                        .background(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .fill(Color.primary.opacity(0.06))
                        )

                        let bodyText = NoteText.split(text).body
                        Text(NoteText.cleanShareText(text).isEmpty ? bodyText : NoteText.cleanShareText(text))
                            .font(.body)
                            .foregroundStyle(.primary)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .paragraphDirection(rightToLeft: NoteText.isRightToLeft(bodyText))
                    }
                    .padding(20)
                }
                .brainSurface(.editor)
            } else {
                ContentUnavailableView(
                    "Note No Longer in Trash",
                    systemImage: "trash.slash",
                    description: Text("It was already restored or permanently deleted.")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .navigationTitle(displayTitle)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            if text != nil {
                ToolbarItemGroup(placement: .trailingAction) {
                    Button {
                        Task {
                            if let restored = await app.restoreFromTrash(path: path, router: router) {
                                if router.usesStack {
                                    router.replaceTop(with: .note(restored))
                                } else {
                                    app.selectSingleNote(restored, router: router)
                                }
                            }
                        }
                    } label: {
                        Label("Restore", systemImage: "arrow.uturn.backward")
                    }
                    .accessibilityIdentifier("trash.detail.restore")

                    Button(role: .destructive) {
                        confirmDelete = true
                    } label: {
                        Label("Delete Permanently", systemImage: "trash")
                    }
                    .accessibilityIdentifier("trash.detail.delete")
                }
            }
        }
        .alert(
            String(localized: "Delete “\(displayTitle)” permanently?"),
            isPresented: $confirmDelete
        ) {
            Button("Delete Permanently", role: .destructive) {
                Task { await app.deletePermanentlyFromTrash(path: path, router: router) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This removes the note from _trash/ in your GitHub repo and can’t be undone.")
        }
        .task(id: path) {
            guard let store = app.session?.store else {
                loaded = true
                return
            }
            let p = path
            text = await Task.detached { (try? store.read(p)) ?? nil }.value
            loaded = true
        }
        .accessibilityIdentifier("trash.detail")
    }
}

import BrainNotesKit
import SwiftUI
#if os(macOS)
import AppKit
#endif

struct RootView: View {
    @Environment(AppModel.self) private var app
    @Environment(Router.self) private var router
    @Environment(\.layoutDirection) private var layoutDirection
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    #endif
    @AppStorage(AppModel.onboardedKey) private var onboarded = false
    @State private var folderDialogs = FolderDialogCenter()

    /// First-run is over when either the view's defaults or the model recorded it.
    private var finishedFirstRun: Bool {
        onboarded || app.defaults.bool(forKey: AppModel.onboardedKey)
    }

    var body: some View {
        @Bindable var app = app
        Group {
            // One branch for the whole flow: it stays the same view from Connect through choosing notes. When the
            // phase reaches `.ready` the notes replace it directly, with no ready screen.
            if app.showsOnboarding {
                OnboardingFlow(start: finishedFirstRun ? .connect : app.options.onboardingStep ?? .welcome)
                    .environment(\.layoutDirection, app.options.hebrew ? .rightToLeft : layoutDirection)
            } else {
                switch app.phase {
                case .loading, .needsSignIn, .needsRepoSelection:
                    ProgressView().controlSize(.large).accessibilityIdentifier("loading")
                case let .failed(message):
                    ContentUnavailableView("Brain Notes can't open", systemImage: "exclamationmark.triangle", description: Text(message))
                case .ready:
                    if let issue = app.repoIssue {
                        RepoIssueView(issue: issue)
                    } else if app.isAwaitingOwnerVerificationAtLaunch {
                        ProgressView().controlSize(.large).accessibilityIdentifier("loading")
                    } else if router.usesStack {
                        StackRoot()
                            #if os(macOS)
                            .overlay {
                                if app.showSignIn || app.webSession.isPresenting { PrivacyCover() }
                            }
                            #endif
                    } else {
                        SplitRoot()
                            #if os(macOS)
                            .overlay {
                                if app.showSignIn || app.webSession.isPresenting { PrivacyCover() }
                            }
                            #endif
                    }
                }
            }
        }
        .progressViewStyle(BrainProgressStyle())
        .folderDialogHost(folderDialogs)
        .sheet(isPresented: $app.showSignIn) {
            SignInView()
                #if os(macOS)
                .frame(minWidth: 460, minHeight: 620)
                #endif
        }
        .sheet(isPresented: $app.isPresentingRepoPicker) {
            #if os(macOS)
            ChooseNotesView()
                .tint(Color("AccentColor"))
                .frame(width: 460)
                .frame(minHeight: 420, maxHeight: 620)
                .sheetPrivacyCover()
            #else
            NavigationStack {
                ChooseNotesView()
            }
            .tint(Color("AccentColor"))
            .sheetPrivacyCover()
            #endif
        }
        .sheet(isPresented: $app.isPresentingQuickSwitcher) {
            QuickSwitcherView()
                .tint(Color("AccentColor"))
                #if os(iOS)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
                .preferredColorScheme(app.appearance.colorScheme)
                #endif
                .sheetPrivacyCover()
        }
        .sheet(item: $app.agentSetupSheet) { setup in
            AgentSetupView(repoSlug: setup.repoSlug)
                .tint(Color("AccentColor"))
                #if os(iOS)
                .presentationDetents([.large])
                .presentationDragIndicator(.visible)
                .preferredColorScheme(app.appearance.colorScheme)
                #else
                .frame(width: 460)
                #endif
                .sheetPrivacyCover()
        }
        .overlay {
            BlackHoleOverlay()
        }
        .overlay(alignment: .bottom) {
            if let notice = app.deepLinkNotice {
                DeepLinkNoticePill(message: notice) {
                    app.dismissDeepLinkNotice()
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 28)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.easeInOut(duration: 0.2), value: app.deepLinkNotice)
        #if os(iOS)
        .onAppear {
            router.setUsesStack(horizontalSizeClass != .regular || app.options.phoneLayout)
        }
        .onChange(of: horizontalSizeClass) { _, sizeClass in
            router.setUsesStack(sizeClass != .regular || app.options.phoneLayout)
        }
        #endif
    }
}

/// Quiet transient floating toast for deep-link status (missing note or copied link).
private struct DeepLinkNoticePill: View {
    let message: String
    var dismiss: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Text(message)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.primary)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .shadow(color: .black.opacity(0.18), radius: 12, y: 4)
        .contentShape(Rectangle())
        .onTapGesture(perform: dismiss)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("deeplink.notice")
    }
}

/// Shown when the previously selected repository is no longer in the user's GitHub App list or was made public.
/// Syncing is stopped; the user can retry (after making a public repository private again) or wipe and pick again.
private struct RepoIssueView: View {
    @Environment(AppModel.self) private var app
    let issue: AppModel.RepoIssue
    @State private var confirmWipe = false

    var body: some View {
        NavigationStack {
            OnboardingPage(id: "repoIssue.view") {
                VStack(spacing: 18) {
                    Image(systemName: symbol)
                        .font(.system(size: 54))
                        .foregroundStyle(.red)
                        .padding(.top, 44)
                        .accessibilityHidden(true)
                    Text(issue.title)
                        .font(.title2.bold())
                        .multilineTextAlignment(.center)
                    Text(issue.message)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("repoIssue.message")
                }
            } bottom: {
                VStack(spacing: 12) {
                    if issue.allowsRetry {
                        Button("Try again") {
                            Task { await app.retryCurrentRepository() }
                        }
                        .buttonStyle(.onboarding(.accent))
                        .accessibilityIdentifier("repoIssue.retry")
                    }
                    if issue.offersSignIn {
                        Button("Sign in to verify") {
                            app.showSignIn = true
                        }
                        .buttonStyle(issue.allowsRetry ? .onboarding(.quiet) : .onboarding(.accent))
                        .accessibilityIdentifier("repoIssue.signIn")
                    } else if !issue.isAccountMismatch {
                        Button(chooseButtonTitle) {
                            Task { await app.changeNotesRepository() }
                        }
                        .buttonStyle(.onboarding(.quiet))
                        .accessibilityIdentifier("repoIssue.chooseNotes")
                    }
                    Button("Sign out and wipe", role: .destructive) {
                        confirmWipe = true
                    }
                    .font(.subheadline)
                    .padding(.top, 4)
                    .accessibilityIdentifier("repoIssue.wipe")
                }
            }
            .alert("Sign out and wipe this device?", isPresented: $confirmWipe) {
                Button("Sign out and wipe", role: .destructive) {
                    Task { await app.signOutAndWipe() }
                }
            } message: {
                Text("This can't be undone.")
            }
        }
        .tint(Color("AccentColor"))
    }

    private var symbol: String {
        switch issue {
        case .publicRepo:
            return "lock.trianglebadge.exclamationmark"
        case .truncated:
            return "exclamationmark.triangle.fill"
        case .unverifiedOwner, .accountCheckFailed, .accountMismatch:
            return "person.crop.circle.badge.exclamationmark"
        case .notListed:
            return "lock.slash"
        }
    }

    private var chooseButtonTitle: LocalizedStringKey {
        if case .publicRepo = issue {
            return "Choose different notes"
        }
        return "Choose your notes"
    }
}

/// iPhone: one column, pushed screens.
private struct StackRoot: View {
    @Environment(Router.self) private var router

    var body: some View {
        @Bindable var router = router
        NavigationStack(path: $router.path) {
            FoldersView()
                // The id gives each route its own screen state: a reused screen would show the previous note.
                .navigationDestination(for: Route.self) { RouteScreen(route: $0).id($0) }
        }
    }
}

/// Mac: sidebar, list, note.
private struct SplitRoot: View {
    @Environment(AppModel.self) private var app
    @Environment(Router.self) private var router

    private var trimmedMacSearch: String {
        app.macSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        @Bindable var app = app
        NavigationSplitView {
            FoldersView()
                .navigationSplitViewColumnWidth(min: 220, ideal: 260, max: 340)
                .brainSurface(.sidebar)
        } content: {
            Group {
                if !trimmedMacSearch.isEmpty {
                    SearchResultsView(query: trimmedMacSearch)
                        .navigationTitle("Search")
                } else if let route = router.content {
                    RouteScreen(route: route).id(route)
                } else {
                    ContentUnavailableView("Choose a folder", systemImage: "folder")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .navigationSplitViewColumnWidth(min: 260, ideal: 320, max: 420)
            .brainSurface(.list)
        } detail: {
            Group {
                if app.selectedNotePaths.count > 1 {
                    ContentUnavailableView(String(localized: "\(app.selectedNotePaths.count) Notes Selected"), systemImage: "doc.on.doc")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .accessibilityIdentifier("detail.multiSelect")
                        #if os(macOS)
                        .toolbar { MacEmptyDetailToolbar() }
                        #endif
                } else if let route = router.detail {
                    RouteScreen(route: route).id(route)
                        #if os(macOS)
                        .modifier(MacDetailToolbarAnchorModifier(needsAnchor: route == .settings || isAttentionDetail(route)))
                        #endif
                } else {
                    ContentUnavailableView("No note selected", systemImage: "note.text")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        #if os(macOS)
                        .toolbar { MacEmptyDetailToolbar() }
                        #endif
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .searchable(text: $app.macSearchQuery, prompt: "Search")
            .brainSurface(.editor)
        }
        .onChange(of: router.content) { _, _ in
            if router.detail == nil {
                app.clearNoteSelection()
            }
        }
    }

    #if os(macOS)
    private func isAttentionDetail(_ route: Route) -> Bool {
        if case .attentionItem = route { return true }
        return false
    }
    #endif
}

#if os(macOS)
/// Disabled Apple Notes–style detail toolbar shown when no single note is open.
/// Keeps the NavigationSplitView content/detail tracking separator active so the middle column's
/// `[New Note | •••]` pill stays permanently anchored to the middle column without shifting on selection.
private struct MacEmptyDetailToolbar: ToolbarContent {
    var body: some ToolbarContent {
        ToolbarItemGroup(placement: .automatic) {
            Button {} label: {
                Label("Undo", systemImage: "arrow.uturn.backward")
            }
            .disabled(true)

            Button {} label: {
                Label("Redo", systemImage: "arrow.uturn.forward")
            }
            .disabled(true)
        }
        ToolbarSpacer(.fixed)
        ToolbarItemGroup(placement: .automatic) {
            Button {} label: {
                Label("Text Style", systemImage: "textformat")
            }
            .disabled(true)

            Button {} label: {
                Label(EditorAction.checklist.label, systemImage: EditorAction.checklist.symbol)
            }
            .disabled(true)

            Button {} label: {
                Label(EditorAction.table.label, systemImage: EditorAction.table.symbol)
            }
            .disabled(true)

            Button {} label: {
                Label("Add Link", systemImage: EditorAction.link.symbol)
            }
            .disabled(true)
        }
        ToolbarSpacer(.fixed)
        ToolbarItemGroup(placement: .trailingAction) {
            Button {} label: {
                Label("Share", systemImage: "square.and.arrow.up")
            }
            .disabled(true)

            Button {} label: {
                Label("More", systemImage: "ellipsis")
            }
            .disabled(true)
        }
    }
}

/// Anchors the detail column toolbar for non-editor detail screens (Settings / Needs Attention detail)
/// so the middle column's `[New Note | •••]` toolbar pill never jumps across the split divider.
private struct MacDetailToolbarAnchorModifier: ViewModifier {
    let needsAnchor: Bool

    func body(content: Content) -> some View {
        if needsAnchor {
            content.toolbar {
                ToolbarItem(placement: .automatic) {
                    Color.clear
                        .frame(width: 1, height: 1)
                        .accessibilityHidden(true)
                }
                .sharedBackgroundVisibility(.hidden)
            }
        } else {
            content
        }
    }
}
#endif

struct RouteScreen: View {
    let route: Route

    var body: some View {
        switch route {
        case .allNotes:
            NoteListView(folder: NoteListView.allNotesToken, title: String(localized: "All Notes"))
        case .rootNotes:
            NoteListView(folder: "", title: String(localized: "Notes"))
        case let .folder(path):
            NoteListView(folder: path, title: PathPolicy.displayName(forFolder: path))
        case .inbox:
            NoteListView(folder: PathPolicy.inboxFolder, title: String(localized: "Inbox"))
        case .trash:
            RecentlyDeletedListView()
        case let .trashedNote(path):
            TrashedNoteDetailView(path: path)
        case let .note(path):
            NoteScreen(path: path)
        case let .compose(folder, _):
            NoteScreen(newNoteIn: folder)
        case .attention:
            AttentionListView()
        case let .attentionItem(id):
            AttentionDetailView(id: id)
        case .settings:
            SettingsView()
        }
    }
}

enum RowSelectionState: Equatable {
    case none
    case activeAccent
    case inactiveNeutral
}

private struct RowSelectionStateKey: EnvironmentKey {
    static let defaultValue: RowSelectionState = .none
}

extension EnvironmentValues {
    var bnRowSelectionState: RowSelectionState {
        get { self[RowSelectionStateKey.self] }
        set { self[RowSelectionStateKey.self] = newValue }
    }
}

#if os(macOS)
/// Tracks which macOS sidebar or note-list row currently owns an open right-click context menu
/// (for rendering Apple Notes' exact inner border) and which sidebar row's hover `•••` menu is open.
@MainActor @Observable
final class MacContextMenuTracker {
    static let shared = MacContextMenuTracker()

    /// Row id whose right-click context menu is currently open.
    private(set) var activeRowID: String?
    /// Sidebar row id whose hover `•••` dropdown menu is currently open (keeps `•••` visible while choosing an item).
    private(set) var activeMoreMenuRowID: String?

    @ObservationIgnored var hoveredSidebarRowID: String?

    private final class WeakView {
        weak var view: NSView?
        init(_ view: NSView) { self.view = view }
    }

    @ObservationIgnored private var anchors: [String: WeakView] = [:]
    @ObservationIgnored private var pendingContextRowID: String?
    @ObservationIgnored private var pendingContextAt: Date?
    @ObservationIgnored private var pendingMoreRowID: String?
    @ObservationIgnored private var pendingMoreAt: Date?
    @ObservationIgnored private var isMenuTracking = false
    @ObservationIgnored private var clearWatchdog: Task<Void, Never>?
    @ObservationIgnored private var eventMonitor: Any?
    @ObservationIgnored private var observers: [any NSObjectProtocol] = []

    private init() {
        eventMonitor = NSEvent.addLocalMonitorForEvents(matching: [.rightMouseDown, .leftMouseDown]) { [weak self] event in
            guard let self else { return event }
            if event.type == .rightMouseDown ||
                (event.type == .leftMouseDown && event.modifierFlags.contains(.control)) {
                self.recordContextClick(event)
            } else if event.type == .leftMouseDown {
                self.recordPrimaryClick()
            }
            return event
        }
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.menuDidBegin() }
        })
        observers.append(center.addObserver(forName: NSMenu.didEndTrackingNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.menuDidEnd() }
        })
    }

    func register(_ view: NSView, for rowID: String) {
        anchors[rowID] = WeakView(view)
    }

    func unregister(_ view: NSView, for rowID: String) {
        if anchors[rowID]?.view === view {
            anchors.removeValue(forKey: rowID)
        }
    }

    #if DEBUG
    func setTestHighlight(contextRowID: String? = nil, moreMenuRowID: String? = nil) {
        activeRowID = contextRowID
        activeMoreMenuRowID = moreMenuRowID
    }
    #endif

    private func recordPrimaryClick() {
        pendingContextRowID = nil
        pendingContextAt = nil
        if let hovered = hoveredSidebarRowID {
            pendingMoreRowID = hovered
            pendingMoreAt = Date()
        } else {
            pendingMoreRowID = nil
            pendingMoreAt = nil
        }
    }

    private func recordContextClick(_ event: NSEvent) {
        pendingMoreRowID = nil
        pendingMoreAt = nil
        guard let window = event.window else { return }
        let windowPoint = event.locationInWindow
        var matched: String?
        var deadKeys: [String] = []
        for (id, holder) in anchors {
            guard let view = holder.view else {
                deadKeys.append(id)
                continue
            }
            guard view.window === window, !view.isHiddenOrHasHiddenAncestor else { continue }
            let local = view.convert(windowPoint, from: nil)
            if view.visibleRect.contains(local) {
                matched = id
                break
            }
        }
        for key in deadKeys { anchors.removeValue(forKey: key) }

        clearWatchdog?.cancel()
        pendingContextRowID = matched
        pendingContextAt = matched != nil ? Date() : nil
        activeRowID = matched
        if let matched {
            clearWatchdog = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(220))
                guard let self, !Task.isCancelled else { return }
                if !self.isMenuTracking, self.activeRowID == matched {
                    self.activeRowID = nil
                    self.pendingContextRowID = nil
                    self.pendingContextAt = nil
                }
            }
        }
    }

    private func menuDidBegin() {
        isMenuTracking = true
        clearWatchdog?.cancel()
        clearWatchdog = nil
        let now = Date()
        if let pending = pendingContextRowID, let at = pendingContextAt, now.timeIntervalSince(at) < 1.0 {
            activeRowID = pending
            activeMoreMenuRowID = nil
        } else if let pendingMore = pendingMoreRowID, let at = pendingMoreAt, now.timeIntervalSince(at) < 1.0 {
            activeMoreMenuRowID = pendingMore
            activeRowID = nil
        }
    }

    private func menuDidEnd() {
        isMenuTracking = false
        clearWatchdog?.cancel()
        clearWatchdog = nil
        activeRowID = nil
        activeMoreMenuRowID = nil
        pendingContextRowID = nil
        pendingContextAt = nil
        pendingMoreRowID = nil
        pendingMoreAt = nil
    }
}

private struct MacContextMenuAnchor: NSViewRepresentable {
    let rowID: String

    final class Coordinator {
        var rowID: String
        init(rowID: String) { self.rowID = rowID }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(rowID: rowID)
    }

    func makeNSView(context: Context) -> NSView {
        let view = NSView(frame: .zero)
        context.coordinator.rowID = rowID
        MacContextMenuTracker.shared.register(view, for: rowID)
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        if context.coordinator.rowID != rowID {
            MacContextMenuTracker.shared.unregister(nsView, for: context.coordinator.rowID)
            context.coordinator.rowID = rowID
        }
        MacContextMenuTracker.shared.register(nsView, for: rowID)
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        MacContextMenuTracker.shared.unregister(nsView, for: coordinator.rowID)
    }
}
#endif

/// Focus-aware continuous rounded pill / card selection matching Apple Notes on macOS,
/// with an exact inner-edge border on right-click context menus.
struct MacSelectionPillModifier: ViewModifier {
    @Environment(\.colorScheme) private var scheme
    let selectionState: RowSelectionState
    let isSidebar: Bool
    var contextRowID: String? = nil
    var inList: Bool = true

    private var cornerRadius: CGFloat { isSidebar ? 8 : 10 }
    private var horizontalPadding: CGFloat { isSidebar ? 8 : 10 }
    private var verticalPadding: CGFloat { isSidebar ? 5 : 6 }

    private var fill: Color {
        switch selectionState {
        case .none:
            return .clear
        case .activeAccent:
            return scheme == .dark
                ? Color(white: 0.32)
                : Color.accentColor
        case .inactiveNeutral:
            return scheme == .dark ? Color.white.opacity(0.12) : Color.black.opacity(0.075)
        }
    }

    private var unselectedInk: Color {
        scheme == .dark ? Color.white : Color.primary
    }

    private var isContextMenuTarget: Bool {
        #if os(macOS)
        guard let contextRowID else { return false }
        return MacContextMenuTracker.shared.activeRowID == contextRowID
        #else
        return false
        #endif
    }

    func body(content: Content) -> some View {
        let base = content
            .environment(\.bnRowSelectionState, selectionState)
            .foregroundStyle(selectionState == .activeAccent ? Color.white : unselectedInk)
            .padding(.horizontal, horizontalPadding)
            .padding(.vertical, verticalPadding)
            .background {
                if selectionState != .none {
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .fill(fill)
                }
            }
            .overlay {
                if isContextMenuTarget {
                    if selectionState == .activeAccent {
                        // Crisp white inner ring inset slightly inside the selected pill, matching Apple Notes.
                        RoundedRectangle(cornerRadius: max(0, cornerRadius - 1.5), style: .continuous)
                            .strokeBorder(Color.white.opacity(0.95), lineWidth: 2)
                            .padding(1.5)
                            .allowsHitTesting(false)
                    } else {
                        // Crisp accent inner ring flush inside the exact pill bounds — zero overhang outside.
                        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                            .strokeBorder(Color.accentColor, lineWidth: 2)
                            .allowsHitTesting(false)
                    }
                }
            }
            #if os(macOS)
            .background {
                if let contextRowID {
                    MacContextMenuAnchor(rowID: contextRowID)
                }
            }
            #endif

        if inList {
            base
                .listRowBackground(Color.clear)
                .listRowSeparator(isSidebar ? .hidden : (selectionState != .none ? .hidden : .visible))
                .listRowInsets(EdgeInsets(
                    top: isSidebar ? 1 : 2,
                    leading: isSidebar ? 4 : 8,
                    bottom: isSidebar ? 1 : 2,
                    trailing: isSidebar ? 8 : 8
                ))
        } else {
            base
        }
    }
}

/// A row that navigates: a `NavigationLink` in the stack, a focus-aware rounded pill button on Mac.
struct RouteLink<Label: View>: View {
    @Environment(AppModel.self) private var app
    @Environment(Router.self) private var router
    let route: Route
    var pane: AppModel.ActivePane = .sidebar
    var contextRowID: String? = nil
    var inList: Bool = true
    @ViewBuilder let label: () -> Label

    init(
        _ route: Route,
        pane: AppModel.ActivePane = .sidebar,
        contextRowID: String? = nil,
        inList: Bool = true,
        @ViewBuilder label: @escaping () -> Label
    ) {
        self.route = route
        self.pane = pane
        self.contextRowID = contextRowID
        self.inList = inList
        self.label = label
    }

    private var isSelected: Bool {
        router.content == route || router.detail == route
    }

    private var selectionState: RowSelectionState {
        guard isSelected else { return .none }
        return app.activePane == pane ? .activeAccent : .inactiveNeutral
    }

    var body: some View {
        if router.usesStack {
            NavigationLink(value: route, label: label)
        } else {
            Button {
                app.activePane = pane
                if pane == .sidebar {
                    app.macSearchQuery = ""
                }
                router.open(route)
            } label: {
                HStack(spacing: 0) {
                    label()
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .modifier(MacSelectionPillModifier(
                selectionState: selectionState,
                isSidebar: pane == .sidebar,
                contextRowID: contextRowID,
                inList: inList
            ))
            // The tint shows the open row; VoiceOver hears it too.
            .accessibilityAddTraits(isSelected ? .isSelected : [])
        }
    }
}

/// Text aligned by its own first strong character, whatever the app's layout direction.
extension View {
    func paragraphDirection(rightToLeft: Bool) -> some View {
        environment(\.layoutDirection, rightToLeft ? .rightToLeft : .leftToRight)
    }
}

extension ToolbarItemPlacement {
    /// Trailing on iPhone, the usual place on Mac.
    static var trailingAction: ToolbarItemPlacement {
        #if os(iOS)
        .topBarTrailing
        #else
        .primaryAction
        #endif
    }
}

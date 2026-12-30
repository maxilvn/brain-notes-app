import BrainNotesKit
import CoreSpotlight
import Observation
import SwiftUI
import os

#if os(iOS)
import UIKit
#else
import AppKit
#endif

/// One line per onboarding step and transition, for finding where a sign-in got stuck. Never a token, a device code,
/// a user code, a login, a repository name or anything from a note: only fixed words and counts, which are the only
/// values marked `.public`.
let onboardingLog = Logger(subsystem: "com.itamargendelman.brainnotes", category: "onboarding")

/// What `AppModel.signedIn` did with a sign-in. A refusal always leaves a visible state as well: the same words in
/// `reSignInError`, or `phase == .failed`. Nothing ends silently.
enum SignInOutcome: Equatable {
    /// Accepted: the next screen (choosing notes, or the notes themselves) is on its way.
    case connected
    /// The person left the sign-in (Cancel, or Use a different account) before it finished: nothing to show.
    case cancelled
    /// Not accepted, with what to tell the person. `differentAccount` is true when signing in with another account
    /// is the way forward (the account does not match the notes on this device).
    case refused(String, differentAccount: Bool)
}

/// App-wide state on the main actor. It owns the account and session, listens to the engine, and keeps the
/// lists' data fresh. All disk work is awaited off the main thread.
@MainActor @Observable
final class AppModel {
    enum Phase: Equatable {
        case loading
        case needsSignIn
        case needsRepoSelection
        case ready
        case failed(String)
    }

    enum ActivePane: Equatable {
        case sidebar
        case list
        case editor
    }

    nonisolated static var accountCheckFailedMessage: String {
        String(localized: "Can't check your GitHub account right now. Try again.")
    }

    nonisolated static func accountMismatchMessage(login: String) -> String {
        String(localized: "Signed in as @\(login), which doesn’t match the account for these notes. Choose Sign out and wipe to switch accounts.")
    }

    /// Plain-language recovery state when the picked repository or GitHub account cannot be verified, is no longer
    /// in the user's GitHub App installation, or was made public on GitHub. Syncing is stopped until resolved or switched.
    enum RepoIssue: Equatable {
        case notListed(slug: String)
        case publicRepo(slug: String)
        case truncated(slug: String)
        case unverifiedOwner(slug: String)
        case accountCheckFailed(unauthorized: Bool)
        case accountMismatch(login: String)

        var title: String {
            switch self {
            case .notListed:
                return String(localized: "Can’t reach these notes")
            case .publicRepo:
                return String(localized: "Private notes only")
            case .truncated:
                return String(localized: "Too many repositories")
            case .unverifiedOwner, .accountCheckFailed:
                return String(localized: "Verify your GitHub account")
            case .accountMismatch:
                return String(localized: "Different GitHub account")
            }
        }

        var message: String {
            switch self {
            case let .notListed(slug):
                return String(localized: "Brain Notes can no longer reach \(slug) on GitHub. Try again or choose your notes again.")
            case .publicRepo:
                return RepoTarget.localizedPublicRepoMessage
            case .truncated:
                return DiscoveryResult.localizedTruncatedMessage
            case let .unverifiedOwner(slug):
                return String(localized: "Sign in to confirm \(slug) belongs to your GitHub account before opening local notes on this device.")
            case let .accountCheckFailed(unauthorized):
                if unauthorized {
                    return String(localized: "GitHub didn’t accept this sign-in. Sign in again or try again to confirm your account.")
                }
                return AppModel.accountCheckFailedMessage
            case let .accountMismatch(login):
                return AppModel.accountMismatchMessage(login: login)
            }
        }

        var allowsRetry: Bool {
            switch self {
            case .notListed, .publicRepo, .truncated, .accountCheckFailed:
                return true
            case .unverifiedOwner, .accountMismatch:
                return false
            }
        }

        var offersSignIn: Bool {
            switch self {
            case .unverifiedOwner, .accountMismatch:
                return true
            case let .accountCheckFailed(unauthorized):
                return unauthorized
            case .notListed, .publicRepo, .truncated:
                return false
            }
        }

        var isAccountMismatch: Bool {
            if case .accountMismatch = self { return true }
            return false
        }

        var hidesLocalNotes: Bool {
            switch self {
            case .unverifiedOwner, .accountCheckFailed, .accountMismatch:
                return true
            case .notListed, .publicRepo, .truncated:
                return false
            }
        }
    }

    enum DiscoveryViewState: Equatable {
        case loading
        case loaded(DiscoveryResult)
        case failed(String)
    }

    static let maxInstallPolls = 60

    /// `@AppStorage` key: the first-run screens are over, so a device with no sign-in starts at Connect.
    /// Set when the notes (or the sample notes) first open, so a kill mid-flow starts at Welcome again. The one other writer
    /// is `signOutAndWipe`, for users who signed in before these screens existed.
    static let onboardedKey = "bn.onboarded"
    /// The user chose the sample notes and has not left them, so the next launch opens them again.
    static let sampleModeKey = "bn.sampleMode"
    /// This install has launched before. `UserDefaults` go when the app is deleted, Keychain items stay, so
    /// a launch without this key and without local data is a new install, and finds no sign-in (audit B2).
    static let installedKey = "bn.installed"
    /// Device-local editor text zoom scale (`0.75...2.50`, default `1.0`). Independent between iPhone and Mac.
    static let editorZoomKey = "bn.editorZoomScale"
    /// Device-local appearance preference on iPhone/iPad (`system`, `light`, `dark`).
    static let appearanceKey = "bn.appearance"
    /// Device-local display preference: show notes marked `hidden: true` (so they can be unhidden). Default off.
    static let showHiddenNotesKey = "bn.showHiddenNotes"
    static let minEditorZoomScale: CGFloat = 0.75
    static let maxEditorZoomScale: CGFloat = 2.50
    static let editorZoomStep: CGFloat = 0.10

    private enum AccessSessionMode: Equatable {
        /// Opened by itself right after a first sign-in (no confirm step), and again by Open GitHub while waiting.
        case initialAfterSignIn
        /// Opened from `ChooseNotesView` (empty selection or picker).
        case chooseNotes(autoSelectSinglePrivate: Bool)
        /// Opened immediately from Settings → "Change notes…" or `RepoIssueView` while keeping current notes intact.
        case switchFromSession(currentRepoId: Int64, expectedUserId: Int64?)
    }

    private struct AccessBaseline: Equatable {
        let installationIds: Set<Int64>
        let repoIds: Set<Int64>
        let isTruncated: Bool
        let hasAllRepositoriesGrant: Bool

        init(_ result: DiscoveryResult) {
            self.installationIds = Set(result.installations.map(\.id))
            self.repoIds = Set(result.repositories.map(\.repoId))
            self.isTruncated = result.isTruncated
            self.hasAllRepositoriesGrant = result.hasAllRepositoriesGrant
        }
    }

    private struct PendingAccessReturn {
        let mode: AccessSessionMode
        let baseline: AccessBaseline?
    }

    private(set) var phase: Phase = .loading
    private(set) var account: BrainAccount?
    private(set) var session: BrainSession?
    private(set) var snapshot = SyncSnapshot()
    /// Short-lived confirmation after edits this device was waiting on have reached GitHub. Central, because the
    /// transition belongs to the sync stream, not to whichever Home toolbar happened to be on screen.
    private(set) var showsSyncedConfirmation = false
    private var syncedConfirmation = SyncedConfirmationState()
    private var syncedConfirmationExpiry: Task<Void, Never>?
    private(set) var isUserPaused = false
    private(set) var discoveryState: DiscoveryViewState = .loading
    private(set) var repoIssue: RepoIssue?
    private(set) var signedInUser: GitHubAccount?
    private(set) var reSignInError: String?
    private(set) var isSelectingRepository = false
    private(set) var isInstallSheetActive = false
    private(set) var isPollingInstallations = false
    private(set) var isAwaitingInitialGitHubGrant = false
    private(set) var isSwitchingRepositories = false
    var isPresentingRepoPicker = false
    var isPresentingQuickSwitcher = false
    var agentSetupSheet: AgentSetupSheet?
    private(set) var awaitingInstallAfterCreate = false
    private(set) var repoSelectionAutoSelect = false
    /// "Use a different account" was chosen: for the rest of this onboarding run the sign-in, access and create-notes
    /// pages open in a private window, so that Safari's GitHub account is not offered again. Reset when a new run
    /// starts (`beginOnboardingRun`), on sign-out, and once notes are chosen.
    private(set) var privateBrowser = false
    /// A GitHub page for the notes (access or create) was opened and has not been followed by a successful look at
    /// the list yet: returning to the app checks the list again.
    private var awaitingAccessReturn = false
    private var activeAccessMode: AccessSessionMode?
    private var activeAccessBaseline: AccessBaseline?
    /// What GitHub granted before a first sign-in opened the access page; Open GitHub reuses it while waiting.
    private var initialGrantBaseline: AccessBaseline?
    /// A first sign-in is between approval and the access page (saving the token, asking GitHub). Cancel can stop it.
    private var firstSignInInFlight = false
    /// Bumped when a first sign-in is cancelled, so the one in flight finds out after each wait and stops.
    private var firstSignInGeneration = 0
    /// An access session ended and its look at the list has not finished yet (kept if the background cancels it).
    private var pendingAccessReturn: PendingAccessReturn?
    private var lastKnownInstallations: [GitHubInstallation]?
    private var sessionOwnerVerifiedThisLaunch = false
    private var accountCheckFailedForNetwork = false
    private(set) var isDeviceOnline = true
    private(set) var folders: [FolderNode] = []
    /// Every folder, `_inbox` too. `folders` is what the home screen lists: no inbox, in any spelling.
    private(set) var folderTree: [FolderNode] = []
    private(set) var rootNotes: [IndexedNote] = []
    private(set) var pinnedNotes: [IndexedNote] = []
    private(set) var trashedNotes: [NoteStore.TrashedNote] = []
    private(set) var inboxCount = 0
    private(set) var statuses: [PathKey: NoteSyncStatus] = [:]
    /// Bumps whenever note lists may have changed; list views reload on it.
    private(set) var revision = 0
    /// The paths from the latest sync change, for an open editor.
    private(set) var changedPaths: [String] = []
    private(set) var changeTick = 0
    private(set) var moved: (from: String, to: String)?
    /// Mac focus tracking and multi-selection state.
    var activePane: ActivePane = .sidebar
    var macSearchQuery = ""
    /// Compact-layout home search text requested by a rendered `#tag` tap (consumed by `FoldersView`).
    var requestedHomeSearchQuery: String?
    /// Mac sidebar disclosure state for nested folders (in-memory per session).
    var expandedSidebarFolders: Set<String> = []
    var selectedNotePaths: Set<String> = []
    var selectionAnchor: String?
    private(set) var activeEditorPath: String?
    private(set) var listPreferences = ListPreferences()
    private var listPreferencesGeneration = 0
    /// Sign in again was requested while data stays browsable.
    var showSignIn = false
    /// Mirrors `BrainNotesApp`'s privacy cover state so modal sheets also cover note metadata/text when unfocused.
    var isPrivacyCovered = false
    /// This session is the sample notes the user chose. A `-BNDemoFixtures` launch is not, unless it says so.
    private(set) var sampleMode = false
    /// Device-local editor typography zoom multiplier (`0.75...2.50`, default `1.0`).
    private(set) var editorZoomScale: CGFloat = 1.0
    /// Device-local appearance mode on iPhone/iPad (`system`, `light`, `dark`).
    private(set) var appearance: AppAppearance = .system
    /// Device-local: include `hidden: true` notes in lists and search, marked, so they can be unhidden.
    private(set) var showHiddenNotes = false
    /// At most one pending validated `brainnotes://page/<path>` or Universal Link waiting for launch/sync readiness.
    private(set) var pendingPageDeepLink: NoteDeepLink?
    /// One resolved backlink mention shown in the collapsible Linked Mentions footer.
    struct BacklinkItem: Identifiable, Equatable, Sendable {
        var id: String { "\(source)::\(link.range.lowerBound)" }
        var source: String
        var title: String
        var folder: String
        var link: WikiLink
        var context: String
    }

    private var backlinkIndex = BacklinkIndex()
    private(set) var backlinkRevision = 0
    private var backlinkBuildTask: Task<Void, Never>?
    private var backlinkIndexedSessionId: ObjectIdentifier?
    private var spotlightTask: Task<Void, Never>?
    private var spotlightTaskID = UUID()
    private var spotlightIndexedRepoId: Int64?
    private var pendingSpotlightRepoId: Int64?
    private(set) var isRebuildingIndex = false
    private(set) var indexRebuildProgress: (done: Int, total: Int)?
    private(set) var indexRebuildNotice: String?
    private(set) var indexRebuildFailed = false
    private var indexRebuildTask: Task<Void, Error>?
    private var indexRebuildTaskID = UUID()
    /// Session-scoped collapsed heading keys per note path (cleared on session drop / repo issue).
    private var noteFoldState: [PathKey: Set<String>] = [:]
    /// Quiet, auto-dismissing bottom toast for deep-link feedback (e.g. missing note or copied link).
    private(set) var deepLinkNotice: String?
    private var waitingForSyncToResolveDeepLink = false
    private var foregroundSyncInFlight = false
    private var deepLinkNoticeTask: Task<Void, Never>?
    private var lastHandledDeepLink: (url: URL, at: Date)?

    /// One reversible sidebar or note-list action for session-scoped Undo/Redo (`⌘Z` / `⇧⌘Z`).
    /// Cleared automatically in `dropSession()` so no deleted note data ever outlives a session.
    struct PinStateRecord: Equatable {
        var path: String
        var wasPinned: Bool
    }

    struct MovePairRecord: Equatable {
        var from: String
        var to: String
    }

    enum NoteActionRecord: Equatable {
        case delete(snapshots: [DeletedNoteSnapshot], placeholders: [String])
        case pin(previousStates: [PinStateRecord], newPinned: Bool)
        case move(pairs: [MovePairRecord])
        case renameFolder(from: String, to: String)
    }

    /// Delete UI: optional cinematic swirl (parked) and/or short Undo offer. Nil when idle.
    private(set) var blackHole: BlackHoleUIState?
    /// Snapshots waiting for the swirl to finish (or for Undo after delete).
    private var blackHoleSnapshots: [DeletedNoteSnapshot] = []
    /// Empty-subfolder placeholder files removed alongside a folder delete so Undo restores them too.
    private var blackHoleDeletedPlaceholders: [String] = []
    private var blackHoleIntensity: BlackHoleIntensity = .light
    private var undoDismissTask: Task<Void, Never>?

    /// Session-scoped note/folder action Undo/Redo history (delete, pin, move, rename folder).
    private(set) var actionUndoStack: [NoteActionRecord] = []
    private(set) var actionRedoStack: [NoteActionRecord] = []
    private var isApplyingActionHistory = false
    private static let maxActionHistoryDepth = 30

    /// Live undo/redo state of the currently open editor (for macOS Edit → Undo / Redo routing).
    private(set) var activeEditorCanUndo = false
    private(set) var activeEditorCanRedo = false
    @ObservationIgnored var activeEditorUndo: (() -> Void)?
    @ObservationIgnored var activeEditorRedo: (() -> Void)?
    @ObservationIgnored private weak var activeEditorBridge: EditorBridge?

    let options: LaunchOptions
    let defaults: UserDefaults
    let webSession: InAppWebSession
    let usesSystemClipboard: Bool
    private let sessions: SessionFactory
    private let log = Logger(subsystem: "com.itamargendelman.brainnotes", category: "app")
    private var listener: Task<Void, Never>?
    private var openVerifyTask: Task<Void, Never>?
    private var openVerifyTaskID = UUID()
    private var installPollTask: Task<Void, Never>?
    private var discoveryTask: Task<Void, Never>?
    private var backgroundCancelTasks: [Task<Void, Never>] = []
    private var monitor: NetworkMonitor?
    private var router: Router?
    private var startedOnce = false
    private var currentPhase: ScenePhase = .active
    @ObservationIgnored private weak var openEditor: NoteEditorModel?
    private final class WeakEditor {
        weak var editor: NoteEditorModel?
        init(_ editor: NoteEditorModel) { self.editor = editor }
    }
    @ObservationIgnored private var openEditors: [WeakEditor] = []

    /// Pure, non-mutating snapshot of mounted editors (pruning runs only in `editorAppeared`/`editorDisappeared`).
    private var liveOpenEditors: [NoteEditorModel] {
        openEditors.compactMap(\.editor)
    }

    func saveAllOpenEditors() async {
        for editor in liveOpenEditors {
            await editor.saveNow(self)
        }
    }

    init(options: LaunchOptions = .current,
         sessions: SessionFactory = .standard,
         defaults: UserDefaults? = nil,
         webSession: InAppWebSession? = nil) {
        self.options = options
        self.sessions = sessions
        self.defaults = defaults ?? Self.launchDefaults(for: options)
        let savedZoom = self.defaults.double(forKey: Self.editorZoomKey)
        self.editorZoomScale = savedZoom > 0 ? Self.clampedEditorZoom(CGFloat(savedZoom)) : 1.0
        self.appearance = self.defaults.string(forKey: Self.appearanceKey).flatMap(AppAppearance.init(rawValue:)) ?? .system
        self.showHiddenNotes = self.defaults.bool(forKey: Self.showHiddenNotesKey)
        self.webSession = webSession ?? (options.demo || !sessions.usesSystemSideEffects ? .inert() : .system())
        self.usesSystemClipboard = !options.demo && sessions.usesSystemSideEffects
        if options.screen == "search" {
            self.macSearchQuery = "books"
        }
    }

    /// A demo launch never touches the real app's settings: its own, empty each time.
    /// A Debug `-BNPreviewRoot` launch uses a different suite, so it does not wipe the shared demo suite.
    private static func launchDefaults(for options: LaunchOptions) -> UserDefaults {
        #if DEBUG
        if options.previewRoot != nil {
            let name = "com.itamargendelman.brainnotes.preview"
            guard let preview = UserDefaults(suiteName: name) else { return .standard }
            preview.removePersistentDomain(forName: name)
            return preview
        }
        #endif
        let name = "com.itamargendelman.brainnotes.demo"
        guard options.demo, let demo = UserDefaults(suiteName: name) else { return .standard }
        demo.removePersistentDomain(forName: name)
        return demo
    }

    /// What `RootView` shows instead of the notes: sign-in (and the wait on GitHub), or choosing notes.
    var showsOnboarding: Bool {
        phase == .needsSignIn || phase == .needsRepoSelection
    }

    /// The Mac privacy cover's "is there note text to hide" (B7-3): the notes are on screen, and neither the sign-in
    /// code sheet nor a GitHub browser sheet is up. Those stay readable while the window is unfocused.
    var showsNoteContentForPrivacyCover: Bool {
        phase == .ready && !showSignIn && !webSession.isPresenting
    }

    /// True during the brief live-launch window before `GET /user` confirms the stored selection's owner.
    var isAwaitingOwnerVerificationAtLaunch: Bool {
        guard let s = session, !s.isDemo, !sampleMode, repoIssue == nil else {
            return false
        }
        return !sessionOwnerVerifiedThisLaunch
    }

    /// Every note the home screen counts.
    var noteCount: Int { folders.reduce(0) { $0 + $1.totalCount } + rootNotes.count + inboxCount }

    /// True when the open session has unsynced edits in its journal outbox.
    var hasUnsyncedEdits: Bool {
        (session?.hasUnsyncedEdits ?? false) || snapshot.unsynced > 0
    }

    var isDemoSignIn: Bool {
        options.demo || session?.isDemo == true
    }

    func deviceFlow() -> DeviceFlow? {
        if let s = session, !s.isDemo {
            return s.deviceFlow()
        }
        return account?.deviceFlow()
    }

    /// A new sign-in run from the Connect screen: shared browser again, and last run's refusal off the screen.
    func beginOnboardingRun() {
        privateBrowser = false
        reSignInError = nil
    }

    /// "Use a different account" turns the private window on for the rest of this run.
    func usePrivateBrowser(_ on: Bool) {
        privateBrowser = on
    }

    /// Who the approved sign-in belongs to (`GET /user`), with nothing saved: the pair stays in memory until the
    /// person confirms. Returns the latest pair too, in case a refresh rotated it while asking.
    func verifyCandidate(_ pair: TokenPair) async throws -> (account: GitHubAccount, pair: TokenPair) {
        guard let acct = account else { throw GitHubError.unauthorized }
        return try await acct.verifyCandidateToken(pair)
    }

    // MARK: start

    func start(router: Router) async {
        guard !startedOnce else { return }
        startedOnce = true
        self.router = router
        // Before anything reads the Keychain. A demo launch never touches it.
        if !options.demo { forgetTokensOfAnEarlierInstall() }
        if options.demo {
            await startDemoLaunch()
        } else if defaults.bool(forKey: Self.sampleModeKey), !sessions.tokensExist() {
            await resumeSampleNotes()
        } else {
            // Tokens win over a stray flag, for good: it must not come back after a later wipe.
            defaults.removeObject(forKey: Self.sampleModeKey)
            await startLive()
        }
    }

    /// What the first launch of an install does about tokens already in the Keychain.
    enum InstallCheck: Equatable {
        /// Not the first launch: the check was made before.
        case nothing
        /// A new install: whatever the Keychain holds was left by a copy of the app that was deleted.
        case clearTokens
        /// The first launch of a version with this check, on a device that used the app before: an update,
        /// which must never sign anyone out.
        case keepTokens
    }

    static func installCheck(launchedBefore: Bool, localDataExists: Bool) -> InstallCheck {
        if launchedBefore { return .nothing }
        return localDataExists ? .keepTokens : .clearTokens
    }

    /// iOS keeps Keychain items when the app is deleted, so a reinstall would open signed in and download
    /// every note with no prompt. The first launch of an install clears them, unless the device already has
    /// local data of this app (`Brain/`, or one of its settings): then this is an update, and it keeps them.
    private func forgetTokensOfAnEarlierInstall() {
        guard !defaults.bool(forKey: Self.installedKey) else { return }
        // No folder to look in: keep the tokens, and look again at the next launch.
        guard let base = try? sessions.baseFolder() else { return }
        // `BrainSession.live` and `SelectedRepoStore` keep everything under `Brain/`.
        let brainURL = base.appendingPathComponent("Brain", isDirectory: true)
        let localData = (!LegacyBrainMigration.isSymbolicLink(brainURL) && FileManager.default.fileExists(atPath: brainURL.path))
            || defaults.object(forKey: Self.onboardedKey) != nil
            || defaults.object(forKey: Self.sampleModeKey) != nil
        if Self.installCheck(launchedBefore: false, localDataExists: localData) == .clearTokens {
            sessions.clearTokens()
            let indexer = sessions.spotlight
            Task { await indexer.wipeAll() }
        }
        defaults.set(true, forKey: Self.installedKey)
    }

    /// For the screen walk tests: their own demo session, away from the host app's.
    func start(session: BrainSession, router: Router) async {
        startedOnce = true
        self.router = router
        self.session = session
        self.sessionOwnerVerifiedThisLaunch = true
        listen(to: session)
        await reloadLists()
        snapshot = await session.engine.snapshot
        phase = .ready
        await tryOpenPendingPageDeepLink(allowWaitingForInFlightSync: false)
    }

    private func startLive() async {
        do {
            let base = try sessions.baseFolder()
            await Task.detached(priority: .userInitiated) {
                LegacyBrainMigration.cleanUpLegacyFolders(baseFolder: base)
            }.value

            let acct = try sessions.account(base)
            account = acct
            reSignInError = nil
            let stored: SelectedRepo?
            do {
                stored = try acct.selectionStore.load()
            } catch {
                // Unreadable or corrupt selection JSON on disk: discard it and wipe orphaned Brain/<id>/ folders.
                acct.selectionStore.clear()
                stored = nil
            }
            if stored == nil {
                do {
                    try await wipeUnboundBrainFolder(baseFolder: base)
                } catch {
                    log.error("orphan brain wipe failed at launch")
                    phase = .failed(Self.repoSwitchWipeFailedMessage)
                    return
                }
                await cancelAndWipeSpotlight(repoId: nil)
            }
            startNetworkMonitor()
            guard acct.hasTokens else {
                signedInUser = nil
                clearPendingPageDeepLink()
                await cancelAndWipeSpotlight(repoId: nil)
                phase = .needsSignIn
                return
            }
            guard let stored else {
                clearPendingPageDeepLink()
                await beginRepoSelection(autoSelectSinglePrivate: false)
                return
            }
            if let uid = stored.userId, let login = stored.userLogin {
                signedInUser = GitHubAccount(id: uid, login: login)
            } else {
                signedInUser = nil
            }
            let s = try sessions.live(acct, stored)
            session = s
            sessionOwnerVerifiedThisLaunch = false
            accountCheckFailedForNetwork = false
            repoIssue = nil
            clearLoadedNoteLists()
            listen(to: s)
            phase = .ready
            launchRepairAndVerify(session: s, stored: stored, account: acct)
        } catch {
            phase = .failed(String(localized: "Could not open the local data."))
            log.error("session open failed")
        }
    }

    private func startNetworkMonitor() {
        guard sessions.usesSystemSideEffects else { return }
        monitor = NetworkMonitor { [weak self] online in
            Task { @MainActor [weak self] in
                await self?.setOnline(online)
            }
        }
    }

    func setOnline(_ online: Bool) async {
        isDeviceOnline = online
        guard let s = session else {
            snapshot.state = online ? .idle : .offline
            return
        }
        if !online {
            await s.engine.setOnline(false)
            return
        }
        if s.isDemo {
            await s.engine.setOnline(true)
            return
        }
        guard sessionOwnerVerifiedThisLaunch, repoIssue == nil else {
            await s.engine.stop()
            await s.engine.setOnline(true)
            if accountCheckFailedForNetwork, currentPhase != .background {
                await retryCurrentRepository()
            }
            return
        }
        await s.engine.setOnline(true)
    }

    /// Runs local launch repair off the main thread, then verifies the signed-in account via `GET /user` and the
    /// installation via `/user/installations` before showing local notes or starting sync.
    private func launchRepairAndVerify(session s: BrainSession, stored: SelectedRepo, account acct: BrainAccount) {
        openVerifyTask?.cancel()
        let taskID = UUID()
        openVerifyTaskID = taskID
        let task = Task { @MainActor [weak self] in
            defer {
                if self?.openVerifyTaskID == taskID {
                    self?.openVerifyTask = nil
                }
            }
            let repairTask = Task.detached(priority: .userInitiated) {
                try Task.checkCancellation()
                do {
                    _ = try s.store.reconcile()
                } catch is CancellationError {
                    throw CancellationError()
                } catch {}
                try Task.checkCancellation()
                try s.store.repairIndexIfNeeded()
                try Task.checkCancellation()
                _ = try? s.store.ensureEmptyFoldersHavePlaceholders()
            }
            await withTaskCancellationHandler {
                _ = try? await repairTask.value
            } onCancel: {
                repairTask.cancel()
            }
            guard !Task.isCancelled, let self, self.session === s else { return }

            let user: GitHubAccount
            do {
                user = try await acct.discoveryClient().authenticatedUser()
            } catch is CancellationError {
                return
            } catch GitHubError.unauthorized {
                guard !Task.isCancelled, self.session === s else { return }
                self.sessionOwnerVerifiedThisLaunch = false
                self.accountCheckFailedForNetwork = false
                await s.engine.stop()
                self.clearLoadedNoteLists()
                self.repoIssue = stored.hasVerifiedOwner
                    ? .accountCheckFailed(unauthorized: true)
                    : .unverifiedOwner(slug: stored.slug)
                self.clearPendingPageDeepLink()
                await self.cancelAndWipeSpotlight(repoId: s.repo.repoId)
                return
            } catch {
                guard !Task.isCancelled, self.session === s else { return }
                self.sessionOwnerVerifiedThisLaunch = false
                self.accountCheckFailedForNetwork = true
                await s.engine.stop()
                self.clearLoadedNoteLists()
                self.repoIssue = stored.hasVerifiedOwner
                    ? .accountCheckFailed(unauthorized: false)
                    : .unverifiedOwner(slug: stored.slug)
                self.clearPendingPageDeepLink()
                return
            }

            guard !Task.isCancelled, self.session === s else { return }
            self.accountCheckFailedForNetwork = false
            if let expectedId = stored.userId, user.id != expectedId {
                self.sessionOwnerVerifiedThisLaunch = false
                await s.engine.stop()
                self.clearLoadedNoteLists()
                self.repoIssue = .accountMismatch(login: user.login)
                self.clearPendingPageDeepLink()
                await self.cancelAndWipeSpotlight(repoId: s.repo.repoId)
                return
            }

            do {
                let candidate = try stored.withAccount(user)
                let verified = try await acct.discoveryClient().verifySelection(candidate)
                guard !Task.isCancelled, self.session === s else { return }
                let activeSession = try await self.applyVerifiedSelection(verified, to: s, account: acct)
                guard !Task.isCancelled, self.session === activeSession else { return }
                self.signedInUser = user
                self.sessionOwnerVerifiedThisLaunch = true
                self.repoIssue = nil
                await self.reloadLists()
                // Open immediately if the linked note is already in the local index; otherwise piggyback on the
                // already-scheduled startup foreground sync below (never starting an extra fetch for a link).
                await self.tryOpenPendingPageDeepLink(allowWaitingForInFlightSync: !activeSession.isUserPaused && self.isDeviceOnline)
                await activeSession.engine.start()
                guard !Task.isCancelled, self.session === activeSession else { return }
                await self.reloadLists()
                await self.tryOpenPendingPageDeepLink(allowWaitingForInFlightSync: false)
                if activeSession.hasUnsyncedEdits {
                    self.syncImmediatelyIfReady()
                }
            } catch is CancellationError {
                return
            } catch SelectionVerificationError.notListed {
                guard !Task.isCancelled, self.session === s else { return }
                await s.engine.stop()
                if !stored.hasVerifiedOwner {
                    self.clearLoadedNoteLists()
                } else {
                    self.signedInUser = user
                    self.sessionOwnerVerifiedThisLaunch = true
                    await self.reloadLists()
                }
                self.repoIssue = .notListed(slug: stored.slug)
                self.clearPendingPageDeepLink()
            } catch SelectionVerificationError.publicRepo {
                guard !Task.isCancelled, self.session === s else { return }
                await s.engine.stop()
                if !stored.hasVerifiedOwner {
                    self.clearLoadedNoteLists()
                } else {
                    self.signedInUser = user
                    self.sessionOwnerVerifiedThisLaunch = true
                    await self.reloadLists()
                }
                self.repoIssue = .publicRepo(slug: stored.slug)
                self.clearPendingPageDeepLink()
            } catch SelectionVerificationError.truncated {
                guard !Task.isCancelled, self.session === s else { return }
                await s.engine.stop()
                if !stored.hasVerifiedOwner {
                    self.clearLoadedNoteLists()
                } else {
                    self.signedInUser = user
                    self.sessionOwnerVerifiedThisLaunch = true
                    await self.reloadLists()
                }
                self.repoIssue = .truncated(slug: stored.slug)
                self.clearPendingPageDeepLink()
            } catch {
                guard !Task.isCancelled, self.session === s else { return }
                if !stored.hasVerifiedOwner {
                    await s.engine.stop()
                    self.clearLoadedNoteLists()
                    self.repoIssue = .unverifiedOwner(slug: stored.slug)
                    self.clearPendingPageDeepLink()
                } else {
                    self.signedInUser = user
                    self.sessionOwnerVerifiedThisLaunch = true
                    await self.reloadLists()
                    await self.tryOpenPendingPageDeepLink(allowWaitingForInFlightSync: !s.isUserPaused && self.isDeviceOnline)
                    await s.engine.start()
                    guard !Task.isCancelled, self.session === s else { return }
                    await self.reloadLists()
                    await self.tryOpenPendingPageDeepLink(allowWaitingForInFlightSync: false)
                    if s.hasUnsyncedEdits {
                        self.syncImmediatelyIfReady()
                    }
                }
            }
        }
        openVerifyTask = task
    }

    /// Updates `s` in place when `verified` names the same `repoId`, `owner`, and `name` (avoiding opening a second
    /// `NoteStore` over the same SQLite files). If a rebuild is ever needed, stops the engine, waits until idle, and
    /// closes the old store's databases before opening the new session.
    private func applyVerifiedSelection(
        _ verified: SelectedRepo,
        to s: BrainSession,
        account acct: BrainAccount
    ) async throws -> BrainSession {
        if verified.repoId == s.repo.repoId,
           verified.owner.utf8.elementsEqual(s.repo.owner.utf8),
           verified.name.utf8.elementsEqual(s.repo.name.utf8) {
            try s.updateVerifiedSelection(verified)
            await s.engine.markSelectionVerified()
            return s
        }
        await s.engine.stop()
        await s.engine.waitUntilIdle()
        s.store.close()
        try acct.selectionStore.save(verified)
        let rebuilt = try sessions.live(acct, verified)
        await rebuilt.engine.markSelectionVerified()
        session = rebuilt
        listen(to: rebuilt)
        return rebuilt
    }

    private func clearLoadedNoteLists() {
        isPresentingQuickSwitcher = false
        noteFoldState = [:]
        backlinkBuildTask?.cancel()
        backlinkBuildTask = nil
        backlinkIndex = BacklinkIndex()
        backlinkIndexedSessionId = nil
        backlinkRevision += 1
        folders = []
        folderTree = []
        rootNotes = []
        pinnedNotes = []
        trashedNotes = []
        inboxCount = 0
        statuses = [:]
        selectedNotePaths = []
        selectionAnchor = nil
        revision += 1
    }

    /// Opens a demo session: fake GitHub in process, no transport, no Keychain, its own folder.
    private func openDemoSession() async -> Bool {
        do {
            let s = try await sessions.demo(try sessions.baseFolder())
            session = s
            listen(to: s)
            await reloadLists()
            snapshot = await s.engine.snapshot
            return true
        } catch {
            phase = .failed(String(localized: "Could not load the demo notes."))
            return false
        }
    }

    /// `-BNDemoFixtures`, `BN_DEMO=1` or an onboarding `-BNScreen`.
    private func startDemoLaunch() async {
        guard await openDemoSession(), let s = session else { return }
        switch options.onboardingStep {
        case nil where options.opensSampleNotes:
            // `-BNScreen sample` (or the older `ready`): the sample notes, open, as after Try with Sample Notes.
            sampleMode = true
            phase = .ready
            await tryOpenPendingPageDeepLink(allowWaitingForInFlightSync: false)
        case nil:
            phase = .ready
            router?.applyDeepLink(options: options, attention: await s.store.openAttention())
            await tryOpenPendingPageDeepLink(allowWaitingForInFlightSync: false)
        case .chooseNotes?:
            signedInUser = GitHubAccount(id: 1, login: "alex")
            discoveryState = .loaded(Self.demoDiscoveryResult)
            clearPendingPageDeepLink()
            phase = .needsRepoSelection
        case _?:
            clearPendingPageDeepLink()
            phase = .needsSignIn
        }
    }

    private static var demoDiscoveryResult: DiscoveryResult {
        let priv = try? DiscoveredRepo(
            installationId: 1, repoId: 1, owner: "alex", name: "brain", defaultBranch: "main", isPrivate: true
        )
        let pub = try? DiscoveredRepo(
            installationId: 1, repoId: 2, owner: "alex", name: "public-blog", defaultBranch: "main", isPrivate: false
        )
        return DiscoveryResult(installationsCount: 1, repositories: [priv, pub].compactMap { $0 })
    }

    /// Cancels the listener first, so nothing from this session reaches the model after this call. What the model
    /// holds of the session's notes goes too, the delete's Undo above all: its snapshots are the deleted notes' text,
    /// and an Undo left on screen after Sign out and wipe would write them into the next session's fresh folder.
    private func dropSession() {
        listener?.cancel()
        listener = nil
        openVerifyTask?.cancel()
        openVerifyTask = nil
        indexRebuildTask?.cancel()
        indexRebuildTask = nil
        indexRebuildTaskID = UUID()
        isRebuildingIndex = false
        indexRebuildProgress = nil
        indexRebuildNotice = nil
        indexRebuildFailed = false
        installPollTask?.cancel()
        installPollTask = nil
        discoveryTask?.cancel()
        discoveryTask = nil
        isInstallSheetActive = false
        isPollingInstallations = false
        isAwaitingInitialGitHubGrant = false
        isSwitchingRepositories = false
        isPresentingRepoPicker = false
        isPresentingQuickSwitcher = false
        agentSetupSheet = nil
        activeAccessMode = nil
        activeAccessBaseline = nil
        initialGrantBaseline = nil
        pendingAccessReturn = nil
        webSession.cancel()
        monitor = nil
        router?.reset()
        session = nil
        isUserPaused = false
        sessionOwnerVerifiedThisLaunch = false
        accountCheckFailedForNetwork = false
        folders = []
        folderTree = []
        rootNotes = []
        pinnedNotes = []
        trashedNotes = []
        inboxCount = 0
        statuses = [:]
        snapshot = SyncSnapshot()
        resetSyncedConfirmation()
        changedPaths = []
        moved = nil
        undoDismissTask?.cancel()
        undoDismissTask = nil
        blackHole = nil
        blackHoleSnapshots = []
        blackHoleDeletedPlaceholders = []
        actionUndoStack = []
        actionRedoStack = []
        isApplyingActionHistory = false
        activeEditorBridge = nil
        activeEditorCanUndo = false
        activeEditorCanRedo = false
        activeEditorUndo = nil
        activeEditorRedo = nil
        openEditor = nil
        openEditors = []
        activeEditorPath = nil
        selectedNotePaths = []
        selectionAnchor = nil
        macSearchQuery = ""
        expandedSidebarFolders = []
        listPreferences = ListPreferences()
        listPreferencesGeneration += 1
        activePane = .sidebar
        backlinkBuildTask?.cancel()
        backlinkBuildTask = nil
        backlinkIndex = BacklinkIndex()
        backlinkIndexedSessionId = nil
        backlinkRevision += 1
        spotlightTask?.cancel()
        spotlightTask = nil
        spotlightTaskID = UUID()
        spotlightIndexedRepoId = nil
        noteFoldState = [:]
        clearPendingPageDeepLink()
        dismissDeepLinkNotice()
    }

    // MARK: sample notes

    /// Try with Sample Notes. Any live data waiting in `Brain/` is left untouched on disk so it comes back when
    /// sample mode ends.
    func startSampleNotes() async {
        // A second tap finds the phase already moved on.
        guard phase == .needsSignIn else { return }
        sampleMode = true
        phase = .loading
        let waiting = session
        dropSession()
        await waiting?.engine.stop()
        guard await openDemoSession() else {
            sampleMode = false
            return
        }
        defaults.set(true, forKey: Self.sampleModeKey)
        // Straight into the sample notes, with no ready screen in between. First run is over.
        defaults.set(true, forKey: Self.onboardedKey)
        phase = .ready
    }

    /// A later launch of someone who chose the sample notes: straight to them, freshly made.
    private func resumeSampleNotes() async {
        guard await openDemoSession() else {
            // Never stuck here: the next launch offers Connect again.
            defaults.removeObject(forKey: Self.sampleModeKey)
            return
        }
        sampleMode = true
        phase = .ready
        await tryOpenPendingPageDeepLink(allowWaitingForInFlightSync: false)
    }

    /// Connect GitHub from Settings: the sample notes, and anything typed in them, are deleted, then the
    /// live flow opens as at any launch. Ends in `.needsSignIn`, since sample mode implies no tokens.
    func leaveSampleNotes() async {
        guard sampleMode else { return }
        let sample = session
        let previousSpotlight = spotlightTask
        phase = .loading
        dropSession()
        sampleMode = false
        if let sample {
            await sample.engine.stop()
            await sample.engine.waitUntilIdle()
            do {
                try await sample.signOutAndWipe()
            } catch {
                log.error("sample wipe failed")
            }
        }
        if let base = try? sessions.baseFolder() {
            try? LegacyBrainMigration.wipeFolderNoFollow(BrainSession.demoFolder(in: base))
        }
        await cancelAndWipeSpotlight(repoId: nil, after: previousSpotlight)
        // Last: a kill before this point just reopens the sample notes, which starts clean.
        defaults.removeObject(forKey: Self.sampleModeKey)
        if options.demo {
            // A demo launch stays away from the Keychain and GitHub, whatever is tapped.
            if await openDemoSession() { phase = .needsSignIn }
        } else {
            await startLive()
        }
    }

    // MARK: discovery, installation browser, and repo selection

    /// Returns the single private repository eligible for auto-connect after a GitHub grant, or `nil` when zero
    /// or multiple repositories are granted, any public repository is listed, the installation list is truncated,
    /// or the installation grants access to "All repositories".
    static func singleAutoConnectableRepo(in result: DiscoveryResult) -> DiscoveredRepo? {
        guard !result.isTruncated,
              !result.hasAllRepositoriesGrant,
              result.repositories.count == 1,
              result.privateRepositories.count == 1 else {
            return nil
        }
        return result.privateRepositories[0]
    }

    func beginRepoSelection(autoSelectSinglePrivate: Bool) async {
        clearPendingPageDeepLink()
        repoSelectionAutoSelect = autoSelectSinglePrivate
        installPollTask?.cancel()
        installPollTask = nil
        isInstallSheetActive = false
        isPollingInstallations = false
        isAwaitingInitialGitHubGrant = false
        awaitingInstallAfterCreate = false
        activeAccessMode = nil
        activeAccessBaseline = nil
        pendingAccessReturn = nil
        discoveryState = .loading
        phase = .needsRepoSelection
        await refreshDiscovery(autoSelectSinglePrivate: autoSelectSinglePrivate)
    }

    func refreshDiscovery(autoSelectSinglePrivate: Bool) async {
        if options.demo {
            signedInUser = GitHubAccount(id: 1, login: "alex")
            discoveryState = .loaded(Self.demoDiscoveryResult)
            return
        }
        guard let acct = account else {
            phase = .needsSignIn
            return
        }
        discoveryTask?.cancel()
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            self.discoveryState = .loading
            do {
                // BN-01: Fetch and expose `@login` on the choose-notes screen BEFORE listing or auto-selecting any repository.
                let user = try await acct.discoveryClient().authenticatedUser()
                try Task.checkCancellation()
                guard self.phase == .needsRepoSelection || self.isPresentingRepoPicker else { return }
                if let s = self.session, let expectedUserId = s.selection?.userId, user.id != expectedUserId {
                    self.isPresentingRepoPicker = false
                    self.isSwitchingRepositories = false
                    self.sessionOwnerVerifiedThisLaunch = false
                    await s.engine.stop()
                    self.clearLoadedNoteLists()
                    self.repoIssue = .accountMismatch(login: user.login)
                    await self.cancelAndWipeSpotlight(repoId: s.repo.repoId)
                    return
                }
                self.signedInUser = user
                await Task.yield()

                let result = try await acct.discoveryClient().listAccessibleRepositories()
                try Task.checkCancellation()
                guard self.phase == .needsRepoSelection || self.isPresentingRepoPicker else { return }
                self.lastKnownInstallations = result.installations
                self.discoveryState = .loaded(result)
                self.logDiscovery(result)
                if !result.repositories.isEmpty, self.awaitingAccessReturn {
                    // They granted access on GitHub and came back with the page still open: close it.
                    self.awaitingAccessReturn = false
                    self.webSession.cancel()
                }
                await Task.yield()

                if autoSelectSinglePrivate,
                   self.signedInUser != nil,
                   let single = Self.singleAutoConnectableRepo(in: result) {
                    await self.selectRepository(single, fromSettingsSwitch: self.session != nil)
                }
            } catch GitHubError.unauthorized {
                guard !Task.isCancelled else { return }
                onboardingLog.error("discovery failed: unauthorized")
                if self.session == nil {
                    self.signedInUser = nil
                }
                self.discoveryState = .failed(String(localized: "GitHub didn’t accept this sign-in. Sign out and connect again."))
            } catch {
                guard !Task.isCancelled else { return }
                onboardingLog.error("discovery failed: could not reach GitHub")
                self.discoveryState = .failed(String(localized: "Couldn’t reach GitHub to load your notes list. Check your connection and try again."))
            }
        }
        discoveryTask = task
        await task.value
        if discoveryTask == task {
            discoveryTask = nil
        }
    }

    func retryDiscovery() async {
        await refreshDiscovery(autoSelectSinglePrivate: false)
    }

    /// What the list of notes on GitHub held: counts only.
    private func logDiscovery(_ result: DiscoveryResult) {
        let installs = result.installationsCount
        let repos = result.repositories.count
        let privateRepos = result.privateRepositories.count
        onboardingLog.info("discovery result: installations \(installs, privacy: .public), repositories \(repos, privacy: .public), private \(privateRepos, privacy: .public)")
        if repos == 0 {
            onboardingLog.info("access step shown: no notes granted yet")
        }
    }

    private func preferredAccessURL(account acct: BrainAccount) throws -> URL {
        let preferredLogin = signedInUser?.login ?? session?.selection?.userLogin
        let preferredId = session?.selection?.installationId
        if case let .loaded(existing) = discoveryState, !existing.installations.isEmpty {
            return try acct.config.accessManagementURL(
                installations: existing.installations,
                preferredInstallationId: preferredId,
                preferredAccountLogin: preferredLogin
            )
        }
        if let known = lastKnownInstallations {
            return try acct.config.accessManagementURL(
                installations: known,
                preferredInstallationId: preferredId,
                preferredAccountLogin: preferredLogin
            )
        }
        if let sel = session?.selection {
            let isOrg: Bool
            if let login = preferredLogin {
                isOrg = sel.owner.lowercased() != login.lowercased()
            } else {
                isOrg = false
            }
            return try acct.config.configureInstallationURL(
                installationId: sel.installationId,
                accountLogin: sel.owner,
                isOrganization: isOrg
            )
        }
        return try acct.config.installAppURL()
    }

    /// Opens GitHub's `installations/new` (first install) or the installation's configure page (`settings/installations/<id>`)
    /// in `ASWebAuthenticationSession`, checks the granted list immediately and every 3 seconds, and rechecks when the
    /// browser closes or the app returns to the foreground.
    func openGitHubAppInstall() {
        if isAwaitingInitialGitHubGrant {
            reopenGitHubForInitialGrant()
            return
        }
        guard !options.demo, let acct = account else { return }
        guard let url = try? preferredAccessURL(account: acct) else {
            discoveryState = .failed(String(localized: "This app build has an invalid GitHub App address."))
            return
        }
        let existingBaseline: AccessBaseline?
        let skipImmediate: Bool
        if case let .loaded(existing) = discoveryState {
            existingBaseline = AccessBaseline(existing)
            skipImmediate = false
        } else {
            existingBaseline = nil
            skipImmediate = false
        }
        let mode: AccessSessionMode
        if let s = session {
            mode = .switchFromSession(currentRepoId: s.repo.repoId, expectedUserId: s.selection?.userId)
        } else {
            mode = .chooseNotes(autoSelectSinglePrivate: repoSelectionAutoSelect)
        }
        startAccessSession(url: url, mode: mode, initialBaseline: existingBaseline, skipImmediateCheck: skipImmediate)
    }

    private func startAccessSession(
        url: URL,
        mode: AccessSessionMode,
        initialBaseline: AccessBaseline?,
        skipImmediateCheck: Bool
    ) {
        guard !options.demo, let acct = account else { return }
        awaitingInstallAfterCreate = false
        awaitingAccessReturn = true
        activeAccessMode = mode
        activeAccessBaseline = initialBaseline
        installPollTask?.cancel()
        isInstallSheetActive = true
        isPollingInstallations = true
        pendingAccessReturn = nil
        if case .switchFromSession = mode {
            // An open picker sheet stays up under the browser (closing it while the browser presents can stop the
            // browser from appearing on iPhone); the return from GitHub decides whether it stays.
            isSwitchingRepositories = true
        }
        onboardingLog.info("browser opened for access page, private window: \(self.privateBrowser, privacy: .public)")

        webSession.open(url, ephemeral: privateBrowser) { [weak self] callbackURL in
            guard let self else { return }
            onboardingLog.info("browser closed on access page")
            if let callbackURL, !Self.isValidSetupCallbackURL(callbackURL) {
                self.stopAccessPollingFlags()
                self.activeAccessMode = nil
                self.activeAccessBaseline = nil
                if case .initialAfterSignIn = mode {
                    self.isAwaitingInitialGitHubGrant = false
                    self.phase = .needsRepoSelection
                } else if case .switchFromSession = mode {
                    self.isSwitchingRepositories = false
                }
                return
            }
            self.completeAccessSession(callbackURL: callbackURL)
        }

        startAccessPollLoop(account: acct, mode: mode, skipImmediateCheck: skipImmediateCheck)
    }

    private func stopAccessPollingFlags(cancelPollTask: Bool = true) {
        isInstallSheetActive = false
        if cancelPollTask {
            installPollTask?.cancel()
        }
        installPollTask = nil
        isPollingInstallations = false
        awaitingAccessReturn = false
    }

    private func isModeStillRelevant(_ mode: AccessSessionMode) -> Bool {
        switch mode {
        case .initialAfterSignIn:
            return isAwaitingInitialGitHubGrant
        case .chooseNotes:
            return phase == .needsRepoSelection || isPresentingRepoPicker
        case .switchFromSession:
            return isSwitchingRepositories || isPresentingRepoPicker
        }
    }

    private func startAccessPollLoop(account acct: BrainAccount, mode: AccessSessionMode, skipImmediateCheck: Bool) {
        installPollTask?.cancel()
        isPollingInstallations = true
        let interval = sessions.installPollInterval

        installPollTask = Task { @MainActor [weak self] in
            guard let self else { return }
            var baselineKnownBeforePolls = self.activeAccessBaseline != nil

            if !skipImmediateCheck {
                do {
                    guard self.isModeStillRelevant(mode) else { return }
                    let user = try await acct.discoveryClient().authenticatedUser()
                    guard !Task.isCancelled, self.isModeStillRelevant(mode) else { return }
                    if case let .switchFromSession(_, expectedUserId) = mode,
                       let expectedUserId,
                       user.id != expectedUserId {
                        self.stopAccessPollingFlags()
                        self.isSwitchingRepositories = false
                        self.isPresentingRepoPicker = false
                        self.activeAccessMode = nil
                        self.activeAccessBaseline = nil
                        self.webSession.cancel()
                        if let s = self.session {
                            self.sessionOwnerVerifiedThisLaunch = false
                            await s.engine.stop()
                            self.clearLoadedNoteLists()
                            self.repoIssue = .accountMismatch(login: user.login)
                            await self.cancelAndWipeSpotlight(repoId: s.repo.repoId)
                        }
                        return
                    }
                    self.signedInUser = user

                    let immediateResult = try await acct.discoveryClient().listAccessibleRepositories()
                    guard !Task.isCancelled, self.isModeStillRelevant(mode) else { return }
                    self.lastKnownInstallations = immediateResult.installations
                    self.discoveryState = .loaded(immediateResult)
                    let current = AccessBaseline(immediateResult)
                    if let prev = self.activeAccessBaseline, current != prev {
                        self.stopAccessPollingFlags(cancelPollTask: false)
                        self.activeAccessMode = nil
                        self.activeAccessBaseline = nil
                        self.webSession.cancel()
                        let returnTask = Task<Void, Never> { @MainActor [weak self] in
                            guard let self else { return }
                            await self.applyAccessReturn(
                                result: immediateResult,
                                user: user,
                                mode: mode,
                                didChange: true,
                                baselineKnown: true
                            )
                        }
                        self.discoveryTask?.cancel()
                        self.discoveryTask = returnTask
                        await returnTask.value
                        if self.discoveryTask == returnTask {
                            self.discoveryTask = nil
                        }
                        return
                    } else if self.activeAccessBaseline == nil {
                        self.activeAccessBaseline = current
                        baselineKnownBeforePolls = true
                    }
                } catch is CancellationError {
                    return
                } catch {
                    // Leave discoveryState and activeAccessBaseline unchanged so polling will not auto-pick without baseline.
                }
            }

            for _ in 0..<Self.maxInstallPolls {
                do {
                    try await Task.sleep(for: interval)
                } catch {
                    return
                }
                guard !Task.isCancelled, self.isModeStillRelevant(mode) else { return }
                let user: GitHubAccount
                let result: DiscoveryResult
                do {
                    user = try await acct.discoveryClient().authenticatedUser()
                    guard !Task.isCancelled, self.isModeStillRelevant(mode) else { return }
                    if case let .switchFromSession(_, expectedUserId) = mode,
                       let expectedUserId,
                       user.id != expectedUserId {
                        self.stopAccessPollingFlags(cancelPollTask: false)
                        self.isSwitchingRepositories = false
                        self.isPresentingRepoPicker = false
                        self.activeAccessMode = nil
                        self.activeAccessBaseline = nil
                        self.webSession.cancel()
                        if let s = self.session {
                            self.sessionOwnerVerifiedThisLaunch = false
                            await s.engine.stop()
                            self.clearLoadedNoteLists()
                            self.repoIssue = .accountMismatch(login: user.login)
                            await self.cancelAndWipeSpotlight(repoId: s.repo.repoId)
                        }
                        return
                    }
                    self.signedInUser = user
                    result = try await acct.discoveryClient().listAccessibleRepositories()
                } catch is CancellationError {
                    return
                } catch {
                    continue
                }
                guard !Task.isCancelled, self.isModeStillRelevant(mode) else { return }
                self.lastKnownInstallations = result.installations
                self.discoveryState = .loaded(result)

                let current = AccessBaseline(result)
                if let knownBaseline = self.activeAccessBaseline {
                    if current != knownBaseline {
                        self.stopAccessPollingFlags(cancelPollTask: false)
                        self.activeAccessMode = nil
                        self.activeAccessBaseline = nil
                        self.webSession.cancel()
                        let returnTask = Task<Void, Never> { @MainActor [weak self] in
                            guard let self else { return }
                            await self.applyAccessReturn(
                                result: result,
                                user: user,
                                mode: mode,
                                didChange: true,
                                baselineKnown: baselineKnownBeforePolls
                            )
                        }
                        self.discoveryTask?.cancel()
                        self.discoveryTask = returnTask
                        await returnTask.value
                        if self.discoveryTask == returnTask {
                            self.discoveryTask = nil
                        }
                        return
                    }
                } else {
                    // Initial baseline fetch failed (e.g. opened from .failed while offline): record baseline now
                    // and never auto-pick without a known pre-install baseline.
                    self.activeAccessBaseline = current
                    self.repoSelectionAutoSelect = false
                    if case .chooseNotes = mode, !result.repositories.isEmpty {
                        self.stopAccessPollingFlags(cancelPollTask: false)
                        self.activeAccessMode = nil
                        self.activeAccessBaseline = nil
                        self.webSession.cancel()
                        return
                    }
                }
            }
            self.installPollTask = nil
            self.isPollingInstallations = false
        }
    }

    /// The browser closed, a `brainnotes://setup` return came in, or the app came forward with the browser gone. Runs
    /// once per access session: a second signal for the same session (the browser's close and the app's return to the
    /// foreground both arrive on a Mac) is ignored, so it can't cancel the first look and leave the screen waiting.
    ///
    /// A `brainnotes://setup` URL is only a cue to look again: any local app or page can open a custom scheme, so it
    /// proves nothing. It closes the browser and runs the same recheck (GET /user, then the grant list) with the same
    /// change gating as a browser close or a return to the foreground; it never counts as confirmation by itself.
    private func completeAccessSession(callbackURL: URL?) {
        guard let mode = activeAccessMode else { return }
        let pending = PendingAccessReturn(mode: mode, baseline: activeAccessBaseline)
        stopAccessPollingFlags()
        activeAccessMode = nil
        activeAccessBaseline = nil
        pendingAccessReturn = pending
        if callbackURL != nil {
            webSession.cancel()
        }
        Task { @MainActor [weak self] in
            await self?.finishAccessSession(pending)
        }
    }

    /// Back in front with no browser on screen: finish the access session, or the look at the list that going to the
    /// background cancelled. Returns false when neither is waiting.
    private func resumeAccessReturnOnForeground() -> Bool {
        if activeAccessMode != nil {
            completeAccessSession(callbackURL: nil)
            return true
        }
        if let pending = pendingAccessReturn {
            if discoveryTask == nil {
                Task { @MainActor [weak self] in await self?.finishAccessSession(pending) }
            }
            return true
        }
        return false
    }

    private func finishAccessSession(_ pending: PendingAccessReturn) async {
        await finishAccessSession(mode: pending.mode, baseline: pending.baseline)
    }

    private func finishAccessSession(
        mode: AccessSessionMode,
        baseline: AccessBaseline?
    ) async {
        guard let acct = account else {
            isAwaitingInitialGitHubGrant = false
            isSwitchingRepositories = false
            phase = .needsSignIn
            return
        }
        discoveryTask?.cancel()
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            let user: GitHubAccount
            do {
                // Always recheck the signed-in user; never trust any installation_id query parameter in callbackURL.
                user = try await acct.discoveryClient().authenticatedUser()
                try Task.checkCancellation()
            } catch is CancellationError {
                return
            } catch GitHubError.unauthorized {
                switch mode {
                case .initialAfterSignIn:
                    self.isAwaitingInitialGitHubGrant = false
                    self.signedInUser = nil
                    self.discoveryState = .failed(String(localized: "GitHub didn’t accept this sign-in. Sign out and connect again."))
                    self.phase = .needsRepoSelection
                case .chooseNotes:
                    if self.session == nil { self.signedInUser = nil }
                    self.discoveryState = .failed(String(localized: "GitHub didn’t accept this sign-in. Sign out and connect again."))
                case .switchFromSession:
                    self.isSwitchingRepositories = false
                    if let s = self.session {
                        self.sessionOwnerVerifiedThisLaunch = false
                        self.accountCheckFailedForNetwork = false
                        await s.engine.stop()
                        self.clearLoadedNoteLists()
                        self.repoIssue = (s.selection?.hasVerifiedOwner == false)
                            ? .unverifiedOwner(slug: s.repo.slug)
                            : .accountCheckFailed(unauthorized: true)
                        await self.cancelAndWipeSpotlight(repoId: s.repo.repoId)
                    }
                }
                return
            } catch {
                switch mode {
                case .initialAfterSignIn:
                    self.isAwaitingInitialGitHubGrant = false
                    self.discoveryState = .failed(String(localized: "Couldn’t reach GitHub to load your notes list. Check your connection and try again."))
                    self.phase = .needsRepoSelection
                case .chooseNotes:
                    self.discoveryState = .failed(String(localized: "Couldn’t reach GitHub to load your notes list. Check your connection and try again."))
                case .switchFromSession:
                    // Transient error after closing configure sheet: keep current session and local notes untouched.
                    self.isSwitchingRepositories = false
                }
                return
            }

            if case let .switchFromSession(_, expectedUserId) = mode,
               let expectedUserId,
               user.id != expectedUserId {
                self.isSwitchingRepositories = false
                self.isPresentingRepoPicker = false
                if let s = self.session {
                    self.sessionOwnerVerifiedThisLaunch = false
                    await s.engine.stop()
                    self.clearLoadedNoteLists()
                    self.repoIssue = .accountMismatch(login: user.login)
                    await self.cancelAndWipeSpotlight(repoId: s.repo.repoId)
                }
                return
            }
            self.signedInUser = user

            let result: DiscoveryResult
            do {
                result = try await acct.discoveryClient().listAccessibleRepositories()
                try Task.checkCancellation()
            } catch is CancellationError {
                return
            } catch GitHubError.unauthorized {
                switch mode {
                case .initialAfterSignIn:
                    self.isAwaitingInitialGitHubGrant = false
                    self.signedInUser = nil
                    self.discoveryState = .failed(String(localized: "GitHub didn’t accept this sign-in. Sign out and connect again."))
                    self.phase = .needsRepoSelection
                case .chooseNotes:
                    if self.session == nil { self.signedInUser = nil }
                    self.discoveryState = .failed(String(localized: "GitHub didn’t accept this sign-in. Sign out and connect again."))
                case .switchFromSession:
                    self.isSwitchingRepositories = false
                }
                return
            } catch {
                switch mode {
                case .initialAfterSignIn:
                    self.isAwaitingInitialGitHubGrant = false
                    self.discoveryState = .failed(String(localized: "Couldn’t reach GitHub to load your notes list. Check your connection and try again."))
                    self.phase = .needsRepoSelection
                case .chooseNotes:
                    self.discoveryState = .failed(String(localized: "Couldn’t reach GitHub to load your notes list. Check your connection and try again."))
                case .switchFromSession:
                    self.isSwitchingRepositories = false
                }
                return
            }

            self.lastKnownInstallations = result.installations
            self.discoveryState = .loaded(result)
            self.logDiscovery(result)
            let didChange = baseline.map { AccessBaseline(result) != $0 } ?? false
            await self.applyAccessReturn(
                result: result,
                user: user,
                mode: mode,
                didChange: didChange,
                baselineKnown: baseline != nil
            )
        }
        discoveryTask = task
        await task.value
        if discoveryTask == task {
            discoveryTask = nil
        }
        // Going to the background cancels this look; the next return to the foreground runs it again.
        if !task.isCancelled {
            pendingAccessReturn = nil
        }
    }

    private func applyAccessReturn(
        result: DiscoveryResult,
        user: GitHubAccount,
        mode: AccessSessionMode,
        didChange: Bool,
        baselineKnown: Bool
    ) async {
        if case .initialAfterSignIn = mode, !isAwaitingInitialGitHubGrant { return }
        signedInUser = user
        switch mode {
        case .initialAfterSignIn:
            isAwaitingInitialGitHubGrant = false
            initialGrantBaseline = nil
            // Auto-connect only when the GitHub grant actually changed from a known baseline; a cancelled sheet,
            // failed browser launch, or spoofed `brainnotes://setup` lands on the picker for explicit confirmation.
            if let single = Self.singleAutoConnectableRepo(in: result), didChange, baselineKnown {
                await selectRepository(single, fromSettingsSwitch: false)
                if phase != .ready {
                    repoSelectionAutoSelect = false
                    phase = .needsRepoSelection
                }
            } else {
                // Unchanged grant, multiple private repos, "All repositories", public repos, 0 repos, or truncated list:
                // show the picker (plus "Create a new private brain"), and allow auto-connect if the user
                // reopens GitHub during initial onboarding and narrows the grant to a single private repo.
                repoSelectionAutoSelect = true
                phase = .needsRepoSelection
            }

        case let .chooseNotes(autoSelectSinglePrivate):
            guard autoSelectSinglePrivate else { return }
            guard baselineKnown else {
                repoSelectionAutoSelect = false
                return
            }
            // Auto-connect only when the grant changed while GitHub was open; a setup URL alone never stands in for that.
            if let single = Self.singleAutoConnectableRepo(in: result), didChange {
                await selectRepository(single, fromSettingsSwitch: session != nil)
            }

        case let .switchFromSession(currentRepoId, _):
            isSwitchingRepositories = false
            if let single = Self.singleAutoConnectableRepo(in: result),
               single.repoId == currentRepoId,
               repoIssue != nil {
                isPresentingRepoPicker = false
                await retryCurrentRepository()
            } else if !isPresentingRepoPicker,
                      let single = Self.singleAutoConnectableRepo(in: result),
                      single.repoId != currentRepoId,
                      didChange,
                      baselineKnown,
                      !hasUnsyncedEdits {
                await selectRepository(single, fromSettingsSwitch: true)
            } else if !isPresentingRepoPicker,
                      (result.repositories.isEmpty || Self.singleAutoConnectableRepo(in: result)?.repoId == currentRepoId),
                      !didChange {
                isPresentingRepoPicker = false
            } else {
                // Keep the picker sheet visible with the freshly loaded repository list so the user
                // explicitly chooses which repository to sync (and confirms if local edits are unsynced).
                repoSelectionAutoSelect = false
                isPresentingRepoPicker = true
            }
        }
    }

    func cancelRepoSwitch() {
        stopAccessPollingFlags()
        discoveryTask?.cancel()
        discoveryTask = nil
        isSwitchingRepositories = false
        isPresentingRepoPicker = false
        isPresentingQuickSwitcher = false
        awaitingInstallAfterCreate = false
        activeAccessMode = nil
        activeAccessBaseline = nil
        pendingAccessReturn = nil
        webSession.cancel()
    }

    /// Guidance flow for creating a new private notes repository on GitHub without asking for extra account-wide
    /// permissions: opens GitHub's pre-filled "New repository" page (`visibility=private`) in the in-app browser,
    /// then guides the user to the "Choose notes on GitHub" step.
    func openCreateBrain() {
        isInstallSheetActive = false
        awaitingInstallAfterCreate = true
        guard !options.demo else { return }
        awaitingAccessReturn = true
        onboardingLog.info("browser opened for create notes page, private window: \(self.privateBrowser, privacy: .public)")
        webSession.open(AppConfig.createBrainURL, ephemeral: privateBrowser) { [weak self] _ in
            // Back from GitHub's "new repository" page: straight to the access step, which carries the hint.
            guard let self else { return }
            onboardingLog.info("browser closed on create notes page")
            if self.phase == .needsRepoSelection || self.isPresentingRepoPicker {
                Task { @MainActor [weak self] in await self?.retryDiscovery() }
            }
        }
    }

    static func isValidSetupCallbackURL(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == InAppWebSession.callbackScheme,
              url.host?.lowercased() == "setup",
              url.user == nil,
              url.password == nil,
              url.port == nil,
              url.fragment == nil,
              url.path.isEmpty || url.path == "/" else {
            return false
        }
        return true
    }

    /// Handles incoming URLs from custom URL schemes (`brainnotes://setup`, `brainnotes://page/<path>`) and
    /// zero-knowledge Universal Links (`https://brain-notes-app.vercel.app/open#<path>`).
    ///
    /// - `brainnotes://setup` is accepted ONLY while an access/configure sheet is active, and then only as a cue to recheck.
    /// - Note deep links are validated strictly by `NoteDeepLink.parse` and open an already-synced note in the open repo
    ///   (or hold a single pending link until launch/sync readiness, dropping it on onboarding or repo switch). They never trigger a
    ///   GitHub fetch and never create, edit, or delete a note.
    func handleOpenURL(_ url: URL) {
        if isInstallSheetActive,
           (isAwaitingInitialGitHubGrant || phase == .needsRepoSelection || isSwitchingRepositories || isPresentingRepoPicker),
           Self.isValidSetupCallbackURL(url) {
            completeAccessSession(callbackURL: url)
            return
        }
        enqueueNoteDeepLink(from: url)
    }

    /// Handles Apple Universal Links delivered via `NSUserActivityTypeBrowsingWeb` on iOS and macOS.
    /// Accepts only `https://` URLs validated by `NoteDeepLink.parse` (never triggers `brainnotes://setup`).
    func handleUserActivity(_ activity: NSUserActivity) {
        guard activity.activityType == NSUserActivityTypeBrowsingWeb,
              let url = activity.webpageURL,
              url.scheme?.lowercased() == NoteDeepLink.universalLinkScheme else {
            return
        }
        pendingSpotlightRepoId = nil
        enqueueNoteDeepLink(from: url)
    }

    /// Handles tapping a Brain Notes search result in macOS/iOS Spotlight (`CSSearchableItemActionType`).
    /// Reuses the exact same owner-verification and launch-readiness gate as Universal Links.
    func handleSpotlightActivity(_ activity: NSUserActivity) {
        guard activity.activityType == CSSearchableItemActionType,
              let id = activity.userInfo?[CSSearchableItemActivityIdentifier] as? String,
              let parsed = SpotlightIdentifiers.parseItemIdentifier(id) else {
            return
        }
        handleSpotlightItem(repoId: parsed.repoId, path: parsed.path)
    }

    func handleSpotlightItem(repoId: Int64, path: String) {
        if sampleMode || session?.isDemo == true {
            clearPendingPageDeepLink()
            return
        }
        if showsOnboarding || showSignIn || isPresentingRepoPicker || isSwitchingRepositories || isInstallSheetActive || webSession.isPresenting {
            clearPendingPageDeepLink()
            return
        }
        if case .failed = phase {
            clearPendingPageDeepLink()
            return
        }
        if repoIssue != nil {
            clearPendingPageDeepLink()
            return
        }
        if let current = session, current.repo.repoId != repoId {
            // Stale Spotlight item from another repository: ignore safely and remove that stale domain.
            let indexer = sessions.spotlight
            Task { await indexer.wipeRepo(repoId: repoId) }
            return
        }
        guard let url = NoteDeepLink.url(forPath: path),
              let link = NoteDeepLink.parse(url) else { return }
        pendingSpotlightRepoId = repoId
        pendingPageDeepLink = link
        waitingForSyncToResolveDeepLink = false
        Task { @MainActor [weak self] in
            await self?.tryOpenPendingPageDeepLink(allowWaitingForInFlightSync: true)
        }
    }

    var canPresentQuickSwitcher: Bool {
        phase == .ready
            && session != nil
            && repoIssue == nil
            && !isAwaitingOwnerVerificationAtLaunch
            && !showSignIn
            && !isPresentingRepoPicker
            && !showsOnboarding
    }

    func presentQuickSwitcher() {
        guard canPresentQuickSwitcher else { return }
        isPresentingQuickSwitcher = true
    }

    func openNoteFromQuickSwitcher(path: String, router: Router) async {
        isPresentingQuickSwitcher = false
        guard canPresentQuickSwitcher,
              PathPolicy.isVisible(path),
              !FolderPlaceholder.isPlaceholder(path) else { return }
        await openResolvedDeepLinkNote(path, router: router)
    }

    private func enqueueNoteDeepLink(from url: URL) {
        guard let link = NoteDeepLink.parse(url) else { return }
        let now = Date()
        if let previous = lastHandledDeepLink,
           previous.url == url,
           now.timeIntervalSince(previous.at) < 0.5 {
            return
        }
        lastHandledDeepLink = (url, now)
        if showsOnboarding || showSignIn || isPresentingRepoPicker || isSwitchingRepositories || isInstallSheetActive || webSession.isPresenting {
            clearPendingPageDeepLink()
            return
        }
        if case .failed = phase {
            clearPendingPageDeepLink()
            return
        }
        if repoIssue != nil {
            clearPendingPageDeepLink()
            return
        }
        pendingSpotlightRepoId = nil
        pendingPageDeepLink = link
        waitingForSyncToResolveDeepLink = false
        Task { @MainActor [weak self] in
            await self?.tryOpenPendingPageDeepLink(allowWaitingForInFlightSync: true)
        }
    }

    private var canConsumePageDeepLink: Bool {
        guard phase == .ready,
              let s = session,
              router != nil,
              repoIssue == nil,
              !showSignIn,
              !isPresentingRepoPicker,
              !isSwitchingRepositories,
              !isInstallSheetActive,
              !webSession.isPresenting else {
            return false
        }
        return s.isDemo || sessionOwnerVerifiedThisLaunch
    }

    func clearPendingPageDeepLink() {
        pendingPageDeepLink = nil
        pendingSpotlightRepoId = nil
        waitingForSyncToResolveDeepLink = false
        lastHandledDeepLink = nil
    }

    func dismissDeepLinkNotice() {
        deepLinkNoticeTask?.cancel()
        deepLinkNoticeTask = nil
        deepLinkNotice = nil
    }

    private func showDeepLinkNotice(_ message: String) {
        deepLinkNoticeTask?.cancel()
        deepLinkNotice = message
        deepLinkNoticeTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled, let self else { return }
            self.deepLinkNotice = nil
            self.deepLinkNoticeTask = nil
        }
    }

    /// Resolves and opens `pendingPageDeepLink` when the app has a verified ready repo.
    /// Never initiates a GitHub fetch; if an already-scheduled startup/foreground sync is running and the note is not
    /// yet in the local index, waits for that sync to settle before showing the quiet not-found message.
    private func tryOpenPendingPageDeepLink(allowWaitingForInFlightSync: Bool) async {
        guard let link = pendingPageDeepLink, canConsumePageDeepLink, let s = session, let router else { return }
        if let expectedRepoId = pendingSpotlightRepoId, s.repo.repoId != expectedRepoId {
            clearPendingPageDeepLink()
            let indexer = sessions.spotlight
            Task { await indexer.wipeRepo(repoId: expectedRepoId) }
            return
        }
        let paths = await s.store.index.allPaths()
        guard session === s, pendingPageDeepLink == link, canConsumePageDeepLink else { return }
        if let resolved = link.resolve(in: paths) {
            clearPendingPageDeepLink()
            await openResolvedDeepLinkNote(resolved, router: router)
            return
        }
        let syncAlreadyInFlight = !s.isDemo
            && isDeviceOnline
            && !isUserPaused
            && (snapshot.state.isBusy || openVerifyTask != nil || foregroundSyncInFlight)
        if allowWaitingForInFlightSync && syncAlreadyInFlight {
            waitingForSyncToResolveDeepLink = true
            return
        }
        clearPendingPageDeepLink()
        showDeepLinkNotice(String(localized: "That note isn’t in this repo"))
    }

    private func openResolvedDeepLinkNote(_ resolvedPath: String, router: Router) async {
        await saveAllOpenEditors()
        let folder = SearchIndex.folder(of: resolvedPath)
        let parentRoute: Route
        if folder.isEmpty {
            parentRoute = .rootNotes
        } else if PathPolicy.isInbox(folder) {
            parentRoute = .inbox
        } else {
            parentRoute = .folder(folder)
        }

        if router.usesStack {
            if router.path.last != .note(resolvedPath) {
                router.path = [parentRoute, .note(resolvedPath)]
            }
        } else {
            macSearchQuery = ""
            if !folder.isEmpty, !PathPolicy.isInbox(folder) {
                let parts = folder.split(separator: "/").map(String.init)
                var prefix = ""
                for part in parts.dropLast() {
                    prefix = prefix.isEmpty ? part : (prefix + "/" + part)
                    expandedSidebarFolders.insert(prefix)
                }
            }
            router.content = parentRoute
            selectSingleNote(resolvedPath, router: router, fromDeepLink: true)
            #if os(macOS)
            if sessions.usesSystemSideEffects {
                NSApp.activate()
                if let win = NSApp.windows.first(where: { $0.isVisible || $0.isMiniaturized }) {
                    if win.isMiniaturized { win.deminiaturize(nil) }
                    win.makeKeyAndOrderFront(nil)
                }
            }
            #endif
        }
    }

    @discardableResult
    func copyNoteLink(for path: String) -> URL? {
        guard let url = NoteDeepLink.universalURL(forPath: path) else { return nil }
        if usesSystemClipboard {
            #if os(iOS)
            UIPasteboard.general.string = url.absoluteString
            #else
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(url.absoluteString, forType: .string)
            #endif
        }
        showDeepLinkNotice(String(localized: "Link copied"))
        return url
    }

    /// Selects a discovered private repository (single-flight), verifies it against `/user` and `/user/installations`
    /// BEFORE wiping any previously open session, persists the owner-bound selection, and starts sync.
    func selectRepository(_ repo: DiscoveredRepo, fromSettingsSwitch: Bool = false) async {
        clearPendingPageDeepLink()
        guard !isSelectingRepository else { return }
        guard repo.isPrivate else {
            discoveryState = .failed(RepoTarget.localizedPublicRepoMessage)
            if fromSettingsSwitch || session != nil {
                isPresentingRepoPicker = true
            }
            return
        }
        if options.demo {
            isPresentingRepoPicker = false
            phase = .ready
            return
        }
        guard let acct = account else {
            phase = .needsSignIn
            return
        }
        isSelectingRepository = true
        defer { isSelectingRepository = false }

        let switchingExisting = fromSettingsSwitch || session != nil
        if let prev = session, prev.repo.repoId == repo.repoId, repoIssue == nil {
            stopAccessPollingFlags()
            isSwitchingRepositories = false
            isPresentingRepoPicker = false
            activeAccessMode = nil
            activeAccessBaseline = nil
            webSession.cancel()
            router?.reset()
            return
        }

        let user: GitHubAccount
        if let previous = session {
            do {
                let fetched = try await acct.discoveryClient().authenticatedUser()
                if let expectedUserId = previous.selection?.userId, fetched.id != expectedUserId {
                    stopAccessPollingFlags()
                    isSwitchingRepositories = false
                    isPresentingRepoPicker = false
                    activeAccessMode = nil
                    activeAccessBaseline = nil
                    webSession.cancel()
                    sessionOwnerVerifiedThisLaunch = false
                    await previous.engine.stop()
                    clearLoadedNoteLists()
                    repoIssue = .accountMismatch(login: fetched.login)
                    await cancelAndWipeSpotlight(repoId: previous.repo.repoId)
                    return
                }
                signedInUser = fetched
                user = fetched
            } catch GitHubError.unauthorized {
                discoveryState = .failed(String(localized: "GitHub didn’t accept this sign-in. Sign out and connect again."))
                isPresentingRepoPicker = true
                return
            } catch {
                discoveryState = .failed(String(localized: "Couldn’t confirm your GitHub account. Check your connection and try again."))
                isPresentingRepoPicker = true
                return
            }
        } else if let knownUser = signedInUser {
            user = knownUser
        } else {
            do {
                let fetched = try await acct.discoveryClient().authenticatedUser()
                signedInUser = fetched
                user = fetched
            } catch GitHubError.unauthorized {
                discoveryState = .failed(String(localized: "GitHub didn’t accept this sign-in. Sign out and connect again."))
                return
            } catch {
                discoveryState = .failed(String(localized: "Couldn’t confirm your GitHub account. Check your connection and try again."))
                return
            }
        }

        guard let selection = try? repo.select(account: user),
              let base = try? sessions.baseFolder() else {
            onboardingLog.error("repository selection failed: could not build selection")
            discoveryState = .failed(String(localized: "That notes repository could not be opened."))
            if switchingExisting { isPresentingRepoPicker = true }
            return
        }

        onboardingLog.info("repository selected")
        stopAccessPollingFlags()
        activeAccessMode = nil
        activeAccessBaseline = nil
        webSession.cancel()

        if let previous = session {
            // Verify the new selection on GitHub BEFORE dropping or wiping the previous repository's local copy.
            let verifiedSelection: SelectedRepo
            do {
                verifiedSelection = try await acct.discoveryClient().verifySelection(selection)
            } catch SelectionVerificationError.publicRepo, RepoTarget.GuardError.publicRepo {
                onboardingLog.error("repository selection failed: public")
                discoveryState = .failed(RepoTarget.localizedPublicRepoMessage)
                isPresentingRepoPicker = true
                return
            } catch SelectionVerificationError.truncated {
                onboardingLog.error("repository selection failed: too many repositories")
                discoveryState = .failed(DiscoveryResult.localizedTruncatedMessage)
                isPresentingRepoPicker = true
                return
            } catch SelectionVerificationError.notListed {
                onboardingLog.error("repository selection failed: not listed")
                discoveryState = .failed(String(localized: "GitHub didn’t list \(repo.slug) under your approved notes. Try choosing it again."))
                isPresentingRepoPicker = true
                return
            } catch {
                onboardingLog.error("repository selection failed: could not verify")
                discoveryState = .failed(String(localized: "Couldn’t open \(repo.slug) right now. Check your connection and try again."))
                isPresentingRepoPicker = true
                return
            }

            await saveAllOpenEditors()
            let previousRepoId = previous.repo.repoId
            let previousSpotlight = spotlightTask
            dropSession()
            await cancelAndWipeSpotlight(repoId: previousRepoId, after: previousSpotlight)
            do {
                try await previous.wipeForRepoSwitch()
            } catch {
                log.error("previous session wipe after verify failed")
                phase = .failed(Self.repoSwitchWipeFailedMessage)
                return
            }

            do {
                try acct.selectionStore.save(verifiedSelection)
                let opened = try sessions.live(acct, verifiedSelection)
                await opened.engine.markSelectionVerified()
                session = opened
                sessionOwnerVerifiedThisLaunch = true
                accountCheckFailedForNetwork = false
                repoIssue = nil
                isPresentingRepoPicker = false
                isSwitchingRepositories = false
                privateBrowser = false
                snapshot = SyncSnapshot()
                snapshot.state = .checking
                listen(to: opened)
                await reloadLists()
                router?.reset()
                phase = .ready
                await opened.engine.start()
            } catch {
                onboardingLog.error("repository selection failed: could not open verified session")
                phase = .failed(String(localized: "Could not open the local data."))
            }
            return
        }

        if (try? acct.selectionStore.load()) == nil {
            acct.selectionStore.clear()
            do {
                try await wipeUnboundBrainFolder(baseFolder: base)
            } catch {
                log.error("orphan brain wipe before select failed")
                discoveryState = .failed(Self.repoSwitchWipeFailedMessage)
                return
            }
            await cancelAndWipeSpotlight(repoId: nil)
        }

        do {
            let opened = try await sessions.openVerified(acct, selection)
            session = opened
            sessionOwnerVerifiedThisLaunch = true
            accountCheckFailedForNetwork = false
            repoIssue = nil
            isPresentingRepoPicker = false
            isSwitchingRepositories = false
            privateBrowser = false
            snapshot = SyncSnapshot()
            snapshot.state = .checking
            listen(to: opened)
            await reloadLists()
            // Straight into the notes; the first sync runs behind them (home list and status show its progress).
            // No ready screen comes after this, so first run ends here.
            defaults.set(true, forKey: Self.onboardedKey)
            onboardingLog.info("notes opened, first sync in the background")
            phase = .ready
            if !fromSettingsSwitch && !opened.isDemo {
                agentSetupSheet = AgentSetupSheet(repoSlug: opened.repo.slug)
            }
            await opened.engine.start()
        } catch SelectionVerificationError.publicRepo, RepoTarget.GuardError.publicRepo {
            onboardingLog.error("repository selection failed: public")
            discoveryState = .failed(RepoTarget.localizedPublicRepoMessage)
        } catch SelectionVerificationError.truncated {
            onboardingLog.error("repository selection failed: too many repositories")
            discoveryState = .failed(DiscoveryResult.localizedTruncatedMessage)
        } catch SelectionVerificationError.notListed {
            onboardingLog.error("repository selection failed: not listed")
            discoveryState = .failed(String(localized: "GitHub didn’t list \(repo.slug) under your approved notes. Try choosing it again."))
        } catch {
            onboardingLog.error("repository selection failed: could not open")
            discoveryState = .failed(String(localized: "Couldn’t open \(repo.slug) right now. Check your connection and try again."))
        }
    }

    // MARK: engine events

    private func updateSyncedConfirmation(with snapshot: SyncSnapshot) {
        let wasVisible = syncedConfirmation.isVisible
        syncedConfirmation.update(with: snapshot)
        if syncedConfirmation.isVisible {
            showsSyncedConfirmation = true
            guard !wasVisible else { return }
            syncedConfirmationExpiry?.cancel()
            syncedConfirmationExpiry = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(4))
                guard !Task.isCancelled, let self else { return }
                expireSyncedConfirmation()
            }
        } else {
            showsSyncedConfirmation = false
            syncedConfirmationExpiry?.cancel()
            syncedConfirmationExpiry = nil
        }
    }

    private func expireSyncedConfirmation() {
        syncedConfirmation.expire()
        showsSyncedConfirmation = false
        syncedConfirmationExpiry = nil
    }

    private func resetSyncedConfirmation() {
        syncedConfirmation = SyncedConfirmationState()
        showsSyncedConfirmation = false
        syncedConfirmationExpiry?.cancel()
        syncedConfirmationExpiry = nil
    }

    private func listen(to s: BrainSession) {
        isUserPaused = s.isUserPaused
        listener?.cancel()
        listener = Task { [weak self] in
            for await event in s.engine.events {
                // A cancelled stream still hands over what it had buffered, and those events belong to a
                // session that is gone.
                guard !Task.isCancelled, let self, self.session === s else { return }
                switch event {
                case let .snapshot(snap):
                    self.snapshot = snap
                    self.updateSyncedConfirmation(with: snap)
                    if case .paused(.user) = snap.state {
                        self.isUserPaused = true
                    } else {
                        self.isUserPaused = s.isUserPaused
                    }
                    if !s.isDemo {
                        switch snap.state {
                        case let .accountMismatch(login):
                            self.sessionOwnerVerifiedThisLaunch = false
                            self.accountCheckFailedForNetwork = false
                            self.clearLoadedNoteLists()
                            self.repoIssue = .accountMismatch(login: login)
                            Task { await s.engine.stop() }
                        case let .accountCheckFailed(unauthorized):
                            self.sessionOwnerVerifiedThisLaunch = false
                            self.accountCheckFailedForNetwork = !unauthorized
                            self.clearLoadedNoteLists()
                            self.repoIssue = (s.selection?.hasVerifiedOwner == false)
                                ? .unverifiedOwner(slug: s.repo.slug)
                                : .accountCheckFailed(unauthorized: unauthorized)
                            Task { await s.engine.stop() }
                        case .accessLost:
                            self.repoIssue = .notListed(slug: s.repo.slug)
                            Task { await s.engine.stop() }
                        case .installationTruncated:
                            self.repoIssue = .truncated(slug: s.repo.slug)
                            Task { await s.engine.stop() }
                        case .publicRepo:
                            self.repoIssue = .publicRepo(slug: s.repo.slug)
                            Task { await s.engine.stop() }
                        default:
                            break
                        }
                        if let issue = self.repoIssue {
                            self.clearPendingPageDeepLink()
                            let shouldWipeSpotlight: Bool
                            switch issue {
                            case .accountMismatch, .accountCheckFailed(unauthorized: true):
                                shouldWipeSpotlight = true
                            default:
                                shouldWipeSpotlight = false
                            }
                            if shouldWipeSpotlight {
                                let repoId = s.repo.repoId
                                Task { @MainActor [weak self] in
                                    await self?.cancelAndWipeSpotlight(repoId: repoId)
                                }
                            }
                        }
                    }
                    if self.waitingForSyncToResolveDeepLink && !snap.state.isBusy {
                        await self.tryOpenPendingPageDeepLink(allowWaitingForInFlightSync: false)
                    }
                case let .notesChanged(paths):
                    self.changedPaths = paths
                    self.changeTick += 1
                    await self.reloadLists()
                    if !paths.isEmpty {
                        await self.updateBacklinks(forPaths: paths, in: s)
                        self.scheduleSpotlightUpdate(paths: paths, for: s)
                    } else if self.listPreferences.spotlightIndexingEnabled {
                        self.scheduleSpotlightFullReindex(for: s)
                    }
                    if self.pendingPageDeepLink != nil {
                        await self.tryOpenPendingPageDeepLink(allowWaitingForInFlightSync: true)
                    }
                case let .noteMoved(from, to):
                    self.moved = (from, to)
                    self.changeTick += 1
                    self.moveFoldState(from: from, to: to)
                    if PathPolicy.isVisible(to), !FolderPlaceholder.isPlaceholder(to) {
                        self.backlinkIndex.move(from: from, to: to)
                    } else {
                        self.backlinkIndex.remove(path: from)
                    }
                    self.backlinkRevision += 1
                    self.scheduleSpotlightMove(from: from, to: to, for: s)
                    for editor in self.liveOpenEditors {
                        if let openPath = editor.path, sameBytes(openPath, from) {
                            editor.moved(to: to)
                            if self.openEditor === editor {
                                self.activeEditorPath = to
                            }
                        }
                    }
                    if let r = self.router {
                        if case let .note(openPath)? = r.detail, sameBytes(openPath, from) {
                            r.detail = .note(to)
                        }
                        r.path = r.path.map { route in
                            if case let .note(openPath) = route, sameBytes(openPath, from) {
                                return .note(to)
                            }
                            return route
                        }
                    }
                }
            }
        }
    }

    func reloadLists() async {
        guard let s = session else { return }
        s.store.index.includeHidden = showHiddenNotes
        if !s.isDemo {
            if !sessionOwnerVerifiedThisLaunch {
                clearLoadedNoteLists()
                return
            }
            if let sel = s.selection, !sel.hasVerifiedOwner {
                clearLoadedNoteLists()
                return
            }
            if repoIssue?.hidesLocalNotes == true {
                clearLoadedNoteLists()
                return
            }
        }
        let paths = await s.store.index.allPaths()
        let root = await s.store.index.notes(inFolder: "")
        let pinned = await s.store.index.pinnedNotes()
        let store = s.store
        let journal = s.store.journal
        let files = s.store.files
        let prefsStore = FileListPreferencesStore(store: s.store)
        let prefsGenBefore = listPreferencesGeneration
        let (noteStatuses, emptyFolders, placeholderFolders, loadedPrefs, trashed) = await Task.detached {
            (journal.statuses(), files.emptyFolders(), store.activePlaceholderFolders(), prefsStore.load(), store.trashedNotes())
        }.value
        // The session can change during those waits: sample notes must not land in the live lists, or the reverse.
        guard session === s else { return }
        folderTree = FolderNode.tree(paths: paths, emptyFolders: emptyFolders + placeholderFolders)
        folders = folderTree.filter { !PathPolicy.isInbox($0.name) }
        rootNotes = root
        pinnedNotes = pinned
        trashedNotes = trashed
        inboxCount = paths.filter(PathPolicy.isInInbox).count
        statuses = noteStatuses
        if listPreferencesGeneration == prefsGenBefore {
            listPreferences = loadedPrefs
        }
        revision += 1
        syncBacklinksWithPaths(paths, in: s)
        syncSpotlightIfNeeded(for: s)
    }

    // MARK: heading fold state

    func collapsedHeadings(for path: String) -> Set<String> {
        noteFoldState[PathKey(path)] ?? []
    }

    func setCollapsedHeadings(_ keys: Set<String>, for path: String) {
        let key = PathKey(path)
        if keys.isEmpty {
            noteFoldState.removeValue(forKey: key)
        } else {
            noteFoldState[key] = keys
        }
    }

    func moveFoldState(from oldPath: String, to newPath: String) {
        let oldKey = PathKey(oldPath)
        guard let existing = noteFoldState.removeValue(forKey: oldKey) else { return }
        if PathPolicy.isVisible(newPath), !FolderPlaceholder.isPlaceholder(newPath) {
            noteFoldState[PathKey(newPath)] = existing
        }
    }

    private func rebaseFoldState(fromFolder oldFolder: String, toFolder newFolder: String) {
        guard !sameBytes(oldFolder, newFolder), !noteFoldState.isEmpty else { return }
        var updated: [PathKey: Set<String>] = [:]
        for (key, value) in noteFoldState {
            if PathPolicy.isInsideFolder(key.path, folder: oldFolder) {
                let rebased = PathPolicy.rebasePath(key.path, from: oldFolder, to: newFolder)
                updated[PathKey(rebased)] = value
            } else {
                updated[key] = value
            }
        }
        noteFoldState = updated
    }

    private func rebaseHomeSectionState(fromFolder oldFolder: String, toFolder newFolder: String) {
        guard !sameBytes(oldFolder, newFolder) else { return }
        updateListPreferences { prefs in
            prefs.homeSectionOrder = prefs.homeSectionOrder.map { PathPolicy.sameLocation($0, oldFolder) ? newFolder : $0 }
            prefs.collapsedHomeSections = prefs.collapsedHomeSections.map { PathPolicy.sameLocation($0, oldFolder) ? newFolder : $0 }
            prefs.homeFolderOrder = prefs.homeFolderOrder.map { PathPolicy.sameLocation($0, oldFolder) ? newFolder : $0 }
        }
    }

    // MARK: spotlight

    private func canIndexSpotlight(for s: BrainSession) -> Bool {
        session === s
            && !s.isDemo
            && !sampleMode
            && sessionOwnerVerifiedThisLaunch
            && repoIssue == nil
            && listPreferences.spotlightIndexingEnabled
    }

    /// Cancels any in-flight Spotlight task, waits for it to finish, then wipes one repo domain or all indexed items.
    private func cancelAndWipeSpotlight(repoId: Int64?, after externalPrevious: Task<Void, Never>? = nil) async {
        let previous = externalPrevious ?? spotlightTask
        previous?.cancel()
        spotlightIndexedRepoId = nil
        let indexer = sessions.spotlight
        let taskID = UUID()
        spotlightTaskID = taskID
        let task = Task { @MainActor [weak self] in
            defer {
                if self?.spotlightTaskID == taskID {
                    self?.spotlightTask = nil
                }
            }
            await previous?.value
            if let repoId {
                await indexer.wipeRepo(repoId: repoId)
            } else {
                await indexer.wipeAll()
            }
        }
        spotlightTask = task
        await task.value
    }

    func setSpotlightIndexingEnabled(_ enabled: Bool) {
        updateListPreferences { $0.spotlightIndexingEnabled = enabled }
        guard let s = session, !s.isDemo, !sampleMode else { return }
        if enabled {
            scheduleSpotlightFullReindex(for: s)
        } else {
            let repoId = s.repo.repoId
            Task { @MainActor [weak self] in
                await self?.cancelAndWipeSpotlight(repoId: repoId)
            }
        }
    }

    func waitForSpotlight() async {
        await spotlightTask?.value
    }

    private func syncSpotlightIfNeeded(for s: BrainSession) {
        guard canIndexSpotlight(for: s) else { return }
        if spotlightIndexedRepoId != s.repo.repoId && spotlightTask == nil {
            scheduleSpotlightFullReindex(for: s)
        }
    }

    private func scheduleSpotlightFullReindex(for s: BrainSession) {
        guard canIndexSpotlight(for: s) else { return }
        let previous = spotlightTask
        previous?.cancel()
        let repoId = s.repo.repoId
        let indexer = sessions.spotlight
        let store = s.store
        let taskID = UUID()
        spotlightTaskID = taskID
        spotlightTask = Task { @MainActor [weak self] in
            defer {
                if self?.spotlightTaskID == taskID {
                    self?.spotlightTask = nil
                }
            }
            await previous?.value
            guard !Task.isCancelled, let self, self.canIndexSpotlight(for: s) else { return }
            let notes = await store.index.notes(inFolder: nil)
            guard !Task.isCancelled, self.canIndexSpotlight(for: s) else { return }
            await indexer.wipeRepo(repoId: repoId)
            guard !Task.isCancelled, self.canIndexSpotlight(for: s) else { return }
            await indexer.indexNotes(notes, repoId: repoId)
            guard !Task.isCancelled, self.canIndexSpotlight(for: s) else { return }
            self.spotlightIndexedRepoId = repoId
        }
    }

    private func scheduleSpotlightUpdate(paths: [String], for s: BrainSession) {
        guard canIndexSpotlight(for: s) else { return }
        let unique = Self.uniquePaths(paths)
        guard !unique.isEmpty else { return }
        let repoId = s.repo.repoId
        let indexer = sessions.spotlight
        let store = s.store
        let previous = spotlightTask
        let taskID = UUID()
        spotlightTaskID = taskID
        spotlightTask = Task { @MainActor [weak self] in
            defer {
                if self?.spotlightTaskID == taskID {
                    self?.spotlightTask = nil
                }
            }
            await previous?.value
            guard !Task.isCancelled, let self, self.canIndexSpotlight(for: s) else { return }
            var toIndex: [IndexedNote] = []
            var toRemove: [String] = []
            for path in unique {
                if PathPolicy.isVisible(path), !FolderPlaceholder.isPlaceholder(path),
                   let note = store.index.note(path: path),
                   SpotlightIdentifiers.isEligibleForSpotlight(note) {
                    toIndex.append(note)
                } else {
                    toRemove.append(path)
                }
            }
            if !toRemove.isEmpty {
                await indexer.removeNotes(paths: toRemove, repoId: repoId)
            }
            guard !Task.isCancelled, self.canIndexSpotlight(for: s) else { return }
            if !toIndex.isEmpty {
                await indexer.indexNotes(toIndex, repoId: repoId)
            }
        }
    }

    private func scheduleSpotlightMove(from: String, to: String, for s: BrainSession) {
        guard canIndexSpotlight(for: s) else { return }
        scheduleSpotlightUpdate(paths: [from, to], for: s)
    }

    // MARK: backlinks

    private func syncBacklinksWithPaths(_ paths: [String], in s: BrainSession) {
        let visiblePaths = paths.filter { PathPolicy.isVisible($0) && !FolderPlaceholder.isPlaceholder($0) }
        let sessionId = ObjectIdentifier(s)
        if backlinkIndexedSessionId != sessionId {
            scheduleBacklinkRebuild(paths: visiblePaths, for: s)
            return
        }
        let currentSet = Set(visiblePaths)
        let existingSet = backlinkIndex.notes
        var removedAny = false
        for gone in existingSet where !currentSet.contains(gone) {
            backlinkIndex.remove(path: gone)
            removedAny = true
        }
        if removedAny {
            backlinkRevision += 1
        }
        let added = visiblePaths.filter { !existingSet.contains($0) }
        if !added.isEmpty {
            let previous = backlinkBuildTask
            backlinkBuildTask = Task { @MainActor [weak self] in
                await previous?.value
                guard !Task.isCancelled, let self, self.session === s else { return }
                await self.updateBacklinks(forPaths: added, in: s)
            }
        }
    }

    private func scheduleBacklinkRebuild(paths: [String], for s: BrainSession) {
        backlinkBuildTask?.cancel()
        let store = s.store
        let sessionId = ObjectIdentifier(s)
        backlinkBuildTask = Task { @MainActor [weak self] in
            let built = await Task.detached(priority: .utility) { () -> BacklinkIndex in
                var index = BacklinkIndex()
                for path in paths {
                    if Task.isCancelled { return index }
                    guard let text = try? store.read(path) else { continue }
                    index.update(path: path, text: text)
                }
                return index
            }.value
            guard !Task.isCancelled, let self, self.session === s else { return }
            self.backlinkIndex = built
            self.backlinkIndexedSessionId = sessionId
            self.backlinkRevision += 1
            self.backlinkBuildTask = nil
        }
    }

    func updateBacklinks(forPaths paths: [String], in s: BrainSession) async {
        guard session === s, backlinkIndexedSessionId == ObjectIdentifier(s) else { return }
        let store = s.store
        let unique = Self.uniquePaths(paths)
        let loaded = await Task.detached(priority: .utility) { () -> [(path: String, text: String?)] in
            unique.map { path in
                guard PathPolicy.isVisible(path), !FolderPlaceholder.isPlaceholder(path) else {
                    return (path, nil)
                }
                return (path, try? store.read(path))
            }
        }.value
        guard session === s, backlinkIndexedSessionId == ObjectIdentifier(s) else { return }
        for entry in loaded {
            if let text = entry.text {
                backlinkIndex.update(path: entry.path, text: text)
            } else {
                backlinkIndex.remove(path: entry.path)
            }
        }
        backlinkRevision += 1
    }

    /// Awaits any in-flight initial backlink index build (used by tests for deterministic verification).
    func waitForBacklinks() async {
        await backlinkBuildTask?.value
    }

    /// All visible notes containing a `[[wikilink]]` resolving to `path`.
    func backlinks(for path: String) -> [BacklinkItem] {
        guard let s = session else { return [] }
        _ = backlinkRevision
        let mentions = backlinkIndex.backlinks(to: path)
        guard !mentions.isEmpty else { return [] }
        return mentions.compactMap { mention in
            guard PathPolicy.isVisible(mention.source), !FolderPlaceholder.isPlaceholder(mention.source) else { return nil }
            let indexed = s.store.index.note(path: mention.source)
            let title = indexed?.title ?? NoteText.title(of: "", path: mention.source)
            let folder = indexed?.folder ?? SearchIndex.folder(of: mention.source)
            return BacklinkItem(
                source: mention.source,
                title: title,
                folder: folder,
                link: mention.link,
                context: mention.context
            )
        }
    }

    /// Remembers a heading/block anchor for the next editor opened at `path` (device-local navigation state only).
    func stageHeadingJump(_ anchor: String, for path: String) {
        pendingHeadingJumps[path] = anchor
    }

    func pendingHeadingJump(for path: String) -> String? {
        pendingHeadingJumps[path]
    }

    func consumeHeadingJump(for path: String) -> String? {
        pendingHeadingJumps.removeValue(forKey: path)
    }

    private var pendingHeadingJumps: [String: String] = [:]

    /// Opens a linked note from the Backlinks footer or a rendered transclusion card (pushes on iPhone; updates list & detail on Mac).
    func openLinkedNote(path: String, router: Router) async {
        guard PathPolicy.isVisible(path), !FolderPlaceholder.isPlaceholder(path) else { return }
        await saveAllOpenEditors()
        if router.usesStack {
            router.open(.note(path))
        } else {
            await openResolvedDeepLinkNote(path, router: router)
        }
    }

    func updateListPreferences(_ change: (inout ListPreferences) -> Void) {
        var next = listPreferences
        change(&next)
        guard next != listPreferences else { return }
        listPreferences = next
        listPreferencesGeneration += 1
        guard let s = session else { return }
        FileListPreferencesStore(store: s.store).save(next)
    }

    // MARK: editor zoom

    static func clampedEditorZoom(_ scale: CGFloat) -> CGFloat {
        guard scale.isFinite else { return 1.0 }
        let clamped = min(maxEditorZoomScale, max(minEditorZoomScale, scale))
        return (clamped * 100).rounded() / 100
    }

    var canZoomInEditor: Bool { editorZoomScale < Self.maxEditorZoomScale - 0.001 }
    var canZoomOutEditor: Bool { editorZoomScale > Self.minEditorZoomScale + 0.001 }
    var canResetEditorZoom: Bool { abs(editorZoomScale - 1.0) > 0.001 }

    func setEditorZoomScale(_ scale: CGFloat) {
        let next = Self.clampedEditorZoom(scale)
        guard abs(next - editorZoomScale) >= 0.001 else { return }
        editorZoomScale = next
        defaults.set(Double(next), forKey: Self.editorZoomKey)
    }

    func zoomInEditor() {
        setEditorZoomScale(editorZoomScale + Self.editorZoomStep)
    }

    func zoomOutEditor() {
        setEditorZoomScale(editorZoomScale - Self.editorZoomStep)
    }

    func resetEditorZoom() {
        setEditorZoomScale(1.0)
    }

    func setAppearance(_ next: AppAppearance) {
        guard next != appearance else { return }
        appearance = next
        defaults.set(next.rawValue, forKey: Self.appearanceKey)
    }

    func setShowHiddenNotes(_ next: Bool) {
        guard next != showHiddenNotes else { return }
        showHiddenNotes = next
        defaults.set(next, forKey: Self.showHiddenNotesKey)
        Task { await reloadLists() }
    }

    func status(of path: String) -> NoteSyncStatus { statuses[PathKey(path)] ?? .synced }

    // MARK: lifecycle

    /// Whether returning to the app while choosing notes should look at the list again: it is still loading, could not
    /// be loaded, holds no notes yet, or a GitHub page for the notes was opened and has not been followed by a look.
    /// A picker the person is reading is left alone.
    private var needsAccessRecheckOnForeground: Bool {
        if awaitingAccessReturn { return true }
        switch discoveryState {
        case .loading, .failed:
            return true
        case let .loaded(result):
            return result.repositories.isEmpty
        }
    }

    func scenePhaseChanged(_ phase: ScenePhase) {
        currentPhase = phase
        if phase == .background {
            let tasksToAwait = [installPollTask, openVerifyTask, discoveryTask].compactMap { $0 }
            for task in tasksToAwait {
                task.cancel()
            }
            installPollTask = nil
            isPollingInstallations = false
            isInstallSheetActive = false
            openVerifyTask = nil
            discoveryTask = nil
            indexRebuildTask?.cancel()
            indexRebuildTask = nil
            indexRebuildTaskID = UUID()
            isRebuildingIndex = false
            indexRebuildProgress = nil
            backgroundCancelTasks = tasksToAwait
        }
        guard let s = session, self.phase == .ready else {
            if phase == .background {
                let tasksToAwait = backgroundCancelTasks
                backgroundCancelTasks = []
                let acct = account
                #if os(iOS)
                let box = BackgroundTaskBox()
                box.id = UIApplication.shared.beginBackgroundTask(withName: "evict") { box.end() }
                #endif
                Task {
                    for task in tasksToAwait {
                        await task.value
                    }
                    if self.currentPhase != .active {
                        await acct?.forgetCachedTokens()
                    }
                    #if os(iOS)
                    box.end()
                    #endif
                }
            } else if phase == .active {
                if isAwaitingInitialGitHubGrant {
                    onboardingLog.info("foreground: checking initial GitHub grant")
                    if webSession.isPresenting, let acct = account, let mode = activeAccessMode {
                        isInstallSheetActive = true
                        startAccessPollLoop(account: acct, mode: mode, skipImmediateCheck: false)
                    } else if !resumeAccessReturnOnForeground(), discoveryTask == nil {
                        // Nothing is left to finish: the list screen, never a screen that keeps waiting.
                        isAwaitingInitialGitHubGrant = false
                        self.phase = .needsRepoSelection
                        Task { await retryDiscovery() }
                    }
                } else if self.phase == .needsRepoSelection,
                          discoveryTask == nil,
                          needsAccessRecheckOnForeground {
                    onboardingLog.info("foreground: checking access again")
                    if webSession.isPresenting, let acct = account, let mode = activeAccessMode {
                        isInstallSheetActive = true
                        startAccessPollLoop(account: acct, mode: mode, skipImmediateCheck: false)
                    } else if !resumeAccessReturnOnForeground() {
                        Task { await retryDiscovery() }
                    }
                }
            }
            return
        }
        switch phase {
        case .active:
            if isSwitchingRepositories {
                onboardingLog.info("foreground: checking repository switch on GitHub")
                if webSession.isPresenting, let acct = account, let mode = activeAccessMode {
                    isInstallSheetActive = true
                    startAccessPollLoop(account: acct, mode: mode, skipImmediateCheck: false)
                } else if !resumeAccessReturnOnForeground(), discoveryTask == nil {
                    // Nothing is left to finish: back to the notes as they were.
                    isSwitchingRepositories = false
                }
                return
            }
            if isPresentingRepoPicker, discoveryTask == nil, needsAccessRecheckOnForeground {
                Task { await retryDiscovery() }
            }
            if repoIssue == nil {
                if s.isDemo || sessionOwnerVerifiedThisLaunch {
                    foregroundSyncInFlight = !s.isDemo
                    Task {
                        await s.engine.start()
                        await reloadLists()
                        if self.session === s {
                            foregroundSyncInFlight = false
                            await tryOpenPendingPageDeepLink(allowWaitingForInFlightSync: false)
                        }
                    }
                } else if openVerifyTask == nil, let stored = s.selection, let acct = account {
                    launchRepairAndVerify(session: s, stored: stored, account: acct)
                }
            } else if accountCheckFailedForNetwork, isDeviceOnline, openVerifyTask == nil {
                Task { await retryCurrentRepository() }
            }
        case .background:
            if s.isDemo || (sessionOwnerVerifiedThisLaunch && repoIssue == nil) {
                flushInBackground(s)
            } else {
                let tasksToAwait = backgroundCancelTasks
                backgroundCancelTasks = []
                let acct = account
                #if os(iOS)
                let box = BackgroundTaskBox()
                box.id = UIApplication.shared.beginBackgroundTask(withName: "evict") { box.end() }
                #endif
                Task {
                    await saveAllOpenEditors()
                    for task in tasksToAwait {
                        await task.value
                    }
                    if self.currentPhase != .active {
                        await acct?.forgetCachedTokens()
                        await s.engine.stop()
                    }
                    #if os(iOS)
                    box.end()
                    #endif
                }
            }
        case .inactive:
            // Whatever is being typed is saved the moment the app stops being in front.
            Task { await saveAllOpenEditors() }
            #if os(macOS)
            if repoIssue == nil, s.isDemo || sessionOwnerVerifiedThisLaunch {
                Task { await s.engine.sync(.leftNote) }
            }
            #endif
        @unknown default:
            break
        }
    }

    /// Plan: a short background task on leaving the app flushes the outbox. No background merge after it.
    /// The open note is saved first, so the flush takes it along. Once it is over, the tokens are in the Keychain only.
    private func flushInBackground(_ s: BrainSession) {
        let tasksToAwait = backgroundCancelTasks
        backgroundCancelTasks = []
        let acct = account
        #if os(iOS)
        let box = BackgroundTaskBox()
        box.id = UIApplication.shared.beginBackgroundTask(withName: "flush") { box.end() }
        #endif
        Task {
            await saveAllOpenEditors()
            for task in tasksToAwait {
                await task.value
            }
            await s.flushInBackground()
            // The user may already be back; then polling must go on.
            if currentPhase != .active {
                await acct?.forgetCachedTokens()
                await s.engine.stop()
            }
            #if os(iOS)
            box.end()
            #endif
        }
    }

    /// The note on screen, so that leaving the app can save it first.
    func editorAppeared(_ editor: NoteEditorModel) {
        openEditor = editor
        activeEditorPath = editor.path
        openEditors.removeAll { $0.editor == nil || $0.editor === editor }
        openEditors.append(WeakEditor(editor))
    }

    func editorDisappeared(_ editor: NoteEditorModel) {
        openEditors.removeAll { $0.editor == nil || $0.editor === editor }
        if openEditor === editor {
            openEditor = liveOpenEditors.last
            activeEditorPath = openEditor?.path
        }
    }

    func registerActiveEditorBridge(_ bridge: EditorBridge) {
        activeEditorBridge = bridge
        activeEditorCanUndo = bridge.canUndo
        activeEditorCanRedo = bridge.canRedo
        activeEditorUndo = { [weak bridge] in bridge?.undo?() }
        activeEditorRedo = { [weak bridge] in bridge?.redo?() }
    }

    func syncActiveEditorUndoState(from bridge: EditorBridge) {
        guard activeEditorBridge === bridge else { return }
        activeEditorCanUndo = bridge.canUndo
        activeEditorCanRedo = bridge.canRedo
    }

    func unregisterActiveEditorBridge(_ bridge: EditorBridge) {
        guard activeEditorBridge === bridge else { return }
        activeEditorBridge = nil
        activeEditorCanUndo = false
        activeEditorCanRedo = false
        activeEditorUndo = nil
        activeEditorRedo = nil
    }

    var canUndoAction: Bool {
        !actionUndoStack.isEmpty || !blackHoleSnapshots.isEmpty || !blackHoleDeletedPlaceholders.isEmpty
    }

    var canRedoAction: Bool {
        !actionRedoStack.isEmpty
    }

    private func recordAction(_ record: NoteActionRecord) {
        guard !isApplyingActionHistory else { return }
        actionUndoStack.append(record)
        if actionUndoStack.count > Self.maxActionHistoryDepth {
            actionUndoStack.removeFirst(actionUndoStack.count - Self.maxActionHistoryDepth)
        }
        actionRedoStack.removeAll()
    }

    func undoLastAction() async {
        guard session != nil, !isApplyingActionHistory else { return }
        guard let record = actionUndoStack.popLast() else {
            if !blackHoleSnapshots.isEmpty || !blackHoleDeletedPlaceholders.isEmpty {
                await undoBlackHoleDelete()
            }
            return
        }
        isApplyingActionHistory = true
        defer { isApplyingActionHistory = false }
        switch record {
        case let .delete(snapshots, placeholders):
            undoDismissTask?.cancel()
            undoDismissTask = nil
            blackHole = nil
            blackHoleSnapshots = []
            blackHoleDeletedPlaceholders = []
            await restoreDeletedRecords(snapshots: snapshots, placeholders: placeholders)
            actionRedoStack.append(.delete(snapshots: snapshots, placeholders: placeholders))
        case let .pin(previousStates, newPinned):
            let toPin = previousStates.filter(\.wasPinned).map(\.path)
            let toUnpin = previousStates.filter { !$0.wasPinned }.map(\.path)
            if !toPin.isEmpty { await setPinned(true, paths: toPin) }
            if !toUnpin.isEmpty { await setPinned(false, paths: toUnpin) }
            actionRedoStack.append(.pin(previousStates: previousStates, newPinned: newPinned))
        case let .move(pairs):
            var updated: [MovePairRecord] = []
            for pair in pairs.reversed() {
                let originalFolder = SearchIndex.folder(of: pair.from)
                let landed = await moveNote(path: pair.to, toFolder: originalFolder) ?? pair.from
                updated.append(MovePairRecord(from: landed, to: pair.to))
            }
            actionRedoStack.append(.move(pairs: updated.reversed()))
        case let .renameFolder(from, to):
            let originalLeaf = String(from.split(separator: "/").last ?? Substring(from))
            if case let .success(restored) = await renameFolder(path: to, to: originalLeaf) {
                actionRedoStack.append(.renameFolder(from: restored, to: to))
            }
        }
    }

    func redoLastAction() async {
        guard let s = session, !isApplyingActionHistory else { return }
        guard let record = actionRedoStack.popLast() else { return }
        isApplyingActionHistory = true
        defer { isApplyingActionHistory = false }
        switch record {
        case let .delete(snapshots, placeholders):
            let targetPaths = snapshots.map(\.path)
            for editor in liveOpenEditors {
                if let openPath = editor.path,
                   targetPaths.contains(where: { PathPolicy.sameLocation($0, openPath) }) {
                    editor.discardForDelete()
                    if openEditor === editor {
                        openEditor = liveOpenEditors.first { $0 !== editor }
                        activeEditorPath = openEditor?.path
                        router?.replaceTop(with: nil)
                    }
                }
            }
            for snap in snapshots {
                do {
                    try await Task.detached { try s.store.delete(path: snap.path) }.value
                } catch {
                    log.error("redo delete failed")
                }
            }
            for placeholder in placeholders {
                do {
                    try await Task.detached { try s.store.delete(path: placeholder) }.value
                } catch {
                    log.error("redo placeholder delete failed")
                }
            }
            selectedNotePaths = selectedNotePaths.filter { p in
                !targetPaths.contains(where: { PathPolicy.sameLocation($0, p) })
            }
            for p in targetPaths { noteFoldState.removeValue(forKey: PathKey(p)) }
            await noteSaved(changedPaths: targetPaths)
            syncImmediatelyIfReady()
            actionUndoStack.append(.delete(snapshots: snapshots, placeholders: placeholders))
        case let .pin(previousStates, newPinned):
            await setPinned(newPinned, paths: previousStates.map(\.path))
            actionUndoStack.append(.pin(previousStates: previousStates, newPinned: newPinned))
        case let .move(pairs):
            var updated: [MovePairRecord] = []
            for pair in pairs {
                let targetFolder = SearchIndex.folder(of: pair.to)
                let landed = await moveNote(path: pair.from, toFolder: targetFolder) ?? pair.to
                updated.append(MovePairRecord(from: pair.from, to: landed))
            }
            actionUndoStack.append(.move(pairs: updated))
        case let .renameFolder(from, to):
            let targetLeaf = String(to.split(separator: "/").last ?? Substring(to))
            if case let .success(renamed) = await renameFolder(path: from, to: targetLeaf) {
                actionUndoStack.append(.renameFolder(from: from, to: renamed))
            }
        }
    }

    private func restoreDeletedRecords(snapshots: [DeletedNoteSnapshot], placeholders: [String]) async {
        guard let s = session, !snapshots.isEmpty || !placeholders.isEmpty else { return }
        for snap in snapshots {
            do {
                try await Task.detached { _ = try s.store.restoreDeleted(path: snap.path, text: snap.text) }.value
            } catch {
                log.error("undo delete failed")
            }
        }
        for placeholder in placeholders {
            do {
                try await Task.detached { _ = try s.store.restoreDeleted(path: placeholder, text: FolderPlaceholder.text) }.value
            } catch {
                log.error("undo placeholder restore failed")
            }
        }
        await noteSaved(changedPaths: snapshots.map(\.path))
        syncImmediatelyIfReady()
    }

    // MARK: selection (Mac)

    func isNoteSelected(_ path: String, detailRoute: Route?) -> Bool {
        if !selectedNotePaths.isEmpty {
            return selectedNotePaths.contains { sameBytes($0, path) }
        }
        if case let .note(openPath)? = detailRoute, sameBytes(openPath, path) {
            return true
        }
        if let active = activeEditorPath, sameBytes(active, path) {
            return true
        }
        return false
    }

    func clearNoteSelection() {
        selectedNotePaths = []
        selectionAnchor = nil
    }

    func selectSingleNote(_ path: String, router: Router, fromDeepLink: Bool = false) {
        if !fromDeepLink {
            clearPendingPageDeepLink()
        }
        selectedNotePaths = [path]
        selectionAnchor = path
        activePane = .list
        router.open(.note(path))
    }

    func toggleNoteSelection(_ path: String, orderedPaths: [String], router: Router) {
        activePane = .list
        if selectedNotePaths.isEmpty {
            if case let .note(openPath)? = router.detail, orderedPaths.contains(where: { sameBytes($0, openPath) }) {
                selectedNotePaths.insert(openPath)
            } else if let active = activeEditorPath, orderedPaths.contains(where: { sameBytes($0, active) }) {
                selectedNotePaths.insert(active)
            }
        }
        if let match = selectedNotePaths.first(where: { sameBytes($0, path) }) {
            selectedNotePaths.remove(match)
        } else {
            selectedNotePaths.insert(path)
            selectionAnchor = path
        }
        syncDetailForNoteSelection(router: router)
    }

    func selectNoteRange(to path: String, orderedPaths: [String], additive: Bool, router: Router) {
        activePane = .list
        let fallbackAnchor: String? = {
            if let anchor = selectionAnchor, orderedPaths.contains(where: { sameBytes($0, anchor) }) { return anchor }
            if case let .note(openPath)? = router.detail, orderedPaths.contains(where: { sameBytes($0, openPath) }) { return openPath }
            if let active = activeEditorPath, orderedPaths.contains(where: { sameBytes($0, active) }) { return active }
            return nil
        }()
        if let anchor = fallbackAnchor,
           let startIdx = orderedPaths.firstIndex(where: { sameBytes($0, anchor) }),
           let endIdx = orderedPaths.firstIndex(where: { sameBytes($0, path) }) {
            let slice = orderedPaths[min(startIdx, endIdx)...max(startIdx, endIdx)]
            if additive {
                selectedNotePaths.formUnion(slice)
            } else {
                selectedNotePaths = Set(slice)
            }
        } else {
            selectedNotePaths = [path]
            selectionAnchor = path
        }
        syncDetailForNoteSelection(router: router)
    }

    func selectAllNotes(_ orderedPaths: [String], router: Router) {
        guard !orderedPaths.isEmpty else { return }
        activePane = .list
        selectedNotePaths = Set(orderedPaths)
        syncDetailForNoteSelection(router: router)
    }

    private func syncDetailForNoteSelection(router: Router) {
        if selectedNotePaths.count == 1, let single = selectedNotePaths.first {
            router.open(.note(single))
        } else if selectedNotePaths.isEmpty {
            router.detail = nil
        }
    }

    // MARK: actions

    func noteSaved(savedPath: String? = nil, changedPaths: [String] = []) async {
        activeEditorPath = openEditor?.path
        guard let s = session else { return }
        await s.engine.noteSaved()
        await reloadLists()
        var paths = changedPaths
        if let savedPath {
            paths.append(savedPath)
        }
        if paths.isEmpty, let active = activeEditorPath {
            paths.append(active)
        }
        let unique = Self.uniquePaths(paths)
        if !unique.isEmpty {
            if liveOpenEditors.count > 1 {
                self.changedPaths = unique
                self.changeTick += 1
            }
            await updateBacklinks(forPaths: unique, in: s)
            scheduleSpotlightUpdate(paths: unique, for: s)
        }
    }

    func isPinned(_ path: String) -> Bool {
        if let editor = liveOpenEditors.first(where: { $0.path.map { sameBytes($0, path) } == true }) {
            return editor.isPinned
        }
        return pinnedNotes.contains { sameBytes($0.path, path) }
    }

    func togglePin(path: String) async {
        await setPinned(!isPinned(path), paths: [path])
    }

    func isHidden(_ path: String) -> Bool {
        if let editor = liveOpenEditors.first(where: { $0.path.map { sameBytes($0, path) } == true }) {
            return editor.isHidden
        }
        return session?.store.index.note(path: path)?.isHidden ?? false
    }

    func toggleHidden(path: String) async {
        await setHidden(!isHidden(path), paths: [path])
    }

    /// Sets or clears `hidden: true` on the notes, same write path as pins. Hidden notes keep syncing; they only
    /// leave the visible lists when `showHiddenNotes` is off. No undo record: unhiding is one tap in the same menu.
    func setHidden(_ hidden: Bool, paths: [String]) async {
        let unique = Self.uniquePaths(paths)
        guard !unique.isEmpty, let s = session else { return }
        for path in unique {
            let matchingEditors = liveOpenEditors.filter { $0.path.map { sameBytes($0, path) } == true }
            if let primary = matchingEditors.first {
                if primary.isHidden != hidden {
                    await primary.toggleHidden(app: self)
                }
                continue
            }
            do {
                try await Task.detached {
                    guard let current = try s.store.read(path) else { return }
                    let updated = NoteText.settingHidden(hidden, in: current)
                    _ = try s.store.save(path: path, text: updated, editingFrom: current)
                }.value
            } catch {
                log.error("hide toggle failed")
            }
        }
        await noteSaved(changedPaths: unique)
        syncImmediatelyIfReady()
    }

    func setPinned(_ pinned: Bool, paths: [String]) async {
        let unique = Self.uniquePaths(paths)
        guard !unique.isEmpty, let s = session else { return }
        let previousStates = unique.map { PinStateRecord(path: $0, wasPinned: isPinned($0)) }
        for path in unique {
            let matchingEditors = liveOpenEditors.filter { $0.path.map { sameBytes($0, path) } == true }
            if let primary = matchingEditors.first {
                if primary.isPinned != pinned {
                    await primary.togglePinned(app: self)
                }
                continue
            }
            do {
                try await Task.detached {
                    guard let current = try s.store.read(path) else { return }
                    let updated = NoteText.settingPinned(pinned, in: current)
                    _ = try s.store.save(path: path, text: updated, editingFrom: current)
                }.value
            } catch {
                log.error("pin toggle failed")
            }
        }
        if previousStates.contains(where: { $0.wasPinned != pinned }) {
            recordAction(.pin(previousStates: previousStates, newPinned: pinned))
        }
        await noteSaved(changedPaths: unique)
        syncImmediatelyIfReady()
    }

    func duplicateNotes(paths: [String]) async -> [String] {
        await saveAllOpenEditors()
        let unique = Self.uniquePaths(paths)
        guard !unique.isEmpty, let s = session else { return [] }
        let created: [String] = await Task.detached {
            var out: [String] = []
            for p in unique {
                if let copy = try? s.store.duplicateNote(p) {
                    out.append(copy)
                }
            }
            return out
        }.value
        if !created.isEmpty {
            await noteSaved(changedPaths: created)
            syncImmediatelyIfReady()
        }
        return created
    }

    func moveNotes(paths: [String], toFolder folder: String) async -> [String] {
        await saveAllOpenEditors()
        let unique = Self.uniquePaths(paths)
        guard !unique.isEmpty, let s = session else { return [] }
        let cleanDest = folder.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let openEditorPaths = liveOpenEditors.compactMap(\.path)
        let pairs: [(from: String, to: String)] = await Task.detached {
            var relocated: [(from: String, to: String)] = []
            var vacatedFolders: [String] = []
            for requested in unique {
                let currentPath = openEditorPaths.first(where: { sameBytes($0, requested) }) ?? requested
                let sourceFolder = SearchIndex.folder(of: currentPath)
                if PathPolicy.sameLocation(sourceFolder, cleanDest) {
                    relocated.append((from: currentPath, to: currentPath))
                    continue
                }
                if let landed = try? s.store.moveNoteLocally(currentPath, toFolder: cleanDest) {
                    relocated.append((from: currentPath, to: landed))
                    if !sourceFolder.isEmpty, !PathPolicy.isInbox(sourceFolder) {
                        vacatedFolders.append(sourceFolder)
                    }
                }
            }
            for vacated in vacatedFolders {
                s.store.preserveFolderIfEmpty(vacated)
            }
            return relocated
        }.value

        var didChange = false
        var changedPairs: [MovePairRecord] = []
        for pair in pairs where !sameBytes(pair.from, pair.to) {
            didChange = true
            changedPairs.append(MovePairRecord(from: pair.from, to: pair.to))
            moveFoldState(from: pair.from, to: pair.to)
            moved = pair
            changeTick += 1
            updateRoutesAfterNoteMove(from: pair.from, to: pair.to, destinationFolder: cleanDest)
        }
        if didChange {
            recordAction(.move(pairs: changedPairs))
            await noteSaved(changedPaths: changedPairs.flatMap { [$0.from, $0.to] })
            syncImmediatelyIfReady()
        }
        return pairs.map(\.to)
    }

    func cleanShareItems(for paths: [String]) async -> [String] {
        let unique = Self.uniquePaths(paths)
        guard !unique.isEmpty, let s = session else { return [] }
        var items: [String] = []
        for path in unique {
            if let editor = liveOpenEditors.first(where: { $0.path.map { sameBytes($0, path) } == true }) {
                items.append(editor.cleanShareText)
                continue
            }
            let text: String? = await Task.detached {
                guard let raw = try? s.store.read(path) else { return nil }
                let cleaned = NoteText.cleanShareText(raw)
                return cleaned.isEmpty ? NoteText.title(of: raw, path: path) : cleaned
            }.value
            if let text {
                items.append(text)
            }
        }
        return items
    }

    func leftNote() {
        guard let s = session, repoIssue == nil, blackHole == nil, s.isDemo || sessionOwnerVerifiedThisLaunch else { return }
        Task { await s.engine.sync(.background) }
    }

    /// Triggers an immediate background push when the session engine is active so discrete structural and metadata
    /// actions (creating/renaming/moving/deleting folders or notes, pinning, duplicating, tapping Done) appear on GitHub
    /// right away without waiting for the prose-typing idle debounce.
    func syncImmediatelyIfReady() {
        guard let s = session, repoIssue == nil, s.isDemo || sessionOwnerVerifiedThisLaunch else { return }
        Task { @MainActor [weak self] in
            guard await s.engine.isStarted else { return }
            await s.engine.sync(.background)
            if self?.session === s {
                await self?.reloadLists()
            }
        }
    }

    /// New Folder or Subfolder: created on disk with `<folder>/.gitkeep` and pushed directly to GitHub.
    func createFolder(named name: String, in parent: String) async -> Result<String, NoteStore.FolderProblem> {
        guard let s = session else { return .failure(.notAllowed) }
        let result: Result<String, NoteStore.FolderProblem> = await Task.detached {
            do {
                return .success(try s.store.createSyncedFolder(named: name, in: parent))
            } catch let problem as NoteStore.FolderProblem {
                return .failure(problem)
            } catch {
                return .failure(.notAllowed)
            }
        }.value
        if case .success = result {
            await noteSaved()
            syncImmediatelyIfReady()
        } else {
            await reloadLists()
        }
        return result
    }

    func renameFolder(path folder: String, to newName: String) async -> Result<String, NoteStore.FolderProblem> {
        await saveAllOpenEditors()
        guard let s = session else { return .failure(.notAllowed) }
        let beforePaths = await notePaths(underFolder: folder)
        let localResult: Result<String, NoteStore.FolderProblem> = await Task.detached {
            do {
                let renamed = try s.store.renameFolderLocally(folder, to: newName)
                _ = try? s.store.ensureEmptyFoldersHavePlaceholders()
                return .success(renamed)
            } catch let problem as NoteStore.FolderProblem {
                return .failure(problem)
            } catch {
                return .failure(.notAllowed)
            }
        }.value
        if case let .success(renamed) = localResult {
            if !sameBytes(folder, renamed) {
                recordAction(.renameFolder(from: folder, to: renamed))
                rebaseFoldState(fromFolder: folder, toFolder: renamed)
                rebaseHomeSectionState(fromFolder: folder, toFolder: renamed)
            }
            updateRoutesAfterFolderRelocation(from: folder, to: renamed)
            let afterPaths = await notePaths(underFolder: renamed)
            await noteSaved(changedPaths: beforePaths + afterPaths)
            syncImmediatelyIfReady()
        }
        return localResult
    }

    func moveFolderResult(path folder: String, into parent: String) async -> Result<String, NoteStore.FolderProblem> {
        await saveAllOpenEditors()
        guard let s = session else { return .failure(.notAllowed) }
        let cleanParent = parent.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let beforePaths = await notePaths(underFolder: folder)
        let result: Result<String, NoteStore.FolderProblem> = await Task.detached {
            do {
                let relocated = try s.store.moveFolderLocally(folder, into: cleanParent)
                _ = try? s.store.ensureEmptyFoldersHavePlaceholders()
                return .success(relocated)
            } catch let problem as NoteStore.FolderProblem {
                return .failure(problem)
            } catch {
                return .failure(.notAllowed)
            }
        }.value
        if case let .success(relocated) = result {
            rebaseFoldState(fromFolder: folder, toFolder: relocated)
            rebaseHomeSectionState(fromFolder: folder, toFolder: relocated)
            updateRoutesAfterFolderRelocation(from: folder, to: relocated)
            let afterPaths = await notePaths(underFolder: relocated)
            await noteSaved(changedPaths: beforePaths + afterPaths)
            syncImmediatelyIfReady()
        }
        return result
    }

    func moveFolder(path folder: String, into parent: String) async -> String? {
        guard case let .success(relocated) = await moveFolderResult(path: folder, into: parent) else { return nil }
        return relocated
    }

    private func updateRoutesAfterFolderRelocation(from oldFolder: String, to newFolder: String) {
        guard !sameBytes(oldFolder, newFolder) else { return }
        for editor in liveOpenEditors {
            editor.folderRelocated(from: oldFolder, to: newFolder)
            if let notePath = editor.path, PathPolicy.isInsideFolder(notePath, folder: oldFolder) {
                let rebased = PathPolicy.rebasePath(notePath, from: oldFolder, to: newFolder)
                editor.moved(to: rebased)
                if openEditor === editor {
                    activeEditorPath = rebased
                }
            }
        }
        func rebaseFolder(_ current: String) -> String? {
            if PathPolicy.sameLocation(current, oldFolder) { return newFolder }
            if PathPolicy.isInsideFolder(current, folder: oldFolder) {
                return PathPolicy.rebasePath(current, from: oldFolder, to: newFolder)
            }
            return nil
        }
        if let r = router {
            if case let .folder(current)? = r.content, let rebased = rebaseFolder(current) {
                r.content = .folder(rebased)
            }
            if case let .note(notePath)? = r.detail, PathPolicy.isInsideFolder(notePath, folder: oldFolder) {
                let rebased = PathPolicy.rebasePath(notePath, from: oldFolder, to: newFolder)
                r.detail = .note(rebased)
                activeEditorPath = rebased
            } else if case let .compose(folder: current?, id: id)? = r.detail, let rebased = rebaseFolder(current) {
                r.detail = .compose(folder: rebased, id: id)
            }
            r.path = r.path.map { route in
                switch route {
                case let .folder(current):
                    if let rebased = rebaseFolder(current) { return .folder(rebased) }
                    return route
                case let .note(notePath) where PathPolicy.isInsideFolder(notePath, folder: oldFolder):
                    let rebased = PathPolicy.rebasePath(notePath, from: oldFolder, to: newFolder)
                    activeEditorPath = rebased
                    return .note(rebased)
                case let .compose(folder: current?, id: id):
                    if let rebased = rebaseFolder(current) { return .compose(folder: rebased, id: id) }
                    return route
                default:
                    return route
                }
            }
        }
        selectedNotePaths = Set(selectedNotePaths.map { p in
            PathPolicy.isInsideFolder(p, folder: oldFolder) ? PathPolicy.rebasePath(p, from: oldFolder, to: newFolder) : p
        })
    }

    private func updateRoutesAfterNoteMove(from oldPath: String, to newPath: String, destinationFolder: String) {
        for editor in liveOpenEditors {
            if let openPath = editor.path, sameBytes(openPath, oldPath) {
                editor.moved(to: newPath)
                if openEditor === editor {
                    activeEditorPath = newPath
                }
            }
        }
        if let r = router {
            if case let .note(openPath)? = r.detail, sameBytes(openPath, oldPath) {
                if case let .folder(listFolder)? = r.content, !sameBytes(listFolder, destinationFolder) {
                    r.detail = nil
                } else {
                    r.detail = .note(newPath)
                }
            }
            r.path = r.path.map { route in
                if case let .note(openPath) = route, sameBytes(openPath, oldPath) {
                    return .note(newPath)
                }
                return route
            }
        }
        selectedNotePaths.remove(oldPath)
    }

    /// Moves a note locally in ~1ms and syncs the relocation to GitHub in the background.
    func moveNote(path: String, toFolder folder: String) async -> String? {
        let movedPaths = await moveNotes(paths: [path], toFolder: folder)
        return movedPaths.first
    }

    /// Immediate store delete without Undo. Prefer `requestDelete` so the Undo chip can appear.
    func delete(path: String) async {
        guard let s = session else { return }
        do {
            try await Task.detached { try s.store.delete(path: path) }.value
        } catch {
            log.error("delete failed")
        }
        noteFoldState.removeValue(forKey: PathKey(path))
        await noteSaved(changedPaths: [path])
        syncImmediatelyIfReady()
    }

    // MARK: recently deleted (_trash/)

    @discardableResult
    func restoreFromTrash(path trashPath: String, router: Router?) async -> String? {
        guard let s = session, PathPolicy.isInTrash(trashPath) else { return nil }
        let restored: String? = await Task.detached {
            try? s.store.restoreFromTrash(path: trashPath)
        }.value
        guard let restored else { return nil }
        if let r = router {
            if case let .trashedNote(openPath)? = r.detail, sameBytes(openPath, trashPath) {
                r.detail = nil
            }
            if r.usesStack, case let .trashedNote(openPath)? = r.path.last, sameBytes(openPath, trashPath) {
                r.path.removeLast()
            }
        }
        await noteSaved(changedPaths: [restored])
        showDeepLinkNotice(String(localized: "Note restored"))
        syncImmediatelyIfReady()
        return restored
    }

    func deletePermanentlyFromTrash(path trashPath: String, router: Router?) async {
        guard let s = session, PathPolicy.isInTrash(trashPath) else { return }
        do {
            try await Task.detached { try s.store.deletePermanentlyFromTrash(path: trashPath) }.value
        } catch {
            log.error("permanent trash delete failed")
            return
        }
        if let r = router {
            if case let .trashedNote(openPath)? = r.detail, sameBytes(openPath, trashPath) {
                r.detail = nil
            }
            if r.usesStack, case let .trashedNote(openPath)? = r.path.last, sameBytes(openPath, trashPath) {
                r.path.removeLast()
            }
        }
        await noteSaved()
        syncImmediatelyIfReady()
    }

    func emptyTrash(router: Router?) async {
        guard let s = session else { return }
        let removed: [String] = await Task.detached {
            (try? s.store.emptyTrash()) ?? []
        }.value
        guard !removed.isEmpty else { return }
        if let r = router {
            if case .trashedNote? = r.detail {
                r.detail = nil
            }
            if r.usesStack {
                r.path.removeAll { route in
                    if case .trashedNote = route { return true }
                    return false
                }
            }
        }
        await noteSaved()
        syncImmediatelyIfReady()
    }

    // MARK: external file import (Drag-and-Drop)

    @discardableResult
    func importExternalFiles(urls: [URL], intoFolder folder: String) async -> [String] {
        guard let s = session, !urls.isEmpty else { return [] }
        let cleanFolder = folder.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let (imported, skippedSecrets, skippedTooLarge) = await Task.detached(priority: .userInitiated) { () -> ([String], Int, Int) in
            let read = ExternalNoteFileReader.readValidatedFiles(from: urls)
            var created: [String] = []
            var secrets = 0
            var tooLarge = read.skippedTooLarge
            for file in read.files {
                if let outcome = try? s.store.importMarkdownNote(suggestedName: file.name, text: file.text, intoFolder: cleanFolder) {
                    switch outcome {
                    case let .imported(path):
                        created.append(path)
                    case .skippedSecret:
                        secrets += 1
                    case .skippedTooLarge:
                        tooLarge += 1
                    case .skippedInvalid:
                        break
                    }
                }
            }
            return (created, secrets, tooLarge)
        }.value

        guard session === s else { return [] }
        if !imported.isEmpty {
            await noteSaved(changedPaths: imported)
            syncImmediatelyIfReady()
            if imported.count == 1 {
                showDeepLinkNotice(String(localized: "Imported 1 note"))
            } else {
                showDeepLinkNotice(String(localized: "Imported \(imported.count) notes"))
            }
        } else if skippedSecrets > 0 {
            showDeepLinkNotice(String(localized: "Skipped file: looks like a secret"))
        } else if skippedTooLarge > 0 {
            showDeepLinkNotice(String(localized: "Skipped file: over 1 MB"))
        }
        return imported
    }

    /// Deletes one or more notes.
    ///
    /// Default (parked): Apple Notes–style — store delete now, list closes the gap, short Undo chip.
    /// When `BlackHoleFeature.isEnabled`, plays the Metal black-hole / path-smear first, then deletes.
    /// Intensity defaults from the count (light for 1, full for ≥ 2); pass `.full` for a folder wipe.
    func requestDelete(paths: [String], intensity: BlackHoleIntensity? = nil) async {
        var unique = Self.uniquePaths(paths)
        guard !unique.isEmpty, let s = session else { return }
        // Flush any open editors being deleted before snapshotting, then mark them deleted so `.onDisappear -> finish()`
        // never resurrects unsaved edits or triggers a premature background sync during the Undo window.
        for editor in liveOpenEditors {
            if let openPath = editor.path,
               let matchIndex = unique.firstIndex(where: { PathPolicy.sameLocation($0, openPath) }) {
                await editor.saveNow(self)
                if let latestPath = editor.path {
                    unique[matchIndex] = latestPath
                }
                editor.discardForDelete()
                if openEditor === editor {
                    openEditor = liveOpenEditors.first { $0 !== editor }
                    activeEditorPath = openEditor?.path
                }
            }
        }
        // A second delete while Undo is up ends the previous offer (notes already gone).
        undoDismissTask?.cancel()
        undoDismissTask = nil
        blackHoleDeletedPlaceholders = []
        if case .undo = blackHole { blackHole = nil }

        var snaps: [DeletedNoteSnapshot] = []
        for path in unique {
            let body: String? = await Task.detached {
                try? s.store.read(path)
            }.value
            guard let body else {
                log.error("delete snapshot read failed")
                continue
            }
            snaps.append(DeletedNoteSnapshot(path: path, text: body))
        }
        // The session ended while the notes were read (Sign out and wipe): nothing of it is kept or offered back.
        guard session === s else { return }
        guard !snaps.isEmpty else { return }

        blackHoleSnapshots = snaps
        blackHoleIntensity = intensity ?? BlackHoleIntensity.forPathCount(snaps.count)

        if BlackHoleFeature.isEnabled {
            blackHole = .swirling(intensity: blackHoleIntensity, count: snaps.count)
            return
        }

        // Simple delete: remove now so the list can slide/dismiss like Apple Notes.
        for snap in snaps {
            do {
                try await Task.detached { try s.store.delete(path: snap.path) }.value
            } catch {
                log.error("delete failed")
            }
            noteFoldState.removeValue(forKey: PathKey(snap.path))
        }
        await noteSaved(changedPaths: snaps.map(\.path))
        // Ended during the deletes: its `dropSession` already cleared the snapshots, and no Undo appears.
        guard session === s else { return }
        recordAction(.delete(snapshots: snaps, placeholders: []))
        withAnimation(.easeInOut(duration: 0.28)) {
            blackHole = .undo(count: snaps.count)
        }
        scheduleUndoDismiss()
    }

    /// Folder delete: removes every note under the folder (and subfolders) with Undo, or removes an empty folder immediately.
    func requestDeleteFolder(path folder: String) async {
        guard let s = session else { return }
        let paths = await notePaths(underFolder: folder)
        if let r = router {
            if case let .folder(current)? = r.content,
               PathPolicy.sameLocation(current, folder) || PathPolicy.isInsideFolder(current, folder: folder) {
                r.content = nil
                r.detail = nil
            }
            r.path.removeAll { route in
                switch route {
                case let .folder(current):
                    return PathPolicy.sameLocation(current, folder) || PathPolicy.isInsideFolder(current, folder: folder)
                case let .note(notePath):
                    return PathPolicy.isInsideFolder(notePath, folder: folder)
                case let .compose(folder: current?, _):
                    return PathPolicy.sameLocation(current, folder) || PathPolicy.isInsideFolder(current, folder: folder)
                default:
                    return false
                }
            }
        }
        selectedNotePaths = selectedNotePaths.filter { !PathPolicy.isInsideFolder($0, folder: folder) }
        if !paths.isEmpty {
            await requestDelete(paths: paths, intensity: .full)
        }
        let removedPlaceholders: [String] = await Task.detached {
            (try? s.store.removeEmptyOrPlaceholderFolder(folder)) ?? []
        }.value
        if !paths.isEmpty, session === s, case .undo = blackHole {
            blackHoleDeletedPlaceholders = removedPlaceholders
            if !removedPlaceholders.isEmpty, case let .delete(snaps, _)? = actionUndoStack.last {
                actionUndoStack[actionUndoStack.count - 1] = .delete(snapshots: snaps, placeholders: removedPlaceholders)
            }
        } else if paths.isEmpty, !removedPlaceholders.isEmpty, session === s {
            recordAction(.delete(snapshots: [], placeholders: removedPlaceholders))
        }
        await noteSaved()
        if paths.isEmpty {
            syncImmediatelyIfReady()
        }
    }

    /// Paths of notes in `folder` and every subfolder.
    func notePaths(underFolder folder: String) async -> [String] {
        guard let s = session else { return [] }
        let all = await s.store.index.notes(inFolder: nil)
        return all.map(\.path).filter { PathPolicy.isInsideFolder($0, folder: folder) }
    }

    func blackHoleAnimationDidFinish() async {
        guard case .swirling = blackHole else { return }
        let snaps = blackHoleSnapshots
        guard let s = session else {
            blackHole = nil
            blackHoleSnapshots = []
            blackHoleDeletedPlaceholders = []
            return
        }
        for snap in snaps {
            do {
                try await Task.detached { try s.store.delete(path: snap.path) }.value
            } catch {
                log.error("delete failed")
            }
            noteFoldState.removeValue(forKey: PathKey(snap.path))
        }
        await noteSaved(changedPaths: snaps.map(\.path))
        guard session === s else { return }
        recordAction(.delete(snapshots: snaps, placeholders: blackHoleDeletedPlaceholders))
        blackHole = .undo(count: snaps.count)
        scheduleUndoDismiss()
    }

    func undoBlackHoleDelete() async {
        undoDismissTask?.cancel()
        undoDismissTask = nil
        let snaps = blackHoleSnapshots
        let placeholders = blackHoleDeletedPlaceholders
        blackHole = nil
        blackHoleSnapshots = []
        blackHoleDeletedPlaceholders = []
        guard session != nil, !snaps.isEmpty || !placeholders.isEmpty else { return }
        if !isApplyingActionHistory {
            if case let .delete(lastSnaps, _)? = actionUndoStack.last,
               lastSnaps.map(\.path) == snaps.map(\.path) {
                let popped = actionUndoStack.removeLast()
                actionRedoStack.append(popped)
            } else {
                actionRedoStack.append(.delete(snapshots: snaps, placeholders: placeholders))
            }
        }
        await restoreDeletedRecords(snapshots: snaps, placeholders: placeholders)
    }

    func dismissBlackHoleUndo() {
        undoDismissTask?.cancel()
        undoDismissTask = nil
        blackHole = nil
        blackHoleSnapshots = []
        blackHoleDeletedPlaceholders = []
        syncImmediatelyIfReady()
    }

    private func scheduleUndoDismiss() {
        undoDismissTask?.cancel()
        undoDismissTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(BlackHoleDeleteLogic.undoSeconds))
            guard !Task.isCancelled, let self else { return }
            if case .undo = self.blackHole {
                self.blackHole = nil
                self.blackHoleSnapshots = []
                self.blackHoleDeletedPlaceholders = []
                self.syncImmediatelyIfReady()
            }
        }
    }

    private static func uniquePaths(_ paths: [String]) -> [String] {
        var seen = Set<PathKey>()
        var out: [String] = []
        for p in paths {
            let key = PathKey(p)
            if seen.insert(key).inserted { out.append(p) }
        }
        return out
    }

    func resolve(_ item: AttentionItem, _ choice: AttentionChoice) async {
        guard let s = session else { return }
        do {
            try await Task.detached { try s.store.resolve(item, choice) }.value
        } catch {
            log.error("resolve failed")
        }
        await s.engine.noteSaved()
        await s.engine.refresh()
        await reloadLists()
        let affected = [item.path, item.copyPath].compactMap { $0 }
        if !affected.isEmpty, session === s {
            await updateBacklinks(forPaths: affected, in: s)
            scheduleSpotlightUpdate(paths: affected, for: s)
        }
        if s.isDemo || (sessionOwnerVerifiedThisLaunch && repoIssue == nil) {
            await s.engine.sync(.background)
        }
    }

    func freshSync() async {
        guard let s = session, s.isDemo || (sessionOwnerVerifiedThisLaunch && repoIssue == nil) else { return }
        await s.engine.freshSync()
        await reloadLists()
        if session === s, listPreferences.spotlightIndexingEnabled {
            scheduleSpotlightFullReindex(for: s)
        }
    }

    /// The Settings switch: its state changes in the same frame as the tap (no flick back while the engine is told),
    /// then the engine follows. A resume that `setPaused` refuses puts the switch back.
    func requestPaused(_ paused: Bool) {
        guard session != nil else { return }
        isUserPaused = paused
        Task { await setPaused(paused) }
    }

    func setPaused(_ paused: Bool) async {
        guard let s = session else { return }
        if !paused, !s.isDemo, (!sessionOwnerVerifiedThisLaunch || repoIssue != nil) {
            isUserPaused = s.isUserPaused
            return
        }
        isUserPaused = paused
        await s.engine.setPaused(paused)
        isUserPaused = s.isUserPaused
    }

    func syncNow() async {
        guard let s = session, s.isDemo || (sessionOwnerVerifiedThisLaunch && repoIssue == nil) else { return }
        await s.engine.sync(.manual)
    }

    var canRebuildSearchIndex: Bool {
        guard let s = session, !isRebuildingIndex else { return false }
        return s.isDemo || (sessionOwnerVerifiedThisLaunch && repoIssue == nil)
    }

    /// Rebuilds `index.sqlite` from local files on disk without wiping or re-downloading from GitHub.
    func rebuildSearchIndex() async {
        guard let s = session, canRebuildSearchIndex else { return }
        isRebuildingIndex = true
        indexRebuildProgress = nil
        indexRebuildNotice = nil
        indexRebuildFailed = false
        await saveAllOpenEditors()
        guard session === s else {
            isRebuildingIndex = false
            return
        }
        let taskID = UUID()
        indexRebuildTaskID = taskID
        let store = s.store
        let task = Task.detached(priority: .userInitiated) { [weak self] in
            try store.rebuildIndex { [weak self] done, total in
                Task { @MainActor [weak self] in
                    guard let self, self.isRebuildingIndex, self.indexRebuildTaskID == taskID, self.session === s else { return }
                    self.indexRebuildProgress = (done, total)
                }
            }
        }
        indexRebuildTask = task
        do {
            try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                task.cancel()
            }
            guard indexRebuildTaskID == taskID, session === s else { return }
            isRebuildingIndex = false
            indexRebuildProgress = nil
            indexRebuildTask = nil
            backlinkIndexedSessionId = nil
            spotlightIndexedRepoId = nil
            await reloadLists()
            guard indexRebuildTaskID == taskID, session === s else { return }
            indexRebuildNotice = String(localized: "Search index rebuilt")
            indexRebuildFailed = false
        } catch is CancellationError {
            if indexRebuildTaskID == taskID {
                isRebuildingIndex = false
                indexRebuildProgress = nil
                indexRebuildTask = nil
            }
        } catch {
            if indexRebuildTaskID == taskID {
                isRebuildingIndex = false
                indexRebuildProgress = nil
                indexRebuildTask = nil
                indexRebuildNotice = String(localized: "Couldn’t rebuild search index")
                indexRebuildFailed = true
            }
        }
    }

    /// Re-checks `GET /user` (matching `selection.userId` every time) and `/user/installations` before updating the
    /// session in place (including any renamed `default_branch`) without wiping local data or opening a second store.
    func retryCurrentRepository() async {
        guard let s = session, !s.isDemo, let acct = account else { return }
        guard let selection = s.selection ?? (try? acct.selectionStore.load()) else {
            await changeNotesRepository()
            return
        }
        openVerifyTask?.cancel()
        let taskID = UUID()
        openVerifyTaskID = taskID
        let task = Task { @MainActor [weak self] in
            defer {
                if self?.openVerifyTaskID == taskID {
                    self?.openVerifyTask = nil
                }
            }
            guard !Task.isCancelled, let self, self.session === s else { return }
            let user: GitHubAccount
            do {
                user = try await acct.discoveryClient().authenticatedUser()
            } catch is CancellationError {
                return
            } catch GitHubError.unauthorized {
                guard !Task.isCancelled, self.session === s else { return }
                self.sessionOwnerVerifiedThisLaunch = false
                self.accountCheckFailedForNetwork = false
                await s.engine.stop()
                self.clearLoadedNoteLists()
                self.repoIssue = selection.hasVerifiedOwner
                    ? .accountCheckFailed(unauthorized: true)
                    : .unverifiedOwner(slug: selection.slug)
                await self.cancelAndWipeSpotlight(repoId: s.repo.repoId)
                return
            } catch {
                guard !Task.isCancelled, self.session === s else { return }
                self.sessionOwnerVerifiedThisLaunch = false
                self.accountCheckFailedForNetwork = true
                await s.engine.stop()
                self.clearLoadedNoteLists()
                self.repoIssue = selection.hasVerifiedOwner
                    ? .accountCheckFailed(unauthorized: false)
                    : .unverifiedOwner(slug: selection.slug)
                return
            }

            guard !Task.isCancelled, self.session === s else { return }
            self.accountCheckFailedForNetwork = false
            if let expectedId = selection.userId, user.id != expectedId {
                self.sessionOwnerVerifiedThisLaunch = false
                await s.engine.stop()
                self.clearLoadedNoteLists()
                self.repoIssue = .accountMismatch(login: user.login)
                await self.cancelAndWipeSpotlight(repoId: s.repo.repoId)
                return
            }

            do {
                let candidate = try selection.withAccount(user)
                let verified = try await acct.discoveryClient().verifySelection(candidate)
                guard !Task.isCancelled, self.session === s else { return }
                let activeSession = try await self.applyVerifiedSelection(verified, to: s, account: acct)
                guard !Task.isCancelled, self.session === activeSession else { return }
                self.signedInUser = user
                self.sessionOwnerVerifiedThisLaunch = true
                self.repoIssue = nil
                await self.reloadLists()
                await activeSession.engine.start()
                await activeSession.engine.sync(.manual)
            } catch is CancellationError {
                return
            } catch SelectionVerificationError.publicRepo {
                guard !Task.isCancelled, self.session === s else { return }
                await s.engine.stop()
                if !selection.hasVerifiedOwner {
                    self.clearLoadedNoteLists()
                } else {
                    self.signedInUser = user
                    self.sessionOwnerVerifiedThisLaunch = true
                    await self.reloadLists()
                }
                self.repoIssue = .publicRepo(slug: selection.slug)
            } catch SelectionVerificationError.notListed {
                guard !Task.isCancelled, self.session === s else { return }
                await s.engine.stop()
                if !selection.hasVerifiedOwner {
                    self.clearLoadedNoteLists()
                } else {
                    self.signedInUser = user
                    self.sessionOwnerVerifiedThisLaunch = true
                    await self.reloadLists()
                }
                self.repoIssue = .notListed(slug: selection.slug)
            } catch SelectionVerificationError.truncated {
                guard !Task.isCancelled, self.session === s else { return }
                await s.engine.stop()
                if !selection.hasVerifiedOwner {
                    self.clearLoadedNoteLists()
                } else {
                    self.signedInUser = user
                    self.sessionOwnerVerifiedThisLaunch = true
                    await self.reloadLists()
                }
                self.repoIssue = .truncated(slug: selection.slug)
            } catch {
                guard !Task.isCancelled, self.session === s else { return }
                await s.engine.stop()
                if !selection.hasVerifiedOwner {
                    self.clearLoadedNoteLists()
                    self.accountCheckFailedForNetwork = true
                    self.repoIssue = .unverifiedOwner(slug: selection.slug)
                } else {
                    self.signedInUser = user
                    if self.repoIssue == nil || self.repoIssue == .accountCheckFailed(unauthorized: false) {
                        self.sessionOwnerVerifiedThisLaunch = false
                        self.accountCheckFailedForNetwork = true
                        self.clearLoadedNoteLists()
                        self.repoIssue = .accountCheckFailed(unauthorized: false)
                    } else {
                        self.sessionOwnerVerifiedThisLaunch = true
                    }
                }
            }
        }
        openVerifyTask = task
        await task.value
    }

    static var unlinkedNotesMessage: String {
        String(localized: "The notes on this device aren’t tied to a GitHub account yet. Choose Sign out and wipe, then connect again. Your notes on GitHub aren’t touched.")
    }
    static var accountCheckCouldNotRunMessage: String {
        String(localized: "We couldn’t check which GitHub account you used. Check your connection and try again.")
    }

    /// Records why a sign-in was not accepted, where the person will see it, and says so to the caller.
    private func refuseSignIn(_ message: String, differentAccount: Bool = false) -> SignInOutcome {
        reSignInError = message
        return .refused(message, differentAccount: differentAccount)
    }

    /// An approved sign-in. `verifiedUser` is the account `GET /user` already named for exactly this `pair` (the
    /// sign-in model asked right after approval): nothing is asked twice. Without it, a
    /// re-sign-in asks here, before anything is saved.
    ///
    /// Every way out leaves something to read: `reSignInError`, `phase == .failed`, or the next screen. The result
    /// says which kind it was.
    @discardableResult
    func signedIn(pair: TokenPair, verifiedUser: GitHubAccount? = nil) async -> SignInOutcome {
        // A demo or sample session never accepts a real sign-in.
        if options.demo || sampleMode || session?.isDemo == true {
            onboardingLog.info("signedIn: refused, sample notes in use")
            return refuseSignIn(String(localized: "You’re using sample notes. Leave them from Settings, then connect GitHub."))
        }
        guard let acct = account else {
            onboardingLog.error("signedIn: refused, no account")
            showSignIn = false
            let message = String(localized: "Brain Notes couldn’t finish connecting. Close and reopen the app, then try again.")
            phase = .failed(message)
            return .refused(message, differentAccount: false)
        }

        let storedSelection = session?.selection ?? (try? acct.selectionStore.load())
        if session != nil || storedSelection != nil {
            onboardingLog.info("signedIn: branch re-sign-in with notes on this device")
            guard let existingSelection = storedSelection else {
                onboardingLog.error("signedIn: refused, session without a selection")
                return refuseSignIn(Self.unlinkedNotesMessage)
            }
            // BN-02 / NB-04: Verify the candidate token against GET /user BEFORE saving to the Keychain or starting sync,
            // and capture the latest TokenPair from the candidate store in case refresh rotated a single-use refresh token.
            // A `verifiedUser` from the confirmation screen has had that check, for this very pair.
            let candidateUser: GitHubAccount
            let verifiedPair: TokenPair
            if let verifiedUser {
                (candidateUser, verifiedPair) = (verifiedUser, pair)
            } else {
                do {
                    (candidateUser, verifiedPair) = try await acct.verifyCandidateToken(pair)
                } catch {
                    onboardingLog.error("signedIn: refused, could not check the account")
                    return refuseSignIn(Self.accountCheckCouldNotRunMessage)
                }
            }
            guard let expectedUserId = existingSelection.userId else {
                onboardingLog.error("signedIn: refused, notes not tied to an account")
                return refuseSignIn(Self.unlinkedNotesMessage)
            }
            guard candidateUser.id == expectedUserId else {
                onboardingLog.error("signedIn: refused, different account")
                return refuseSignIn(Self.accountMismatchMessage(login: candidateUser.login), differentAccount: true)
            }

            let refreshedSelection = (try? existingSelection.withAccount(candidateUser)) ?? existingSelection
            do {
                try await acct.saveTokens(verifiedPair)
                try? acct.selectionStore.save(refreshedSelection)
            } catch {
                onboardingLog.error("signedIn: could not store the sign-in")
                showSignIn = false
                let message = String(localized: "Could not store the sign-in in the Keychain.")
                phase = .failed(message)
                return .refused(message, differentAccount: false)
            }
            showSignIn = false
            reSignInError = nil
            signedInUser = candidateUser
            sessionOwnerVerifiedThisLaunch = true
            accountCheckFailedForNetwork = false

            if let s = session {
                openVerifyTask?.cancel()
                openVerifyTask = nil
                try? s.updateVerifiedSelection(refreshedSelection)
                repoIssue = nil
                await reloadLists()
                await s.engine.signedIn()
                let snap = await s.engine.snapshot
                if repoIssue == nil,
                   currentPhase == .active,
                   snap.state != .accessLost,
                   snap.state != .installationTruncated,
                   snap.state != .publicRepo,
                   snap.state != .signedOut {
                    if case .accountMismatch = snap.state {} else if case .accountCheckFailed = snap.state {} else {
                        await s.engine.resumePolling()
                    }
                }
            } else {
                do {
                    let s = try sessions.live(acct, refreshedSelection)
                    session = s
                    repoIssue = nil
                    listen(to: s)
                    await reloadLists()
                    phase = .ready
                    launchRepairAndVerify(session: s, stored: refreshedSelection, account: acct)
                } catch {
                    onboardingLog.error("signedIn: could not open the local data")
                    let message = String(localized: "Could not open the local data.")
                    phase = .failed(message)
                    return .refused(message, differentAccount: false)
                }
            }
            return .connected
        }

        onboardingLog.info("signedIn: branch first-time sign-in")
        firstSignInGeneration += 1
        let firstRun = firstSignInGeneration
        firstSignInInFlight = true
        defer {
            if firstRun == firstSignInGeneration { firstSignInInFlight = false }
        }
        guard let base = try? sessions.baseFolder() else {
            onboardingLog.error("signedIn: could not open the local data")
            showSignIn = false
            let message = String(localized: "Could not open the local data.")
            phase = .failed(message)
            return .refused(message, differentAccount: false)
        }
        acct.selectionStore.clear()
        do {
            try await wipeUnboundBrainFolder(baseFolder: base)
        } catch {
            onboardingLog.error("signedIn: could not clear leftover local data")
            showSignIn = false
            phase = .failed(Self.repoSwitchWipeFailedMessage)
            return .refused(Self.repoSwitchWipeFailedMessage, differentAccount: false)
        }
        await cancelAndWipeSpotlight(repoId: nil)
        guard firstRun == firstSignInGeneration else { return .cancelled }

        reSignInError = nil
        signedInUser = nil
        do {
            try await acct.saveTokens(pair)
        } catch {
            onboardingLog.error("signedIn: could not store the sign-in")
            showSignIn = false
            let message = String(localized: "Could not store the sign-in in the Keychain.")
            phase = .failed(message)
            return .refused(message, differentAccount: false)
        }
        guard firstRun == firstSignInGeneration else { return await forgetCancelledFirstSignIn(acct) }
        showSignIn = false
        // Check the signed-in account and current installations immediately, then open GitHub's install/configure page
        // right away without landing on an in-app Choose notes screen first or auto-picking an ungranted repository.
        isAwaitingInitialGitHubGrant = true
        discoveryState = .loading

        let user: GitHubAccount
        if let verifiedUser {
            signedInUser = verifiedUser
            user = verifiedUser
        } else {
            do {
                let fetched = try await acct.discoveryClient().authenticatedUser()
                guard firstRun == firstSignInGeneration else { return await forgetCancelledFirstSignIn(acct) }
                signedInUser = fetched
                user = fetched
            } catch GitHubError.unauthorized {
                guard firstRun == firstSignInGeneration else { return await forgetCancelledFirstSignIn(acct) }
                onboardingLog.error("signedIn: initial account check unauthorized")
                isAwaitingInitialGitHubGrant = false
                signedInUser = nil
                discoveryState = .failed(String(localized: "GitHub didn’t accept this sign-in. Sign out and connect again."))
                phase = .needsRepoSelection
                return .connected
            } catch {
                guard firstRun == firstSignInGeneration else { return await forgetCancelledFirstSignIn(acct) }
                onboardingLog.error("signedIn: initial account check failed")
                isAwaitingInitialGitHubGrant = false
                repoSelectionAutoSelect = true
                signedInUser = nil
                discoveryState = .failed(String(localized: "Couldn’t reach GitHub to load your notes list. Check your connection and try again."))
                phase = .needsRepoSelection
                return .connected
            }
        }

        let initialResult: DiscoveryResult
        do {
            initialResult = try await acct.discoveryClient().listAccessibleRepositories()
        } catch GitHubError.unauthorized {
            guard firstRun == firstSignInGeneration else { return await forgetCancelledFirstSignIn(acct) }
            onboardingLog.error("signedIn: initial installation check unauthorized")
            isAwaitingInitialGitHubGrant = false
            signedInUser = nil
            discoveryState = .failed(String(localized: "GitHub didn’t accept this sign-in. Sign out and connect again."))
            phase = .needsRepoSelection
            return .connected
        } catch {
            guard firstRun == firstSignInGeneration else { return await forgetCancelledFirstSignIn(acct) }
            onboardingLog.error("signedIn: initial installation check failed")
            isAwaitingInitialGitHubGrant = false
            repoSelectionAutoSelect = true
            discoveryState = .failed(String(localized: "Couldn’t reach GitHub to load your notes list. Check your connection and try again."))
            phase = .needsRepoSelection
            return .connected
        }

        guard firstRun == firstSignInGeneration else { return await forgetCancelledFirstSignIn(acct) }
        lastKnownInstallations = initialResult.installations
        discoveryState = .loaded(initialResult)
        logDiscovery(initialResult)

        // Second-device fast path: if the user already granted Brain Notes access to at least one
        // private repository (for example, on their iPhone), show the in-app Choose Notes picker
        // immediately for a 1-click connect instead of bouncing them out to GitHub again.
        if !initialResult.privateRepositories.isEmpty {
            isAwaitingInitialGitHubGrant = false
            initialGrantBaseline = nil
            repoSelectionAutoSelect = false
            phase = .needsRepoSelection
            return .connected
        }

        guard let accessURL = try? acct.config.accessManagementURL(
            installations: initialResult.installations,
            preferredAccountLogin: user.login
        ) else {
            isAwaitingInitialGitHubGrant = false
            discoveryState = .failed(String(localized: "This app build has an invalid GitHub App address."))
            phase = .needsRepoSelection
            return .connected
        }

        repoSelectionAutoSelect = true
        initialGrantBaseline = AccessBaseline(initialResult)
        startAccessSession(
            url: accessURL,
            mode: .initialAfterSignIn,
            initialBaseline: AccessBaseline(initialResult),
            skipImmediateCheck: true
        )
        return .connected
    }

    /// A first sign-in that was cancelled while it waited: whatever it saved comes out of the Keychain again.
    private func forgetCancelledFirstSignIn(_ acct: BrainAccount) async -> SignInOutcome {
        onboardingLog.info("signedIn: first sign-in was cancelled, forgetting it")
        if session == nil, (try? acct.selectionStore.load()) == nil {
            acct.tokens.clear()
            await acct.manager.reload()
        }
        return .cancelled
    }

    /// Whether Open GitHub can reopen the access page of a first sign-in that is waiting on GitHub.
    var canReopenGitHubForInitialGrant: Bool {
        isAwaitingInitialGitHubGrant && !isSelectingRepository && account != nil
    }

    /// Open GitHub while a first sign-in waits on the access page (it was closed, is behind the app, or never showed):
    /// the same page again, with the same starting point, so a grant made there is still noticed.
    func reopenGitHubForInitialGrant() {
        guard canReopenGitHubForInitialGrant, !options.demo, let acct = account else { return }
        guard let url = try? preferredAccessURL(account: acct) else { return }
        onboardingLog.info("access page reopened while waiting for GitHub")
        // A look at the list that the last page's close started is replaced by this page's own.
        discoveryTask?.cancel()
        discoveryTask = nil
        startAccessSession(
            url: url,
            mode: .initialAfterSignIn,
            initialBaseline: initialGrantBaseline ?? activeAccessBaseline,
            skipImmediateCheck: true
        )
    }

    /// Cancel or "Use a different account" during a first sign-in, before any notes were chosen: GitHub's page closes,
    /// every wait stops, and the sign-in comes out of the Keychain, so the next launch starts at Connect. Does nothing
    /// when notes are on this device (a re-sign-in never reaches this state) or nothing is in flight.
    func cancelFirstTimeSignIn() async {
        guard !options.demo, session == nil, phase == .needsSignIn,
              isAwaitingInitialGitHubGrant || firstSignInInFlight,
              let acct = account else { return }
        onboardingLog.info("first sign-in cancelled before notes were chosen")
        firstSignInGeneration += 1
        firstSignInInFlight = false
        stopAccessPollingFlags()
        discoveryTask?.cancel()
        discoveryTask = nil
        activeAccessMode = nil
        activeAccessBaseline = nil
        pendingAccessReturn = nil
        initialGrantBaseline = nil
        isAwaitingInitialGitHubGrant = false
        repoSelectionAutoSelect = false
        awaitingInstallAfterCreate = false
        lastKnownInstallations = nil
        signedInUser = nil
        discoveryState = .loading
        webSession.cancel()
        guard (try? acct.selectionStore.load()) == nil else { return }
        acct.tokens.clear()
        await acct.manager.reload()
    }

    private func wipeUnboundBrainFolder(baseFolder base: URL) async throws {
        let brainDir = base.appendingPathComponent("Brain", isDirectory: true)
        try await Task.detached(priority: .userInitiated) {
            try LegacyBrainMigration.wipeFolderNoFollow(brainDir)
        }.value
    }

    /// Saves any open editor buffer to disk first, then answers whether the local journal has unsynced edits so the UI
    /// can warn and require explicit confirmation before switching repositories.
    func checkUnsyncedBeforeRepoSwitch() async -> Bool {
        await saveAllOpenEditors()
        return hasUnsyncedEdits
    }

    /// Opens the in-app Choose Notes sheet immediately and refreshes already-granted repositories via GitHub's API,
    /// without forcing a browser trip. Users can switch between already-granted repos in one click or open GitHub
    /// on demand from inside the sheet. Local notes are wiped only inside `selectRepository` after a different
    /// private repository is confirmed and verified.
    func changeNotesRepository() async {
        clearPendingPageDeepLink()
        guard let s = session else { return }
        if s.isDemo {
            await leaveSampleNotes()
            return
        }
        await saveAllOpenEditors()
        guard account != nil || options.demo else { return }
        stopAccessPollingFlags()
        activeAccessMode = nil
        activeAccessBaseline = nil
        pendingAccessReturn = nil
        awaitingInstallAfterCreate = false
        repoSelectionAutoSelect = false
        isSwitchingRepositories = false
        isPresentingRepoPicker = true
        await refreshDiscovery(autoSelectSinglePrivate: false)
    }

    func signOutAndWipe() async {
        let s = session
        let acct = account
        guard s != nil || acct != nil else { return }
        phase = .loading
        repoIssue = nil
        accountCheckFailedForNetwork = false
        reSignInError = nil
        signedInUser = nil
        showSignIn = false
        privateBrowser = false
        awaitingAccessReturn = false
        lastKnownInstallations = nil
        onboardingLog.info("signed out and wiped")
        let previousSpotlight = spotlightTask
        dropSession()
        await cancelAndWipeSpotlight(repoId: nil, after: previousSpotlight)
        // Back to Connect, not Welcome, also for someone who signed in before these screens existed.
        defaults.set(true, forKey: Self.onboardedKey)
        do {
            if let s {
                try await s.signOutAndWipe()
                if let acct {
                    acct.tokens.clear()
                    await acct.manager.reload()
                }
            } else if let acct {
                try await acct.signOutAndWipe()
            }
        } catch {
            log.error("wipe failed")
            // The tokens are gone, the notes are not. Connect would hide that, so say it instead.
            phase = .failed(Self.wipeFailedMessage)
            return
        }
        startedOnce = false
        if let router { await start(router: router) }
    }

    /// Shown instead of Connect when the notes outlived a wipe: the user must know they are still here.
    static var wipeFailedMessage: String {
        String(localized: "You're signed out, but some notes could not be deleted from this device. Open Brain Notes again, sign in, and choose Sign out and wipe in Settings to try again.")
    }

    static var repoSwitchWipeFailedMessage: String {
        String(localized: "Some notes from the previous repository could not be deleted from this device. Open Brain Notes again and choose Sign out and wipe in Settings before switching.")
    }
}

/// How the model opens its account and sessions. Tests pass their own: tokens in memory, a transport that refuses
/// every request, a throwaway folder. So no test can reach the Keychain or GitHub.
@MainActor
struct SessionFactory {
    var baseFolder: () throws -> URL
    /// Read without opening a live session, which a device in sample mode never needs.
    var tokensExist: () -> Bool
    var account: (URL) throws -> BrainAccount
    var openVerified: (BrainAccount, SelectedRepo) async throws -> BrainSession
    var live: (BrainAccount, SelectedRepo) throws -> BrainSession
    var demo: (URL) async throws -> BrainSession
    /// Removes the tokens without opening a session: the first launch of a new install (`installedKey`).
    var clearTokens: () -> Void
    var installPollInterval: Duration = .seconds(3)
    var usesSystemSideEffects = false
    var spotlight: any SpotlightIndexing = NoOpSpotlightIndexer()

    static let standard = SessionFactory(
        baseFolder: {
            #if DEBUG
            // Demo only. `previewRoot` is nil unless this process was launched as a demo with -BNPreviewRoot.
            if let root = LaunchOptions.current.previewRoot {
                try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
                return root
            }
            #endif
            return try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        },
        tokensExist: {
            // As `BrainSession.hasTokens`: a token that cannot be read right now still counts, any other failure does not.
            KeychainTokenStore().holdsTokens()
        },
        account: { base in
            BrainAccount(config: AppConfig(info: Bundle.main.infoDictionary ?? [:]), baseFolder: base)
        },
        openVerified: { account, selection in
            try await BrainSession.openVerified(
                account: account,
                selection: selection,
                deviceLabel: deviceLabel
            )
        },
        live: { account, selection in
            try BrainSession.live(
                account: account,
                selection: selection,
                deviceLabel: deviceLabel
            )
        },
        demo: { base in
            let fixtures = await Task.detached { bundledFixtures() }.value
            return try await BrainSession.demo(fixtures: fixtures, baseFolder: base)
        },
        clearTokens: {
            KeychainTokenStore().clear()
        },
        installPollInterval: .seconds(3),
        usesSystemSideEffects: true,
        spotlight: SystemSpotlightIndexer())

    private static var deviceLabel: String {
        #if os(iOS)
        UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "iphone"
        #else
        "mac"
        #endif
    }

    /// The bundled demo set, or the small built-in one if the demo set is not in this build.
    private nonisolated static func bundledFixtures() -> [(path: String, text: String)] {
        for name in ["demo-brain", "DemoFixtures"] {
            if let url = Bundle.main.url(forResource: name, withExtension: nil) {
                let notes = DemoBrain.load(from: url)
                if !notes.isEmpty { return notes }
            }
        }
        return [("README.md", "# Demo\nNo fixtures in this build.\n")]
    }
}

#if os(iOS)
/// Holds a background task id for a completion handler that may run on any thread.
private final class BackgroundTaskBox: @unchecked Sendable {
    var id: UIBackgroundTaskIdentifier = .invalid
    @MainActor func end() {
        if id != .invalid {
            UIApplication.shared.endBackgroundTask(id)
            id = .invalid
        }
    }
}
#endif

/// Navigation for both layouts: a stack on iPhone, three columns on Mac.
enum Route: Hashable {
    case allNotes
    case rootNotes
    case folder(String)
    case inbox
    case trash
    case trashedNote(String)
    case note(String)
    /// New note. The folder is nil for the home screen: the note goes to `_inbox`.
    case compose(folder: String?, id: UUID)
    case attention
    case attentionItem(Int64)
    case settings
}

@MainActor @Observable
final class Router {
    private(set) var usesStack: Bool
    var path: [Route] = []
    /// Mac and iPad regular width: middle column (a list) and right column (a note or a detail).
    var content: Route?
    var detail: Route?

    init(usesStack: Bool) { self.usesStack = usesStack }

    /// Adapts navigation state smoothly when an iPad window resizes between Regular (3-column split) and Compact (stack).
    func setUsesStack(_ stack: Bool) {
        guard usesStack != stack else { return }
        if stack {
            var nextPath: [Route] = []
            if let c = content { nextPath.append(c) }
            if let d = detail { nextPath.append(d) }
            path = nextPath
            usesStack = true
        } else {
            var nextContent: Route?
            var nextDetail: Route?
            for route in path {
                switch route {
                case .allNotes, .rootNotes, .folder, .inbox, .trash, .attention:
                    nextContent = route
                    nextDetail = nil
                case .note, .trashedNote, .compose, .attentionItem, .settings:
                    nextDetail = route
                }
            }
            content = nextContent ?? listRoute(forDetail: nextDetail) ?? content ?? .inbox
            detail = nextDetail
            path = []
            usesStack = false
        }
    }

    /// The middle-column list that best explains a detail route when a compact stack widens.
    /// Search can open a note without pushing its source list first, so the note path itself
    /// is the only reliable evidence for whether that list is a folder, Inbox, or root Notes.
    private func listRoute(forDetail detail: Route?) -> Route? {
        guard let detail else { return nil }
        switch detail {
        case let .note(path):
            return listRoute(forNotePath: path)
        case let .compose(folder, _):
            guard let folder else { return .inbox }
            if folder.isEmpty { return .rootNotes }
            return PathPolicy.isInbox(folder) ? .inbox : .folder(folder)
        case .trashedNote:
            return .trash
        case .attentionItem:
            return .attention
        case .settings, .allNotes, .rootNotes, .folder, .inbox, .trash, .attention:
            return nil
        }
    }

    private func listRoute(forNotePath path: String) -> Route {
        if PathPolicy.isInInbox(path) { return .inbox }
        let folder = SearchIndex.folder(of: path)
        return folder.isEmpty ? .rootNotes : .folder(folder)
    }

    func open(_ route: Route) {
        if usesStack {
            path.append(route)
            return
        }
        switch route {
        case .allNotes, .rootNotes, .folder, .inbox, .trash, .attention:
            content = route
            detail = nil
        case .note, .trashedNote, .compose, .attentionItem, .settings:
            detail = route
        }
    }

    /// A note moved or vanished under the screen showing it.
    func replaceTop(with route: Route?) {
        if usesStack {
            if !path.isEmpty { path.removeLast() }
            if let route { path.append(route) }
        } else {
            detail = route
        }
    }

    func reset() {
        path = []
        content = nil
        detail = nil
    }

    /// `-BNScreen` and `-BNHebrew`: open a screen directly, for screenshots and UI tests.
    func applyDeepLink(options: LaunchOptions, attention: [AttentionItem]) {
        let sampleFolder = "reading"
        let sampleNote = "reading/01-zero-to-one-secrets.md"
        let hebrewNote = "עברית/סודות-ועקרונות.md"
        switch options.screen {
        case "list":
            open(.folder(sampleFolder))
        case "note", "edit":
            open(.folder(sampleFolder))
            open(.note(options.hebrew ? hebrewNote : sampleNote))
        case "editor-spike":
            open(.folder("עברית"))
            open(.note("עברית/בדיקת-עורך.md"))
        case "algorithm":
            open(.folder("reading"))
            open(.note("reading/00-the-algorithm.md"))
        case "live":
            // Screenshot helper: The Prince study note, editing, no StyleTimingLine.
            open(.folder("reading"))
            open(.note("reading/the-prince-virtue-fortune.md"))
        case "table":
            // A note with a table, in the editor: English, or Hebrew with `-BNHebrew`.
            let folder = options.hebrew ? "עברית" : "health"
            open(.folder(folder))
            open(.note(options.hebrew ? "עברית/תקציב-טיול.md" : "health/running-log.md"))
        case "compose":
            open(.compose(folder: nil, id: UUID()))
        case "inbox":
            open(.inbox)
        case "attention":
            open(.attention)
        case "conflict":
            open(.attention)
            if let item = attention.first(where: { $0.reason == "conflict-copy" && $0.detail != "deleted-remotely" }) {
                open(.attentionItem(item.id))
            }
        case "settings":
            open(.settings)
        default:
            if options.hebrew {
                open(.folder("עברית"))
                open(.note(hebrewNote))
            }
        }
    }
}

import BrainNotesKit
import SwiftUI

/// The first-run screens, in order. `-BNScreen welcome|connect|code|choose` opens one directly.
/// Welcome and Connect are the same screen: a fresh install and a return to sign-in both offer GitHub
/// and sample notes, with no extra Continue step. The two cases stay so a launch can still open either,
/// and so leaving the device code returns to Connect rather than replaying a separate welcome.
enum OnboardingStep: Hashable {
    case welcome, connect, deviceCode, chooseNotes
}

/// The first-run screen, the device code (which, once signed in, waits on GitHub's access page), and choosing notes
/// when GitHub granted several or none. There is no confirm step and no ready screen: exactly one granted private
/// repository goes straight to the notes. `AppModel.showsOnboarding` decides whether this is on screen at all;
/// transitions use default `NavigationStack` pushes with Reduce Motion left to the system.
struct OnboardingFlow: View {
    private enum Destination: Hashable {
        case deviceCode
        case chooseNotes
    }

    @Environment(AppModel.self) private var app
    @AppStorage(AppModel.onboardedKey) private var onboarded = false
    @State private var initialStep: OnboardingStep
    @State private var path: [Destination]
    @State private var signIn: SignInModel

    init(start: OnboardingStep, signIn: SignInModel = SignInModel()) {
        _initialStep = State(initialValue: start)
        let startingPath: [Destination]
        switch start {
        case .welcome, .connect:
            startingPath = []
        case .deviceCode:
            startingPath = [.deviceCode]
        case .chooseNotes:
            startingPath = [.chooseNotes]
        }
        _path = State(initialValue: startingPath)
        _signIn = State(initialValue: signIn)
    }

    /// The model sets this once notes open (or the sample notes do), and `signOutAndWipe` sets it too. Either store
    /// counts: `@AppStorage` follows the view's defaults, and the model writes its own.
    private var finishedFirstRun: Bool {
        onboarded || app.defaults.bool(forKey: AppModel.onboardedKey)
    }

    private var rootIdentifier: String {
        (finishedFirstRun || initialStep == .connect) ? "onboarding.connect" : "onboarding.welcome"
    }

    var body: some View {
        NavigationStack(path: $path) {
            StartView(id: rootIdentifier, onSignIn: beginSignIn, onSample: beginSample)
                #if os(iOS)
                .navigationBarTitleDisplayMode(.inline)
                #endif
                .navigationDestination(for: Destination.self) { destination in
                    destinationView(for: destination)
                        #if os(iOS)
                        .navigationBarTitleDisplayMode(.inline)
                        #endif
                }
        }
        // The asset itself: on a Mac, `Color.accentColor` can follow the system's accent setting.
        .tint(Color("AccentColor"))
        .task {
            syncPathWithModel()
            if initialStep == .deviceCode, signIn.step == .start {
                signIn.begin(app)
            }
        }
        .onChange(of: signIn.step) { _, _ in
            syncPathWithModel()
        }
        .onChange(of: app.phase) { oldPhase, newPhase in
            if oldPhase != .needsSignIn, newPhase == .needsSignIn {
                signIn.cancel()
                initialStep = .connect
                path = []
            } else {
                syncPathWithModel()
            }
        }
        .onChange(of: app.reSignInError) { _, err in
            // A refusal that came from this screen's own sign-in is shown on the code screen, with its choices.
            if err != nil, !signIn.ownsOutcome {
                signIn.cancel()
                initialStep = .connect
                path = []
            }
        }
        .onDisappear { signIn.cancel() }
    }

    @ViewBuilder
    private func destinationView(for destination: Destination) -> some View {
        switch destination {
        case .deviceCode:
            DeviceCodeView(model: signIn, onCancel: cancelSignIn)
                .navigationBarBackButtonHidden(true)
        case .chooseNotes:
            ChooseNotesView()
                .navigationBarBackButtonHidden(true)
        }
    }

    /// The code screen stays on through sign-in and the wait on GitHub; choosing notes is pushed only when GitHub
    /// granted several repositories, "All repositories", or none. One granted private repository opens the notes,
    /// which takes this whole flow off screen.
    private func syncPathWithModel() {
        if app.phase == .needsRepoSelection, path.last != .chooseNotes {
            path.append(.chooseNotes)
        }
    }

    /// Cancel on the code screen, also while it waits on GitHub: the page closes, and a first sign-in that was
    /// already saved is forgotten, so this is never a dead end.
    private func cancelSignIn() {
        app.webSession.cancel()
        signIn.cancel()
        initialStep = .connect
        path = []
        Task { await app.cancelFirstTimeSignIn() }
    }

    private func beginSignIn() {
        // A new run: the shared browser again, and last time's refusal off the screen.
        app.beginOnboardingRun()
        signIn.begin(app)
        path = [.deviceCode]
    }

    private func beginSample() {
        Task { await app.startSampleNotes() }
    }
}

// MARK: - First screen

/// Welcome and Connect as one screen: the mark and wordmark, one line about what the app is,
/// then Connect GitHub and the sample notes.
private struct StartView: View {
    @Environment(AppModel.self) private var app
    @Environment(\.colorScheme) private var colorScheme
    let id: String
    let onSignIn: () -> Void
    let onSample: () -> Void

    var body: some View {
        OnboardingPage(id: id) {
            VStack(spacing: 26) {
                VStack(spacing: 18) {
                    BrainMark(side: 84, animated: true)
                    VStack(spacing: 8) {
                        Text(verbatim: "Inkwell")
                            .font(InkwellTypography.wordmark(size: 44))
                            .accessibilityIdentifier("onboarding.title")
                        Text("Private Markdown notes, synced with GitHub.")
                            .font(.title3)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.top, 24)

                Text("No Inkwell server. Your sign-in stays on this device.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
        } bottom: {
            VStack(spacing: 12) {
                if let reSignInError = app.reSignInError {
                    Text(reSignInError)
                        .font(.footnote)
                        .foregroundStyle(.red)
                        .multilineTextAlignment(.center)
                        .accessibilityIdentifier("onboarding.reSignInError")
                    Button("Sign out and wipe", role: .destructive) {
                        Task { await app.signOutAndWipe() }
                    }
                    .font(.footnote.weight(.semibold))
                    .accessibilityIdentifier("onboarding.wipeForNewAccount")
                }
                if !app.isDeviceOnline || app.snapshot.state == .offline {
                    Label {
                        Text("You’re offline. Try Sample Notes now and connect later.")
                    } icon: {
                        InkwellGlyph(.offline, side: 14, ink: .secondary)
                    }
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.bottom, 2)
                    .accessibilityIdentifier("onboarding.offline")
                }
                Button(action: onSignIn) {
                    Label {
                        Text("Connect GitHub")
                    } icon: {
                        InkwellGlyph(.key, side: 16, ink: colorScheme == .dark ? .black : .white)
                    }
                }
                .buttonStyle(.onboarding(.ink))
                .keyboardShortcut(.defaultAction)
                .accessibilityIdentifier("signin.start")
                Button("Try with Sample Notes", action: onSample)
                    .buttonStyle(.onboarding(.quiet))
                    .accessibilityIdentifier("onboarding.sample")
            }
        }
    }
}

// MARK: - Choose your notes

struct ChooseNotesView: View {
    @Environment(AppModel.self) private var app
    @Environment(\.colorScheme) private var scheme
    @State private var pendingUnsyncedSwitch: DiscoveredRepo?
    @State private var selectingRepoId: Int64?

    private var isSwitchingExistingSession: Bool {
        app.session != nil
    }

    private var currentRepoId: Int64? {
        guard app.repoIssue == nil else { return nil }
        return app.session?.repo.repoId
    }

    var body: some View {
        content
            #if os(iOS)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    if isSwitchingExistingSession {
                        Button("Cancel") {
                            app.cancelRepoSwitch()
                        }
                        .accessibilityIdentifier("onboarding.cancelSwitch")
                    } else {
                        Button("Sign out") {
                            Task { await app.signOutAndWipe() }
                        }
                        .accessibilityIdentifier("onboarding.signOut")
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        Task { await app.refreshDiscovery(autoSelectSinglePrivate: false) }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .disabled(app.discoveryState == .loading || app.isSelectingRepository)
                    .accessibilityLabel("Refresh")
                    .accessibilityIdentifier("onboarding.refreshRepos")
                }
            }
            #endif
            .confirmationDialog(
                "Unsynced changes on this device",
                isPresented: Binding(
                    get: { pendingUnsyncedSwitch != nil },
                    set: { if !$0 { pendingUnsyncedSwitch = nil } }
                )
            ) {
                if let repo = pendingUnsyncedSwitch {
                    Button("Switch to \(repo.name)", role: .destructive) {
                        pendingUnsyncedSwitch = nil
                        commitSelection(repo)
                    }
                    .accessibilityIdentifier("onboarding.switchRepo.confirm")
                }
                Button("Cancel", role: .cancel) {
                    pendingUnsyncedSwitch = nil
                }
            } message: {
                Text("Some notes on this device haven’t synced to GitHub yet. Switching replaces this local copy; GitHub keeps what’s already synced.")
            }
    }

    private func handleSelect(_ repo: DiscoveredRepo) {
        guard repo.isPrivate, !app.isSelectingRepository else { return }
        if isSwitchingExistingSession, let currentRepoId, repo.repoId == currentRepoId {
            app.cancelRepoSwitch()
            return
        }
        Task {
            if isSwitchingExistingSession, await app.checkUnsyncedBeforeRepoSwitch() {
                pendingUnsyncedSwitch = repo
            } else {
                commitSelection(repo)
            }
        }
    }

    private func commitSelection(_ repo: DiscoveredRepo) {
        selectingRepoId = repo.repoId
        Task {
            await app.selectRepository(repo, fromSettingsSwitch: isSwitchingExistingSession)
            selectingRepoId = nil
        }
    }

    @ViewBuilder private var signedInBanner: some View {
        if let user = app.signedInUser ?? fallbackSignedInUser {
            Text("Signed in as @\(user.login)")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("onboarding.signedInAs")
        }
    }

    private var fallbackSignedInUser: GitHubAccount? {
        guard let login = app.session?.selection?.userLogin,
              let id = app.session?.selection?.userId else { return nil }
        return GitHubAccount(id: id, login: login)
    }

    @ViewBuilder private var content: some View {
        switch app.discoveryState {
        case .loading:
            #if os(macOS)
            macSheetShell(showsRefresh: false) {
                VStack(spacing: 14) {
                    Spacer(minLength: 32)
                    BrainMark(side: 34, animated: true, ink: .secondary, cycle: 9)
                    Text("Checking your repositories on GitHub…")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("onboarding.choose.loading")
                    Spacer(minLength: 32)
                }
                .frame(maxWidth: .infinity)
            }
            #else
            OnboardingPage(id: "onboarding.choose") {
                VStack(spacing: 18) {
                    signedInBanner
                        .padding(.top, 24)
                    BrainMark(side: 34, animated: true, ink: .secondary, cycle: 9)
                        .padding(.top, 40)
                    Text("Checking your notes on GitHub…")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("onboarding.choose.loading")
                }
            } bottom: {
                EmptyView()
            }
            #endif

        case let .failed(message):
            #if os(macOS)
            macSheetShell(showsRefresh: false) {
                VStack(spacing: 16) {
                    Spacer(minLength: 16)
                    InkwellGlyph(.warning, side: 42, ink: .primary, animated: true)
                    Text("Couldn’t Load Repositories")
                        .font(InkwellTypography.wordmark(size: 24))
                    Text(message)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("onboarding.choose.error")
                    VStack(spacing: 10) {
                        Button("Try again") {
                            Task { await app.retryDiscovery() }
                        }
                        .buttonStyle(.onboarding(.accent))
                        .accessibilityIdentifier("onboarding.refreshRepos")
                        Button {
                            app.openGitHubAppInstall()
                        } label: {
                            Label("Choose notes on GitHub", systemImage: "arrow.up.forward.app")
                        }
                        .buttonStyle(.onboarding(.quiet))
                        .accessibilityIdentifier("onboarding.installApp")
                    }
                    .padding(.top, 8)
                    Spacer(minLength: 12)
                }
                .frame(maxWidth: .infinity)
            }
            #else
            OnboardingPage(id: "onboarding.choose") {
                VStack(spacing: 16) {
                    signedInBanner
                        .padding(.top, 12)
                    InkwellGlyph(.warning, side: 48, ink: .primary, animated: true)
                        .padding(.top, 32)
                    Text("Choose your notes")
                        .font(InkwellTypography.wordmark(size: 30))
                        .multilineTextAlignment(.center)
                    Text(message)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("onboarding.choose.error")
                }
            } bottom: {
                VStack(spacing: 12) {
                    Button("Try again") {
                        Task { await app.retryDiscovery() }
                    }
                    .buttonStyle(.onboarding(.accent))
                    .accessibilityIdentifier("onboarding.refreshRepos")
                    Button {
                        app.openGitHubAppInstall()
                    } label: {
                        Label("Choose notes on GitHub", systemImage: "arrow.up.forward.app")
                    }
                    .buttonStyle(.onboarding(.quiet))
                    .accessibilityIdentifier("onboarding.installApp")
                }
            }
            #endif

        case let .loaded(result):
            if result.repositories.isEmpty {
                emptySelectionScreen(isTruncated: result.isTruncated)
            } else {
                repositoryPickerScreen(result)
            }
        }
    }

    /// Nothing granted yet: one line, Choose repositories on GitHub, and Create a new private brain. No extra chrome.
    private func emptySelectionScreen(isTruncated: Bool) -> some View {
        #if os(macOS)
        macSheetShell(showsRefresh: true) {
            VStack(spacing: 16) {
                Spacer(minLength: 14)
                InkwellGlyph(.folder, side: 44, ink: .primary, animated: true)
                Text("Choose your notes")
                    .font(InkwellTypography.wordmark(size: 26))
                    .accessibilityIdentifier("onboarding.access.title")
                Text("On GitHub, choose ‘Only select repositories’ and pick the private repository for your notes.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("onboarding.installHint")
                if isTruncated {
                    Text(DiscoveryResult.localizedTruncatedMessage)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .accessibilityIdentifier("onboarding.truncatedNotice")
                }
                if app.awaitingInstallAfterCreate {
                    Text("Made your new notes? Now choose them on GitHub.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .accessibilityIdentifier("onboarding.createHint")
                }
                VStack(spacing: 10) {
                    Button {
                        app.openGitHubAppInstall()
                    } label: {
                        Label("Choose repositories on GitHub", systemImage: "arrow.up.forward.app")
                    }
                    .buttonStyle(.onboarding(.accent))
                    .keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("onboarding.installApp")
                    Button("Create a new private brain") {
                        app.openCreateBrain()
                    }
                    .buttonStyle(.onboarding(.quiet))
                    .accessibilityIdentifier("onboarding.createBrain")
                }
                .padding(.top, 8)
                Spacer(minLength: 10)
            }
            .frame(maxWidth: .infinity)
        }
        #else
        OnboardingPage(id: "onboarding.choose") {
            VStack(spacing: 14) {
                signedInBanner
                InkwellGlyph(.folder, side: 44, ink: .primary, animated: true)
                    .padding(.top, 18)
                Text("Choose your notes")
                    .font(InkwellTypography.wordmark(size: 30))
                    .multilineTextAlignment(.center)
                    .accessibilityIdentifier("onboarding.access.title")
                Text("On GitHub, choose ‘Only select repositories’ and pick your notes.")
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .accessibilityIdentifier("onboarding.installHint")
                if isTruncated {
                    Text(DiscoveryResult.localizedTruncatedMessage)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .accessibilityIdentifier("onboarding.truncatedNotice")
                }
                if app.awaitingInstallAfterCreate {
                    Text("Made your new notes? Now choose them on GitHub.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .accessibilityIdentifier("onboarding.createHint")
                }
            }
        } bottom: {
            VStack(spacing: 12) {
                if app.isPollingInstallations {
                    HStack(spacing: 8) {
                        BrainMark(side: 16, animated: true, ink: .secondary, cycle: 9)
                        Text("Waiting for GitHub…")
                    }
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("onboarding.installPolling")
                }
                Button {
                    app.openGitHubAppInstall()
                } label: {
                    Label("Choose repositories on GitHub", systemImage: "arrow.up.forward.app")
                }
                .buttonStyle(.onboarding(.accent))
                .keyboardShortcut(.defaultAction)
                .accessibilityIdentifier("onboarding.installApp")
                Button("Create a new private brain") {
                    app.openCreateBrain()
                }
                .buttonStyle(.onboarding(.quiet))
                .accessibilityIdentifier("onboarding.createBrain")
            }
        }
        #endif
    }

    @ViewBuilder
    private func repositoryPickerScreen(_ result: DiscoveryResult) -> some View {
        #if os(iOS)
        List {
            iosPickerSections(result)
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Choose Notes")
        .navigationBarTitleDisplayMode(.inline)
        .accessibilityIdentifier("onboarding.choose")
        #else
        macSheetShell(showsRefresh: true) {
            VStack(alignment: .leading, spacing: 18) {
                if result.isTruncated {
                    Text(DiscoveryResult.localizedTruncatedMessage)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .fill(Color.orange.opacity(0.12))
                        )
                        .accessibilityIdentifier("onboarding.truncatedNotice")
                }

                VStack(alignment: .leading, spacing: 8) {
                    Text(result.privateRepositories.isEmpty ? LocalizedStringKey("Repositories") : LocalizedStringKey("Private Notes"))
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 4)

                    ChooseNotesCard {
                        let priv = result.privateRepositories
                        let pub = result.publicRepositories
                        ForEach(Array(priv.enumerated()), id: \.element.id) { idx, repo in
                            ChooseNotesRepoButton(
                                repo: repo,
                                isCurrent: currentRepoId == repo.repoId,
                                isSelecting: selectingRepoId == repo.repoId && app.isSelectingRepository,
                                isDisabled: app.isSelectingRepository
                            ) {
                                handleSelect(repo)
                            }
                            .accessibilityIdentifier("onboarding.pick.\(repo.slug)")
                            if idx < priv.count - 1 || !pub.isEmpty {
                                Divider().padding(.leading, 56)
                            }
                        }
                        ForEach(Array(pub.enumerated()), id: \.element.id) { idx, repo in
                            ChooseNotesRepoRow(
                                repo: repo,
                                isCurrent: false,
                                isSelecting: false,
                                isHovered: false
                            )
                            .opacity(0.65)
                            .accessibilityIdentifier("onboarding.public.\(repo.slug)")
                            if idx < pub.count - 1 {
                                Divider().padding(.leading, 56)
                            }
                        }
                    }

                    Text(pickerFooter(for: result))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 4)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("onboarding.installHint")
                }

                VStack(alignment: .leading, spacing: 8) {
                    Text("GitHub Access")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 4)

                    ChooseNotesCard {
                        ChooseNotesActionRow(
                            title: "Manage repositories on GitHub",
                            glyph: .external,
                            trailingSymbol: "arrow.up.forward"
                        ) {
                            app.openGitHubAppInstall()
                        }
                        .accessibilityIdentifier("onboarding.installApp")

                        Divider().padding(.leading, 44)

                        ChooseNotesActionRow(
                            title: "Create a new private brain",
                            glyph: .plus,
                            trailingSymbol: "arrow.up.forward"
                        ) {
                            app.openCreateBrain()
                        }
                        .accessibilityIdentifier("onboarding.createBrain")
                    }

                    if app.awaitingInstallAfterCreate {
                        Label {
                            Text("Made your new notes? Open Manage repositories on GitHub to select them.")
                        } icon: {
                            InkwellGlyph(.check, side: 15, ink: .secondary)
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 4)
                        .accessibilityIdentifier("onboarding.createHint")
                    }
                }
            }
        }
        #endif
    }

    #if os(macOS)
    private func macSheetShell<Body: View>(showsRefresh: Bool, @ViewBuilder body: () -> Body) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                BrainMark(side: 34)

                VStack(alignment: .leading, spacing: 2) {
                    Text("Choose Notes")
                        .font(InkwellTypography.wordmark(size: 22))
                    if let user = app.signedInUser ?? fallbackSignedInUser {
                        Text("Signed in as @\(user.login)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .accessibilityIdentifier("onboarding.signedInAs")
                    }
                }

                Spacer(minLength: 8)

                if showsRefresh {
                    Button {
                        Task { await app.refreshDiscovery(autoSelectSinglePrivate: false) }
                    } label: {
                        InkwellGlyph(.sync, side: 17, ink: .secondary)
                            .frame(width: 28, height: 28)
                            .background(
                                Circle()
                                    .fill(Color.primary.opacity(scheme == .dark ? 0.08 : 0.06))
                            )
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .disabled(app.discoveryState == .loading || app.isSelectingRepository)
                    .help("Refresh repositories")
                    .accessibilityLabel("Refresh")
                    .accessibilityIdentifier("onboarding.refreshRepos")
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 16)

            Divider().opacity(0.6)

            ScrollView {
                body()
                    .padding(.horizontal, 20)
                    .padding(.vertical, 18)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollBounceBehavior(.basedOnSize)

            Divider().opacity(0.6)

            HStack(spacing: 10) {
                if app.isPollingInstallations || app.isSelectingRepository {
                    HStack(spacing: 8) {
                        BrainMark(side: 16, animated: true, ink: .secondary, cycle: 9)
                        Text(app.isSelectingRepository ? LocalizedStringKey("Connecting notes…") : LocalizedStringKey("Waiting for GitHub…"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .accessibilityIdentifier("onboarding.installPolling")
                }
                Spacer(minLength: 8)
                if isSwitchingExistingSession {
                    Button("Cancel") {
                        app.cancelRepoSwitch()
                    }
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("onboarding.cancelSwitch")
                } else {
                    Button("Sign out") {
                        Task { await app.signOutAndWipe() }
                    }
                    .accessibilityIdentifier("onboarding.signOut")
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("onboarding.choose")
    }
    #endif

    #if os(iOS)
    @ViewBuilder
    private func iosPickerSections(_ result: DiscoveryResult) -> some View {
        if let user = app.signedInUser ?? fallbackSignedInUser {
            Section {
                HStack(spacing: 12) {
                    BrainMark(side: 30)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("GitHub Account")
                            .font(.subheadline.weight(.semibold))
                        Text("Signed in as @\(user.login)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .accessibilityIdentifier("onboarding.signedInAs")
                    }
                }
                .padding(.vertical, 2)
            }
        }

        if result.isTruncated {
            Section {
                Text(DiscoveryResult.localizedTruncatedMessage)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("onboarding.truncatedNotice")
            }
        }

        Section {
            ForEach(result.privateRepositories) { repo in
                Button {
                    handleSelect(repo)
                } label: {
                    ChooseNotesRepoRow(
                        repo: repo,
                        isCurrent: currentRepoId == repo.repoId,
                        isSelecting: selectingRepoId == repo.repoId && app.isSelectingRepository,
                        isHovered: false,
                        insetPadding: false
                    )
                }
                .buttonStyle(.plain)
                .disabled(app.isSelectingRepository)
                .accessibilityIdentifier("onboarding.pick.\(repo.slug)")
            }
            ForEach(result.publicRepositories) { repo in
                ChooseNotesRepoRow(
                    repo: repo,
                    isCurrent: false,
                    isSelecting: false,
                    isHovered: false,
                    insetPadding: false
                )
                .opacity(0.65)
                .disabled(true)
                .accessibilityIdentifier("onboarding.public.\(repo.slug)")
            }
        } header: {
            Text(result.privateRepositories.isEmpty ? LocalizedStringKey("Repositories") : LocalizedStringKey("Private Notes"))
        } footer: {
            Text(pickerFooter(for: result))
                .accessibilityIdentifier("onboarding.installHint")
        }

        Section("GitHub Access") {
            Button {
                app.openGitHubAppInstall()
            } label: {
                Label {
                    Text("Manage repositories on GitHub")
                } icon: {
                    InkwellGlyph(.external, side: 18, ink: .primary)
                }
            }
            .accessibilityIdentifier("onboarding.installApp")

            Button {
                app.openCreateBrain()
            } label: {
                Label {
                    Text("Create a new private brain")
                } icon: {
                    InkwellGlyph(.plus, side: 18, ink: .primary)
                }
            }
            .accessibilityIdentifier("onboarding.createBrain")

            if app.awaitingInstallAfterCreate {
                Label {
                    Text("Made your new notes? Tap Manage repositories on GitHub and pick them.")
                } icon: {
                    InkwellGlyph(.check, side: 15, ink: .secondary)
                }
                .font(.footnote)
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("onboarding.createHint")
            }

            if app.isPollingInstallations || app.isSelectingRepository {
                HStack(spacing: 8) {
                    BrainMark(side: 16, animated: true, ink: .secondary, cycle: 9)
                    Text(app.isSelectingRepository ? LocalizedStringKey("Connecting notes…") : LocalizedStringKey("Waiting for GitHub…"))
                        .foregroundStyle(.secondary)
                }
                .font(.footnote)
                .accessibilityIdentifier("onboarding.installPolling")
            }
        }
    }
    #endif

    private func pickerFooter(for result: DiscoveryResult) -> String {
        if result.privateRepositories.isEmpty {
            return String(localized: "None of your selected repositories on GitHub are private. Inkwell only opens private ones.")
        }
        if result.hasAllRepositoriesGrant {
            return String(localized: "GitHub granted access to all repositories. Pick the private notes for this device, or limit access on GitHub to only select repositories.")
        }
        if isSwitchingExistingSession {
            return String(localized: "Pick a repository to switch immediately. Need another repository? Add it under GitHub Access below.")
        }
        return String(localized: "Choose a private repository to sync with this device.")
    }
}

#if os(macOS)
private struct ChooseNotesCard<Content: View>: View {
    @Environment(\.colorScheme) private var scheme
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(spacing: 0) {
            content()
        }
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color.primary.opacity(scheme == .dark ? 0.055 : 0.035))
        )
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.primary.opacity(scheme == .dark ? 0.1 : 0.08), lineWidth: 0.75)
        }
    }
}

private struct ChooseNotesRepoButton: View {
    let repo: DiscoveredRepo
    let isCurrent: Bool
    let isSelecting: Bool
    let isDisabled: Bool
    let action: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            ChooseNotesRepoRow(
                repo: repo,
                isCurrent: isCurrent,
                isSelecting: isSelecting,
                isHovered: hovered && !isDisabled
            )
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .onHover { hovered = $0 }
    }
}

private struct ChooseNotesActionRow: View {
    @Environment(\.colorScheme) private var scheme
    let title: LocalizedStringKey
    let glyph: InkwellGlyphKind
    let trailingSymbol: String
    let action: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                InkwellGlyph(glyph, side: 18, ink: .primary)
                    .frame(width: 22)
                Text(title)
                    .font(.body)
                    .foregroundStyle(.primary)
                Spacer(minLength: 8)
                Image(systemName: trailingSymbol)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(hovered ? .secondary : .tertiary)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 11)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(hovered ? Color.primary.opacity(scheme == .dark ? 0.07 : 0.045) : Color.clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
    }
}
#endif

private struct ChooseNotesRepoRow: View {
    @Environment(\.colorScheme) private var scheme
    let repo: DiscoveredRepo
    let isCurrent: Bool
    let isSelecting: Bool
    let isHovered: Bool
    var insetPadding: Bool = true

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(badgeBackground)
                        .frame(width: 32, height: 32)
                    InkwellGlyph(repo.isPrivate ? .lock : .globe, side: 18, ink: badgeForeground)
                }
                .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 2) {
                    Text(repo.name)
                        .font(.body.weight(.semibold))
                        .foregroundStyle(repo.isPrivate ? .primary : .secondary)
                        .lineLimit(1)
                    let visibility = repo.isPrivate ? String(localized: "Private") : String(localized: "Public")
                    Text("\(repo.owner) · \(visibility)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 8)

                if isSelecting {
                    BrainMark(side: 18, animated: true, ink: .secondary, cycle: 9)
                } else if isCurrent {
                    HStack(spacing: 6) {
                        Text("Current")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                        InkwellGlyph(.check, side: 13, ink: .primary)
                    }
                } else if repo.isPrivate {
                    Image(systemName: "chevron.forward")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(isHovered ? .secondary : .tertiary)
                        .accessibilityHidden(true)
                }
            }
            if !repo.isPrivate {
                Text(RepoTarget.localizedPublicRepoMessage)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.leading, 44)
            }
        }
        .padding(.horizontal, insetPadding ? 14 : 0)
        .padding(.vertical, insetPadding ? 11 : 4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(isHovered && insetPadding ? Color.primary.opacity(scheme == .dark ? 0.07 : 0.045) : Color.clear)
        .contentShape(Rectangle())
    }

    private var badgeBackground: Color {
        guard repo.isPrivate else { return Color.secondary.opacity(0.14) }
        if isCurrent { return Color.primary }
        return Color.primary.opacity(scheme == .dark ? 0.14 : 0.08)
    }

    private var badgeForeground: Color {
        guard repo.isPrivate else { return .secondary }
        if isCurrent { return scheme == .dark ? .black : .white }
        return .primary
    }
}

// MARK: - Shared

/// One screen: content that scrolls when it has to, buttons that stay at the bottom.
struct OnboardingPage<Content: View, Bottom: View>: View {
    /// The screen's accessibility identifier. A container, so its buttons keep theirs.
    let id: String
    @ViewBuilder let content: Content
    @ViewBuilder let bottom: Bottom

    var body: some View {
        ScrollView {
            content
                .frame(maxWidth: Self.columnWidth)
                .padding(.horizontal, 32)
                .padding(.vertical, 24)
                .frame(maxWidth: .infinity)
        }
        .scrollBounceBehavior(.basedOnSize)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            bottom
                .frame(maxWidth: Self.columnWidth)
                .padding(.horizontal, 32)
                .padding(.top, 12)
                .padding(.bottom, 16)
                .frame(maxWidth: .infinity)
                .background(.background)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(id)
    }

    private static var columnWidth: CGFloat { 460 }
}

/// The filled pills of the mockups, with the same look on iPhone and Mac.
struct OnboardingButtonStyle: ButtonStyle {
    enum Kind {
        /// The main action: ink.
        case accent
        /// Sign in with GitHub: black in light mode, white in dark.
        case ink
        /// The other way forward: ink on a neutral fill.
        case quiet
    }

    let kind: Kind
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.headline)
            .multilineTextAlignment(.center)
            .foregroundStyle(foreground)
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 20)
            .padding(.vertical, 15)
            .background(background, in: .capsule)
            .contentShape(.capsule)
            .opacity(!isEnabled ? 0.4 : configuration.isPressed ? 0.75 : 1)
    }

    private var inverse: Color { colorScheme == .dark ? .black : .white }

    private var foreground: Color {
        switch kind {
        case .accent, .ink: inverse
        case .quiet: Color("AccentColor")
        }
    }

    private var background: AnyShapeStyle {
        switch kind {
        case .accent: AnyShapeStyle(Color("AccentColor"))
        case .ink: AnyShapeStyle(colorScheme == .dark ? Color.white : Color.black)
        case .quiet: AnyShapeStyle(.fill.tertiary)
        }
    }
}

extension ButtonStyle where Self == OnboardingButtonStyle {
    static func onboarding(_ kind: OnboardingButtonStyle.Kind) -> OnboardingButtonStyle {
        OnboardingButtonStyle(kind: kind)
    }
}

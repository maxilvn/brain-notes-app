import BrainNotesKit
import SwiftUI

/// What a status icon says. Plain data, so a test can go through every state.
struct StatusBadge: Equatable {
    enum Tone: Equatable {
        case good, waiting, moving, quiet, problem

        var color: Color {
            switch self {
            case .good: .green
            case .waiting: .orange
            case .moving: .accentColor
            case .quiet: .secondary
            case .problem: .red
            }
        }
    }

    var symbol: String
    var tone: Tone
    /// A few words: what VoiceOver says, and the top line of the detail.
    var title: String
    /// One sentence, shown on a tap.
    var detail: String
    /// Moving right now: shown as a spinner.
    var isBusy = false

    /// One note, on its own screen.
    static func note(status: NoteSyncStatus, offline: Bool, saveFailed: Bool, isNew: Bool) -> StatusBadge {
        if saveFailed {
            return StatusBadge(symbol: "exclamationmark.triangle.fill", tone: .problem, title: String(localized: "Couldn't save"),
                               detail: String(localized: "Couldn't save on this device. Keep this screen open and free up some space."))
        }
        if isNew {
            return StatusBadge(symbol: "circle.dashed", tone: .waiting, title: String(localized: "Not saved yet"),
                               detail: String(localized: "A new note starts existing with its first text."))
        }
        switch status {
        case .needsAttention:
            return StatusBadge(symbol: "exclamationmark.circle.fill", tone: .problem, title: status.label,
                               detail: String(localized: "This note hasn't reached GitHub as it is. See Needs attention."))
        case .savedOnDevice:
            if offline {
                return StatusBadge(symbol: "wifi.slash", tone: .waiting, title: String(localized: "Offline"),
                                   detail: String(localized: "Saved on this device. It goes to GitHub when you're back online."))
            }
            return StatusBadge(symbol: "arrow.up.circle", tone: .waiting, title: status.label,
                               detail: String(localized: "Saved on this device, and waiting to go to GitHub."))
        case .syncing:
            return StatusBadge(symbol: "arrow.triangle.2.circlepath", tone: .moving, title: status.label,
                               detail: String(localized: "On its way to GitHub."), isBusy: true)
        case .synced:
            if offline {
                return StatusBadge(symbol: "wifi.slash", tone: .quiet, title: String(localized: "Offline"),
                                   detail: String(localized: "Nothing to send. Changes on GitHub come down when you're back online."))
            }
            return StatusBadge(symbol: "checkmark.circle", tone: .good, title: status.label,
                               detail: String(localized: "The same here and on GitHub."))
        }
    }

    /// The whole device, on the home screen.
    static func sync(_ snapshot: SyncSnapshot, now: Date) -> StatusBadge {
        let suffix = snapshot.unsynced > 0 ? String(localized: " · \(snapshot.unsynced) unsynced") : ""
        func working(_ title: String) -> StatusBadge {
            StatusBadge(symbol: "arrow.triangle.2.circlepath", tone: .moving, title: title, detail: String(localized: "Comparing this device with GitHub."), isBusy: true)
        }
        switch snapshot.state {
        case .idle:
            if snapshot.unsyncedTooLong(now: now) {
                return StatusBadge(symbol: "exclamationmark.circle.fill", tone: .problem, title: String(localized: "Unsynced for over a day"),
                                   detail: String(localized: "Some notes have been waiting to go to GitHub for more than a day."))
            }
            if snapshot.unsynced > 0 {
                return StatusBadge(symbol: "arrow.up.circle", tone: .waiting, title: String(localized: "\(snapshot.unsynced) unsynced"),
                                   detail: String(localized: "Saved on this device, and waiting to go to GitHub."))
            }
            return StatusBadge(symbol: "checkmark.circle", tone: .good, title: String(localized: "Synced"), detail: String(localized: "Everything here is on GitHub too."))
        case .checking: return working(String(localized: "Checking"))
        case .pulling: return working(String(localized: "Getting changes"))
        case .merging: return working(String(localized: "Merging"))
        case .applying: return working(String(localized: "Updating"))
        case .pushing: return working(String(localized: "Sending"))
        case .verifying: return working(String(localized: "Verifying"))
        case let .firstSync(phase):
            switch phase {
            case .downloading: return working(String(localized: "Downloading notes"))
            case let .verifying(done, total): return working(String(localized: "Checking \(done) of \(total)"))
            case let .indexing(done, total): return working(String(localized: "Indexing \(done) of \(total)"))
            }
        case let .needsAttention(n):
            return StatusBadge(symbol: "exclamationmark.circle.fill", tone: .problem, title: String(localized: "\(n) needs attention") + suffix,
                               detail: String(localized: "Some notes need a decision from you."))
        case .signedOut:
            return StatusBadge(symbol: "person.crop.circle.badge.exclamationmark", tone: .problem, title: String(localized: "Sign in again"),
                               detail: String(localized: "GitHub stopped accepting this sign-in. Your notes stay on this device."))
        case .paused(.user):
            return StatusBadge(symbol: "pause.circle", tone: .quiet, title: String(localized: "Sync paused"), detail: String(localized: "You paused sync in Settings."))
        case let .paused(.rateLimited(until)):
            let title = until.map { String(localized: "Sync paused until \($0.formatted(date: .omitted, time: .shortened))") } ?? String(localized: "Sync paused for now")
            return StatusBadge(symbol: "pause.circle", tone: .quiet, title: title, detail: String(localized: "GitHub asked the app to wait. It carries on by itself."))
        case .offline:
            return StatusBadge(symbol: "wifi.slash", tone: .quiet, title: String(localized: "Offline") + suffix,
                               detail: String(localized: "Changes stay on this device and go to GitHub when you're back online."))
        case .retrying:
            return StatusBadge(symbol: "clock.arrow.circlepath", tone: .waiting, title: String(localized: "Trying again soon") + suffix,
                               detail: String(localized: "GitHub didn't answer. The app tries again by itself."))
        case .accessLost:
            return StatusBadge(symbol: "lock.slash", tone: .problem, title: String(localized: "Can't reach your notes"),
                               detail: String(localized: "Brain Notes no longer has access to these notes on GitHub. Choose your notes again in Settings."))
        case .installationTruncated:
            return StatusBadge(symbol: "exclamationmark.triangle.fill", tone: .problem, title: String(localized: "Too many repositories"),
                               detail: DiscoveryResult.localizedTruncatedMessage)
        case .publicRepo:
            return StatusBadge(symbol: "lock.trianglebadge.exclamationmark", tone: .problem, title: String(localized: "Private notes only"),
                               detail: RepoTarget.localizedPublicRepoMessage)
        case let .accountMismatch(login):
            return StatusBadge(symbol: "person.crop.circle.badge.xmark", tone: .problem, title: String(localized: "Different GitHub account"),
                               detail: AppModel.accountMismatchMessage(login: login))
        case let .accountCheckFailed(unauthorized):
            return StatusBadge(symbol: "person.crop.circle.badge.exclamationmark", tone: .problem, title: String(localized: "Verify your GitHub account"),
                               detail: unauthorized
                                   ? String(localized: "GitHub didn’t accept this sign-in. Sign in again or try again to confirm your account.")
                                   : AppModel.accountCheckFailedMessage)
        case let .repoTooLarge(limit):
            return StatusBadge(symbol: "exclamationmark.triangle.fill", tone: .problem, title: String(localized: "Notes space too large"),
                               detail: limit.localizedMessage)
        }
    }
}

/// View-independent state for the home screen's short “synced” confirmation. The confirmation appears only
/// after this view has seen pending local edits later reach an idle, fully pushed state; a clean launch does not
/// manufacture a permanent checkmark.
struct SyncedConfirmationState: Equatable {
    private(set) var sawUnsyncedChanges = false
    private(set) var isVisible = false

    mutating func update(with snapshot: SyncSnapshot) {
        if snapshot.unsynced > 0 {
            sawUnsyncedChanges = true
            isVisible = false
        } else if sawUnsyncedChanges, snapshot.state == .idle {
            sawUnsyncedChanges = false
            isVisible = true
        }
    }

    mutating func expire() {
        isVisible = false
    }
}

/// What can be done about a status, offered in its detail.
struct StatusAction {
    let title: String
    let perform: () -> Void
}

/// The sync button and its detail use the same pencil strokes at different sizes.
private struct SyncMark: View {
    let badge: StatusBadge
    let side: CGFloat

    var body: some View {
        Group {
            if badge.isBusy {
                BrainMark(side: side, animated: true, cycle: 9)
            } else {
                PencilReveal(badge: badge, strokes: strokes)
                    .id(badge.symbol)
            }
        }
        .frame(width: side, height: side)
        .accessibilityHidden(true)
    }

    private var strokes: [Path] {
        // Stable grain avoids flickering when sync updates trigger a redraw.
        func line(_ points: (Double, Double)...) -> Path {
            var path = Path()
            let origin = points[0]
            path.move(to: CGPoint(x: origin.0, y: origin.1))
            for (a, b) in zip(points, points.dropFirst()) {
                let count = max(1, Int(hypot(b.0 - a.0, b.1 - a.1) * 2))
                for i in 1...count {
                    let t = Double(i) / Double(count)
                    let x = a.0 + (b.0 - a.0) * t
                    let y = a.1 + (b.1 - a.1) * t
                    path.addLine(to: CGPoint(x: x + 0.15 * sin(y * 4.7), y: y + 0.16 * cos(x * 5.3)))
                }
            }
            return path
        }
        func loop(_ x: Double, _ y: Double, _ radius: Double, sweep: Double = 6.46) -> Path {
            var path = Path()
            for i in 0...64 {
                let angle = -2.35 + sweep * Double(i) / 64
                let r = radius * (1 + 0.035 * sin(3 * angle) + 0.017 * cos(13 * angle))
                let p = CGPoint(x: x + r * cos(angle), y: y + r * sin(angle))
                if i == 0 { path.move(to: p) } else { path.addLine(to: p) }
            }
            return path
        }
        let ring = loop(16, 16, 12)
        let slash = line((5, 5), (15, 16), (27, 27))
        let alert = [line((16.5, 10), (16, 17.5)), line((15.7, 22), (16.1, 22))]
        let lock = [line((8, 14), (24, 13), (25, 26), (7, 27), (8, 14)),
                    line((11, 13), (11, 9), (13, 5), (17, 4), (21, 7), (21, 13))]
        switch badge.symbol {
        case "checkmark.circle":
            return [line((5, 16), (9, 20), (12, 24), (18, 16), (23, 10), (28, 6)),
                    line((12, 23), (17, 17), (25, 8))]
        case "arrow.up.circle":
            return [ring, line((16, 23), (15.7, 10)), line((10, 15), (16, 9), (22, 15))]
        case "pause.circle":
            return [ring, line((13, 11), (12.7, 21)), line((19, 11), (19.2, 21))]
        case "wifi.slash":
            return [slash, line((3, 12), (7, 9)), line((13, 7), (19, 7), (24, 9), (29, 12)),
                    line((7, 17), (11, 14)), line((19, 13), (24, 16)), line((12, 21), (16, 19)),
                    line((16, 25), (16.3, 25))]
        case "clock.arrow.circlepath":
            return [loop(16, 16, 11, sweep: 5.55), line((7, 3), (7, 10), (13, 9)),
                    line((16, 10), (16, 16), (20, 19))]
        case "lock.slash": return lock + [slash]
        case "lock.trianglebadge.exclamationmark":
            return lock + [line((16, 16), (16, 20)), line((16, 23), (16.2, 23))]
        case "person.crop.circle.badge.exclamationmark", "person.crop.circle.badge.xmark":
            let profile = [loop(13, 10, 5), line((4, 25), (6, 20), (11, 18), (16, 18), (19, 20))]
            if badge.symbol.hasSuffix("xmark") {
                return profile + [line((22, 17), (29, 24)), line((29, 17), (22, 24))]
            }
            return profile + [line((25, 12), (25, 20)), line((25, 25), (25.3, 25))]
        case "exclamationmark.triangle.fill":
            return [line((3, 26), (16, 4), (29, 26), (3, 26))] + alert
        case "circle.dashed":
            return [loop(16, 16, 11, sweep: 4.95)]
        default: return [ring] + alert
        }
    }
}

/// Draw once per symbol change. Repeated sync snapshots leave the finished mark in place.
private struct PencilReveal: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let badge: StatusBadge
    let strokes: [Path]
    @State private var complete = false

    var body: some View {
        let ink: Color = switch badge.tone {
        case .problem: .red
        case .waiting: .orange
        case .quiet: .secondary
        default: .primary
        }
        PencilDrawing(strokes: strokes, ink: ink, progress: complete || reduceMotion ? 1 : 0)
            .onAppear {
                let duration = badge.symbol == "checkmark.circle" ? 0.58 : 0.96
                withAnimation(reduceMotion ? nil : .timingCurve(0.28, 0.07, 0.62, 1, duration: duration)) {
                    complete = true
                }
            }
    }
}

nonisolated private struct PencilDrawing: View, Animatable {
    let strokes: [Path]
    let ink: Color
    var progress: CGFloat
    var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }

    var body: some View {
        Canvas { context, size in
            context.scaleBy(x: size.width / 32, y: size.height / 32)
            // Budget by distance, with a short minimum for dots and pen lifts.
            let lengths = strokes.map { path -> CGFloat in
                var previous = CGPoint.zero
                var length: CGFloat = 0
                path.forEach { element in
                    switch element {
                    case let .move(to: p): previous = p
                    case let .line(to: p):
                        length += hypot(p.x - previous.x, p.y - previous.y)
                        previous = p
                    default: break
                    }
                }
                return max(5, length)
            }
            var remaining = lengths.reduce(0, +) * progress
            for (path, length) in zip(strokes, lengths) {
                guard remaining > 0 else { break }
                let stroke = remaining >= length ? path : path.trimmedPath(from: 0, to: remaining / length)
                context.stroke(stroke, with: .color(ink.opacity(0.86)),
                               style: StrokeStyle(lineWidth: 2.45, lineCap: .round, lineJoin: .round))
                var echo = context
                echo.translateBy(x: 0.6, y: -0.5)
                echo.rotate(by: .degrees(1.7))
                echo.stroke(stroke, with: .color(ink.opacity(0.38)),
                            style: StrokeStyle(lineWidth: 1.65, lineCap: .round, lineJoin: .round))
                remaining -= length
            }
        }
    }
}

/// A small icon in the navigation bar: words only for VoiceOver, and on a tap.
struct StatusIconButton<Extra: View>: View {
    let badge: StatusBadge
    let identifier: String
    var action: StatusAction?
    @ViewBuilder let extra: () -> Extra
    @State private var showsDetail = false
    /// Runs once the detail has gone: a sheet asked for while a popover is up is refused.
    @State private var afterClosing: (() -> Void)?

    var body: some View {
        Button {
            showsDetail = true
        } label: {
            SyncMark(badge: badge, side: 30)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(badge.title)
        .accessibilityHint("Shows what this means")
        .accessibilityIdentifier(identifier)
        // Not the popover's `onDisappear`: on a Mac that doesn't run when it closes.
        .onChange(of: showsDetail) { _, shown in
            guard !shown, let then = afterClosing else { return }
            afterClosing = nil
            Task {
                // The time the popover takes to go.
                try? await Task.sleep(for: .milliseconds(350))
                then()
            }
        }
        .popover(isPresented: $showsDetail) {
            VStack(alignment: .leading, spacing: 8) {
                Label { Text(badge.title) } icon: { SyncMark(badge: badge, side: 22) }
                    .font(.headline)
                    .foregroundStyle(badge.tone == .problem ? AnyShapeStyle(.red) : AnyShapeStyle(.primary))
                Text(badge.detail)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                extra()
                if let action {
                    Button(action.title) {
                        afterClosing = action.perform
                        showsDetail = false
                    }
                    .font(.subheadline.weight(.semibold))
                    .accessibilityIdentifier(identifier + ".action")
                }
            }
            .padding(16)
            .frame(width: 280, alignment: .leading)
            // A container, so that its button keeps an identifier of its own.
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier(identifier + ".detail")
            // A small popover on the iPhone too, not a sheet over the note.
            .presentationCompactAdaptation(.popover)
        }
    }
}

extension ToolbarItemPlacement {
    /// Top left, next to the back button.
    static var statusIcon: ToolbarItemPlacement {
        #if os(iOS)
        .topBarLeading
        #else
        .navigation
        #endif
    }
}

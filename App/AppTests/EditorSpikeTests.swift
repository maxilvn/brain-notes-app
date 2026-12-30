import AppKit
import BrainNotesKit
import XCTest
@testable import BrainNotes

/// The numbers for the editor spike's go or no-go, and what makes the bar's direction button visible.
/// The screen itself is in `ScreenWalkTests`.
@MainActor
final class EditorSpikeTests: XCTestCase {
    /// `.logs/editor-spike-timing.txt` in this repo (git-ignored): the numbers from the last run.
    private static let timingFile = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent(".logs/editor-spike-timing.txt")

    /// On this Mac, in a debug build. The phone's own numbers are on the `-BNScreen editor-spike` screen.
    func testStylingA271KBNoteStaysWithinTheBudgets() throws {
        let note = StyleTiming.syntheticNote()
        XCTAssertEqual(Double(note.utf8.count), 271_000, accuracy: 1_000)
        let result = try XCTUnwrap(StyleTiming.measure(text: note, fullPasses: 7, paragraphSamples: 400))
        let attachment = XCTAttachment(string: result.summary)
        attachment.name = "style timing"
        attachment.lifetime = .keepAlways
        add(attachment)
        try? result.summary.write(to: Self.timingFile, atomically: true, encoding: .utf8)
        XCTAssertLessThan(result.firstFull, 150)
        XCTAssertLessThan(result.medianFull, 150)
        XCTAssertLessThan(result.medianParagraph, 2)
    }

    /// Return in a list reads the whole note, for its fences and to write one replacement. A keystroke's worth, in a debug
    /// build, on the longest note there is. Only Return in a list and edits that add or take away lines pay for this.
    func testReturnInAListOfALongNoteStaysWithinTheBudget() throws {
        let note = "1. a\n2. b\n3. c\n" + StyleTiming.syntheticNote()
        let caret = NSRange(location: 4, length: 0)
        let clock = ContinuousClock()
        var times: [Double] = []
        for _ in 0..<15 {
            let time = clock.measure { XCTAssertNotNil(MarkdownEdits.typing("\n", replacing: caret, in: note)) }
            times.append(Double(time.components.attoseconds) / 1e15 + Double(time.components.seconds) * 1000)
        }
        times.sort()
        let line = "Return in a numbered list on a 271 KB note: median \(times[times.count / 2]) ms, worst \(times.last ?? 0) ms\n"
        try? line.write(to: Self.timingFile.deletingLastPathComponent().appendingPathComponent("editor-return-timing.txt"), atomically: true, encoding: .utf8)
        XCTAssertLessThan(times[times.count / 2], 50, line)
    }

    func testStylingNeverChangesTheText() throws {
        let note = StyleTiming.syntheticNote(targetBytes: 20_000) + "\r\nCRLF line\r\n\u{200F}marked\n\u{200E}שלום"
        let storage = NSTextStorage(string: note)
        MarkdownStyler.style(storage, in: NSRange(location: 0, length: storage.length))
        XCTAssertEqual(Array(storage.string.utf8), Array(note.utf8))
    }

    private func direction(of paragraph: String) throws -> NSWritingDirection {
        let storage = NSTextStorage(string: paragraph + "\n")
        MarkdownStyler.style(storage, in: NSRange(location: 0, length: storage.length))
        let style = try XCTUnwrap(storage.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle)
        XCTAssertEqual(style.alignment, style.baseWritingDirection == .rightToLeft ? .right : .left)
        return style.baseWritingDirection
    }

    func testTheEditorHonoursDirectionMarksAndIgnoresBlockMarkers() throws {
        XCTAssertEqual(try direction(of: "Hello"), .leftToRight)
        XCTAssertEqual(try direction(of: "\u{200F}Hello"), .rightToLeft)
        XCTAssertEqual(try direction(of: "שלום"), .rightToLeft)
        XCTAssertEqual(try direction(of: "\u{200E}שלום"), .leftToRight)
        XCTAssertEqual(try direction(of: "# \u{200F}Title"), .rightToLeft)
        XCTAssertEqual(try direction(of: "- [ ] \u{200F}Task"), .rightToLeft)
        XCTAssertEqual(try direction(of: "- [x] משימה"), .rightToLeft, "the x is not a letter of the text")
    }

    /// A wrong symbol name gives a button with nothing on it. The names are shared with the phone.
    func testEveryBarSymbolExists() {
        for action in EditorAction.allCases {
            XCTAssertNotNil(NSImage(systemSymbolName: action.symbol, accessibilityDescription: nil), action.symbol)
        }
    }

    /// The phone's bar is built from this list, and its views only exist on iOS: `.plan/editor-spike-harness/` checks those
    /// on real UIKit. Every action can be reached there, once, and the Mac's menu has them all (`ScreenWalkTests`).
    func testTheBarHoldsEveryActionOnce() {
        let onTheBar = EditorBar.styleMenu.flatMap { $0 } + EditorBar.buttons
        XCTAssertEqual(onTheBar.count, Set(onTheBar).count, "nothing twice")
        XCTAssertEqual(Set(onTheBar), Set(EditorAction.allCases), "nothing missing")
    }

    /// The phone's bar only compiles for iOS and these tests run on a Mac, so this reads its source. The real one is checked
    /// on real UIKit by `.plan/editor-spike-harness/`, which is not in the repo. This much is: dark clear glass, from the
    /// system, with white tools, the scroller kept clear (and no global scroll-view black proxy to cover it), as the keyboard's accessory,
    /// and the note running on under it, so that there is text for the glass to show.
    func testThePhonesBarIsMadeOfSystemGlass() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources")
        let bar = try String(contentsOf: sources.appendingPathComponent("EditorToolbar.swift"), encoding: .utf8)
        for needle in ["UIGlassEffect(style: .clear)", "effect.tintColor = Self.glassTint", "UIColor(white: 1, alpha: 0.08)",
                       "toolInk = UIColor.label", "withTintColor(Self.toolInk, renderingMode: .alwaysOriginal)",
                       "capsule.backgroundColor = .secondarySystemBackground",
                       "scroller.backgroundColor = .clear", "scroller.isOpaque = false", "UIGlassContainerEffect()", "isInteractive = true",
                       "capsule.cornerConfiguration = .capsule()", "capsule.backgroundColor = nil",
                       "useMaterial(reduceTransparency: UIAccessibility.isReduceTransparencyEnabled)", "        followReduceTransparency()\n",
                       "#selector(followReduceTransparency), name: UIAccessibility.reduceTransparencyStatusDidChangeNotification", "backgroundColor = .clear"] {
            XCTAssertTrue(bar.contains(needle), needle)
        }
        XCTAssertFalse(bar.contains("overrideUserInterfaceStyle = .dark"), "keyboard pill adapts to both Light and Dark modes")
        XCTAssertFalse(bar.contains("doneCapsule"), "single full-width Apple Notes tool pill; Donecheckmark lives in the top bar")
        XCTAssertTrue(bar.contains("func updateContext(hasSelection: Bool"), "context-scrolls between Aa and B..Link on selection")
        XCTAssertFalse(bar.contains("UIGlassEffect(style: .regular)"), "regular glass is a heavy frost: the note barely shows through")
        XCTAssertFalse(bar.contains("overrideUserInterfaceStyle = .light"), "white tools on a white frost")
        XCTAssertFalse(bar.contains("BN_SOLID_PILL"), "an opaque capture fill is not the bar")
        XCTAssertFalse(bar.contains("UIToolbar("), "its height wouldn't be ours")
        let chrome = try String(contentsOf: sources.appendingPathComponent("BrainChrome.swift"), encoding: .utf8)
        XCTAssertFalse(chrome.contains("UIScrollView.appearance().backgroundColor = black"), "no global scroll-view black proxy; the bar's scroller stays clear on its own")
        let views = try String(contentsOf: sources.appendingPathComponent("MarkdownViews.swift"), encoding: .utf8)
        XCTAssertTrue(views.contains("view.inputAccessoryView = EditorKeyboardBar("), "on every note")
        let screen = try String(contentsOf: sources.appendingPathComponent("NoteScreen.swift"), encoding: .utf8)
        XCTAssertTrue(screen.contains(".ignoresSafeArea(.keyboard, edges: .bottom)"), "the note goes on behind the bar, or the glass only has black to show")
        XCTAssertTrue(views.contains("UIResponder.keyboardWillChangeFrameNotification"), "and it makes room for the keyboard itself")
    }

    /// The Folders search field is SwiftUI's `.searchable`, on iOS only, so this reads the source too. A global
    /// `UIScrollView` black appearance proxy painted an opaque black plate inside the search field's liquid-glass capsule,
    /// and opting the field out with `whenContainedInInstancesOf: [UISearchTextField.self]` did not reach its private
    /// scroll views. So there is no global scroll-view proxy: lists stay black through the table and collection proxies,
    /// and nothing restyles the search field or replaces it.
    func testTheSearchFieldKeepsItsGlassWhileTyping() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources")
        let chrome = try String(contentsOf: sources.appendingPathComponent("BrainChrome.swift"), encoding: .utf8)
        XCTAssertFalse(chrome.contains("UIScrollView.appearance().backgroundColor = black"), "the global proxy is the plate in the glass")
        XCTAssertFalse(chrome.contains("UIScrollView.appearance(whenContainedInInstancesOf:"), "the containment opt-out did not work; nothing to opt out of now")
        XCTAssertTrue(chrome.contains("UITableView.appearance().backgroundColor = iosGroupedCanvasUI"), "lists stay adaptive OLED black / light grouped")
        XCTAssertTrue(chrome.contains("UICollectionView.appearance().backgroundColor = iosGroupedCanvasUI"), "lists stay adaptive OLED black / light grouped")
        XCTAssertFalse(chrome.contains("UISearchTextField.appearance("), "no fill of our own on the field: the capsule is the system's glass")
        XCTAssertFalse(chrome.contains("UISearchBar.appearance("), "nor on the bar around it")
        let home = try String(contentsOf: sources.appendingPathComponent("FoldersView.swift"), encoding: .utf8)
        XCTAssertTrue(home.contains(".searchable(text: $query, prompt: \"Search\")"), "still the system's search field")
        for custom in ["UISearchBar", "UISearchController", "TextField(\"Search\""] {
            XCTAssertFalse(home.contains(custom), "no search UI of our own: \(custom)")
        }
    }

    /// Welcome and Connect are one screen. Sign-in and sample notes are both on it, and nothing asks for an extra Continue.
    /// A signed-in launch still skips the flow (`testASignedInUserNeverGoesThroughOnboarding`).
    func testWelcomeAndConnectAreOneScreen() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources")
        let flow = try String(contentsOf: sources.appendingPathComponent("Onboarding/OnboardingFlow.swift"), encoding: .utf8)
        // One StartView at the root of the navigation stack; its identifier says Welcome or Connect.
        XCTAssertTrue(flow.contains("StartView(id: rootIdentifier"), "a fresh install and a return to sign-in open the same screen")
        XCTAssertEqual(flow.components(separatedBy: "StartView(id:").count - 1, 1, "one start screen, not two")
        XCTAssertTrue(flow.contains("(finishedFirstRun || initialStep == .connect) ? \"onboarding.connect\" : \"onboarding.welcome\""),
                      "Welcome on a fresh install, Connect after first-run or a return to sign-in")
        XCTAssertTrue(flow.contains("accessibilityIdentifier(\"signin.start\")"), "GitHub sign-in is on the first screen")
        XCTAssertTrue(flow.contains("accessibilityIdentifier(\"onboarding.sample\")"), "sample notes stay the other way in")
        XCTAssertTrue(flow.contains("No Inkwell server. Your sign-in stays on this device."))
        XCTAssertTrue(flow.contains("Private Markdown notes, synced with GitHub."))
        XCTAssertTrue(flow.contains("Try Sample Notes now and connect later."))
        XCTAssertFalse(flow.contains("onboarding.continue"), "no extra Continue step")
        XCTAssertFalse(flow.contains("arrow.triangle.branch"), "the old fork mark is gone")
        XCTAssertFalse(flow.contains("Button(\"Continue\""), "no Continue button")
        let root = try String(contentsOf: sources.appendingPathComponent("RootView.swift"), encoding: .utf8)
        XCTAssertTrue(root.contains("app.showsOnboarding"), "authenticated users still never reach this flow")
        XCTAssertTrue(root.contains("finishedFirstRun ? .connect"), "Settings returns to Connect, not a fresh Welcome")
    }

    /// Build 7: nothing stands between GitHub sign-in and the notes but GitHub itself. No "Connected as" confirm step,
    /// no "You're all set" (first run or Settings), no Continue after sign-in, and the wait on GitHub never disables
    /// its way out.
    func testNoConnectedAsOrAllSetScreens() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources")
        let files = ["Onboarding/OnboardingFlow.swift", "SignInAndSettings.swift", "AppModel.swift", "RootView.swift"]
        for name in files {
            let text = try String(contentsOf: sources.appendingPathComponent(name), encoding: .utf8)
            for gone in ["\"Connected as", "You’re all set\"", "You're all set\"", "Open My Notes\"", "ConfirmAccountView",
                         "ReadyView", "ReadyContent", "readyScreenPending", "signin.confirm.continue", "onboarding.ready\"",
                         "Button(\"Continue\""] {
                XCTAssertFalse(text.contains(gone), "\(name) still has \(gone)")
            }
        }
        let signIn = try String(contentsOf: sources.appendingPathComponent("SignInAndSettings.swift"), encoding: .utf8)
        let codeView = try XCTUnwrap(signIn.range(of: "struct DeviceCodeView: View {"))
        let rest = String(signIn[codeView.lowerBound...])
        let body = String(rest[..<(rest.range(of: "@MainActor\nenum DeviceCodeClipboard")?.lowerBound ?? rest.endIndex)])
        XCTAssertTrue(body.contains("Signed in as @\\(account.login)"), "a quiet Signed in as line on the code screen")
        XCTAssertTrue(body.contains("Button(\"Use a different account\")"), "with a small link to change account")
        XCTAssertTrue(body.contains("app.reopenGitHubForInitialGrant()"), "Open GitHub while waiting")
        XCTAssertTrue(body.contains("Button(\"Cancel\", systemImage: \"xmark\", action: onCancel)\n                        .accessibilityIdentifier(\"signin.cancel\")"),
                      "Cancel is never disabled")
        XCTAssertTrue(body.contains(".disabled(!app.canReopenGitHubForInitialGrant)"), "Open GitHub is on whenever there is a page to reopen")
    }

    #if DEBUG
    /// The preview root is a demo-only escape from Application Support. A normal launch cannot set it.
    func testPreviewRootAppliesOnlyToADemoLaunch() {
        let preview = LaunchOptions(
            arguments: ["-BNDemoFixtures", "-BNScreen", "welcome", "-BNPreviewRoot", "/tmp/bn-preview"],
            environment: [:])
        XCTAssertTrue(preview.demo)
        XCTAssertEqual(preview.onboardingStep, .welcome)
        XCTAssertEqual(preview.previewRoot?.path, "/tmp/bn-preview")
        let fromEnvironment = LaunchOptions(arguments: ["-BNDemoFixtures"], environment: ["BN_PREVIEW_ROOT": "/tmp/bn-other"])
        XCTAssertEqual(fromEnvironment.previewRoot?.path, "/tmp/bn-other")
        let live = LaunchOptions(arguments: ["-BNPreviewRoot", "/tmp/bn-preview"], environment: [:])
        XCTAssertFalse(live.demo)
        XCTAssertNil(live.previewRoot, "a live launch ignores the preview root")
        let relative = LaunchOptions(arguments: ["-BNDemoFixtures", "-BNPreviewRoot", "relative"], environment: [:])
        XCTAssertTrue(relative.demo)
        XCTAssertNil(relative.previewRoot, "a relative preview root is not a directory we may create")
        let relativeEnvironment = LaunchOptions(arguments: ["-BNDemoFixtures"], environment: ["BN_PREVIEW_ROOT": "bn-preview"])
        XCTAssertNil(relativeEnvironment.previewRoot)
    }

    /// Observers, the startup log, and the fallback window all use this one gate.
    func testPreviewTraceRequiresDemoAndAnAbsoluteRoot() {
        XCTAssertEqual(LaunchOptions.validatedPreviewRoot(demo: true, path: "/tmp/bn-preview")?.path, "/tmp/bn-preview")
        XCTAssertNil(LaunchOptions.validatedPreviewRoot(demo: false, path: "/tmp/bn-preview"))
        XCTAssertNil(LaunchOptions.validatedPreviewRoot(demo: true, path: "relative"))
        XCTAssertNil(LaunchOptions.validatedPreviewRoot(demo: true, path: "./bn-preview"))
        XCTAssertNil(LaunchOptions.validatedPreviewRoot(demo: true, path: ""))
        XCTAssertNil(LaunchOptions.validatedPreviewRoot(demo: true, path: nil))
        XCTAssertNil(LaunchOptions.validatedPreviewRoot(demo: true, path: "/"))
        XCTAssertNil(LaunchOptions.validatedPreviewRoot(demo: true, path: "/tmp/../etc"))
        XCTAssertNil(LaunchOptions.validatedPreviewRoot(demo: false, arguments: ["-BNPreviewRoot", "/tmp/bn-preview"], environment: [:]))
        XCTAssertEqual(
            LaunchOptions.validatedPreviewRoot(demo: true, arguments: ["-BNPreviewRoot", "/tmp/bn-preview"], environment: [:])?.path,
            "/tmp/bn-preview")
        XCTAssertNil(LaunchOptions.validatedPreviewRoot(demo: true, arguments: ["-BNPreviewRoot", "relative"], environment: [:]))
        let absolute = URL(fileURLWithPath: "/tmp/bn-preview", isDirectory: true)
        XCTAssertEqual(PreviewStartup.activeRoot(LaunchOptions(arguments: ["-BNDemoFixtures", "-BNPreviewRoot", "/tmp/bn-preview"], environment: [:]))?.path, "/tmp/bn-preview")
        var notDemo = LaunchOptions()
        notDemo.demo = true
        notDemo.previewRoot = absolute
        notDemo.demo = false
        XCTAssertNil(PreviewStartup.activeRoot(notDemo), "demo is required even when a root is already stored")
    }

    /// The Mac app scene must present its window. Tests build an NSWindow themselves, so a `Window`
    /// scene that stays closed still passes the suite while a real launch shows only the menu bar.
    func testTheMacWindowIsPresentedAtLaunch() throws {
        let app = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources/BrainNotesApp.swift")
        let source = try String(contentsOf: app, encoding: .utf8)
        XCTAssertTrue(source.contains("Window(\"Brain Notes\", id: \"main\")"), "a normal launch keeps its single window")
        XCTAssertTrue(source.contains("restorationBehavior(LaunchOptions.current.demo ? .disabled : .automatic)"), "demo launch does not restore the shared bundle scene")
        XCTAssertFalse(source.contains("@SceneBuilder"), "SceneBuilder rejects an if in this scene")
        XCTAssertTrue(source.contains(".defaultLaunchBehavior(.presented)"), "the content window opens on launch")
        XCTAssertTrue(source.contains(".task { await app.start(router: router) }"), "start runs only once that content exists")
        XCTAssertTrue(source.contains("enum BrainNotesMain"), "a preview can log before SwiftUI")
        XCTAssertTrue(source.contains("openWindowIfStillMissing"), "a preview with no content window opens one")
        XCTAssertTrue(source.contains("host.sizingOptions = []"), "the hosting view must not shrink the preview window to its ideal size")
        XCTAssertTrue(source.contains("window.contentMinSize = minimumSize"), "the preview window stays large enough to resize")
        XCTAssertTrue(source.contains("startup.log"))
        let line = PreviewStartup.format(stage: "didFinish", demo: true, root: "/tmp/bn-preview", detail: "windows=0")
        XCTAssertEqual(line, "didFinish demo=true parsedRoot=/tmp/bn-preview windows=0")
        XCTAssertTrue(source.contains("activeRoot()"), "logging and observers use the validated root")
        XCTAssertFalse(source.contains("func rawRoot"))
        XCTAssertTrue(source.contains("@MainActor static func install()"), "observer tokens stay on the main actor")
        XCTAssertTrue(source.contains("Task { @MainActor in"), "the window check hops to the main actor")
        XCTAssertFalse(source.contains("PreviewLaunchObserver"))
        XCTAssertFalse(source.contains("nonisolated(unsafe)"))
        XCTAssertFalse(source.contains("@unchecked Sendable"))
    }
    #endif

    /// The welcome document and the in-app mark use the approved hand-drawn brain orbit.
    func testTheOnboardingMarkIsTheBrainOrbit() throws {
        let app = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let sources = app.appendingPathComponent("Sources")
        let flow = try String(contentsOf: sources.appendingPathComponent("Onboarding/OnboardingFlow.swift"), encoding: .utf8)
        XCTAssertTrue(flow.contains("BrainMark(side: 84, animated: true)"), "the first screen uses the animated brain mark")
        XCTAssertFalse(flow.contains("Image(\"BrainMark\")"), "no boxed bitmap: the drawn mark stands on its own")
        XCTAssertFalse(flow.contains("NotepadMark"), "the retired notepad drawing is gone")
        let catalog = try String(contentsOf: app.appendingPathComponent("Assets.xcassets/BrainMark.imageset/Contents.json"), encoding: .utf8)
        XCTAssertTrue(catalog.contains("\"filename\" : \"orbit.png\""))
        XCTAssertTrue(catalog.contains("\"template-rendering-intent\" : \"template\""))
        XCTAssertFalse(catalog.contains("B4-cut-out"))
        let png = app.appendingPathComponent("Assets.xcassets/BrainMark.imageset/orbit.png")
        XCTAssertTrue(FileManager.default.fileExists(atPath: png.path))
        let oldPNG = app.appendingPathComponent("Assets.xcassets/BrainMark.imageset/notepad.png")
        XCTAssertFalse(FileManager.default.fileExists(atPath: oldPNG.path), "the retired notepad bitmap is gone")
        let svg = app.appendingPathComponent("Assets.xcassets/BrainMark.imageset/B4-cut-out-link-mark.svg")
        XCTAssertFalse(FileManager.default.fileExists(atPath: svg.path), "the old bracket mark is not still in the asset")
    }

    /// iOS and macOS use one Xcode icon-composer document, so neither platform can drift to a different app icon.
    func testMacAndIOSUseTheSameIconComposerArtwork() throws {
        let app = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let project = try String(contentsOf: app.appendingPathComponent("project.yml"), encoding: .utf8)
        XCTAssertTrue(project.contains("path: Brain.icon"), "the icon-composer document is a resource")
        XCTAssertTrue(project.contains("ASSETCATALOG_COMPILER_APPICON_NAME: Brain"), "both platforms compile the same Brain icon")
        let iconFolder = app.appendingPathComponent("Brain.icon")
        let iconJSON = try String(contentsOf: iconFolder.appendingPathComponent("icon.json"), encoding: .utf8)
        XCTAssertTrue(iconJSON.contains("\"supported-platforms\""))
        XCTAssertTrue(iconJSON.contains("\"squares\":\"shared\""), "the square icon definition is shared across platforms")
        XCTAssertTrue(FileManager.default.fileExists(atPath: iconFolder.appendingPathComponent("Assets/Ink.png").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: iconFolder.appendingPathComponent("Assets/Paper.png").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: app.appendingPathComponent("Assets.xcassets/AppIcon.appiconset").path), "the divergent legacy asset-catalog icon is gone")
    }

    /// Mac dark mode is the Notes charcoal, with the sidebar, list, and editor apart. Light mode stays light.
    /// iPhone lists stay true black, and the search-field fix stays: no global scroll-view black proxy.
    func testMacSurfacesFollowNotesAndThePhoneStaysTrueBlack() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources")
        let chrome = try String(contentsOf: sources.appendingPathComponent("BrainChrome.swift"), encoding: .utf8)
        XCTAssertTrue(chrome.contains("traits.userInterfaceStyle == .dark ? .black : .systemBackground"), "iPhone/iPad editor canvas: OLED black in Dark Mode, white paper in Light Mode")
        XCTAssertTrue(chrome.contains("traits.userInterfaceStyle == .dark ? .black : .systemGroupedBackground"), "iPhone/iPad grouped canvas: OLED black in Dark Mode, grouped grey in Light Mode")
        XCTAssertTrue(chrome.contains("UITableView.appearance().backgroundColor = iosGroupedCanvasUI"))
        XCTAssertTrue(chrome.contains("UICollectionView.appearance().backgroundColor = iosGroupedCanvasUI"))
        XCTAssertFalse(chrome.contains("UIScrollView.appearance().backgroundColor ="), "the search field's glass stays clear")
        XCTAssertFalse(chrome.contains("UIScrollView.appearance(whenContainedInInstancesOf:"))
        XCTAssertTrue(chrome.contains("case .sidebar: return rgb(dark ? 40 : 236, dark ? 40 : 236, dark ? 39 : 236)"))
        XCTAssertTrue(chrome.contains("case .list: return rgb(dark ? 31 : 246, dark ? 31 : 246, dark ? 31 : 247)"))
        XCTAssertTrue(chrome.contains("case .editor: return rgb(dark ? 30 : 255, dark ? 30 : 255, dark ? 30 : 255)"))
        XCTAssertTrue(chrome.contains("scheme == .dark"), "SwiftUI follows the text's color scheme, not a named dynamic color")
        XCTAssertTrue(chrome.contains("#else\n        self\n        #endif"), "Mac chrome does not force dark")
        let folders = try String(contentsOf: sources.appendingPathComponent("FoldersView.swift"), encoding: .utf8)
        XCTAssertTrue(folders.contains(".brainSurface(.sidebar)"))
        let lists = try String(contentsOf: sources.appendingPathComponent("NoteListView.swift"), encoding: .utf8)
        XCTAssertTrue(lists.contains("return listStyle(.inset).brainBlackList()"), "the note list is its own surface")
        let editor = try String(contentsOf: sources.appendingPathComponent("MarkdownViews.swift"), encoding: .utf8)
        XCTAssertTrue(editor.contains("view.backgroundColor = BrainChrome.iosEditorCanvasUI"), "the iPhone/iPad editor uses adaptive OLED black / white paper")
        XCTAssertTrue(editor.contains("MacNotesPalette.paintEditor(in: scroll)"))
        let bar = try String(contentsOf: sources.appendingPathComponent("EditorToolbar.swift"), encoding: .utf8)
        XCTAssertTrue(bar.contains("UIGlassEffect(style: .clear)"), "the iPhone keyboard pill stays glass")
        XCTAssertTrue(bar.contains("toolInk = UIColor.label"), "the iPhone keyboard pill tools adapt to Light and Dark modes")

        let dark = try XCTUnwrap(NSAppearance(named: .darkAqua))
        let light = try XCTUnwrap(NSAppearance(named: .aqua))
        func red(_ role: MacNotesPalette.Role, _ appearance: NSAppearance) -> CGFloat {
            MacNotesPalette.nsColor(role, appearance).usingColorSpace(.sRGB)!.redComponent
        }
        let editorDark = red(.editor, dark)
        XCTAssertGreaterThan(editorDark, 0.08, "charcoal, not black")
        XCTAssertLessThan(editorDark, 0.16)
        XCTAssertGreaterThan(red(.sidebar, dark), red(.list, dark), "the sidebar is the lighter dark column")
        XCTAssertGreaterThan(red(.list, dark), editorDark, "the list sits off the editor")
        XCTAssertGreaterThan(red(.editor, light), 0.98)
        XCTAssertLessThan(red(.sidebar, light), red(.list, light))
        XCTAssertLessThan(red(.list, light), red(.editor, light))
    }

    /// The Mac format tools are in the toolbar as soon as a note is open, with pencil mode retired in v1.1.
    /// iPhone still builds its keyboard pill and does not take this toolbar.
    func testMacFormatToolsAreExpandedWheneverANoteIsOpen() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources")
        let screen = try String(contentsOf: sources.appendingPathComponent("NoteScreen.swift"), encoding: .utf8)
        XCTAssertTrue(screen.contains("if model.loaded, !model.missing"))
        XCTAssertTrue(screen.contains("ToolbarItemGroup(placement: .automatic)"))
        XCTAssertTrue(screen.contains("EditorToolbarButtons(bridge: bridge, perform: applyFormat)"))
        XCTAssertFalse(screen.contains("accessibilityIdentifier(\"note.edit\")"), "pencil mode is removed in v1.1")
        XCTAssertFalse(screen.contains("accessibilityIdentifier(\"note.viewer\")"), "every note opens directly in the WYSIWYG editor")
        XCTAssertTrue(screen.contains("accessibilityIdentifier(\"note.share\")"), "native Share button in toolbar")
        XCTAssertTrue(screen.contains("ToolbarItemGroup(placement: .trailingAction)"), "Share and More share one connected pill")
        XCTAssertTrue(screen.contains("systemImage: \"ellipsis\""), "plain 3 dots without circle")
        XCTAssertFalse(screen.contains("ellipsis.circle"), "no circle around 3 dots")
        XCTAssertTrue(screen.contains(".menuIndicator(.hidden)"), "no downward chevron next to 3 dots")
        XCTAssertTrue(screen.contains("accessibilityIdentifier(\"note.pin\")"), "Pin Note in menu")
        XCTAssertTrue(screen.contains("accessibilityIdentifier(\"note.done\")"))
        XCTAssertTrue(screen.contains(".ignoresSafeArea(.keyboard, edges: .bottom)"), "the iPhone note still runs under its bar")
        let folders = try String(contentsOf: sources.appendingPathComponent("FoldersView.swift"), encoding: .utf8)
        XCTAssertFalse(folders.contains("route: .allNotes"), "home has no All Notes row on either platform")
        XCTAssertTrue(folders.contains("route: .rootNotes"), "home keeps vault-root notes reachable when they exist")
        XCTAssertTrue(folders.contains("home.foldersSection.toggle"), "the Mac sidebar keeps the ungrouped Folders section collapsible")
        XCTAssertTrue(folders.contains("homeSectionExpansionBinding"), "iPhone home sections collapse")
        XCTAssertTrue(folders.contains("SectionHeaderInteractionBridge"), "iOS 27 section headers use the UIKit interaction bridge")
        XCTAssertTrue(folders.contains("UIContextMenuInteraction"), "long-press section menus do not rely on SwiftUI contextMenu in a List header")
        XCTAssertTrue(folders.contains("listSectionSpacing(.compact)"), "home keeps the verified compact system spacing")
        XCTAssertTrue(folders.contains("collapsedHomeSections"), "both platforms share section collapse state")
        XCTAssertTrue(folders.contains("SectionRootNotesRow"), "notes directly in a section root stay reachable")
        XCTAssertTrue(folders.contains("onNewFolder: { folderDialogs.presentCreateFolder(parent: \"\") }"), "the Mac sidebar New Folder action creates a folder")
        XCTAssertFalse(folders.contains("app.pinnedNotes"), "folder pins stay scoped inside their folder list")
        let editor = try String(contentsOf: sources.appendingPathComponent("MarkdownViews.swift"), encoding: .utf8)
        XCTAssertTrue(editor.contains("view.inputAccessoryView = EditorKeyboardBar("), "the iPhone bar is unchanged")
        let bar = try String(contentsOf: sources.appendingPathComponent("EditorToolbar.swift"), encoding: .utf8)
        XCTAssertTrue(bar.contains("UIGlassEffect(style: .clear)"), "the iPhone pill stays glass")
        XCTAssertTrue(bar.contains("ToolbarItemGroup"), "a narrow Mac window uses the system overflow")
        // Same as the mark slice: take each match's lower bound before forming the subscript range.
        let commands = try XCTUnwrap(bar.range(of: "struct FormatCommands"))
        let buttons = try XCTUnwrap(bar.range(of: "struct EditorToolbarButtons"))
        XCTAssertLessThan(commands.lowerBound, buttons.lowerBound)
        let menu = bar[commands.lowerBound..<buttons.lowerBound]
        XCTAssertTrue(menu.contains("keyboardShortcut(\"b\""))
        XCTAssertTrue(menu.contains("keyboardShortcut(\"i\""))
    }

    /// User sections are macOS sidebar peers of `Folders`, not disclosure rows nested inside it. This
    /// source-level regression test pins the macOS composition without booting a simulator.
    func testMacSidebarUserSectionsAreTopLevelPeersOfFolders() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources")
        let folders = try String(contentsOf: sources.appendingPathComponent("FoldersView.swift"), encoding: .utf8)

        let peerLoop = try XCTUnwrap(folders.range(of: "ForEach(sections) { node in"))
        let ungroupedFolders = try XCTUnwrap(folders.range(of: "if !topLevelFolders.isEmpty {", range: peerLoop.lowerBound..<folders.endIndex))
        XCTAssertLessThan(peerLoop.lowerBound, ungroupedFolders.lowerBound, "user sections are rendered before the ungrouped Folders section, matching Home ordering")
        XCTAssertTrue(folders.contains("collapsed: isHomeSectionCollapsed(node)"), "macOS section headers use the persisted per-section collapse state")
        XCTAssertTrue(folders.contains("toggle: { toggleHomeSection(node) }"), "macOS section header chevrons toggle that same state")
        XCTAssertTrue(folders.contains("ForEach(orderedHomeChildren(node))"), "macOS section folders keep the shared Home folder ordering")
        let peerContent = String(folders[peerLoop.lowerBound..<ungroupedFolders.lowerBound])
        XCTAssertTrue(peerContent.contains("SectionRootNotesRow(node: node)"), "notes directly in a section root stay reachable inside the expanded macOS section")
        XCTAssertFalse(
            folders.contains("ForEach(orderedHomeSections) { node in\n                        FolderRow(node: node, depth: 0)"),
            "macOS no longer renders user sections as nested grid-icon folder rows inside Folders"
        )

        let start = try XCTUnwrap(folders.range(of: "private struct MacSidebarHomeSectionHeader"))
        let end = try XCTUnwrap(folders.range(of: "\n#endif\n\nextension View", range: start.lowerBound..<folders.endIndex))
        let macSection = String(folders[start.lowerBound..<end.lowerBound])
        XCTAssertTrue(macSection.contains("MacSidebarSectionHeader("), "user sections reuse the exact Folders header style")
        XCTAssertTrue(macSection.contains("accessibilityID: \"section.toggle.\\(node.path)\""), "each macOS section header has a stable section toggle identifier")
        XCTAssertTrue(macSection.contains("folderDialogs.presentCreateFolder(parent: node.path)"), "section headers keep New Folder in section")
        XCTAssertTrue(macSection.contains("folderDialogs.presentRename(node, section: true)"), "section headers keep Rename Section")
        XCTAssertTrue(macSection.contains("folderDialogs.presentDelete(node, section: true)"), "section headers keep Delete Section")
        XCTAssertTrue(macSection.contains("Label(\"Move Up\", systemImage: \"arrow.up\")"), "section headers expose the shared section reordering")
        XCTAssertTrue(macSection.contains("allowsNoteDrop: false"), "section headers keep the previous no-note-drop behavior")
        XCTAssertTrue(macSection.contains("allowsFolderDrop: true"), "section headers remain drop targets for folders")
    }

    /// New Section uses ordinary folder storage: no leading underscore is added or stripped, and section
    /// presentation comes from the visible folder tree instead of a path naming convention.
    func testNewSectionCreationUsesOrdinaryFolderNames() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources")
        let folders = try String(contentsOf: sources.appendingPathComponent("FoldersView.swift"), encoding: .utf8)
        XCTAssertFalse(folders.contains("sectionStorageName"), "New Section must not add a leading underscore")
        XCTAssertFalse(folders.contains("isSectionFolder"), "section presentation no longer comes from underscore paths")
        XCTAssertTrue(folders.contains("app.createFolder(named: typed, in: parent)"), "New Section stores the typed folder name unchanged")
        XCTAssertTrue(folders.contains("router.open(.folder(path))"), "the new ordinary folder opens so its first subfolder can be added")
        XCTAssertTrue(folders.contains("filter(\\.isTopLevelSection)"), "sections come from visible top-level folders with subfolders")
    }

    func testTheNumberedListButtonIsNextToTheBulletedOne() throws {
        let listSection = try XCTUnwrap(EditorBar.styleMenu.first { $0.contains(.bullet) })
        let bullet = try XCTUnwrap(listSection.firstIndex(of: .bullet))
        XCTAssertEqual(listSection[bullet + 1], .dashed)
        XCTAssertEqual(listSection[bullet + 2], .numbered)
    }

    func testTheTextStylesMenuIsTheFourStylesThenTheMarks() {
        XCTAssertEqual(EditorBar.styleMenu.first, [.title, .heading, .subheading, .body, .monostyled])
        XCTAssertEqual(EditorBar.styleMenu.last, [.indent, .outdent])
        XCTAssertEqual(EditorAction.title.edit(in: "a", selection: NSRange(location: 0, length: 0)).applied(to: "a"), "# a")
        XCTAssertEqual(EditorAction.heading.edit(in: "a", selection: NSRange(location: 0, length: 0)).applied(to: "a"), "## a")
        XCTAssertEqual(EditorAction.subheading.edit(in: "a", selection: NSRange(location: 0, length: 0)).applied(to: "a"), "### a")
        XCTAssertEqual(EditorAction.body.edit(in: "# a", selection: NSRange(location: 2, length: 0)).applied(to: "# a"), "a")
    }

    func testBarActionsAreTheKitsEdits() {
        let selection = NSRange(location: 2, length: 0)
        XCTAssertEqual(EditorAction.checklist.edit(in: "שלום", selection: selection), MarkdownEdits.toggleTask(in: "שלום", selection: selection))
        XCTAssertEqual(EditorAction.bold.edit(in: "שלום", selection: selection), MarkdownEdits.toggleWrap("**", in: "שלום", selection: selection))
        XCTAssertEqual(EditorAction.direction.edit(in: "שלום", selection: selection), MarkdownEdits.toggleDirection(in: "שלום", selection: selection))
        XCTAssertEqual(EditorAction.numbered.edit(in: "שלום", selection: selection), MarkdownEdits.toggleNumbered(in: "שלום", selection: selection))
        XCTAssertEqual(EditorAction.indent.edit(in: "- a\n- b", selection: NSRange(location: 6, length: 0)), MarkdownEdits.indent(in: "- a\n- b", selection: NSRange(location: 6, length: 0)))
        XCTAssertEqual(EditorAction.outdent.edit(in: "  - a", selection: selection), MarkdownEdits.outdent(in: "  - a", selection: selection))
        XCTAssertEqual(EditorAction.table.edit(in: "a", selection: NSRange(location: 1, length: 0)), MarkdownEdits.insertTable(in: "a", selection: NSRange(location: 1, length: 0)))
    }

    func testTheTableButtonSitsBetweenLinkAndDirection() throws {
        XCTAssertEqual(EditorBar.buttons, [.checklist, .table, .link, .direction])
        XCTAssertEqual(
            EditorBar.phoneStrip,
            [.checklist, .table, .bold, .italic, .underline, .strikethrough, .highlight, .link, .outdent, .indent, .moveUp, .moveDown, .quote, .direction]
        )
    }
}



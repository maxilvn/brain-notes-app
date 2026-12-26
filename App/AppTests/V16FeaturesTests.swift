import AppKit
import BrainNotesKit
import Foundation
import os
import XCTest
@testable import BrainNotes

/// App-level regression tests for Brain Notes v1.6 features:
/// - Print & paginated PDF export (HTML escaping, RTL Hebrew, GFM tables, `%PDF-` bytes)
/// - Appearance preference persistence (`bn.appearance`)
/// - Recently Deleted (`_trash/`) recovery & permanent delete flows on `AppModel`
/// - Drag-and-drop external file reader security (symlinks, extensions, size, UTF-8)
/// - Adaptive `Router.setUsesStack` transitions for iPad Split View / Slide Over
@MainActor
final class V16FeaturesTests: XCTestCase {
    private var env: OnboardingEnvironment!
    private var models: [AppModel] = []

    override func tearDown() async throws {
        for app in models {
            app.clearPendingPageDeepLink()
            app.dismissDeepLinkNotice()
            await app.session?.engine.stop()
        }
        models = []
        try? await Task.sleep(for: .milliseconds(50))
        env?.cleanUp()
        env = nil
    }

    private func waitUntil(_ what: String, timeout: TimeInterval = 10, _ condition: () -> Bool) async {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("timed out waiting for \(what)")
    }

    private func makeDemoApp(usesStack: Bool = false) async throws -> (AppModel, Router) {
        env = try OnboardingEnvironment()
        let app = AppModel(
            options: LaunchOptions(arguments: ["-BNDemoFixtures"], environment: [:]),
            sessions: env.sessions,
            defaults: env.defaults,
            webSession: env.webSession
        )
        let router = Router(usesStack: usesStack)
        await app.start(router: router)
        models.append(app)
        await waitUntil("demo ready") { app.phase == .ready }
        return (app, router)
    }

    // MARK: 1. Print & Paginated PDF Export

    func testPDFHTMLRendererEscapesHTMLSupportsHebrewRTLAndGFMTables() {
        let md = """
        # <script>alert(1)</script> Report

        \u{05E9}\u{05DC}\u{05D5}\u{05DD} \u{05E2}\u{05D5}\u{05DC}\u{05DD}

        - [x] Done
        - [ ] Pending

        | Name | Value |
        |---|---|
        | <b>One</b> | 100 |
        """
        let html = NotePDFExporter.renderHTML(markdown: md, title: "Test <Title>")
        XCTAssertFalse(html.contains("<script>"), "raw HTML script tags must be escaped")
        XCTAssertTrue(html.contains("&lt;script&gt;alert(1)&lt;/script&gt;"))
        XCTAssertTrue(html.contains("dir=\"rtl\""))
        XCTAssertTrue(html.contains("<table dir=\"ltr\">"))
        XCTAssertTrue(html.contains("&lt;b&gt;One&lt;/b&gt;"))
        XCTAssertTrue(html.contains("&#9745;"))
        XCTAssertTrue(html.contains("&#9744;"))
    }

    func testPDFExporterProducesValidPDFDocumentBytes() {
        let md = "# Weekly Summary\n\n\u{05E1}\u{05D9}\u{05DB}\u{05D5}\u{05DD} \u{05E9}\u{05D1}\u{05D5}\u{05E2}\u{05D9}\n\n| Item | Status |\n|---|---|\n| Launch | Ready |\n"
        let data = NotePDFExporter.pdfData(markdown: md, title: "Weekly Summary")
        XCTAssertGreaterThan(data.count, 500)
        XCTAssertEqual(String(decoding: data.prefix(5), as: UTF8.self), "%PDF-")
    }

    // MARK: 2. Appearance Persistence

    func testAppearancePersistsAcrossAppModelInstances() throws {
        env = try OnboardingEnvironment()
        let app1 = AppModel(
            options: LaunchOptions(arguments: ["-BNDemoFixtures"], environment: [:]),
            sessions: env.sessions,
            defaults: env.defaults,
            webSession: env.webSession
        )
        XCTAssertEqual(app1.appearance, .system)
        app1.setAppearance(.light)
        XCTAssertEqual(app1.appearance, .light)
        XCTAssertEqual(env.defaults.string(forKey: AppModel.appearanceKey), "light")

        let app2 = AppModel(
            options: LaunchOptions(arguments: ["-BNDemoFixtures"], environment: [:]),
            sessions: env.sessions,
            defaults: env.defaults,
            webSession: env.webSession
        )
        XCTAssertEqual(app2.appearance, .light)
        app2.setAppearance(.dark)
        XCTAssertEqual(env.defaults.string(forKey: AppModel.appearanceKey), "dark")
    }

    // MARK: 3. Recently Deleted AppModel Recovery & Empty Trash

    func testRecentlyDeletedRecoveryAndEmptyTrashInAppModel() async throws {
        let (app, router) = try await makeDemoApp(usesStack: false)
        let store = try XCTUnwrap(app.session?.store)

        try store.save(path: "_trash/notes/lost.md", text: "# Lost Thought\nRecover me.\n")
        try store.save(path: "_trash/notes/junk.md", text: "# Junk\nDrop me.\n")
        await app.reloadLists()
        XCTAssertEqual(app.trashedNotes.count, 2)

        let restored = await app.restoreFromTrash(path: "_trash/notes/lost.md", router: router)
        XCTAssertEqual(restored, "notes/lost.md")
        XCTAssertEqual(app.trashedNotes.count, 1)
        XCTAssertEqual(try store.read("notes/lost.md"), "# Lost Thought\nRecover me.\n")

        await app.emptyTrash(router: router)
        XCTAssertTrue(app.trashedNotes.isEmpty)
    }

    // MARK: 4. External File Drop Reader Security

    func testExternalNoteFileReaderAcceptsUTF8MarkdownAndRejectsSymlinksAndBinaries() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("bn-v16-drop-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let goodMD = tmp.appendingPathComponent("idea.md")
        try "# Great Idea\nHello.\n".write(to: goodMD, atomically: true, encoding: .utf8)

        let goodTXT = tmp.appendingPathComponent("memo.txt")
        try "Plain memo".write(to: goodTXT, atomically: true, encoding: .utf8)

        let badExt = tmp.appendingPathComponent("script.sh")
        try "#!/bin/sh\necho hi\n".write(to: badExt, atomically: true, encoding: .utf8)

        let symlinkMD = tmp.appendingPathComponent("link.md")
        try FileManager.default.createSymbolicLink(at: symlinkMD, withDestinationURL: goodMD)

        let subdir = tmp.appendingPathComponent("folder.md")
        try FileManager.default.createDirectory(at: subdir, withIntermediateDirectories: true)

        let oversized = tmp.appendingPathComponent("huge.md")
        try Data(repeating: 0x41, count: 1_048_576 + 32).write(to: oversized)

        let invalidUTF8 = tmp.appendingPathComponent("binary.md")
        try Data([0xFF, 0xFE, 0x00, 0x80]).write(to: invalidUTF8)

        let result = ExternalNoteFileReader.readValidatedFiles(from: [
            goodMD, goodTXT, badExt, symlinkMD, subdir, oversized, invalidUTF8
        ])
        XCTAssertEqual(result.files.count, 2)
        XCTAssertEqual(result.files.map(\.name), ["idea", "memo"])
        XCTAssertEqual(result.skippedTooLarge, 1)
        XCTAssertEqual(result.skippedUnsupported, 4)
    }

    // MARK: 5. Adaptive iPad Router Transitions (Regular 3-Column <-> Compact Stack)

    func testRouterAdaptsCleanlyBetweenCompactStackAndRegularSplit() {
        let router = Router(usesStack: true)
        router.open(.folder("projects"))
        router.open(.note("projects/plan.md"))
        XCTAssertEqual(router.path, [.folder("projects"), .note("projects/plan.md")])

        // Widen to iPad Regular 3-column split:
        router.setUsesStack(false)
        XCTAssertFalse(router.usesStack)
        XCTAssertTrue(router.path.isEmpty)
        XCTAssertEqual(router.content, .folder("projects"))
        XCTAssertEqual(router.detail, .note("projects/plan.md"))

        // Narrow back to iPad Compact Slide Over / Split View:
        router.setUsesStack(true)
        XCTAssertTrue(router.usesStack)
        XCTAssertEqual(router.path, [.folder("projects"), .note("projects/plan.md")])
    }

    func testRouterFallsBackToInboxWhenStackHomeWidens() {
        let router = Router(usesStack: true)
        router.setUsesStack(false)
        XCTAssertEqual(router.content, .inbox)
    }

    // MARK: 6. Regression: Reading `isPinned` During View Rendering Never Mutates `@Observable` State

    func testIsPinnedDoesNotTriggerSelfInvalidatingObservationLoop() async throws {
        let (app, _) = try await makeDemoApp(usesStack: false)
        let invalidated = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking {
            _ = app.isPinned("README.md")
            _ = app.isPinned("projects/plan.md")
        } onChange: {
            invalidated.withLock { $0 = true }
        }
        XCTAssertFalse(invalidated.withLock { $0 }, "Reading app.isPinned during SwiftUI body evaluation must never mutate @Observable properties")
    }

    // MARK: 7. Manual Rebuild Search Index Action Recovers Truncated Index

    func testRebuildSearchIndexRecoversMissingIndexedNotes() async throws {
        let (app, _) = try await makeDemoApp(usesStack: false)
        let session = try XCTUnwrap(app.session)
        let originalCount = app.noteCount
        XCTAssertGreaterThan(originalCount, 1)

        // Simulate a truncated index.sqlite where a note row disappeared while still present on disk + journal.
        let allPaths = await session.store.index.allPaths()
        let droppedPath = try XCTUnwrap(allPaths.first)
        try session.store.index.remove(path: droppedPath)
        await app.reloadLists()
        XCTAssertEqual(app.noteCount, originalCount - 1)

        // Trigger the manual Rebuild Search Index action and verify full recovery.
        XCTAssertTrue(app.canRebuildSearchIndex)
        await app.rebuildSearchIndex()
        XCTAssertFalse(app.isRebuildingIndex)
        XCTAssertFalse(app.indexRebuildFailed)
        XCTAssertNotNil(app.indexRebuildNotice)
        XCTAssertEqual(app.noteCount, originalCount)
    }
}

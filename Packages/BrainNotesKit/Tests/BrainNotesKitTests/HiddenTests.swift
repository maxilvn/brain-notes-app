import Foundation
import Testing
@testable import BrainNotesKit

/// Hidden notes: `hidden: true` in frontmatter, synced via Git like pins. They stay in the repository and keep
/// syncing — lists, inbox, search and the switcher simply skip them unless the device shows them marked.
@Suite struct HiddenTests {
    private func index() throws -> SearchIndex { try SearchIndex(path: nil) }

    // MARK: frontmatter parsing

    @Test func hiddenParsesLikePins() {
        #expect(NoteText.isHidden("---\nhidden: true\n---\n# A\n"))
        #expect(NoteText.isHidden("---\nhidden: yes\n---\n# A\n"))
        #expect(NoteText.isHidden("---\nhidden: 1\n---\n# A\n"))
        #expect(NoteText.isHidden("---\ntitle: x\nhidden: true\n---\n# A\n"))
        #expect(!NoteText.isHidden("---\nhidden: false\n---\n# A\n"))
        #expect(!NoteText.isHidden("---\ntitle: x\n---\n# A\n"))
        #expect(!NoteText.isHidden("# no frontmatter at all\n"))
        // The word inside a value is not the key.
        #expect(!NoteText.isHidden("---\ntitle: hidden things\n---\n# A\n"))
    }

    // MARK: settingHidden

    @Test func settingHiddenAddsAndRemovesTheFlag() {
        let bare = "# Just a title\nsome body\n"
        let hidden = NoteText.settingHidden(true, in: bare)
        #expect(NoteText.isHidden(hidden))
        #expect(hidden.hasPrefix("---\nhidden: true\n---\n"))
        #expect(hidden.hasSuffix("# Just a title\nsome body\n"))
        let back = NoteText.settingHidden(false, in: hidden)
        #expect(!NoteText.isHidden(back))
        // The emptied frontmatter block goes away completely.
        #expect(back == bare)
    }

    @Test func settingHiddenKeepsOtherKeysAndPinned() {
        let start = "---\ntitle: Keep me\npinned: true\n---\n# A\n"
        let hidden = NoteText.settingHidden(true, in: start)
        #expect(NoteText.isHidden(hidden))
        #expect(NoteText.isPinned(hidden))
        #expect(NoteText.frontmatterValue(NoteText.split(hidden).frontmatter, key: "title") == "Keep me")
        let unpinned = NoteText.settingPinned(false, in: hidden)
        #expect(!NoteText.isPinned(unpinned))
        #expect(NoteText.isHidden(unpinned))
    }

    /// The shared helper must not change how pins behave.
    @Test func settingPinnedRoundtripUnchanged() {
        let bare = "# Note\n"
        let pinned = NoteText.settingPinned(true, in: bare)
        #expect(pinned == "---\npinned: true\n---\n# Note\n")
        #expect(NoteText.settingPinned(false, in: pinned) == bare)
        #expect(NoteText.settingPinned(true, in: pinned) == pinned)
    }

    // MARK: index filtering

    @Test func hiddenNotesLeaveEveryListAndComeBackWhenShown() async throws {
        let i = try index()
        let now = Date()
        try i.upsert(path: "visible.md", text: "# Visible\n", modified: now)
        try i.upsert(path: "hidden.md", text: "---\nhidden: true\n---\n# Hidden\n", modified: now)
        try i.upsert(path: "_inbox/hidden-inbox.md", text: "---\nhidden: true\n---\n# Inbox Hidden\n", modified: now)
        try i.upsert(path: "_inbox/visible-inbox.md", text: "# Inbox Visible\n", modified: now)

        #expect(await i.notes(inFolder: "").map(\.path) == ["visible.md"])
        #expect(await i.notes(inFolder: nil).map(\.path).sorted() == ["_inbox/visible-inbox.md", "visible.md"])
        #expect(await i.inboxNotes().map(\.path) == ["_inbox/visible-inbox.md"])
        #expect(await i.allPaths().sorted() == ["_inbox/visible-inbox.md", "visible.md"])

        i.includeHidden = true
        #expect(await i.notes(inFolder: "").map(\.path).sorted() == ["hidden.md", "visible.md"])
        #expect(await i.inboxNotes().map(\.path).sorted() == ["_inbox/hidden-inbox.md", "_inbox/visible-inbox.md"])
        #expect(await i.allPaths().count == 4)
        let hidden = await i.notes(inFolder: "").first { $0.path == "hidden.md" }
        #expect(hidden?.isHidden == true)
    }

    @Test func hiddenPinsHideToo() async throws {
        let i = try index()
        let now = Date()
        try i.upsert(path: "pin.md", text: "---\npinned: true\n---\n# Pin\n", modified: now)
        try i.upsert(path: "hiddenpin.md", text: "---\npinned: true\nhidden: true\n---\n# Hidden Pin\n", modified: now)
        #expect(await i.pinnedNotes().map(\.path) == ["pin.md"])
        i.includeHidden = true
        #expect(await i.pinnedNotes().map(\.path).sorted() == ["hiddenpin.md", "pin.md"])
    }

    @Test func hiddenNotesLeaveSearch() async throws {
        let i = try index()
        try i.upsert(path: "cook-visible.md", text: "# Lentil soup\ncook the onions\n", modified: nil)
        try i.upsert(path: "cook-hidden.md", text: "---\nhidden: true\n---\n# Secret soup\ncook the onions hidden\n", modified: nil)
        #expect(await i.search("onions").map(\.path) == ["cook-visible.md"])
        i.includeHidden = true
        #expect(await i.search("onions").count == 2)
    }

    /// Edits re-read the flag: hiding a note that was indexed visible removes it without any rebuild.
    @Test func hidingTakesEffectOnTheNextUpsert() async throws {
        let i = try index()
        let now = Date()
        try i.upsert(path: "a.md", text: "# A\n", modified: now)
        #expect(await i.notes(inFolder: "").count == 1)
        try i.upsert(path: "a.md", text: "---\nhidden: true\n---\n# A\n", modified: now)
        #expect(await i.notes(inFolder: "").isEmpty)
        #expect(i.note(path: "a.md")?.isHidden == true)
        try i.upsert(path: "a.md", text: "# A\n", modified: now)
        #expect(await i.notes(inFolder: "").count == 1)
    }
}

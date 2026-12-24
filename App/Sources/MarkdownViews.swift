import BrainNotesKit
import SwiftUI

#if os(iOS)
import UIKit
typealias PlatformFont = UIFont
typealias PlatformColor = UIColor
typealias StorageEditActions = NSTextStorage.EditActions
#else
import AppKit
typealias PlatformFont = NSFont
typealias PlatformColor = NSColor
typealias StorageEditActions = NSTextStorageEditActions
#endif

/// The rendered note. Each block takes its own direction, so Hebrew and English lines each align to
/// their own side. No web views: the text is parsed by Foundation, raw HTML stays literal text,
/// and only http and https links are tappable.
struct MarkdownView: View {
    let blocks: [MarkdownBlock]
    let onTapText: () -> Void
    /// A tap on a table's cell starts editing that cell: its table among the note's tables, and the cell.
    var onTapCell: (TableCellAddress) -> Void = { _ in }

    var body: some View {
        LazyVStack(alignment: .leading, spacing: 8) {
            ForEach(blocks) { block in
                BlockView(block: block, onTapText: onTapText, onTapCell: { cell in
                    onTapCell(TableCellAddress(table: tableIndex(of: block), cell: cell))
                })
            }
        }
    }

    private func tableIndex(of block: MarkdownBlock) -> Int {
        blocks.prefix(while: { $0.id != block.id }).filter {
            if case .table = $0.kind { return true }
            return false
        }.count
    }
}

struct BlockView: View {
    let block: MarkdownBlock
    let onTapText: () -> Void
    var onTapCell: (GridCell) -> Void = { _ in }

    var body: some View {
        content
            .frame(maxWidth: .infinity, alignment: .leading)
            .paragraphDirection(rightToLeft: block.isRightToLeft)
    }

    /// A tap on text starts editing, but a block with a link keeps its taps for the link.
    @ViewBuilder private func tappable(_ text: Text, _ inline: AttributedString) -> some View {
        if inline.runs.contains(where: { $0.link != nil }) {
            text
        } else {
            text.onTapGesture(perform: onTapText)
        }
    }

    private var inline: AttributedString { NoteText.inlineMarkdown(block.text) }

    @ViewBuilder private var content: some View {
        switch block.kind {
        case let .heading(level):
            let s = inline
            tappable(Text(s).font(Self.font(level: level)).fontWeight(level == 1 ? .bold : .semibold), s)
                .padding(.top, level == 1 ? 4 : 8)
                .accessibilityAddTraits(.isHeader)
        case .paragraph:
            let s = inline
            tappable(Text(s), s)
        case let .bullet(indent):
            // VoiceOver would stop on the dot and say "bullet" before every item.
            row(indent: indent, marker: Text("•").foregroundStyle(.secondary).accessibilityHidden(true))
        case let .numbered(marker, indent):
            row(indent: indent, marker: Text(marker).foregroundStyle(.secondary).monospacedDigit())
        case let .task(done, indent):
            row(indent: indent, marker: Text(Image(systemName: done ? "checkmark.circle.fill" : "circle")).foregroundStyle(done ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary)))
                // One element: a label on a bare stack would land on the box and the text alike. The words are the
                // rendered ones, so VoiceOver says "Done: Buy milk", not the asterisks of "**Buy** milk".
                .accessibilityElement(children: .combine)
                .accessibilityLabel(Self.taskLabel(done: done, inline: inline))
        case .quote:
            HStack(alignment: .top, spacing: 8) {
                RoundedRectangle(cornerRadius: 1.5).fill(.tint).frame(width: 3)
                let s = inline
                tappable(innerHeading(Text(s)).foregroundStyle(.secondary), s)
            }
            .fixedSize(horizontal: false, vertical: true)
        case .code:
            Text(block.text)
                .font(.system(.callout, design: .monospaced))
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
                .onTapGesture(perform: onTapText)
                // Code reads left to right, even inside a Hebrew note.
                .environment(\.layoutDirection, .leftToRight)
        case .rule:
            Divider().padding(.vertical, 4)
        case .table(let table):
            TablePreview(table: table, onTapCell: onTapCell)
                .accessibilityElement(children: .combine)
                .accessibilityLabel(Self.tableLabel(table))
                .accessibilityIdentifier("note.table")
                .environment(\.layoutDirection, (table.statedRightToLeft ?? false) ? .rightToLeft : .leftToRight)
        }
    }

    /// What VoiceOver says for a table in the viewer.
    static func tableLabel(_ table: MarkdownTable) -> String {
        let cols = table.columnCount
        let rows = table.rows.count
        let headers = table.headerTexts.joined(separator: ", ")
        return String(localized: "Table, \(cols) columns, \(rows) rows. \(headers)")
    }

    private func row(indent: Int, marker: some View) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            marker
            let s = inline
            tappable(innerHeading(Text(s)), s)
        }
        .padding(.leading, CGFloat(indent) * 16)
    }

    /// What VoiceOver says for a task in the viewer.
    static func taskLabel(done: Bool, inline: AttributedString) -> String {
        (done ? String(localized: "Done: ") : String(localized: "To do: ")) + String(inline.characters)
    }

    /// A heading inside a list item or a quote, as in `- [ ] # a`.
    private func innerHeading(_ text: Text) -> Text {
        guard let level = block.innerHeadingLevel else { return text }
        return text.font(Self.font(level: level)).fontWeight(level == 1 ? .bold : .semibold)
    }

    private static func font(level: Int) -> Font {
        switch level {
        case 1: return .title
        case 2: return .title2
        case 3: return .title3
        default: return .headline
        }
    }
}


/// A GFM table in the note viewer: a grid of cells, as Notes would show it, in the look of the editor's grid. A tap starts
/// editing that cell; the bytes stay the pipe Markdown.
struct TablePreview: View {
    let table: MarkdownTable
    var onTapCell: (GridCell) -> Void = { _ in }

    var body: some View {
        if table.fitsInInteractiveGrid {
            // Wider than the note scrolls sideways, as in the editor.
            ViewThatFits(in: .horizontal) {
                grid
                ScrollView(.horizontal, showsIndicators: false) { grid.frame(minWidth: 0) }
            }
        } else {
            Text(table.markdown)
                .font(.system(.body, design: .monospaced))
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var columns: Int { table.gridColumnCount }

    private var grid: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(0..<table.gridRowCount, id: \.self) { row in
                HStack(alignment: .top, spacing: 0) {
                    ForEach(0..<columns, id: \.self) { column in
                        cell(row: row, column: column)
                        if column + 1 < columns {
                            Rectangle().fill(Color.white.opacity(0.18)).frame(width: 1)
                        }
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
                if row + 1 < table.gridRowCount { Divider() }
            }
        }
        .frame(minWidth: CGFloat(columns) * TableGridMetrics.minimumColumn, maxWidth: .infinity, alignment: .leading)
        .background {
            RoundedRectangle(cornerRadius: TableGridMetrics.cornerRadius, style: .continuous)
                .fill(Color.white.opacity(0.06))
        }
        .overlay {
            RoundedRectangle(cornerRadius: TableGridMetrics.cornerRadius, style: .continuous)
                .strokeBorder(Color.white.opacity(0.18), lineWidth: 1)
        }
        .clipShape(RoundedRectangle(cornerRadius: TableGridMetrics.cornerRadius, style: .continuous))
    }

    private func cell(row: Int, column: Int) -> some View {
        let text = table.gridText(row: row, column: column)
        let alignment = Self.alignment(table.gridAlignment(column: column), text: text, tableRightToLeft: table.statedRightToLeft ?? false)
        return Text(NoteText.inlineMarkdown(text))
            .font(row == 0 ? .body.weight(.semibold) : .body)
            .multilineTextAlignment(alignment.text)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: alignment.frame)
            .padding(.horizontal, TableGridMetrics.cellPaddingX)
            .padding(.vertical, TableGridMetrics.cellPaddingY)
            .frame(minHeight: TableGridMetrics.minimumRow)
            .background(row == 0 ? Color.white.opacity(0.08) : Color.clear)
            .contentShape(Rectangle())
            .onTapGesture { onTapCell(GridCell(row: row, column: column)) }
    }

    /// As in the editor: a cell's text goes to its own side unless its column says otherwise. These are in terms of the
    /// layout direction, which is the table's, so a right-to-left table's leading is its right.
    private static func alignment(_ column: MarkdownTable.Alignment, text: String, tableRightToLeft: Bool) -> (frame: Alignment, text: TextAlignment) {
        switch column {
        case .none:
            let rightToLeft = MarkdownTable.statedRightToLeft(ofText: text) ?? tableRightToLeft
            return rightToLeft == tableRightToLeft ? (.topLeading, .leading) : (.topTrailing, .trailing)
        case .left: return (.topLeading, .leading)
        case .center: return (.top, .center)
        case .right: return (.topTrailing, .trailing)
        }
    }
}


#if os(iOS)

/// The note's date line as Apple Notes has it: small, grey, centered, the scroll content's own first row. A button
/// only because a tap opens Note Info — it never looks like one.
final class TimestampButton: UIButton {

    override init(frame: CGRect) {
        super.init(frame: frame)
        titleLabel?.font = .preferredFont(forTextStyle: .caption1)
        titleLabel?.adjustsFontForContentSizeCategory = true
        titleLabel?.textAlignment = .center
        setTitleColor(.secondaryLabel, for: .normal)
        // Born invisible: the scroll position's alpha decides when the date may appear, never a first flash.
        alpha = 0
        isUserInteractionEnabled = false
        accessibilityLabel = String(localized: "Note Info")
        accessibilityIdentifier = "note.timestamp"
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("made in code") }
}

/// TextKit 2 text view. The delegate only fires on real edits, so opening a note can never change it.
struct MarkdownTextView: UIViewRepresentable {
    let text: String
    let externalRevision: Int
    /// A cell tapped in the note view: it opens with the focus. Nil: the note does, with its caret.
    var startCell: TableCellAddress?
    /// Unused on iPhone. The Mac passes a format tool pressed while reading.
    var startAction: EditorAction?
    var onDidApplyStartAction: () -> Void = {}
    var bridge: EditorBridge? = nil
    var autofocus: Bool = true
    var zoomScale: CGFloat = 1.0
    var onZoomChange: ((CGFloat) -> Void)? = nil
    var initialCollapsedHeadings: Set<String> = []
    var onCollapsedHeadingsChange: ((Set<String>) -> Void)? = nil
    var autoSortCheckedTasks: Bool = true
    /// The note's date line. It is the content's own first row, scrolling away with it — the way Apple Notes has it —
    /// never a fixture of the bar. A tap opens Note Info.
    var timestamp: String? = nil
    var onTimestampTap: (() -> Void)? = nil
    let onEdit: (String) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onEdit: onEdit, bridge: bridge, onZoomChange: onZoomChange, onCollapsedHeadingsChange: onCollapsedHeadingsChange, autoSortCheckedTasks: autoSortCheckedTasks)
    }

    func makeUIView(context: Context) -> EditorContainerView {
        let view = EditorTextView(usingTextLayoutManager: true)
        view.delegate = context.coordinator
        view.typingAttributes = MarkdownStyler.typing(scale: zoomScale)
        view.adjustsFontForContentSizeCategory = true
        view.smartQuotesType = .no
        view.smartDashesType = .no
        view.smartInsertDeleteType = .no
        view.keyboardDismissMode = .interactive
        // The deep top inset is the date line's room: it floats there as the content's own first row (`timestamp`),
        // scrolling away with the note instead of pinning the text under it.
        view.textContainerInset = UIEdgeInsets(top: 44, left: 12, bottom: 80, right: 12)
        // The note scrolls edge to edge under the bars (`NoteScreen`): insets are managed by the coordinator,
        // not by the system's automatic adjustment, which does not reach through the representable reliably.
        view.contentInsetAdjustmentBehavior = .never
        // The automatic edge effect does not reach through the representable either: it never learns that the note
        // runs under the bars, so nothing fades. The soft style is asked for explicitly, top and bottom, for the
        // progressive dissolve the notes have in Apple Notes.
        if #available(iOS 26.0, *) {
            view.topEdgeEffect.style = .soft
            view.bottomEdgeEffect.style = .soft
        }
        view.alwaysBounceVertical = true
        view.backgroundColor = BrainChrome.iosEditorCanvasUI
        view.dataDetectorTypes = []
        // In its panel, not in place: in place it would rewrite the text while the autosave and the styling carry on, and
        // hidden marks are text to it, so a half-done rewrite could reach the file.
        view.writingToolsBehavior = .limited
        view.isFindInteractionEnabled = true
        view.text = text
        if text == "# " {
            view.selectedRange = NSRange(location: 2, length: 0)
        }
        context.coordinator.attach(to: view, zoomScale: zoomScale, initialCollapsedHeadings: initialCollapsedHeadings)
        view.inputAccessoryView = EditorKeyboardBar(textView: view, coordinator: context.coordinator)
        context.coordinator.revision = externalRevision
        // The date line lives inside the scroll content, in the room the deep top container inset keeps for it: a row
        // of the note itself, so it scrolls away with the text like in Apple Notes and only the note's very start
        // shows it. It rides above the text but below the grids, which are added later.
        let dateButton = TimestampButton()
        dateButton.frame = CGRect(x: view.textContainerInset.left, y: 10, width: max(100, view.bounds.width - view.textContainerInset.left - view.textContainerInset.right), height: 22)
        dateButton.addTarget(context.coordinator, action: #selector(Coordinator.timestampTapped), for: .touchUpInside)
        view.addSubview(dateButton)
        context.coordinator.timestampButton = dateButton
        context.coordinator.onTimestampTap = onTimestampTap
        dateButton.setTitle(timestamp, for: .normal)
        let startCell = startCell
        let startAction = startAction
        let applied = onDidApplyStartAction
        let shouldFocus = autofocus || startAction != nil
        DispatchQueue.main.async { [weak coordinator = context.coordinator] in
            if let startCell, let tables = coordinator?.tables, tables.spans.indices.contains(startCell.table) {
                view.layoutIfNeeded()
                tables.focusCell(startCell, caret: .end)
            } else if shouldFocus {
                view.becomeFirstResponder()
                if let startAction, let coordinator {
                    coordinator.perform(startAction, in: view)
                    applied()
                }
            }
        }
        #if DEBUG
        if LaunchOptions.current.scrollProbe {
            // The chrome geometry's canonical picture needs the note at rest: no keyboard, scrolled all the way up.
            // The insets settle only once the window does, so the probe makes its way there in a few passes.
            for pass in [1.0, 2.0, 3.0] {
                DispatchQueue.main.asyncAfter(deadline: .now() + pass) {
                    view.resignFirstResponder()
                    view.setContentOffset(CGPoint(x: 0, y: -view.contentInset.top), animated: false)
                }
            }
        }
        #endif
        return EditorContainerView(textView: view)
    }

    func updateUIView(_ container: EditorContainerView, context: Context) {
        let view = container.textView
        context.coordinator.onEdit = onEdit
        context.coordinator.onZoomChange = onZoomChange
        context.coordinator.onCollapsedHeadingsChange = onCollapsedHeadingsChange
        context.coordinator.autoSortCheckedTasks = autoSortCheckedTasks
        context.coordinator.bridge = bridge
        context.coordinator.bindBridge(to: view)
        context.coordinator.setZoomScale(zoomScale, in: view)
        context.coordinator.onTimestampTap = onTimestampTap
        context.coordinator.timestampButton?.setTitle(timestamp, for: .normal)
        guard context.coordinator.revision != externalRevision else { return }
        context.coordinator.revision = externalRevision
        let selection = view.selectedRange
        let offset = view.contentOffset
        view.text = text
        // The undo steps were for the old text. Replayed on this one, they would write wrong bytes.
        view.undoManager?.removeAllActions()
        view.selectedRange = NSRange(location: MarkdownEdits.caret(at: selection.location, in: text), length: 0)
        context.coordinator.reloaded(view)
        context.coordinator.syncBridge(for: view)
        view.setContentOffset(offset, animated: false)
    }

    @MainActor
    final class Coordinator: NSObject, UITextViewDelegate {
        var onEdit: (String) -> Void
        var onZoomChange: ((CGFloat) -> Void)?
        var onCollapsedHeadingsChange: ((Set<String>) -> Void)?
        var autoSortCheckedTasks: Bool = true
        weak var bridge: EditorBridge?
        var revision = 0
        private(set) var preview: LivePreview?
        private(set) var tables: TableOverlay?
        private nonisolated(unsafe) var voiceOverObserver: NSObjectProtocol?
        /// Text size and Bold Text. The styling sets its fonts itself, so `adjustsFontForContentSizeCategory` alone
        /// can't follow them: bold and heading fonts made from a text style's font lose that style.
        private nonisolated(unsafe) var textSizeObservers: [NSObjectProtocol] = []
        private nonisolated(unsafe) var undoObservers: [NSObjectProtocol] = []
        private nonisolated(unsafe) var keyboardObserver: NSObjectProtocol?
        private nonisolated(unsafe) var resignActiveObserver: NSObjectProtocol?

        /// An edit of `apply` is running: what it does to the selection is on purpose.
        private var applyingEdit = false
        private var checkboxSortTask: Task<Void, Never>?

        init(onEdit: @escaping (String) -> Void, bridge: EditorBridge? = nil, onZoomChange: ((CGFloat) -> Void)? = nil, onCollapsedHeadingsChange: ((Set<String>) -> Void)? = nil, autoSortCheckedTasks: Bool = true) {
            self.onEdit = onEdit
            self.bridge = bridge
            self.onZoomChange = onZoomChange
            self.onCollapsedHeadingsChange = onCollapsedHeadingsChange
            self.autoSortCheckedTasks = autoSortCheckedTasks
        }

        deinit {
            checkboxSortTask?.cancel()
            if let voiceOverObserver { NotificationCenter.default.removeObserver(voiceOverObserver) }
            for observer in textSizeObservers { NotificationCenter.default.removeObserver(observer) }
            for observer in undoObservers { NotificationCenter.default.removeObserver(observer) }
            if let keyboardObserver { NotificationCenter.default.removeObserver(keyboardObserver) }
            if let resignActiveObserver { NotificationCenter.default.removeObserver(resignActiveObserver) }
        }

        /// How much of the text view's bottom the keyboard covers right now, in the view's coordinates.
        private var keyboardCover: CGFloat = 0

        /// The date line's button, inside the scroll content (`makeUIView`). Owned by the text view; the coordinator
        /// only passes title and tap through.
        weak var timestampButton: TimestampButton?
        var onTimestampTap: (() -> Void)?

        /// The note opens the way Apple Notes opens one: the date line tucked just above the top edge, the text's own
        /// first line the topmost thing on screen. Scrolling up is what brings the date in. While this is on, the
        /// layout passes keep the offset there until the bar measurement and the fonts have converged; the first
        /// drag of the user's own ends it at once.
        private var settleTimestampHiding = true

        /// The rest position above the note's topmost offset: far enough that the first text line clears the
        /// edge fade entirely, no farther — hiding the date is the alpha's job (`updateTimestampVisibility`),
        /// because no single rise can both tuck the date out of the glass and keep the text out of the fade.
        static let timestampHideRise: CGFloat = 28

        @objc func timestampTapped() {
            onTimestampTap?()
        }

        /// A pull of the user's own finger: the open-time settling must never fight it.
        func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
            settleTimestampHiding = false
        }

        /// The date line's visibility follows the scroll itself: invisible where the note rests, fading in over
        /// the last stretch of an upward pull, fully present at the note's very top. No spatial tuck can do that —
        /// the rise that hides the date behind the bar also lifts the first text line into the fade.
        func updateTimestampVisibility(in view: UITextView) {
            guard let button = timestampButton, view.contentInset.top > 0 else { return }
            let rest = -view.contentInset.top + Self.timestampHideRise
            let progress = (rest - view.contentOffset.y) / 26
            let alpha = max(0, min(1, progress))
            button.alpha = alpha
            // Invisible and untouchable together — a button you cannot see must not eat the text's touches.
            button.isUserInteractionEnabled = alpha > 0.6
        }

        func scrollViewDidScroll(_ scrollView: UIScrollView) {
            if let view = scrollView as? UITextView { updateTimestampVisibility(in: view) }
        }

        /// When the note's text first arrived. The settling runs in the moments after that — not after the screen
        /// opened: over a real sync the content lands long after the chrome, and a window measured from the open
        /// would have closed before there was anything to place. Once they pass, the position belongs to the caret
        /// and the user even if neither has scrolled yet (the keyboard appearing is not a drag).
        private var contentSeenAt: Date?

        /// One pass of the open-time settling (`settleTimestampHiding`): the note at rest, date tucked above the
        /// edge. Passes repeat over the first layout rounds because the bar measurement converges asynchronously.
        func applyTimestampHiding(in view: UITextView) {
            guard settleTimestampHiding, view.window != nil, view.contentSize.height > 0 else { return }
            let seen = contentSeenAt ?? Date()
            contentSeenAt = seen
            guard Date().timeIntervalSince(seen) < 0.8 else { return }
            view.setContentOffset(CGPoint(x: 0, y: -view.contentInset.top + Self.timestampHideRise), animated: false)
        }

        /// How far the note's first row must come down so nothing of it hides behind the navigation bar. Simply the
        /// safe area wherever it is honest — but the edge-to-edge editor strips it to nothing on the phone, so there
        /// the bar itself is measured: the lowest bottom edge of any navigation bar over the note, plus a breath.
        func topClearance(in view: UITextView) -> CGFloat {
            var clear = view.safeAreaInsets.top
            if let window = view.window {
                for bar in navigationBars(in: window) {
                    guard !bar.isHidden, bar.alpha > 0 else { continue }
                    let bottom = bar.convert(bar.bounds, to: view).maxY
                    if bottom > 0 { clear = max(clear, bottom + 8) }
                }
            }
            return clear
        }

        /// The navigation bars in `root`'s tree, shallowest first. SwiftUI's bar is a real one underneath the glass.
        private func navigationBars(in root: UIView, depth: Int = 0) -> [UINavigationBar] {
            guard depth < 8 else { return [] }
            var found: [UINavigationBar] = []
            for sub in root.subviews {
                if let bar = sub as? UINavigationBar { found.append(bar) }
                found.append(contentsOf: navigationBars(in: sub, depth: depth + 1))
            }
            return found
        }

        /// The note runs edge to edge under the bars and the keyboard, for their glass to show it through (`NoteScreen`).
        /// The content insets are managed here, deterministically (`contentInsetAdjustmentBehavior` is `.never`): the top
        /// clears the navigation bar, the bottom clears the bottom bar or — when it is taller — the keyboard.
        func applyVerticalInsets(in view: UITextView) {
            let safe = view.safeAreaInsets
            let top = topClearance(in: view)
            let bottom = max(safe.bottom, keyboardCover)
            if view.contentInset.top != top { view.contentInset.top = top }
            if view.contentInset.bottom != bottom { view.contentInset.bottom = bottom }
            if view.verticalScrollIndicatorInsets.top != top { view.verticalScrollIndicatorInsets.top = top }
            if view.verticalScrollIndicatorInsets.bottom != bottom { view.verticalScrollIndicatorInsets.bottom = bottom }
            applyTimestampHiding(in: view)
            updateTimestampVisibility(in: view)
        }

        /// The note runs on under the keyboard and its bar, for their glass to show it through (`NoteScreen`). This is the
        /// room it makes for them, so that the caret and the note's last line can still come clear. The frame is in the
        /// screen's coordinates, as the notification gives it.
        func keyboardMoved(to frame: CGRect, in view: UITextView) {
            guard let screen = view.window?.windowScene?.screen else { return }
            let keyboard = view.convert(frame, from: screen.coordinateSpace)
            // A keyboard that floats, on an iPad, doesn't reach the bottom: the note goes on around it.
            let covered = keyboard.maxY < view.bounds.maxY ? 0 : max(0, view.bounds.maxY - keyboard.minY)
            keyboardCover = covered
            applyVerticalInsets(in: view)
            guard covered > 0 else { return }
            if tables?.hasFocus == true {
                tables?.revealFocus()
            } else if view.isFirstResponder {
                view.scrollRangeToVisible(view.selectedRange)
            }
        }

        /// The user changed the text size or Bold Text: every paragraph again, with fonts of the new size. Only
        /// attributes change, never a character, so nothing is saved. A composition still running is left alone.
        func textSizeChanged(in view: UITextView) {
            guard view.markedTextRange == nil, let preview else { return }
            preview.restyleAll()
            view.typingAttributes = preview.typingAttributes(at: view.selectedRange.location)
            tables?.fontsChanged()
        }

        func setZoomScale(_ scale: CGFloat, in view: UITextView) {
            guard view.markedTextRange == nil, let preview else { return }
            let clamped = AppModel.clampedEditorZoom(scale)
            guard abs(clamped - preview.context.zoomScale) >= 0.001 else { return }
            preview.setZoomScale(clamped)
            view.typingAttributes = preview.typingAttributes(at: view.selectedRange.location)
            tables?.fontsChanged()
        }

        func applyInteractiveZoom(_ scale: CGFloat, in view: UITextView) {
            let clamped = AppModel.clampedEditorZoom(scale)
            setZoomScale(clamped, in: view)
            onZoomChange?(clamped)
        }

        func reloaded(_ view: UITextView) {
            guard let preview else { return }
            let focus = tables?.focusBeforeReload()
            let savedCollapsed = preview.collapsedHeadingKeys()
            preview.reload(selection: view.selectedRange, focused: view.isFirstResponder)
            preview.restoreCollapsedHeadingKeys(savedCollapsed, avoiding: view.selectedRange)
            view.typingAttributes = preview.typingAttributes(at: view.selectedRange.location)
            tables?.tablesReloaded(from: focus)
            settleSelection(of: view)
            onCollapsedHeadingsChange?(preview.collapsedHeadingKeys())
        }

        /// The selection can't rest in a table's hidden text.
        private func settleSelection(of view: UITextView) {
            if let moved = tables?.settleSelection(view.selectedRange, isFirstResponder: view.isFirstResponder) { view.selectedRange = moved }
        }

        func attach(to view: EditorTextView, zoomScale: CGFloat = 1.0, initialCollapsedHeadings: Set<String> = []) {
            view.coordinator = self
            let preview = LivePreview(storage: view.textStorage, layoutManager: view.textLayoutManager, hidesMarks: !UIAccessibility.isVoiceOverRunning, zoomScale: zoomScale)
            self.preview = preview
            let tables = TableOverlay(textView: view, preview: preview)
            tables.focusChanged = { [weak self, weak view] in
                guard let self, let view else { return }
                self.tableFocusChanged(in: view)
            }
            self.tables = tables
            preview.editWentUnannounced = { [weak self, weak view] in
                guard let self, let view, view.markedTextRange == nil else { return }
                self.textViewDidChange(view)
            }
            preview.reload(selection: view.selectedRange, focused: view.isFirstResponder)
            preview.restoreCollapsedHeadingKeys(initialCollapsedHeadings, avoiding: view.selectedRange)
            tables.tablesChanged()
            settleSelection(of: view)
            voiceOverObserver = NotificationCenter.default.addObserver(forName: UIAccessibility.voiceOverStatusDidChangeNotification, object: nil, queue: .main) { [weak self, weak preview, weak view] _ in
                MainActor.assumeIsolated {
                    preview?.setHidesMarks(!UIAccessibility.isVoiceOverRunning)
                    if let self, let view {
                        if preview?.takeTablesChange() == true { self.tables?.tablesChanged() }
                        self.tables?.layoutGrids()
                        self.syncBridge(for: view)
                    }
                }
            }
            textSizeObservers = [UIContentSizeCategory.didChangeNotification, UIAccessibility.boldTextStatusDidChangeNotification].map { name in
                NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self, weak view] _ in
                    MainActor.assumeIsolated {
                        guard let self, let view else { return }
                        self.textSizeChanged(in: view)
                    }
                }
            }
            keyboardObserver = NotificationCenter.default.addObserver(forName: UIResponder.keyboardWillChangeFrameNotification, object: nil, queue: .main) { [weak self, weak view] note in
                let frame = (note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue)?.cgRectValue
                MainActor.assumeIsolated {
                    guard let self, let view, let frame else { return }
                    self.keyboardMoved(to: frame, in: view)
                }
            }
            resignActiveObserver = NotificationCenter.default.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { [weak view] _ in
                MainActor.assumeIsolated {
                    view?.findInteraction?.dismissFindNavigator()
                }
            }
            if let manager = view.undoManager {
                let undoNames: [Notification.Name] = [
                    .NSUndoManagerDidUndoChange,
                    .NSUndoManagerDidRedoChange,
                    .NSUndoManagerDidCloseUndoGroup,
                    .NSUndoManagerCheckpoint,
                ]
                undoObservers = undoNames.map { name in
                    NotificationCenter.default.addObserver(forName: name, object: manager, queue: .main) { [weak self, weak view] _ in
                        MainActor.assumeIsolated {
                            guard let self, let view else { return }
                            self.syncBridge(for: view)
                        }
                    }
                }
            }
            // With VoiceOver a checkbox has no glyph to find, so ticking is an action on the line.
            view.accessibilityCustomActions = [UIAccessibilityCustomAction(name: String(localized: "Tick or Untick This Task")) { [weak self, weak view] _ in
                guard let self, let view else { return false }
                return MainActor.assumeIsolated { self.toggleTick(paragraphAt: view.selectedRange.location, in: view) }
            }]
            bindBridge(to: view)
            syncBridge(for: view)
        }

        func bindBridge(to view: UITextView) {
            guard let bridge else { return }
            bridge.applyAction = { [weak self, weak view] action in
                guard let self, let view else { return }
                self.perform(action, in: view)
            }
            bridge.applyHighlight = { [weak self, weak view] color, switchOnly in
                guard let self, let view else { return }
                self.performHighlight(color: color, switchColorOnly: switchOnly, in: view)
            }
            bridge.applyLink = { [weak self, weak view] dest, title, isWiki, replacing in
                guard let self, let view else { return }
                self.performLink(destination: dest, title: title, isWiki: isWiki, replacing: replacing, in: view)
            }
            bridge.removeLink = { [weak self, weak view] range in
                guard let self, let view else { return }
                self.performRemoveLink(range: range, in: view)
            }
            bridge.dismissKeyboard = { [weak self, weak view] in
                guard let self, let view else { return }
                self.dismissKeyboard(from: view)
            }
            bridge.restoreKeyboardIfNeeded = { [weak self, weak view] in
                guard let self, let view, let bridge = self.bridge, bridge.restoreKeyboardAfterSheet else { return }
                bridge.restoreKeyboardAfterSheet = false
                if self.tables?.hasFocus != true, !view.isFirstResponder {
                    _ = view.becomeFirstResponder()
                }
            }
            bridge.undo = { [weak self, weak view] in
                guard let self, let view else { return }
                view.undoManager?.undo()
                self.refresh(view)
                self.onEdit(view.text)
            }
            bridge.redo = { [weak self, weak view] in
                guard let self, let view else { return }
                view.undoManager?.redo()
                self.refresh(view)
                self.onEdit(view.text)
            }
            bridge.presentFind = { [weak self, weak view] in
                guard let view else { return }
                self?.bridge?.restoreKeyboardAfterSheet = false
                self?.bridge?.showFormatPopover = false
                self?.tables?.endFocus()
                if !view.isFirstResponder { _ = view.becomeFirstResponder() }
                view.findInteraction?.presentFindNavigator(showingReplace: false)
            }
            bridge.presentFindAndReplace = { [weak self, weak view] in
                guard let view else { return }
                self?.bridge?.restoreKeyboardAfterSheet = false
                self?.bridge?.showFormatPopover = false
                self?.tables?.endFocus()
                if !view.isFirstResponder { _ = view.becomeFirstResponder() }
                view.findInteraction?.presentFindNavigator(showingReplace: true)
            }
            bridge.expandAllSections = { [weak self, weak view] in
                guard let self, let view else { return }
                self.expandAllSections(in: view)
            }
            bridge.collapseAllSections = { [weak self, weak view] in
                guard let self, let view else { return }
                self.collapseAllSections(in: view)
            }
            bridge.uncheckAllTasks = { [weak self, weak view] in
                guard let self, let view, view.markedTextRange == nil else { return }
                self.tables?.endFocus()
                if let edit = MarkdownEdits.uncheckAllTasks(in: view.text, selection: view.selectedRange),
                   let safe = TableEdits.safeguarding(edit, in: view.text, spans: self.tables?.kitSpans ?? []) {
                    self.apply(safe, in: view)
                }
            }
            bridge.deleteCheckedTasks = { [weak self, weak view] in
                guard let self, let view, view.markedTextRange == nil else { return }
                self.tables?.endFocus()
                if let edit = MarkdownEdits.deleteCheckedTasks(in: view.text, selection: view.selectedRange),
                   let safe = TableEdits.safeguarding(edit, in: view.text, spans: self.tables?.kitSpans ?? []) {
                    self.apply(safe, in: view)
                }
            }
            bridge.moveCheckedTasksToBottom = { [weak self, weak view] in
                guard let self, let view, view.markedTextRange == nil else { return }
                self.tables?.endFocus()
                if let edit = MarkdownEdits.moveCheckedTasksToBottom(in: view.text, selection: view.selectedRange),
                   let safe = TableEdits.safeguarding(edit, in: view.text, spans: self.tables?.kitSpans ?? []) {
                    self.apply(safe, in: view)
                }
            }
            bridge.focusEditorAndApply = { [weak self, weak view] action in
                guard let self, let view else { return }
                if self.tables?.hasFocus != true, !view.isFirstResponder {
                    let end = (view.text as NSString?)?.length ?? 0
                    if view.selectedRange.location == 0 && view.selectedRange.length == 0 && end > 0 {
                        view.selectedRange = NSRange(location: end, length: 0)
                    }
                    _ = view.becomeFirstResponder()
                }
                if let action {
                    self.perform(action, in: view)
                }
            }
        }

        func syncBridge(for view: UITextView) {
            let active: MarkdownEdits.ActiveFormat
            let hasSelection: Bool
            let selectedSnippet: String
            let inCell: Bool
            if let cellState = tables?.activeCellTextAndSelection {
                inCell = true
                let cellNS = cellState.text as NSString
                var fmt = MarkdownEdits.activeFormat(in: cellState.text, selection: cellState.selection)
                fmt.block = .body
                active = fmt
                hasSelection = cellState.selection.length > 0
                if cellState.selection.length > 0, NSMaxRange(cellState.selection) <= cellNS.length {
                    selectedSnippet = cellNS.substring(with: cellState.selection)
                } else {
                    selectedSnippet = ""
                }
            } else {
                inCell = false
                let text = view.text ?? ""
                let ns = text as NSString
                let sel = view.selectedRange
                active = MarkdownEdits.activeFormat(in: text, selection: sel, fences: preview?.context.fences)
                hasSelection = sel.length > 0
                if sel.length > 0, NSMaxRange(sel) <= ns.length {
                    selectedSnippet = ns.substring(with: sel)
                } else {
                    selectedSnippet = ""
                }
            }
            (view.inputAccessoryView as? EditorKeyboardBar)?.updateContext(hasSelection: hasSelection, activeFormat: active)
            guard let bridge else { return }
            bridge.isTableCellFocused = inCell
            bridge.activeFormat = active
            if let h = active.highlight { bridge.selectedHighlightColor = h }
            bridge.selectedText = selectedSnippet
            bridge.isKeyboardActive = view.isFirstResponder || (tables?.hasFocus == true)
            bridge.canUndo = view.undoManager?.canUndo ?? false
            bridge.canRedo = view.undoManager?.canRedo ?? false
            bridge.hasFoldableHeadings = preview?.hasFoldableHeadings ?? false
            bridge.hasCollapsedHeadings = preview?.hasCollapsedHeadings ?? false
            bridge.hasExpandedFoldableHeadings = preview?.hasExpandedFoldableHeadings ?? false
            bridge.onUndoStateChanged?()
        }

        func openFormatPopover(from view: UITextView) {
            syncBridge(for: view)
            let wasActive = view.isFirstResponder || (tables?.hasFocus == true)
            if view.isFirstResponder {
                view.resignFirstResponder()
            }
            bridge?.restoreKeyboardAfterSheet = wasActive
            bridge?.showFormatPopover = true
        }

        func openLinkEditor(from view: UITextView) {
            syncBridge(for: view)
            let wasActive = view.isFirstResponder || (tables?.hasFocus == true)
            if view.isFirstResponder {
                view.resignFirstResponder()
            }
            bridge?.restoreKeyboardAfterSheet = wasActive
            bridge?.presentLinkEditor()
        }

        func performHighlight(color: HighlightColor, switchColorOnly: Bool, in textView: UITextView) {
            if let tables, tables.hasFocus {
                tables.performHighlightInCell(color: color, switchColorOnly: switchColorOnly)
                return
            }
            guard textView.markedTextRange == nil else { return }
            if let tables, tables.selectionHoldsTable(textView.selectedRange) { return }
            let edit = MarkdownEdits.toggleHighlight(color: color, in: textView.text, selection: textView.selectedRange, switchColorOnly: switchColorOnly)
            guard let safe = TableEdits.safeguarding(edit, in: textView.text, spans: tables?.kitSpans ?? []) else { return }
            apply(safe, in: textView)
        }

        func performLink(destination: String, title: String, isWiki: Bool, replacing: NSRange?, in textView: UITextView) {
            if let tables, tables.hasFocus {
                tables.performLinkInCell(destination: destination, title: title, isWiki: isWiki, replacing: replacing)
                return
            }
            guard textView.markedTextRange == nil else { return }
            let targetRange = replacing ?? textView.selectedRange
            if let tables, tables.selectionHoldsTable(targetRange) { return }
            let edit = MarkdownEdits.applyLink(destination: destination, title: title, isWiki: isWiki, in: textView.text, selection: targetRange)
            guard let safe = TableEdits.safeguarding(edit, in: textView.text, spans: tables?.kitSpans ?? []) else { return }
            apply(safe, in: textView)
        }

        func performRemoveLink(range: NSRange, in textView: UITextView) {
            if let tables, tables.hasFocus {
                tables.performRemoveLinkInCell(range: range)
                return
            }
            guard textView.markedTextRange == nil,
                  let match = MarkdownEdits.activeFormat(in: textView.text, selection: NSRange(location: range.location, length: 0), fences: preview?.context.fences).link else { return }
            let edit = MarkdownEdits.removeLink(match, in: textView.text)
            guard let safe = TableEdits.safeguarding(edit, in: textView.text, spans: tables?.kitSpans ?? []) else { return }
            apply(safe, in: textView)
        }

        func textView(_ textView: UITextView, shouldChangeTextIn range: NSRange, replacementText text: String) -> Bool {
            // A composition's text isn't final, and an undo or a redo puts back what was there.
            guard textView.markedTextRange == nil, textView.undoManager?.isUndoing != true, textView.undoManager?.isRedoing != true else { return true }
            if let tables, !tables.spans.isEmpty {
                let allowFindReplace = (textView as? EditorTextView)?.isFindActive == true
                switch TableEdits.typing(text, replacing: range, in: textView.textStorage.string as NSString, spans: tables.kitSpans, allowInCellReplace: allowFindReplace) {
                case .allow:
                    break
                case let .edit(edit):
                    apply(edit, in: textView)
                    return false
                case let .enters(table, atStart):
                    tables.enter(table: table, atStart: atStart)
                    return false
                case let .moveCaret(location):
                    textView.selectedRange = NSRange(location: location, length: 0)
                    return false
                case .ignore:
                    return false
                }
            }
            if let edit = MarkdownEdits.typing(text, replacing: range, in: textView.text) {
                applyGuarded(edit, in: textView)
                return false
            }
            return true
        }

        /// An edit worked out from a key: `MarkdownEdits` may have made it more than what was asked about the table next
        /// to it, so it is asked about again.
        func applyGuarded(_ edit: MarkdownEdits.Edit, in textView: UITextView) {
            guard let safe = TableEdits.safeguarding(edit, in: textView.text, spans: tables?.kitSpans ?? []) else { return }
            apply(safe, in: textView)
        }

        /// A bar button. The edit goes through the text view as typing does: one undo step, and
        /// `textViewDidChange` styles it and saves it. A composition still running waits: its text isn't final.
        func perform(_ action: EditorAction, in textView: UITextView) {
            if let tables, tables.hasFocus { return tables.performInCell(action) }
            guard textView.markedTextRange == nil else { return }
            if action == .table { return insertTable(in: textView) }
            // Marks written into a table's hidden rows would break it, so a selection that holds one is left alone.
            if let tables, tables.selectionHoldsTable(textView.selectedRange) { return }
            let edit = action.edit(in: textView.text, selection: textView.selectedRange)
            guard let safe = TableEdits.safeguarding(edit, in: textView.text, spans: tables?.kitSpans ?? []) else { return }
            apply(safe, in: textView)
        }

        /// The bar's table button: a grid at once, with the caret in its first cell.
        private func insertTable(in textView: UITextView) {
            guard let tables else { return }
            let edit = EditorAction.table.edit(in: textView.text, selection: textView.selectedRange)
            apply(edit, in: textView)
            guard let index = tables.spans.firstIndex(where: { NSLocationInRange(edit.selection.location, $0.range) }) else { return }
            tables.focusCell(TableCellAddress(table: index, cell: GridCell(row: 0, column: 0)), caret: .start)
        }

        /// The bar's Done: puts the keyboard away, from the note or from a cell.
        func dismissKeyboard(from textView: UITextView) {
            if let tables, tables.hasFocus {
                tables.endFocus()
            } else {
                textView.resignFirstResponder()
            }
        }

        /// A cell took or lost the focus: the bar shows what can be done there.
        private func tableFocusChanged(in textView: UITextView) {
            syncBridge(for: textView)
            guard let bar = textView.inputAccessoryView as? EditorKeyboardBar else { return }
            guard let tables, let focus = tables.focus, tables.grids.indices.contains(focus.table) else {
                return bar.showTableActions(nil)
            }
            bar.showTableActions(tables.grids[focus.table].menu(of: TableCommand.cellMenu))
        }

        func apply(_ edit: MarkdownEdits.Edit, in textView: UITextView) {
            let nsLen = ((textView.text ?? "") as NSString).length
            guard !edit.changesNothing,
                  edit.range.location != NSNotFound,
                  edit.range.location >= 0,
                  NSMaxRange(edit.range) <= nsLen,
                  let start = textView.position(from: textView.beginningOfDocument, offset: edit.range.location),
                  let end = textView.position(from: start, offset: edit.range.length),
                  let range = textView.textRange(from: start, to: end) else { return }
            // What it sets is meant, a place in a new table's source included: that table takes the focus right after this.
            applyingEdit = true
            defer { applyingEdit = false }
            textView.replace(range, withText: edit.replacement)
            let newLen = ((textView.text ?? "") as NSString).length
            let loc = min(max(0, edit.selection.location), newLen)
            textView.selectedRange = NSRange(location: loc, length: min(max(0, edit.selection.length), newLen - loc))
        }

        /// A tap on a heading disclosure chevron: folds/unfolds visually without touching note bytes or opening the keyboard.
        @discardableResult
        func toggleHeadingFold(paragraphAt location: Int, in textView: UITextView) -> Bool {
            guard textView.markedTextRange == nil, let preview else { return false }
            // End table cell editing BEFORE collapsing so any in-progress IME composition commits cleanly first.
            if let focus = tables?.focus, let spans = tables?.spans, spans.indices.contains(focus.table),
               let section = HeadingSections.section(startingAt: location, in: preview.context.headingSections),
               !preview.context.collapsedHeadings.contains(location),
               NSIntersectionRange(spans[focus.table].range, section.bodyRange).length > 0 {
                tables?.endFocus()
            }
            let result = preview.toggleHeadingFold(at: location, currentSelection: textView.selectedRange)
            guard result.toggled else { return false }
            if let adjusted = result.adjustedSelection {
                applyingEdit = true
                textView.selectedRange = adjusted
                applyingEdit = false
            }
            if preview.takeTablesChange() { tables?.tablesChanged() }
            tables?.layoutGrids()
            (textView as? EditorTextView)?.gridsNeedLayout()
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            onCollapsedHeadingsChange?(preview.collapsedHeadingKeys())
            syncBridge(for: textView)
            return true
        }

        func expandAllSections(in textView: UITextView) {
            guard textView.markedTextRange == nil, let preview, preview.expandAllHeadings() else { return }
            if preview.takeTablesChange() { tables?.tablesChanged() }
            tables?.layoutGrids()
            (textView as? EditorTextView)?.gridsNeedLayout()
            onCollapsedHeadingsChange?(preview.collapsedHeadingKeys())
            syncBridge(for: textView)
        }

        func collapseAllSections(in textView: UITextView) {
            guard textView.markedTextRange == nil, let preview else { return }
            if tables?.hasFocus == true {
                tables?.endFocus()
            }
            let result = preview.collapseAllHeadings(currentSelection: textView.selectedRange)
            guard result.changed else { return }
            if let adjusted = result.adjustedSelection {
                applyingEdit = true
                textView.selectedRange = adjusted
                applyingEdit = false
            }
            if preview.takeTablesChange() { tables?.tablesChanged() }
            tables?.layoutGrids()
            (textView as? EditorTextView)?.gridsNeedLayout()
            onCollapsedHeadingsChange?(preview.collapsedHeadingKeys())
            syncBridge(for: textView)
        }

        /// A tap on a checkbox: one byte. The caret stays where it is and the keyboard stays as it is.
        @discardableResult
        func toggleTick(paragraphAt location: Int, in textView: UITextView) -> Bool {
            checkboxSortTask?.cancel()
            checkboxSortTask = nil
            guard textView.markedTextRange == nil, preview?.isInCode(location) != true,
                  let edit = MarkdownEdits.toggleTick(in: textView.text, paragraphAt: location, selection: textView.selectedRange) else {
                (textView as? EditorTextView)?.clearPressedCheckbox()
                return false
            }
            apply(edit, in: textView)
            (textView as? EditorTextView)?.animateCheckboxToggle(forParagraphAt: location)
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            if autoSortCheckedTasks, edit.replacement == "x", textView.window != nil {
                checkboxSortTask = Task { @MainActor [weak self, weak textView] in
                    try? await Task.sleep(for: .milliseconds(260))
                    guard !Task.isCancelled, let self, let textView, textView.markedTextRange == nil,
                          let sortEdit = MarkdownEdits.sortCheckedTaskToBottom(in: textView.text, paragraphAt: location, selection: textView.selectedRange),
                          let safe = TableEdits.safeguarding(sortEdit, in: textView.text, spans: self.tables?.kitSpans ?? []) else { return }
                    self.apply(safe, in: textView)
                }
            }
            return true
        }

        private func refresh(_ textView: UITextView) {
            // Never restyle in the middle of a composition.
            guard textView.markedTextRange == nil, let preview else { return }
            let beforeCollapsed = preview.context.collapsedHeadings
            preview.update(selection: textView.selectedRange, focused: textView.isFirstResponder)
            textView.typingAttributes = preview.typingAttributes(at: textView.selectedRange.location)
            if preview.takeTablesChange() { tables?.tablesChanged() }
            if preview.context.collapsedHeadings != beforeCollapsed {
                onCollapsedHeadingsChange?(preview.collapsedHeadingKeys())
            }
            syncBridge(for: textView)
        }

        func textView(_ textView: UITextView, editMenuForTextIn range: NSRange, suggestedActions: [UIMenuElement]) -> UIMenu? {
            guard let match = MarkdownEdits.activeFormat(in: textView.text, selection: range, fences: preview?.context.fences).link else {
                return UIMenu(children: suggestedActions)
            }
            let open = UIAction(title: String(localized: "Open Link"), image: UIImage(systemName: "arrow.up.right.square")) { [weak self] _ in
                self?.bridge?.onOpenLinkDestination?(match)
            }
            let edit = UIAction(title: String(localized: "Edit Link…"), image: UIImage(systemName: "link")) { [weak self] _ in
                self?.bridge?.presentLinkEditor(for: match)
            }
            let remove = UIAction(title: String(localized: "Remove Link"), image: UIImage(systemName: "link.badge.plus"), attributes: .destructive) { [weak self, weak textView] _ in
                guard let self, let textView else { return }
                self.performRemoveLink(range: match.wholeRange, in: textView)
            }
            let linkMenu = UIMenu(options: .displayInline, children: [open, edit, remove])
            return UIMenu(children: [linkMenu] + suggestedActions)
        }

        func textViewDidChange(_ textView: UITextView) {
            refresh(textView)
            if tables?.isApplying != true, !applyingEdit { settleSelection(of: textView) }
            onEdit(textView.text)
        }

        func textViewDidChangeSelection(_ textView: UITextView) {
            // A grid writing to the table it shows has already put the selection where it goes.
            if tables?.isApplying == true { return }
            // An edit of `apply` means where it puts it, even in a new table's source: that table takes the focus next.
            if !applyingEdit, textView.markedTextRange == nil, preview?.isEditPending != true,
               let moved = tables?.settleSelection(textView.selectedRange, isFirstResponder: textView.isFirstResponder) {
                textView.selectedRange = moved
                return
            }
            if textView.markedTextRange == nil, let caret = preview?.caretBehindMarker(selection: textView.selectedRange, focused: textView.isFirstResponder) {
                // This comes straight back here, with the caret where it can stay.
                textView.selectedRange = NSRange(location: caret, length: 0)
                return
            }
            guard preview?.isEditPending == true else { return refresh(textView) }
            // Part of an edit: `textViewDidChange` comes next. If it doesn't, nothing must stay unstyled.
            DispatchQueue.main.async { [weak self, weak textView] in
                guard let self, let textView, self.preview?.isEditPending == true else { return }
                self.refresh(textView)
            }
        }

        func textViewDidBeginEditing(_ textView: UITextView) {
            if bridge?.showFormatPopover == true {
                bridge?.restoreKeyboardAfterSheet = false
                bridge?.showFormatPopover = false
            }
            refresh(textView)
        }
        func textViewDidEndEditing(_ textView: UITextView) { refresh(textView) }
    }
}

/// The real text view of the editor, with what plain `UITextView` can't do for Live Preview.
final class EditorTextView: UITextView {
    weak var coordinator: MarkdownTextView.Coordinator?
    private weak var checkboxOverlay: CheckboxOverlayView?

    /// A button wins a single tap over the recognizers of the view it is in (UIGestureRecognizer's documentation), so a tap
    /// on a checkbox neither moves the caret nor brings up the keyboard. It has no look of its own: it goes where the
    /// finger lands, when that is a checkbox.
    private(set) lazy var boxTarget: TaskBoxTarget = {
        let target = TaskBoxTarget(frame: .zero)
        target.isAccessibilityElement = false
        target.addAction(UIAction { [weak self, weak target] _ in
            guard let self, let target else { return }
            self.showPressedCheckbox(forParagraphAt: target.paragraph)
        }, for: .touchDown)
        target.addAction(UIAction { [weak self] _ in
            self?.clearPressedCheckbox()
        }, for: [.touchCancel, .touchUpOutside, .touchDragExit])
        target.addAction(UIAction { [weak self, weak target] _ in
            guard let self, let target else { return }
            self.coordinator?.toggleTick(paragraphAt: target.paragraph, in: self)
        }, for: .touchUpInside)
        addSubview(target)
        return target
    }()

    func showPressedCheckbox(forParagraphAt location: Int) {
        clearPressedCheckbox()
        guard window != nil, !UIAccessibility.isReduceMotionEnabled,
              let info = coordinator?.preview?.checkboxCircleRect(forParagraphAt: location) else { return }
        let rect = info.rect.offsetBy(dx: textContainerInset.left, dy: textContainerInset.top)
        let overlay = CheckboxOverlayView(circleRectInView: rect, backdropColor: backgroundColor ?? BrainChrome.iosEditorCanvasUI, mode: .pressed(done: info.done))
        addSubview(overlay)
        checkboxOverlay = overlay
    }

    func clearPressedCheckbox() {
        checkboxOverlay?.dismissImmediately()
        checkboxOverlay = nil
    }

    func animateCheckboxToggle(forParagraphAt location: Int) {
        clearPressedCheckbox()
        guard window != nil, !UIAccessibility.isReduceMotionEnabled,
              let info = coordinator?.preview?.checkboxCircleRect(forParagraphAt: location) else { return }
        let rect = info.rect.offsetBy(dx: textContainerInset.left, dy: textContainerInset.top)
        let overlay = CheckboxOverlayView(circleRectInView: rect, backdropColor: backgroundColor ?? BrainChrome.iosEditorCanvasUI, mode: info.done ? .checking : .unchecking)
        addSubview(overlay)
        checkboxOverlay = overlay
    }

    private(set) lazy var foldTarget: TaskBoxTarget = {
        let target = TaskBoxTarget(frame: .zero)
        target.isAccessibilityElement = false
        target.addAction(UIAction { [weak self, weak target] _ in
            guard let self, let target else { return }
            self.coordinator?.toggleHeadingFold(paragraphAt: target.paragraph, in: self)
        }, for: .touchUpInside)
        addSubview(target)
        return target
    }()

    /// The paragraph whose checkbox is under a point of this view.
    func taskParagraph(at point: CGPoint) -> Int? {
        coordinator?.preview?.taskParagraph(atContainerPoint: CGPoint(x: point.x - textContainerInset.left, y: point.y - textContainerInset.top))
    }

    /// The foldable heading paragraph whose disclosure chevron (or collapsed pill) is under a point of this view.
    func headingDisclosure(at point: CGPoint) -> Int? {
        coordinator?.preview?.headingDisclosure(atContainerPoint: CGPoint(x: point.x - textContainerInset.left, y: point.y - textContainerInset.top))
    }

    func linkMatch(at point: CGPoint) -> MarkdownEdits.LinkMatch? {
        coordinator?.preview?.linkMatch(atContainerPoint: CGPoint(x: point.x - textContainerInset.left, y: point.y - textContainerInset.top))
    }

    @MainActor
    private final class TapDelegate: NSObject, UIGestureRecognizerDelegate {
        weak var owner: EditorTextView?
        init(_ owner: EditorTextView) { self.owner = owner }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            guard let owner else { return false }
            if gestureRecognizer === owner.pinchZoomRecognizer {
                return true
            }
            let point = touch.location(in: owner)
            if owner.taskParagraph(at: point) != nil || owner.headingDisclosure(at: point) != nil { return false }
            if let tables = owner.coordinator?.tables, tables.grids.contains(where: { !$0.isHidden && $0.frame.contains(point) }) {
                return false
            }
            if gestureRecognizer === owner.linkTapRecognizer {
                return owner.linkMatch(at: point) != nil
            }
            if gestureRecognizer === owner.focusTapRecognizer {
                guard !owner.isFirstResponder, owner.coordinator?.tables?.hasFocus != true else { return false }
                return owner.linkMatch(at: point) == nil
            }
            return true
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
            guard let owner else { return false }
            if gestureRecognizer === owner.focusTapRecognizer || otherGestureRecognizer === owner.focusTapRecognizer {
                return true
            }
            return false
        }
    }

    private lazy var tapDelegate = TapDelegate(self)
    private var pinchBaseScale: CGFloat = 1.0

    private lazy var pinchZoomRecognizer: UIPinchGestureRecognizer = {
        let pinch = UIPinchGestureRecognizer(target: self, action: #selector(handlePinchZoom(_:)))
        pinch.delegate = tapDelegate
        return pinch
    }()

    private lazy var linkTapRecognizer: UITapGestureRecognizer = {
        let tap = UITapGestureRecognizer(target: self, action: #selector(handleLinkTap(_:)))
        tap.numberOfTapsRequired = 1
        tap.cancelsTouchesInView = true
        tap.delegate = tapDelegate
        return tap
    }()

    private lazy var focusTapRecognizer: UITapGestureRecognizer = {
        let tap = UITapGestureRecognizer(target: self, action: #selector(handleFocusTap(_:)))
        tap.numberOfTapsRequired = 1
        tap.cancelsTouchesInView = false
        tap.delaysTouchesBegan = false
        tap.delaysTouchesEnded = false
        tap.delegate = tapDelegate
        return tap
    }()

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil {
            let existing = gestureRecognizers ?? []
            if !existing.contains(linkTapRecognizer) { addGestureRecognizer(linkTapRecognizer) }
            if !existing.contains(focusTapRecognizer) { addGestureRecognizer(focusTapRecognizer) }
            if !existing.contains(pinchZoomRecognizer) { addGestureRecognizer(pinchZoomRecognizer) }
        }
    }

    @objc private func handlePinchZoom(_ recognizer: UIPinchGestureRecognizer) {
        guard markedTextRange == nil, let coordinator else { return }
        switch recognizer.state {
        case .began:
            pinchBaseScale = coordinator.preview?.context.zoomScale ?? 1.0
        case .changed:
            let target = AppModel.clampedEditorZoom(pinchBaseScale * recognizer.scale)
            let current = coordinator.preview?.context.zoomScale ?? 1.0
            if abs(target - current) >= 0.02 {
                coordinator.applyInteractiveZoom(target, in: self)
            }
        case .ended:
            var target = AppModel.clampedEditorZoom(pinchBaseScale * recognizer.scale)
            if abs(target - 1.0) <= 0.03 { target = 1.0 }
            coordinator.applyInteractiveZoom(target, in: self)
        default:
            break
        }
    }

    @objc private func handleLinkTap(_ recognizer: UITapGestureRecognizer) {
        guard recognizer.state == .ended,
              let match = linkMatch(at: recognizer.location(in: self)) else { return }
        coordinator?.bridge?.onOpenLinkDestination?(match)
    }

    @objc private func handleFocusTap(_ recognizer: UITapGestureRecognizer) {
        guard recognizer.state == .ended,
              !isFirstResponder,
              coordinator?.tables?.hasFocus != true else { return }
        let point = recognizer.location(in: self)
        if taskParagraph(at: point) != nil || headingDisclosure(at: point) != nil || linkMatch(at: point) != nil { return }
        if let tables = coordinator?.tables, tables.grids.contains(where: { !$0.isHidden && $0.frame.contains(point) }) { return }
        let docLength = (text as NSString?)?.length ?? 0
        if let pos = closestPosition(to: point) {
            let rawOffset = offset(from: beginningOfDocument, to: pos)
            let clamped = min(max(0, rawOffset), docLength)
            selectedRange = NSRange(location: clamped, length: 0)
        } else {
            selectedRange = NSRange(location: docLength, length: 0)
        }
        _ = becomeFirstResponder()
        if selectedRange.length == 0, isFirstResponder {
            coordinator?.tables?.addLineUnderLastTable(at: selectedRange.location)
        }
    }

    /// The grids sit over their tables' first lines, wherever scrolling or new layout puts them.
    override func layoutSubviews() {
        super.layoutSubviews()
        coordinator?.tables?.layoutGrids()
    }

    override var canBecomeFirstResponder: Bool {
        coordinator?.tables?.isEditorResigning != true && super.canBecomeFirstResponder
    }

    /// At the very end of a note whose last line is a table's, the caret has only that hidden line to sit on, with no
    /// height: it shows where what is typed will go, under the grid.
    override func caretRect(for position: UITextPosition) -> CGRect {
        let rect = super.caretRect(for: position)
        guard let y = coordinator?.tables?.caretLineUnderLastTable(at: offset(from: beginningOfDocument, to: position)) else { return rect }
        let scale = coordinator?.preview?.context.zoomScale ?? 1.0
        let height = PlatformFont.preferredFont(forTextStyle: .body).lineHeight * scale
        let x = coordinator?.tables?.spans.last?.rightToLeft == true ? bounds.width - textLeftEdge - rect.width : textLeftEdge
        return CGRect(x: x, y: y, width: max(rect.width, 2), height: height)
    }

    /// VoiceOver reads the note's text from here, and a table in it is its grid, a neighbour of this view.
    override var accessibilityValue: String? {
        get {
            guard UIAccessibility.isVoiceOverRunning, let ranges = coordinator?.tables?.tableRanges, !ranges.isEmpty else { return super.accessibilityValue }
            var text = (self.text ?? "") as NSString
            for range in ranges.reversed() where NSMaxRange(range) <= text.length {
                text = text.replacingCharacters(in: range, with: String(localized: "Table.\n")) as NSString
            }
            return text as String
        }
        set { super.accessibilityValue = newValue }
    }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        if self.point(inside: point, with: event) {
            if let paragraph = taskParagraph(at: point) {
                boxTarget.paragraph = paragraph
                boxTarget.frame = CGRect(x: point.x - 22, y: point.y - 22, width: 44, height: 44)
                return boxTarget
            }
            if let paragraph = headingDisclosure(at: point) {
                foldTarget.paragraph = paragraph
                foldTarget.frame = CGRect(x: point.x - 22, y: point.y - 22, width: 44, height: 44)
                return foldTarget
            }
        }
        return super.hitTest(point, with: event)
    }

    /// A drag that starts on a checkbox or heading chevron is still a scroll.
    override func touchesShouldCancel(in view: UIView) -> Bool {
        (view === boxTarget || view === foldTarget) ? true : super.touchesShouldCancel(in: view)
    }

    /// The text view's own tap recognizers too, in case the rule above doesn't reach them: a tap on a checkbox or chevron places no caret.
    override func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool {
        let point = recognizer.location(in: self)
        if recognizer === linkTapRecognizer {
            if taskParagraph(at: point) != nil || headingDisclosure(at: point) != nil { return false }
            if let tables = coordinator?.tables, tables.grids.contains(where: { !$0.isHidden && $0.frame.contains(point) }) { return false }
            return linkMatch(at: point) != nil
        }
        if let tap = recognizer as? UITapGestureRecognizer {
            if taskParagraph(at: point) != nil || headingDisclosure(at: point) != nil { return false }
            if tap.numberOfTapsRequired == 1, linkMatch(at: point) != nil { return false }
        }
        // A press on a grid is the grid's: it places no caret in the hidden text. A drag or pinch still scrolls/zooms the note.
        if recognizer !== panGestureRecognizer, recognizer !== pinchZoomRecognizer, let tables = coordinator?.tables {
            if tables.grids.contains(where: { !$0.isHidden && $0.frame.contains(point) }) { return false }
        }
        return super.gestureRecognizerShouldBegin(recognizer)
    }

    /// Tab on a list item goes through the text view's delegate like any key. Its opposite is no text, so it comes here.
    override var keyCommands: [UIKeyCommand]? {
        let outdent = UIKeyCommand(input: "\t", modifierFlags: .shift, action: #selector(outdentFromKeyboard))
        outdent.wantsPriorityOverSystemBehavior = true
        let zoomInPlus = UIKeyCommand(input: "+", modifierFlags: .command, action: #selector(zoomInFromKeyboard))
        zoomInPlus.discoverabilityTitle = String(localized: "Zoom In")
        let zoomInEq = UIKeyCommand(input: "=", modifierFlags: .command, action: #selector(zoomInFromKeyboard))
        let zoomOut = UIKeyCommand(input: "-", modifierFlags: .command, action: #selector(zoomOutFromKeyboard))
        zoomOut.discoverabilityTitle = String(localized: "Zoom Out")
        let zoomReset = UIKeyCommand(input: "0", modifierFlags: .command, action: #selector(resetZoomFromKeyboard))
        zoomReset.discoverabilityTitle = String(localized: "Actual Size")
        let quickOpen = UIKeyCommand(input: "o", modifierFlags: .command, action: #selector(quickOpenFromKeyboard))
        quickOpen.discoverabilityTitle = String(localized: "Quick Open…")
        return (super.keyCommands ?? []) + [outdent, zoomInPlus, zoomInEq, zoomOut, zoomReset, quickOpen]
    }

    @objc private func quickOpenFromKeyboard() {
        coordinator?.bridge?.onQuickOpen?()
    }

    @objc private func outdentFromKeyboard() {
        coordinator?.perform(.outdent, in: self)
    }

    @objc private func zoomInFromKeyboard() {
        let current = coordinator?.preview?.context.zoomScale ?? 1.0
        coordinator?.applyInteractiveZoom(current + AppModel.editorZoomStep, in: self)
    }

    @objc private func zoomOutFromKeyboard() {
        let current = coordinator?.preview?.context.zoomScale ?? 1.0
        coordinator?.applyInteractiveZoom(current - AppModel.editorZoomStep, in: self)
    }

    @objc private func resetZoomFromKeyboard() {
        coordinator?.applyInteractiveZoom(1.0, in: self)
    }

    /// Copy gives the Markdown source, plain, marks and all: never the look, with its hidden characters.
    override func copy(_ sender: Any?) {
        guard let source = text, selectedRange.location != NSNotFound, selectedRange.length > 0 else { return }
        let ns = source as NSString
        guard NSMaxRange(selectedRange) <= ns.length else { return }
        UIPasteboard.general.string = ns.substring(with: selectedRange)
    }

    override func cut(_ sender: Any?) {
        guard let source = text, selectedRange.location != NSNotFound, selectedRange.length > 0 else { return }
        let ns = source as NSString
        guard NSMaxRange(selectedRange) <= ns.length else { return }
        copy(sender)
        // As a delete would: lines cut out of a list renumber it.
        let plain = MarkdownEdits.Edit(range: selectedRange, replacement: "", selection: NSRange(location: selectedRange.location, length: 0))
        coordinator?.applyGuarded(MarkdownEdits.typing("", replacing: selectedRange, in: source) ?? plain, in: self)
    }
}

final class TaskBoxTarget: UIButton {
    var paragraph = 0

    /// Found only by the text view's own hit test, when a checkbox is under the finger right now. Otherwise, sitting where
    /// the last tap left it, it would catch the next tap nearby and flip that old task again.
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? { nil }
}

#else

/// The same on Mac.
struct MarkdownTextView: NSViewRepresentable {
    let text: String
    let externalRevision: Int
    /// A cell clicked in the note view: it opens with the focus. Nil: the note does, with its caret.
    var startCell: TableCellAddress?
    /// A format tool pressed while reading. Applied once the editor is the first responder.
    var startAction: EditorAction?
    var onDidApplyStartAction: () -> Void = {}
    var bridge: EditorBridge? = nil
    var autofocus: Bool = true
    var zoomScale: CGFloat = 1.0
    var onZoomChange: ((CGFloat) -> Void)? = nil
    var initialCollapsedHeadings: Set<String> = []
    var onCollapsedHeadingsChange: ((Set<String>) -> Void)? = nil
    var autoSortCheckedTasks: Bool = true
    /// Unused on Mac: the date line there is a fixed row above the editor (`NoteScreen.noteTimestampHeader`).
    var timestamp: String? = nil
    var onTimestampTap: (() -> Void)? = nil
    let onEdit: (String) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onEdit: onEdit, bridge: bridge, onZoomChange: onZoomChange, onCollapsedHeadingsChange: onCollapsedHeadingsChange, autoSortCheckedTasks: autoSortCheckedTasks)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = EditorTextView.scrollableTextView()
        scroll.drawsBackground = true
        MacNotesPalette.paintEditor(in: scroll)
        guard let view = scroll.documentView as? EditorTextView else { return scroll }
        view.delegate = context.coordinator
        view.isRichText = false
        MacNotesPalette.paintEditor(in: scroll)
        view.drawsBackground = true
        view.allowsUndo = true
        view.isAutomaticQuoteSubstitutionEnabled = false
        view.isAutomaticDashSubstitutionEnabled = false
        view.isAutomaticTextReplacementEnabled = false
        view.isAutomaticLinkDetectionEnabled = false
        // In its panel, not in place: in place it would rewrite the text while the autosave and the styling carry on, and
        // hidden marks are text to it, so a half-done rewrite could reach the file.
        view.writingToolsBehavior = .limited
        view.usesFindBar = true
        view.isIncrementalSearchingEnabled = true
        view.textContainerInset = NSSize(width: 12, height: 8)
        view.typingAttributes = MarkdownStyler.typing(scale: zoomScale)
        view.string = text
        if text == "# " {
            view.setSelectedRange(NSRange(location: 2, length: 0))
        }
        view.setAccessibilityIdentifier("note.editor.text")
        context.coordinator.attach(to: view, zoomScale: zoomScale, initialCollapsedHeadings: initialCollapsedHeadings)
        context.coordinator.revision = externalRevision
        let startCell = startCell
        let startAction = startAction
        let applied = onDidApplyStartAction
        let shouldFocus = autofocus || startAction != nil
        DispatchQueue.main.async { [weak coordinator = context.coordinator] in
            if let startCell, let tables = coordinator?.tables, tables.spans.indices.contains(startCell.table) {
                tables.focusCell(startCell, caret: .end)
            } else if shouldFocus {
                view.window?.makeFirstResponder(view)
                if let startAction, let coordinator {
                    coordinator.perform(startAction, in: view)
                    applied()
                }
            }
        }
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.onEdit = onEdit
        context.coordinator.onZoomChange = onZoomChange
        context.coordinator.onCollapsedHeadingsChange = onCollapsedHeadingsChange
        context.coordinator.autoSortCheckedTasks = autoSortCheckedTasks
        context.coordinator.bridge = bridge
        if let view = scroll.documentView as? NSTextView {
            context.coordinator.bindBridge(to: view)
            context.coordinator.setZoomScale(zoomScale, in: view)
        }
        guard context.coordinator.revision != externalRevision, let view = scroll.documentView as? NSTextView else { return }
        context.coordinator.revision = externalRevision
        let selection = view.selectedRange()
        view.string = text
        // The undo steps were for the old text. Replayed on this one, they would write wrong bytes.
        context.coordinator.undoManager.removeAllActions()
        view.setSelectedRange(NSRange(location: MarkdownEdits.caret(at: selection.location, in: text), length: 0))
        context.coordinator.reloaded(view)
        context.coordinator.syncBridge(for: view)
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var onEdit: (String) -> Void
        var onZoomChange: ((CGFloat) -> Void)?
        var onCollapsedHeadingsChange: ((Set<String>) -> Void)?
        var autoSortCheckedTasks: Bool = true
        weak var bridge: EditorBridge?
        var revision = 0
        /// Dedicated per-note undo stack so switching notes never leaks or corrupts undo history across notes.
        let undoManager = UndoManager()
        private(set) var preview: LivePreview?
        private(set) var tables: TableOverlay?
        private var voiceOverObservation: NSKeyValueObservation?
        private nonisolated(unsafe) var undoObservers: [NSObjectProtocol] = []
        private var isApplying = false
        private var checkboxSortTask: Task<Void, Never>?

        init(onEdit: @escaping (String) -> Void, bridge: EditorBridge? = nil, onZoomChange: ((CGFloat) -> Void)? = nil, onCollapsedHeadingsChange: ((Set<String>) -> Void)? = nil, autoSortCheckedTasks: Bool = true) {
            self.onEdit = onEdit
            self.bridge = bridge
            self.onZoomChange = onZoomChange
            self.onCollapsedHeadingsChange = onCollapsedHeadingsChange
            self.autoSortCheckedTasks = autoSortCheckedTasks
        }

        isolated deinit {
            checkboxSortTask?.cancel()
            undoManager.removeAllActions()
            for observer in undoObservers { NotificationCenter.default.removeObserver(observer) }
        }

        func undoManager(for view: NSTextView) -> UndoManager? {
            undoManager
        }

        func reloaded(_ view: NSTextView) {
            guard let preview else { return }
            let focus = tables?.focusBeforeReload()
            let savedCollapsed = preview.collapsedHeadingKeys()
            preview.reload(selection: view.selectedRange(), focused: view.window?.firstResponder === view)
            preview.restoreCollapsedHeadingKeys(savedCollapsed, avoiding: view.selectedRange())
            view.typingAttributes = preview.typingAttributes(at: view.selectedRange().location)
            tables?.tablesReloaded(from: focus)
            settleSelection(of: view)
            onCollapsedHeadingsChange?(preview.collapsedHeadingKeys())
        }

        /// The selection can't rest in a table's hidden text.
        private func settleSelection(of view: NSTextView) {
            if let moved = tables?.settleSelection(view.selectedRange(), isFirstResponder: view.window?.firstResponder === view) { view.setSelectedRange(moved) }
        }

        func setZoomScale(_ scale: CGFloat, in view: NSTextView) {
            guard !view.hasMarkedText(), let preview else { return }
            let clamped = AppModel.clampedEditorZoom(scale)
            guard abs(clamped - preview.context.zoomScale) >= 0.001 else { return }
            preview.setZoomScale(clamped)
            view.typingAttributes = preview.typingAttributes(at: view.selectedRange().location)
            tables?.fontsChanged()
        }

        func applyInteractiveZoom(_ scale: CGFloat, in view: NSTextView) {
            let clamped = AppModel.clampedEditorZoom(scale)
            setZoomScale(clamped, in: view)
            onZoomChange?(clamped)
        }

        func attach(to view: EditorTextView, zoomScale: CGFloat = 1.0, initialCollapsedHeadings: Set<String> = []) {
            guard let storage = view.textStorage else { return }
            view.coordinator = self
            let preview = LivePreview(storage: storage, layoutManager: view.textLayoutManager, hidesMarks: !NSWorkspace.shared.isVoiceOverEnabled, zoomScale: zoomScale)
            self.preview = preview
            let tables = TableOverlay(textView: view, preview: preview)
            tables.focusChanged = { [weak self, weak view] in
                guard let self, let view else { return }
                if self.tables?.hasFocus == true {
                    self.bridge?.onEditorFocused?()
                }
                self.syncBridge(for: view)
            }
            self.tables = tables
            preview.editWentUnannounced = { [weak self, weak view] in
                guard let self, let view, !view.hasMarkedText() else { return }
                self.textChanged(in: view)
            }
            preview.reload(selection: view.selectedRange(), focused: view.window?.firstResponder === view)
            preview.restoreCollapsedHeadingKeys(initialCollapsedHeadings, avoiding: view.selectedRange())
            tables.tablesChanged()
            settleSelection(of: view)
            voiceOverObservation = NSWorkspace.shared.observe(\.isVoiceOverEnabled) { [weak self, weak preview, weak view] workspace, _ in
                let enabled = workspace.isVoiceOverEnabled
                DispatchQueue.main.async {
                    preview?.setHidesMarks(!enabled)
                    if let self, let view {
                        if preview?.takeTablesChange() == true { self.tables?.tablesChanged() }
                        self.tables?.layoutGrids()
                        self.syncBridge(for: view)
                    }
                }
            }
            // With VoiceOver a checkbox has no glyph to find, so ticking is an action on the line.
            view.setAccessibilityCustomActions([NSAccessibilityCustomAction(name: String(localized: "Tick or Untick This Task")) { [weak self, weak view] in
                guard let self, let view else { return false }
                return MainActor.assumeIsolated { self.toggleTick(paragraphAt: view.selectedRange().location, in: view) }
            }])
            let undoNames: [Notification.Name] = [
                .NSUndoManagerDidUndoChange,
                .NSUndoManagerDidRedoChange,
                .NSUndoManagerDidCloseUndoGroup,
                .NSUndoManagerCheckpoint,
            ]
            undoObservers = undoNames.map { name in
                NotificationCenter.default.addObserver(forName: name, object: undoManager, queue: .main) { [weak self, weak view] _ in
                    MainActor.assumeIsolated {
                        guard let self, let view else { return }
                        self.syncBridge(for: view)
                    }
                }
            }
            bindBridge(to: view)
            syncBridge(for: view)
        }

        func bindBridge(to view: NSTextView) {
            guard let bridge else { return }
            bridge.applyAction = { [weak self, weak view] action in
                guard let self, let view else { return }
                if view.window?.firstResponder !== view, self.tables?.hasFocus != true {
                    view.window?.makeFirstResponder(view)
                }
                self.perform(action, in: view)
            }
            bridge.applyHighlight = { [weak self, weak view] color, switchOnly in
                guard let self, let view else { return }
                self.performHighlight(color: color, switchColorOnly: switchOnly, in: view)
            }
            bridge.applyLink = { [weak self, weak view] dest, title, isWiki, replacing in
                guard let self, let view else { return }
                self.performLink(destination: dest, title: title, isWiki: isWiki, replacing: replacing, in: view)
            }
            bridge.removeLink = { [weak self, weak view] range in
                guard let self, let view else { return }
                self.performRemoveLink(range: range, in: view)
            }
            bridge.undo = { [weak self, weak view] in
                guard let self, let view else { return }
                if view.window?.firstResponder !== view, self.tables?.hasFocus != true {
                    view.window?.makeFirstResponder(view)
                }
                view.breakUndoCoalescing()
                self.undoManager.undo()
                self.textChanged(in: view)
            }
            bridge.redo = { [weak self, weak view] in
                guard let self, let view else { return }
                if view.window?.firstResponder !== view, self.tables?.hasFocus != true {
                    view.window?.makeFirstResponder(view)
                }
                view.breakUndoCoalescing()
                self.undoManager.redo()
                self.textChanged(in: view)
            }
            bridge.presentFind = { [weak self, weak view] in
                guard let view else { return }
                self?.tables?.endFocus()
                view.window?.makeFirstResponder(view)
                let item = NSMenuItem()
                item.tag = NSTextFinder.Action.showFindInterface.rawValue
                view.performFindPanelAction(item)
            }
            bridge.presentFindAndReplace = { [weak self, weak view] in
                guard let view else { return }
                self?.tables?.endFocus()
                view.window?.makeFirstResponder(view)
                let item = NSMenuItem()
                item.tag = NSTextFinder.Action.showReplaceInterface.rawValue
                view.performFindPanelAction(item)
            }
            bridge.expandAllSections = { [weak self, weak view] in
                guard let self, let view else { return }
                self.expandAllSections(in: view)
            }
            bridge.collapseAllSections = { [weak self, weak view] in
                guard let self, let view else { return }
                self.collapseAllSections(in: view)
            }
            bridge.uncheckAllTasks = { [weak self, weak view] in
                guard let self, let view, !view.hasMarkedText() else { return }
                self.tables?.endFocus()
                if let edit = MarkdownEdits.uncheckAllTasks(in: view.string, selection: view.selectedRange()),
                   let safe = TableEdits.safeguarding(edit, in: view.string, spans: self.tables?.kitSpans ?? []) {
                    self.apply(safe, in: view)
                }
            }
            bridge.deleteCheckedTasks = { [weak self, weak view] in
                guard let self, let view, !view.hasMarkedText() else { return }
                self.tables?.endFocus()
                if let edit = MarkdownEdits.deleteCheckedTasks(in: view.string, selection: view.selectedRange()),
                   let safe = TableEdits.safeguarding(edit, in: view.string, spans: self.tables?.kitSpans ?? []) {
                    self.apply(safe, in: view)
                }
            }
            bridge.moveCheckedTasksToBottom = { [weak self, weak view] in
                guard let self, let view, !view.hasMarkedText() else { return }
                self.tables?.endFocus()
                if let edit = MarkdownEdits.moveCheckedTasksToBottom(in: view.string, selection: view.selectedRange()),
                   let safe = TableEdits.safeguarding(edit, in: view.string, spans: self.tables?.kitSpans ?? []) {
                    self.apply(safe, in: view)
                }
            }
        }

        func syncBridge(for view: NSTextView) {
            guard let bridge else { return }
            if let cellState = tables?.activeCellTextAndSelection {
                bridge.isTableCellFocused = true
                let cellNS = cellState.text as NSString
                var fmt = MarkdownEdits.activeFormat(in: cellState.text, selection: cellState.selection)
                fmt.block = .body
                bridge.activeFormat = fmt
                if let h = fmt.highlight { bridge.selectedHighlightColor = h }
                if cellState.selection.length > 0, NSMaxRange(cellState.selection) <= cellNS.length {
                    bridge.selectedText = cellNS.substring(with: cellState.selection)
                } else {
                    bridge.selectedText = ""
                }
            } else {
                bridge.isTableCellFocused = false
                let text = view.string
                let ns = text as NSString
                let sel = view.selectedRange()
                let active = MarkdownEdits.activeFormat(in: text, selection: sel, fences: preview?.context.fences)
                bridge.activeFormat = active
                if let h = active.highlight { bridge.selectedHighlightColor = h }
                if sel.length > 0, NSMaxRange(sel) <= ns.length {
                    bridge.selectedText = ns.substring(with: sel)
                } else {
                    bridge.selectedText = ""
                }
            }
            bridge.canUndo = undoManager.canUndo
            bridge.canRedo = undoManager.canRedo
            bridge.hasFoldableHeadings = preview?.hasFoldableHeadings ?? false
            bridge.hasCollapsedHeadings = preview?.hasCollapsedHeadings ?? false
            bridge.hasExpandedFoldableHeadings = preview?.hasExpandedFoldableHeadings ?? false
            bridge.onUndoStateChanged?()
        }

        func performHighlight(color: HighlightColor, switchColorOnly: Bool, in view: NSTextView) {
            if let tables, tables.hasFocus {
                tables.performHighlightInCell(color: color, switchColorOnly: switchColorOnly)
                return
            }
            guard !view.hasMarkedText() else { return }
            if let tables, tables.selectionHoldsTable(view.selectedRange()) { return }
            let edit = MarkdownEdits.toggleHighlight(color: color, in: view.string, selection: view.selectedRange(), switchColorOnly: switchColorOnly)
            guard let safe = TableEdits.safeguarding(edit, in: view.string, spans: tables?.kitSpans ?? []) else { return }
            apply(safe, in: view)
        }

        func performLink(destination: String, title: String, isWiki: Bool, replacing: NSRange?, in view: NSTextView) {
            if let tables, tables.hasFocus {
                tables.performLinkInCell(destination: destination, title: title, isWiki: isWiki, replacing: replacing)
                return
            }
            guard !view.hasMarkedText() else { return }
            let targetRange = replacing ?? view.selectedRange()
            if let tables, tables.selectionHoldsTable(targetRange) { return }
            let edit = MarkdownEdits.applyLink(destination: destination, title: title, isWiki: isWiki, in: view.string, selection: targetRange)
            guard let safe = TableEdits.safeguarding(edit, in: view.string, spans: tables?.kitSpans ?? []) else { return }
            apply(safe, in: view)
        }

        func performRemoveLink(range: NSRange, in view: NSTextView) {
            if let tables, tables.hasFocus {
                tables.performRemoveLinkInCell(range: range)
                return
            }
            guard !view.hasMarkedText(),
                  let match = MarkdownEdits.activeFormat(in: view.string, selection: NSRange(location: range.location, length: 0), fences: preview?.context.fences).link else { return }
            let edit = MarkdownEdits.removeLink(match, in: view.string)
            guard let safe = TableEdits.safeguarding(edit, in: view.string, spans: tables?.kitSpans ?? []) else { return }
            apply(safe, in: view)
        }

        func textView(_ textView: NSTextView, shouldChangeTextIn range: NSRange, replacementString text: String?) -> Bool {
            // `apply` comes back through here, and it has decided already. A composition's text isn't final.
            guard !isApplying, let text, !textView.hasMarkedText() else { return true }
            if textView.undoManager?.isUndoing == true || textView.undoManager?.isRedoing == true { return true }
            if let tables, !tables.spans.isEmpty {
                let allowFindReplace = (textView as? EditorTextView)?.isFindActive == true
                switch TableEdits.typing(text, replacing: range, in: textView.string as NSString, spans: tables.kitSpans, allowInCellReplace: allowFindReplace) {
                case .allow:
                    break
                case let .edit(edit):
                    apply(edit, in: textView)
                    return false
                case let .enters(table, atStart):
                    tables.enter(table: table, atStart: atStart)
                    return false
                case let .moveCaret(location):
                    textView.setSelectedRange(NSRange(location: location, length: 0))
                    return false
                case .ignore:
                    return false
                }
            }
            if let edit = MarkdownEdits.typing(text, replacing: range, in: textView.string) {
                // `MarkdownEdits` may have made it more than what was asked about the table next to it.
                if let safe = TableEdits.safeguarding(edit, in: textView.string, spans: tables?.kitSpans ?? []) { apply(safe, in: textView) }
                return false
            }
            return true
        }

        /// Tab on a list item goes through `shouldChangeTextIn` like any key. Its opposite is no text, so it comes here.
        func textView(_ textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            guard selector == #selector(NSResponder.insertBacktab(_:)), !textView.hasMarkedText() else { return false }
            let edit = EditorAction.outdent.edit(in: textView.string, selection: textView.selectedRange())
            guard !edit.changesNothing else { return false }
            apply(edit, in: textView)
            return true
        }

        /// A menu item or a toolbar button. The edit goes through the text view as typing does. A composition still
        /// running waits: its text isn't final.
        func perform(_ action: EditorAction, in view: NSTextView) {
            if let tables, tables.hasFocus { return tables.performInCell(action) }
            guard !view.hasMarkedText() else { return }
            if action == .table { return insertTable(in: view) }
            // Marks written into a table's hidden rows would break it, so a selection that holds one is left alone.
            if let tables, tables.selectionHoldsTable(view.selectedRange()) { return }
            let edit = action.edit(in: view.string, selection: view.selectedRange())
            guard let safe = TableEdits.safeguarding(edit, in: view.string, spans: tables?.kitSpans ?? []) else { return }
            apply(safe, in: view)
        }

        /// The table button: a grid at once, with the caret in its first cell.
        private func insertTable(in view: NSTextView) {
            guard let tables else { return }
            let edit = EditorAction.table.edit(in: view.string, selection: view.selectedRange())
            apply(edit, in: view)
            guard let index = tables.spans.firstIndex(where: { NSLocationInRange(edit.selection.location, $0.range) }) else { return }
            tables.focusCell(TableCellAddress(table: index, cell: GridCell(row: 0, column: 0)), caret: .start)
        }

        /// A table's edit, through the same checks as `apply` but its own undo.
        func writingTable(_ write: () -> Void) {
            isApplying = true
            defer { isApplying = false }
            write()
        }

        /// One undo step of its own, not merged with the typing around it.
        func apply(_ edit: MarkdownEdits.Edit, in view: NSTextView) {
            let nsLen = (view.string as NSString).length
            guard !edit.changesNothing,
                  edit.range.location != NSNotFound,
                  edit.range.location >= 0,
                  NSMaxRange(edit.range) <= nsLen else { return }
            isApplying = true
            defer { isApplying = false }
            view.breakUndoCoalescing()
            view.insertText(edit.replacement, replacementRange: edit.range)
            let newLen = (view.string as NSString).length
            let loc = min(max(0, edit.selection.location), newLen)
            view.setSelectedRange(NSRange(location: loc, length: min(max(0, edit.selection.length), newLen - loc)))
            view.breakUndoCoalescing()
        }

        /// A click on a heading disclosure chevron: folds/unfolds visually without touching note bytes.
        @discardableResult
        func toggleHeadingFold(paragraphAt location: Int, in view: NSTextView) -> Bool {
            guard !view.hasMarkedText(), let preview else { return false }
            // End table cell editing BEFORE collapsing so any in-progress IME composition commits cleanly first.
            if let focus = tables?.focus, let spans = tables?.spans, spans.indices.contains(focus.table),
               let section = HeadingSections.section(startingAt: location, in: preview.context.headingSections),
               !preview.context.collapsedHeadings.contains(location),
               NSIntersectionRange(spans[focus.table].range, section.bodyRange).length > 0 {
                tables?.endFocus()
            }
            let result = preview.toggleHeadingFold(at: location, currentSelection: view.selectedRange())
            guard result.toggled else { return false }
            if let adjusted = result.adjustedSelection {
                isApplying = true
                view.setSelectedRange(adjusted)
                isApplying = false
            }
            if preview.takeTablesChange() { tables?.tablesChanged() }
            tables?.layoutGrids()
            (view as? EditorTextView)?.gridsNeedLayout()
            onCollapsedHeadingsChange?(preview.collapsedHeadingKeys())
            syncBridge(for: view)
            return true
        }

        func expandAllSections(in view: NSTextView) {
            guard !view.hasMarkedText(), let preview, preview.expandAllHeadings() else { return }
            if preview.takeTablesChange() { tables?.tablesChanged() }
            tables?.layoutGrids()
            (view as? EditorTextView)?.gridsNeedLayout()
            onCollapsedHeadingsChange?(preview.collapsedHeadingKeys())
            syncBridge(for: view)
        }

        func collapseAllSections(in view: NSTextView) {
            guard !view.hasMarkedText(), let preview else { return }
            if tables?.hasFocus == true {
                tables?.endFocus()
            }
            let result = preview.collapseAllHeadings(currentSelection: view.selectedRange())
            guard result.changed else { return }
            if let adjusted = result.adjustedSelection {
                isApplying = true
                view.setSelectedRange(adjusted)
                isApplying = false
            }
            if preview.takeTablesChange() { tables?.tablesChanged() }
            tables?.layoutGrids()
            (view as? EditorTextView)?.gridsNeedLayout()
            onCollapsedHeadingsChange?(preview.collapsedHeadingKeys())
            syncBridge(for: view)
        }

        /// A click on a checkbox: one byte. The caret stays where it is.
        @discardableResult
        func toggleTick(paragraphAt location: Int, in view: NSTextView) -> Bool {
            checkboxSortTask?.cancel()
            checkboxSortTask = nil
            guard !view.hasMarkedText(), preview?.isInCode(location) != true,
                  let edit = MarkdownEdits.toggleTick(in: view.string, paragraphAt: location, selection: view.selectedRange()) else {
                (view as? EditorTextView)?.clearPressedCheckbox()
                return false
            }
            apply(edit, in: view)
            (view as? EditorTextView)?.animateCheckboxToggle(forParagraphAt: location)
            if autoSortCheckedTasks, edit.replacement == "x", view.window != nil {
                checkboxSortTask = Task { @MainActor [weak self, weak view] in
                    try? await Task.sleep(for: .milliseconds(260))
                    guard !Task.isCancelled, let self, let view, !view.hasMarkedText(),
                          let sortEdit = MarkdownEdits.sortCheckedTaskToBottom(in: view.string, paragraphAt: location, selection: view.selectedRange()),
                          let safe = TableEdits.safeguarding(sortEdit, in: view.string, spans: self.tables?.kitSpans ?? []) else { return }
                    self.apply(safe, in: view)
                }
            }
            return true
        }

        func refresh(_ view: NSTextView) {
            // Never restyle in the middle of a composition.
            guard !view.hasMarkedText(), let preview else { return }
            let beforeCollapsed = preview.context.collapsedHeadings
            preview.update(selection: view.selectedRange(), focused: view.window?.firstResponder === view)
            view.typingAttributes = preview.typingAttributes(at: view.selectedRange().location)
            if preview.takeTablesChange() { tables?.tablesChanged() }
            if preview.context.collapsedHeadings != beforeCollapsed {
                onCollapsedHeadingsChange?(preview.collapsedHeadingKeys())
            }
            syncBridge(for: view)
        }

        func textDidChange(_ notification: Notification) {
            guard let view = notification.object as? NSTextView else { return }
            textChanged(in: view)
        }

        private func textChanged(in view: NSTextView) {
            refresh(view)
            if tables?.isApplying != true, !isApplying { settleSelection(of: view) }
            onEdit(view.string)
        }

        func textViewDidChangeSelection(_ notification: Notification) {
            guard let view = notification.object as? NSTextView else { return }
            // A grid writing to the table it shows has already put the selection where it goes.
            if tables?.isApplying == true { return }
            // An edit of `apply` means where it puts it, even in a new table's source: that table takes the focus next.
            if !isApplying, !view.hasMarkedText(), preview?.isEditPending != true,
               let moved = tables?.settleSelection(view.selectedRange(), isFirstResponder: view.window?.firstResponder === view) {
                view.setSelectedRange(moved)
                return
            }
            if !view.hasMarkedText(), let caret = preview?.caretBehindMarker(selection: view.selectedRange(), focused: view.window?.firstResponder === view) {
                // This comes straight back here, with the caret where it can stay.
                view.setSelectedRange(NSRange(location: caret, length: 0))
                return
            }
            guard preview?.isEditPending == true else { return refresh(view) }
            // Part of an edit: `textDidChange` comes next. If it doesn't, nothing must stay unstyled.
            DispatchQueue.main.async { [weak self, weak view] in
                guard let self, let view, self.preview?.isEditPending == true else { return }
                self.refresh(view)
            }
        }
    }
}

/// The real text view of the editor, with what plain `NSTextView` can't do for Live Preview.
final class EditorTextView: NSTextView {
    weak var coordinator: MarkdownTextView.Coordinator?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let scroll = enclosingScrollView { MacNotesPalette.paintEditor(in: scroll) }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        if let scroll = enclosingScrollView { MacNotesPalette.paintEditor(in: scroll) }
    }

    /// The paragraph whose checkbox is under a point of this view.
    func taskParagraph(at point: NSPoint) -> Int? {
        coordinator?.preview?.taskParagraph(atContainerPoint: CGPoint(x: point.x - textContainerOrigin.x, y: point.y - textContainerOrigin.y))
    }

    /// The foldable heading paragraph whose disclosure chevron (or collapsed pill) is under a point of this view.
    func headingDisclosure(at point: NSPoint) -> Int? {
        coordinator?.preview?.headingDisclosure(atContainerPoint: CGPoint(x: point.x - textContainerOrigin.x, y: point.y - textContainerOrigin.y))
    }

    func linkMatch(at point: NSPoint) -> MarkdownEdits.LinkMatch? {
        coordinator?.preview?.linkMatch(atContainerPoint: CGPoint(x: point.x - textContainerOrigin.x, y: point.y - textContainerOrigin.y))
    }

    /// A press on a checkbox, heading disclosure chevron, or link, waiting to see whether it is a click or the start of a selection.
    private var pressOnBox: (paragraph: Int, down: NSEvent)?
    private var pressOnHeadingFold: (paragraph: Int, down: NSEvent)?
    private var pressOnLink: (match: MarkdownEdits.LinkMatch, down: NSEvent)?
    private var contextMenuLinkMatch: MarkdownEdits.LinkMatch?
    private weak var checkboxOverlay: CheckboxOverlayView?
    private var cursorTrackingArea: NSTrackingArea?
    private var pinchRunningScale: CGFloat = 1.0

    override func magnify(with event: NSEvent) {
        guard !hasMarkedText(), let coordinator else {
            super.magnify(with: event)
            return
        }
        switch event.phase {
        case .began:
            pinchRunningScale = coordinator.preview?.context.zoomScale ?? 1.0
        case .changed:
            pinchRunningScale = AppModel.clampedEditorZoom(pinchRunningScale * (1 + event.magnification))
            let current = coordinator.preview?.context.zoomScale ?? 1.0
            if abs(pinchRunningScale - current) >= 0.02 {
                coordinator.applyInteractiveZoom(pinchRunningScale, in: self)
            }
        case .ended, .cancelled:
            var finalScale = AppModel.clampedEditorZoom(pinchRunningScale * (1 + event.magnification))
            if abs(finalScale - 1.0) <= 0.03 { finalScale = 1.0 }
            pinchRunningScale = finalScale
            coordinator.applyInteractiveZoom(finalScale, in: self)
        default:
            break
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let cursorTrackingArea { removeTrackingArea(cursorTrackingArea) }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseMoved, .cursorUpdate, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        cursorTrackingArea = area
    }

    private func updateHoverCursor(at point: NSPoint) -> Bool {
        if let tables = coordinator?.tables, tables.grids.contains(where: { !$0.isHidden && $0.frame.contains(point) }) {
            return false
        }
        if taskParagraph(at: point) != nil {
            NSCursor.arrow.set()
            return true
        }
        if headingDisclosure(at: point) != nil {
            NSCursor.pointingHand.set()
            return true
        }
        if coordinator?.bridge != nil, linkMatch(at: point) != nil {
            NSCursor.pointingHand.set()
            return true
        }
        return false
    }

    override func mouseMoved(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if updateHoverCursor(at: point) { return }
        super.mouseMoved(with: event)
    }

    override func cursorUpdate(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if updateHoverCursor(at: point) { return }
        super.cursorUpdate(with: event)
    }

    func showPressedCheckbox(forParagraphAt location: Int) {
        clearPressedCheckbox()
        guard window != nil, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
              let info = coordinator?.preview?.checkboxCircleRect(forParagraphAt: location) else { return }
        let rect = info.rect.offsetBy(dx: textContainerOrigin.x, dy: textContainerOrigin.y)
        let overlay = CheckboxOverlayView(circleRectInView: rect, backdropColor: backgroundColor, mode: .pressed(done: info.done))
        addSubview(overlay)
        checkboxOverlay = overlay
    }

    func clearPressedCheckbox() {
        checkboxOverlay?.dismissImmediately()
        checkboxOverlay = nil
    }

    func animateCheckboxToggle(forParagraphAt location: Int) {
        clearPressedCheckbox()
        guard window != nil, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
              let info = coordinator?.preview?.checkboxCircleRect(forParagraphAt: location) else { return }
        let rect = info.rect.offsetBy(dx: textContainerOrigin.x, dy: textContainerOrigin.y)
        let overlay = CheckboxOverlayView(circleRectInView: rect, backdropColor: backgroundColor, mode: info.done ? .checking : .unchecking)
        addSubview(overlay)
        checkboxOverlay = overlay
    }

    /// The grids sit over their tables' first lines, wherever scrolling or new layout puts them.
    override func layout() {
        super.layout()
        coordinator?.tables?.layoutGrids()
    }

    override func prepareContent(in rect: NSRect) {
        super.prepareContent(in: rect)
        coordinator?.tables?.layoutGrids()
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        coordinator?.tables?.layoutGrids()
    }

    /// The grids are this view's children to a screen reader too.
    override func accessibilityChildren() -> [Any]? {
        (super.accessibilityChildren() ?? []) + (coordinator?.tables?.grids.filter { !$0.isHidden } ?? [])
    }

    override func mouseDown(with event: NSEvent) {
        pressOnBox = nil
        pressOnHeadingFold = nil
        pressOnLink = nil
        let point = convert(event.locationInWindow, from: nil)
        let plain = event.clickCount == 1 && event.modifierFlags.intersection([.shift, .command, .option, .control]).isEmpty
        if plain, let paragraph = taskParagraph(at: point) {
            pressOnBox = (paragraph, event)
            showPressedCheckbox(forParagraphAt: paragraph)
            return
        }
        if plain, let paragraph = headingDisclosure(at: point) {
            pressOnHeadingFold = (paragraph, event)
            return
        }
        if plain || event.modifierFlags.contains(.command), coordinator?.bridge != nil, let match = linkMatch(at: point) {
            pressOnLink = (match, event)
            return
        }
        super.mouseDown(with: event)
        // A click under a table that ends the note, with no line ending, is a click for a line to write on.
        let selection = selectedRange()
        if selection.length == 0, window?.firstResponder === self { coordinator?.tables?.addLineUnderLastTable(at: selection.location) }
    }

    override func mouseDragged(with event: NSEvent) {
        if let press = pressOnBox {
            pressOnBox = nil
            clearPressedCheckbox()
            super.mouseDown(with: press.down)
            return
        }
        if let press = pressOnHeadingFold {
            pressOnHeadingFold = nil
            super.mouseDown(with: press.down)
            return
        }
        if let press = pressOnLink {
            pressOnLink = nil
            super.mouseDown(with: press.down)
            return
        }
        super.mouseDragged(with: event)
    }

    override func mouseUp(with event: NSEvent) {
        if let press = pressOnBox {
            pressOnBox = nil
            coordinator?.toggleTick(paragraphAt: press.paragraph, in: self)
            return
        }
        if let press = pressOnHeadingFold {
            pressOnHeadingFold = nil
            coordinator?.toggleHeadingFold(paragraphAt: press.paragraph, in: self)
            return
        }
        if let press = pressOnLink {
            pressOnLink = nil
            coordinator?.bridge?.onOpenLinkDestination?(press.match)
            return
        }
        super.mouseUp(with: event)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let base = super.menu(for: event) ?? NSMenu()
        let point = convert(event.locationInWindow, from: nil)
        guard let match = linkMatch(at: point) ?? coordinator?.bridge?.activeFormat.link else {
            return base
        }
        contextMenuLinkMatch = match
        let openItem = NSMenuItem(title: String(localized: "Open Link"), action: #selector(openContextLink), keyEquivalent: "")
        openItem.target = self
        let editItem = NSMenuItem(title: String(localized: "Edit Link…"), action: #selector(editContextLink), keyEquivalent: "")
        editItem.target = self
        let removeItem = NSMenuItem(title: String(localized: "Remove Link"), action: #selector(removeContextLink), keyEquivalent: "")
        removeItem.target = self
        base.insertItem(NSMenuItem.separator(), at: 0)
        base.insertItem(removeItem, at: 0)
        base.insertItem(editItem, at: 0)
        base.insertItem(openItem, at: 0)
        return base
    }

    @objc private func openContextLink() {
        guard let match = contextMenuLinkMatch else { return }
        coordinator?.bridge?.onOpenLinkDestination?(match)
    }

    @objc private func editContextLink() {
        guard let match = contextMenuLinkMatch else { return }
        coordinator?.bridge?.presentLinkEditor(for: match)
    }

    @objc private func removeContextLink() {
        guard let match = contextMenuLinkMatch else { return }
        coordinator?.performRemoveLink(range: match.wholeRange, in: self)
    }

    override func becomeFirstResponder() -> Bool {
        let became = super.becomeFirstResponder()
        // The window's first responder changes after this returns.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if self.window?.firstResponder === self {
                self.coordinator?.bridge?.onEditorFocused?()
            }
            self.coordinator?.refresh(self)
        }
        return became
    }

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.coordinator?.refresh(self)
        }
        return resigned
    }

    /// From the Format menu and the toolbar, through the responder chain.
    @objc func performEditorAction(_ sender: Any?) {
        guard let action = (sender as? EditorActionSender)?.action else { return }
        coordinator?.perform(action, in: self)
    }
}

#endif



#if os(iOS)
import SwiftUI
import UIKit

private struct InkwellSidebarOpenKey: EnvironmentKey {
    static let defaultValue: @MainActor () -> Void = {}
}

extension EnvironmentValues {
    var inkwellOpenSidebar: @MainActor () -> Void {
        get { self[InkwellSidebarOpenKey.self] }
        set { self[InkwellSidebarOpenKey.self] = newValue }
    }
}

enum InkwellSidebarTab: Hashable, CaseIterable, Identifiable {
    case notes
    case graph

    var id: Self { self }

    var title: LocalizedStringKey {
        switch self {
        case .notes:
            return "Notes"
        case .graph:
            return "Graph"
        }
    }

    var systemImage: String {
        switch self {
        case .notes:
            return "note.text"
        case .graph:
            return "circle.hexagongrid"
        }
    }

    var destination: TopLevelDestination {
        switch self {
        case .notes: .notes
        case .graph: .graph
        }
    }

    init(destination: TopLevelDestination) {
        switch destination {
        case .notes: self = .notes
        case .graph: self = .graph
        }
    }
}

private enum InkwellSidebarDragMode: Equatable {
    case opening
    case closing
}

struct InkwellSidebarContainer<Content: View>: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(Router.self) private var router
    @State private var openProgress: CGFloat = 0
    @State private var isOpen = false
    @State private var sidebarDragMode: InkwellSidebarDragMode?
    @State private var sidebarDragStartProgress: CGFloat = 0
    @GestureState private var isSidebarDragActive = false

    let isAtRoot: Bool
    let content: Content

    init(isAtRoot: Bool, @ViewBuilder content: () -> Content) {
        self.isAtRoot = isAtRoot
        self.content = content()
    }

    var body: some View {
        GeometryReader { safeProxy in
            let sidebarTopInset = safeProxy.safeAreaInsets.top

            GeometryReader { proxy in
                let width = proxy.size.width
                let height = proxy.size.height
                let sidebarWidth = width * 0.84
                let progress = clamped(openProgress)

                ZStack(alignment: .leading) {
                    InkwellSidebarView(
                        topInset: sidebarTopInset,
                        selectedTab: InkwellSidebarTab(destination: router.topLevelDestination),
                        onSelect: selectTab
                    )
                    .frame(width: sidebarWidth, height: height)
                    .allowsHitTesting(progress > 0)

                    ZStack {
                        content
                            .frame(width: width, height: height)
                            .allowsHitTesting(progress == 0)

                        if progress > 0 {
                            ZStack {
                                Color.black.opacity(0.14 * progress)

                                if colorScheme == .dark {
                                    Color(red: 0x1C / 255.0, green: 0x1C / 255.0, blue: 0x1E / 255.0)
                                        .opacity(progress)
                                        .blendMode(.lighten)
                                }
                            }
                            .contentShape(Rectangle())
                            .onTapGesture(perform: closeSidebar)
                        }
                    }
                    .frame(width: width, height: height)
                    .background(BrainChrome.groupedCanvas.opacity(progress))
                    .clipped()
                    .overlay(alignment: .leading) {
                        if colorScheme == .dark {
                            Color.white.opacity(0.12 * progress)
                                .frame(width: 0.75)
                                .allowsHitTesting(false)
                        }
                    }
                    .offset(x: sidebarWidth * progress)
                    .shadow(color: .black.opacity(0.28 * progress), radius: 18, x: -10, y: 0)
                }
                .frame(width: width, height: height)
                .clipped()
                .simultaneousGesture(sidebarDragGesture(width: sidebarWidth))
            }
            .ignoresSafeArea(.container, edges: [.top, .bottom])
            .environment(\.inkwellOpenSidebar, openSidebar)
            .onChange(of: isAtRoot) { _, atRoot in
                if !atRoot {
                    sidebarDragMode = nil
                    sidebarDragStartProgress = 0
                    closeSidebar()
                }
            }
            .onChange(of: isSidebarDragActive) { _, isActive in
                if !isActive {
                    finishInterruptedSidebarDrag()
                }
            }
        }
    }

    private func selectTab(_ tab: InkwellSidebarTab) {
        router.showTopLevel(tab.destination)
        closeSidebar()
    }

    private func sidebarDragGesture(width: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: isOpen || isAtRoot ? 12 : 10_000, coordinateSpace: .global)
            .updating($isSidebarDragActive) { _, isActive, _ in
                isActive = true
            }
            .onChanged { updateSidebarDrag($0, width: width) }
            .onEnded { finishSidebarDrag($0, width: width) }
    }

    private func updateSidebarDrag(_ value: DragGesture.Value, width: CGFloat) {
        guard width > 0 else { return }

        if sidebarDragMode == nil {
            guard isHorizontal(value) else { return }

            let mode: InkwellSidebarDragMode
            if isOpen, value.translation.width < 0 {
                mode = .closing
            } else if !isOpen,
                      isAtRoot,
                      value.translation.width > 0,
                      canOpenSidebar(from: value.startLocation.x) {
                mode = .opening
            } else {
                return
            }

            sidebarDragMode = mode
            sidebarDragStartProgress = clamped(openProgress)
            dismissKeyboard()
        }

        openProgress = clamped(sidebarDragStartProgress + value.translation.width / width)
    }

    private func finishSidebarDrag(_ value: DragGesture.Value, width: CGFloat) {
        guard width > 0, let mode = sidebarDragMode else { return }

        openProgress = clamped(sidebarDragStartProgress + value.translation.width / width)
        sidebarDragMode = nil
        sidebarDragStartProgress = 0

        switch mode {
        case .opening:
            let draggedOpen = value.translation.width > width * 0.25
            let flickedOpen = value.predictedEndTranslation.width > width * 0.35
            settle(open: draggedOpen || flickedOpen)
        case .closing:
            let draggedClosed = value.translation.width < -width * 0.25
            let flickedClosed = value.predictedEndTranslation.width < -width * 0.35
            settle(open: !(draggedClosed || flickedClosed))
        }
    }

    private func finishInterruptedSidebarDrag() {
        guard sidebarDragMode != nil else { return }
        sidebarDragMode = nil
        sidebarDragStartProgress = 0
        settle(open: isOpen)
    }

    private func openSidebar() {
        dismissKeyboard()
        withAnimation(.spring(response: 0.3, dampingFraction: 0.88)) {
            isOpen = true
            openProgress = 1
        }
    }

    private func closeSidebar() {
        guard isOpen || openProgress != 0 else { return }
        withAnimation(.spring(response: 0.3, dampingFraction: 0.88)) {
            isOpen = false
            openProgress = 0
        }
    }

    private func settle(open: Bool) {
        if open {
            openSidebar()
        } else {
            closeSidebar()
        }
    }

    private func canOpenSidebar(from startX: CGFloat) -> Bool {
        guard router.topLevelDestination == .graph else { return true }
        return startX <= 24
    }

    private func clamped(_ value: CGFloat) -> CGFloat {
        min(max(value, 0), 1)
    }

    private func isHorizontal(_ value: DragGesture.Value) -> Bool {
        abs(value.translation.width) > abs(value.translation.height) * 1.2
    }

    private func dismissKeyboard() {
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
    }
}

private struct InkwellSidebarView: View {
    @Environment(\.colorScheme) private var colorScheme

    let topInset: CGFloat
    let selectedTab: InkwellSidebarTab
    let onSelect: (InkwellSidebarTab) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(verbatim: "Inkwell")
                .font(InkwellTypography.wordmark(size: 28))
                .foregroundStyle(.primary)
                .padding(.horizontal, 24)
                .frame(maxWidth: .infinity, minHeight: 44, maxHeight: 44, alignment: .leading)
                .padding(.top, topInset)

            VStack(alignment: .leading, spacing: 2) {
                ForEach(InkwellSidebarTab.allCases) { tab in
                    Button {
                        onSelect(tab)
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: tab.systemImage)
                                .font(.system(size: 21, weight: .regular))
                                .frame(width: 24)
                                .accessibilityHidden(true)
                            Text(tab.title)
                                .font(.system(size: 19, weight: .regular))
                            Spacer(minLength: 0)
                        }
                        .foregroundStyle(.primary)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 12)
                        .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
                        .background(
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .fill(tab == selectedTab ? selectedRowFill : Color.clear)
                        )
                        .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("inkwell.sidebar.\(tab)")
                    .padding(.horizontal, 12)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 22)

            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(BrainChrome.groupedCanvas.ignoresSafeArea())
    }

    private var selectedRowFill: Color {
        colorScheme == .dark
            ? Color(red: 0x1F / 255.0, green: 0x1F / 255.0, blue: 0x22 / 255.0)
            : Color.primary.opacity(0.08)
    }
}
#endif

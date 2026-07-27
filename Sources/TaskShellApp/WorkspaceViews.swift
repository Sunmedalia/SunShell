import AppKit
import SwiftUI
import TaskShellCore
import UniformTypeIdentifiers

struct WorkspaceCanvasView: View {
    @Environment(AppModel.self) private var model
    @Environment(AppearanceController.self) private var appearance
    @Environment(\.colorScheme) private var colorScheme
    var body: some View {
        if let workspace = model.selectedWorkspace {
            VStack(spacing: 0) {
                WorkspaceTabBar(workspace: workspace)
                WorkspaceTabCanvasStack(workspace: workspace)
                    .background {
                        TerminalCanvasBackgroundView(
                            color: terminalCanvasBackground,
                            imagePath: appearance.backgroundImagePath,
                            imageOpacity: appearance.backgroundImageOpacity,
                            imageMode: appearance.backgroundImageMode,
                            blur: TerminalAppearance.effectiveBackgroundBlur(appearance.backgroundBlur)
                        )
                    }
            }
        } else {
            ContentUnavailableView {
                Label("No workspace", systemImage: "rectangle.3.group")
            } description: {
                Text("Create a workspace or import an SSH connection to begin.")
            } actions: {
                HStack {
                    Button("New workspace") { model.createWorkspace() }.buttonStyle(.borderedProminent)
                    Button("Import SSH config") { model.prepareSSHConfigImport() }
                }
            }
        }
    }

    private var terminalCanvasBackground: Color {
        let profile = model.terminalAppearanceProfile
        let terminalTheme = colorScheme == .dark ? profile.darkTheme : profile.lightTheme
        return Color(nsColor: NSColor(terminalHex: terminalTheme.background) ?? .black)
            .opacity(TerminalAppearance.effectiveBackgroundOpacity(profile.backgroundOpacity))
    }

}

struct TerminalCanvasBackgroundView: View {
    let color: Color
    let imagePath: String?
    let imageOpacity: Double
    let imageMode: TerminalBackgroundImageMode
    var blur: Double = 0
    @State private var image: NSImage?

    var body: some View {
        ZStack {
            // Absent entirely at the default (0): zero cost for users who
            // never opt in. Sits beneath the image/color layers so it
            // softens whatever desktop content is visible through them.
            if blur > 0 {
                TerminalBackgroundBlurView().opacity(blur)
            }
            Color.clear
            if let image {
                backgroundImage(image)
                    .opacity(imageOpacity)
            }
            color
        }
        .clipped()
        .allowsHitTesting(false)
        // Decode off the main thread; a large wallpaper must not stall first
        // paint. The previous image stays visible until the replacement loads.
        .task(id: imagePath) {
            guard let imagePath else { image = nil; return }
            if let cached = BackgroundImageCache.shared.image(forPath: imagePath) {
                image = cached
                return
            }
            let loaded = await Task.detached(priority: .userInitiated) {
                NSImage(contentsOfFile: imagePath)
            }.value
            guard !Task.isCancelled else { return }
            if let loaded { BackgroundImageCache.shared.store(loaded, forPath: imagePath) }
            image = loaded
        }
    }

    @ViewBuilder private func backgroundImage(_ image: NSImage) -> some View {
        switch imageMode {
        case .fill:
            Image(nsImage: image)
                .resizable()
                .scaledToFill()
        case .fit:
            Image(nsImage: image)
                .resizable()
                .scaledToFit()
        case .stretch:
            Image(nsImage: image)
                .resizable()
        }
    }

}

/// Blurs whatever is visible behind the window, softening the desktop
/// backdrop a translucent terminal background reveals. `NSVisualEffectView`
/// has no public variable-radius API, so intensity is approximated by
/// ramping this view's own opacity — a documented, public-API-only tradeoff.
private struct TerminalBackgroundBlurView: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.blendingMode = .behindWindow
        view.material = .underWindowBackground
        view.state = .active
        view.isEmphasized = false
        return view
    }
    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {}
}

/// One decoded wallpaper shared by every workspace canvas; keyed by path so a
/// replaced image invalidates naturally.
@MainActor
final class BackgroundImageCache {
    static let shared = BackgroundImageCache()
    private var path: String?
    private var cached: NSImage?

    func image(forPath requested: String) -> NSImage? {
        requested == path ? cached : nil
    }

    func store(_ image: NSImage, forPath newPath: String) {
        path = newPath
        cached = image
    }
}

/// Which tabs keep a live AppKit hierarchy mounted. The active tab plus the
/// most recently used ones stay mounted up to `cap`; runtimes for evicted
/// tabs keep running in the registry — eviction only removes NSViews.
enum TabMountPolicy {
    static func mounted(active: UUID, recency: [UUID], all: [UUID], cap: Int) -> Set<UUID> {
        let limit = max(1, cap)
        var result: Set<UUID> = [active]
        for id in recency.reversed() where result.count < limit {
            if all.contains(id) { result.insert(id) }
        }
        for id in all where result.count < limit {
            result.insert(id)
        }
        return result
    }
}

/// Keeps each tab's AppKit terminal hierarchy alive. Switching tabs now changes
/// visibility and hit testing instead of dismantling and reattaching SwiftTerm.
private struct WorkspaceTabCanvasStack: View {
    @Environment(AppModel.self) private var model
    @State private var mountedTabIDs: Set<UUID> = []
    @State private var recentTabIDs: [UUID] = []
    @State private var preloadTask: Task<Void, Never>?
    let workspace: Workspace

    private var mountCap: Int {
        let stored = UserDefaults.standard.integer(forKey: "terminalTabMountCap")
        return stored > 0 ? stored : 6
    }

    var body: some View {
        let activeTabID = workspace.activeTabID
        ZStack {
            ForEach(workspace.tabs.filter { $0.id == activeTabID || mountedTabIDs.contains($0.id) }) { tab in
                let isVisible = tab.id == activeTabID
                paneCanvas(tab, isVisible: isVisible)
                    .id(tab.id)
                    .opacity(isVisible ? 1 : 0)
                    .allowsHitTesting(isVisible)
                    .accessibilityHidden(!isVisible)
                    .zIndex(isVisible ? 1 : 0)
            }
        }
        .padding(LayoutMetrics.terminalCanvasInset)
        .onAppear { synchronizeMountedTabs(reset: true) }
        .onChange(of: workspace.id) { _, _ in synchronizeMountedTabs(reset: true) }
        .onChange(of: workspace.tabs.map(\.id)) { _, _ in synchronizeMountedTabs(reset: false) }
        .onChange(of: workspace.activeTabID) { _, newValue in
            recentTabIDs.removeAll { $0 == newValue }
            recentTabIDs.append(newValue)
            synchronizeMountedTabs(reset: false)
        }
        .onDisappear { preloadTask?.cancel() }
    }

    @ViewBuilder private func paneCanvas(_ tab: WorkspaceTab, isVisible: Bool) -> some View {
        if let zoomed = model.zoomedPaneID,
           let session = tab.paneTree.session(id: zoomed) {
            TerminalPaneView(session: session, isActive: true, tabIsVisible: isVisible)
        } else {
            PaneTreeView(node: tab.paneTree, activeID: tab.activePaneID,
                         tabIsVisible: isVisible)
        }
    }

    private func synchronizeMountedTabs(reset: Bool) {
        preloadTask?.cancel()
        let ids = workspace.tabs.map(\.id)
        recentTabIDs.removeAll { !ids.contains($0) }
        let target = TabMountPolicy.mounted(
            active: workspace.activeTabID, recency: recentTabIDs, all: ids, cap: mountCap
        )
        if reset {
            mountedTabIDs = [workspace.activeTabID]
        } else {
            mountedTabIDs.formIntersection(target)
            mountedTabIDs.insert(workspace.activeTabID)
        }
        let pending = ids.filter { target.contains($0) && !mountedTabIDs.contains($0) }
        preloadTask = Task { @MainActor in
            for id in pending {
                try? await Task.sleep(for: .milliseconds(16))
                guard !Task.isCancelled else { return }
                mountedTabIDs.insert(id)
            }
        }
    }
}

private struct WorkspaceTabBar: View {
    @Environment(\.sunShellTheme) private var theme
    @Environment(AppModel.self) private var model
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hoveredTabID: UUID?
    @State private var hoveringNewTabMenu = false
    @State private var tabFrameWidths: [UUID: CGFloat] = [:]
    let workspace: Workspace
    var body: some View {
        let tabs = model.interaction.orderedTabs(in: workspace)
        let ghostIndex = model.interaction.tabInsertionIndex
        let restoresNewTab = model.interaction.draggedPaneID != nil
            || model.interaction.draggedConnectionID != nil
        HStack(spacing: 4) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 2) {
                    ForEach(Array(tabs.enumerated()), id: \.element.id) { index, tab in
                        if restoresNewTab, index == ghostIndex { tabInsertionGhost }
                        HStack(spacing: 7) {
                            Image(systemName: tab.id == workspace.activeTabID ? "terminal.fill" : "terminal")
                                .font(.system(size: 9, weight: .medium))
                                .foregroundStyle(tab.id == workspace.activeTabID ? .primary : .secondary)
                            Text(model.titles.title(forTab: tab))
                                .lineLimit(1)
                                .frame(maxWidth: 170, alignment: .leading)
                            if model.tabBellBadges.contains(tab.id) {
                                Circle()
                                    .fill(.orange)
                                    .frame(width: 5, height: 5)
                                    .accessibilityLabel("Bell rang in this tab")
                            }
                            if tab.id == workspace.activeTabID || hoveredTabID == tab.id {
                                Button { model.closeTab(tab.id) } label: {
                                    Image(systemName: "xmark").font(.system(size: 8, weight: .bold))
                                }
                                .buttonStyle(.plain)
                                .foregroundStyle(.secondary)
                                .accessibilityLabel("Close tab")
                            }
                        }
                        .font(.system(size: 11, weight: tab.id == workspace.activeTabID ? .semibold : .regular))
                        .padding(.horizontal, 9)
                        .frame(height: LayoutMetrics.tabItemHeight)
                        .background(tab.id == workspace.activeTabID ? theme.raisedFill(for: colorScheme)
                                    : hoveredTabID == tab.id ? theme.hoverFill(for: colorScheme) : .clear,
                                    in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                        .overlay {
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .stroke(
                                    tab.id == workspace.activeTabID
                                        ? theme.separator(for: colorScheme).opacity(0.72)
                                        : .clear,
                                    lineWidth: 0.5
                                )
                                .allowsHitTesting(false)
                        }
                        .background(
                            // Non-intrusive width probe: `.background` sizes to
                            // its content, so this never affects the tab's own
                            // layout — only feeds the reorder swap-point math.
                            GeometryReader { proxy in
                                Color.clear
                                    .onAppear { tabFrameWidths[tab.id] = proxy.size.width }
                                    .onChange(of: proxy.size.width) { _, newValue in
                                        tabFrameWidths[tab.id] = newValue
                                    }
                            }
                        )
                        .contentShape(Rectangle()).onTapGesture { model.selectTab(tab.id) }
                        .onHover { hovering in
                            hoveredTabID = hovering ? tab.id : (hoveredTabID == tab.id ? nil : hoveredTabID)
                            model.hoverTabDuringDrag(tab.id, hovering: hovering)
                        }
                        .onDrag {
                            model.beginTabDrag(tab.id)
                            let payload = WorkspaceDragPayload(
                                kind: .tab,
                                id: tab.id,
                                sourceTabID: nil
                            )
                            return NSItemProvider(object: payload.encodedString as NSString)
                        }
                        .onDrop(of: [UTType.text], delegate: TabReorderDropDelegate(
                            targetTabID: tab.id,
                            targetIndex: index,
                            width: tabFrameWidths[tab.id] ?? 0,
                            model: model
                        ))
                        .contextMenu {
                            if tab.id != workspace.activeTabID {
                                Menu("Combine with active tab") {
                                    Button("Split left") { model.dockTab(tab.id, edge: .left) }
                                    Button("Split right") { model.dockTab(tab.id, edge: .right) }
                                    Button("Split above") { model.dockTab(tab.id, edge: .top) }
                                    Button("Split below") { model.dockTab(tab.id, edge: .bottom) }
                                }
                                Divider()
                            }
                            Button("Close tab", role: .destructive) { model.closeTab(tab.id) }
                        }
                    }
                    if restoresNewTab, ghostIndex == tabs.count { tabInsertionGhost }
                    newTerminalMenu
                }
                // Reindexing slides tabs into place instead of snapping; a
                // cancelled/settled drag falls back to the real order through
                // the same modifier, so cancel-restore animates for free. The
                // second modifier animates the pane-restore ghost the same way.
                .animation(reduceMotion ? nil : .interactiveSpring(response: 0.28, dampingFraction: 0.86),
                           value: tabs.map(\.id))
                .animation(reduceMotion ? nil : .interactiveSpring(response: 0.28, dampingFraction: 0.86),
                           value: ghostIndex)
            }
        }
        .padding(.horizontal, 8).frame(height: LayoutMetrics.tabBarHeight)
        .background(theme.sidebarBackground(for: colorScheme))
        .overlay(alignment: .bottom) {
            Rectangle().fill(theme.separator(for: colorScheme)).frame(height: 0.5)
        }
        // Trailing catch-all: dropping past the last tab commits a pure tab
        // drag as "move to end" and a pane/connection drag as a new last tab.
        .onDrop(of: [UTType.text], isTargeted: Binding(
            get: { false },
            set: { targeted in
                if targeted, restoresNewTab {
                    model.interaction.tabInsertionIndex = tabs.count
                }
            }
        )) { _ in
            if model.interaction.draggedTabID != nil {
                if let lastTabID = tabs.last?.id {
                    model.previewDraggedTabPosition(over: lastTabID, placeAfter: true)
                }
                model.finishTabDrag()
                return true
            }
            return model.completeTabBarDrop(
                at: model.interaction.tabInsertionIndex ?? tabs.count
            )
        }
    }

    /// Chrome-style insertion preview while a pane or connection drag hovers:
    /// a lightweight ghost tab occupies the exact slot the drop will fill,
    /// and the surrounding tabs slide aside via the shared spring animation.
    private var tabInsertionGhost: some View {
        HStack(spacing: 7) {
            Image(systemName: "terminal")
                .font(.system(size: 9, weight: .medium))
            Text(model.interaction.draggedItemTitleSnapshot ?? String(localized: "Terminal"))
                .lineLimit(1)
                .frame(maxWidth: 170, alignment: .leading)
        }
        .font(.system(size: 11, weight: .medium))
        .foregroundStyle(theme.accent(for: colorScheme))
        .padding(.horizontal, 9)
        .frame(height: LayoutMetrics.tabItemHeight)
        .background(
            theme.accent(for: colorScheme).opacity(0.12),
            in: RoundedRectangle(cornerRadius: 7, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder(theme.accent(for: colorScheme).opacity(0.7),
                              style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
        }
        .allowsHitTesting(false)
        .transition(.opacity)
    }

    private var newTerminalMenu: some View {
        Menu {
            Button("New tab like active terminal", systemImage: "plus.rectangle.on.rectangle") {
                model.newTabMatchingActive()
            }
            Button("New local shell", systemImage: "terminal") {
                model.newLocalTab()
            }
        } label: {
            Image(systemName: "plus")
                .font(.system(size: 11, weight: .medium))
                .frame(width: 26, height: 24)
                .background(
                    hoveringNewTabMenu ? theme.hoverFill(for: colorScheme) : .clear,
                    in: RoundedRectangle(cornerRadius: 5)
                )
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .foregroundStyle(.secondary)
        .accessibilityLabel("New terminal")
        .help("New terminal")
        .onHover { hoveringNewTabMenu = $0 }
    }
}

/// Continuous tab-bar reorder, mirroring the proven `PaneDockDropDelegate`
/// pattern (`dropUpdated` sampled at pointer rate) but scoped ONLY to
/// reordering — it never mounts/switches a terminal canvas or touches
/// `workspace.activeTabID`, so it cannot reintroduce the AppKit drag-session
/// freeze class that `PaneDockOverlay`'s hazard comments describe.
@MainActor private struct TabReorderDropDelegate: DropDelegate {
    let targetTabID: UUID
    let targetIndex: Int
    let width: CGFloat
    let model: AppModel

    func validateDrop(info: DropInfo) -> Bool {
        info.hasItemsConforming(to: [UTType.text])
            && model.interaction.isWorkspaceItemDragging
    }

    func dropEntered(info: DropInfo) { updatePreview(info) }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        updatePreview(info)
        return DropProposal(operation: .move)
    }

    func dropExited(info: DropInfo) {}

    func performDrop(info: DropInfo) -> Bool {
        if model.interaction.draggedPaneID != nil
            || model.interaction.draggedConnectionID != nil {
            updatePreview(info)
            return model.completeTabBarDrop(at: model.interaction.tabInsertionIndex)
        }
        guard model.interaction.draggedTabID != nil else { return false }
        updatePreview(info)
        model.finishTabDrag()
        return true
    }

    private func updatePreview(_ info: DropInfo) {
        let placeAfter = TabReorderLayout.placesAfter(location: info.location, in: CGSize(width: width, height: 0))
        if model.interaction.draggedTabID != nil {
            model.previewDraggedTabPosition(over: targetTabID, placeAfter: placeAfter)
        } else if model.interaction.draggedPaneID != nil
                    || model.interaction.draggedConnectionID != nil {
            // Ghost-tab position for a pane restore; not cleared on exit so
            // brief flickers between adjacent tabs can't wipe a fresher value.
            model.interaction.tabInsertionIndex = targetIndex + (placeAfter ? 1 : 0)
        }
    }
}

enum DockPreviewLayout {
    static let splitFraction: CGFloat = 0.5

    static func previewRect(in size: CGSize, edge: TabDockEdge) -> CGRect {
        let width = edge == .left || edge == .right ? size.width * splitFraction : size.width
        let height = edge == .top || edge == .bottom ? size.height * splitFraction : size.height
        let originX = edge == .right ? size.width - width : 0
        let originY = edge == .bottom ? size.height - height : 0
        return CGRect(x: originX, y: originY, width: width, height: height)
    }

    static func targetRect(in size: CGSize, edge: TabDockEdge?) -> CGRect {
        guard let edge else { return CGRect(origin: .zero, size: size) }
        let preview = previewRect(in: size, edge: edge)
        switch edge {
        case .left:
            return CGRect(x: preview.maxX, y: 0, width: size.width - preview.width, height: size.height)
        case .right:
            return CGRect(x: 0, y: 0, width: size.width - preview.width, height: size.height)
        case .top:
            return CGRect(x: 0, y: preview.maxY, width: size.width, height: size.height - preview.height)
        case .bottom:
            return CGRect(x: 0, y: 0, width: size.width, height: size.height - preview.height)
        }
    }

    /// Zones cover the entire pane: every interior point maps to its nearest
    /// edge (normalized per dimension), so dropping anywhere in the left half
    /// splits left, etc. — no dead zone in the middle. A small hysteresis
    /// keeps the current edge stable across the diagonal boundaries.
    static func edge(at location: CGPoint, in size: CGSize,
                     preferred: TabDockEdge? = nil) -> TabDockEdge? {
        guard size.width > 0, size.height > 0 else { return nil }
        let normalizedX = min(1, max(0, location.x / size.width))
        let normalizedY = min(1, max(0, location.y / size.height))
        let candidates: [(TabDockEdge, CGFloat)] = [
            (.left, normalizedX),
            (.right, 1 - normalizedX),
            (.top, normalizedY),
            (.bottom, 1 - normalizedY)
        ]
        guard let nearest = candidates.min(by: { $0.1 < $1.1 }) else { return nil }
        if let preferred,
           let preferredScore = candidates.first(where: { $0.0 == preferred })?.1,
           preferredScore <= nearest.1 + 0.05 {
            return preferred
        }
        return nearest.0
    }
}

/// Chrome-style tab-reorder swap point: crossing a hovered tab's horizontal
/// midpoint decides which side of it the dragged tab lands on. Kept pure and
/// SwiftUI-free so it's directly unit-testable, mirroring `DockPreviewLayout`.
enum TabReorderLayout {
    static func placesAfter(location: CGPoint, in size: CGSize) -> Bool {
        guard size.width > 0 else { return false }
        return location.x > size.width / 2
    }
}

enum TerminalSplitLayout {
    static func availableLength(total: CGFloat) -> CGFloat {
        max(1, total - LayoutMetrics.terminalPaneSpacing)
    }

    static func safeRatio(total: CGFloat, desiredRatio: Double, minimumLength: CGFloat) -> Double {
        let available = availableLength(total: total)
        let minimumFraction = min(0.45, Double(minimumLength / available))
        return min(1 - minimumFraction, max(minimumFraction, desiredRatio))
    }

    static func primaryLength(total: CGFloat, desiredRatio: Double, minimumLength: CGFloat) -> CGFloat {
        let available = availableLength(total: total)
        let ratio = safeRatio(total: total, desiredRatio: desiredRatio, minimumLength: minimumLength)
        return available * CGFloat(ratio)
    }
}

private struct PaneDockOverlay: View {
    @Environment(\.sunShellTheme) private var theme
    @Environment(AppModel.self) private var model
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let targetPaneID: UUID

    var body: some View {
        GeometryReader { geometry in
            if model.interaction.tabDropPaneID == targetPaneID, let edge = model.interaction.tabDropTarget {
                dockPreview(edge, in: geometry.size)
                    .transition(.opacity.combined(with: .scale(scale: 0.98)))
            }
        }
        .allowsHitTesting(false)
        .transition(.opacity)
    }

    private func dockPreview(_ edge: TabDockEdge, in size: CGSize) -> some View {
        let rect = DockPreviewLayout.previewRect(in: size, edge: edge)
        // Solid fills only: blur materials during drag sample at 60–120 Hz and
        // dominate the main thread while the pointer is on a dock edge.
        return ZStack {
            RoundedRectangle(cornerRadius: 9)
                .fill(theme.canvasBackground(for: colorScheme).opacity(0.88))
            if let sourceTab = draggedSourceTab {
                PaneTreePreview(node: sourceTab.paneTree, activeID: sourceTab.activePaneID)
                    .padding(5)
                    .clipShape(RoundedRectangle(cornerRadius: 9))
            } else {
                placeholder(edge)
            }
            RoundedRectangle(cornerRadius: 9).fill(theme.accent(for: colorScheme).opacity(0.10))
            RoundedRectangle(cornerRadius: 9)
                .stroke(theme.accent(for: colorScheme).opacity(0.9), lineWidth: 2)
            Label(edgeLabel(edge), systemImage: "arrow.down.right.and.arrow.up.left")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(theme.accent(for: colorScheme))
                .padding(.horizontal, 8).padding(.vertical, 5)
                .background(theme.sidebarBackground(for: colorScheme).opacity(0.94), in: Capsule())
                .padding(8)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .frame(width: max(1, rect.width - 8), height: max(1, rect.height - 8))
        .position(x: rect.midX, y: rect.midY)
        .allowsHitTesting(false)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.10), value: edge)
    }

    // Snapshot taken at drag start: dropUpdated samples at pointer rate and
    // must not copy the selected workspace per frame.
    private var draggedSourceTab: WorkspaceTab? {
        model.interaction.draggedSourceTabSnapshot
    }

    private func placeholder(_ edge: TabDockEdge) -> some View {
        VStack(spacing: 7) {
            Image(systemName: edge == .left || edge == .right
                  ? "rectangle.split.2x1.fill" : "rectangle.split.1x2.fill")
                .font(.title2)
            Text(draggedItemTitle).font(.caption.weight(.semibold)).lineLimit(1)
        }
        .foregroundStyle(theme.accent(for: colorScheme))
        .padding(8)
    }

    private var draggedItemTitle: String {
        model.interaction.draggedItemTitleSnapshot
            ?? String(localized: "Drop on an edge to combine tabs")
    }

    private func edgeLabel(_ edge: TabDockEdge) -> LocalizedStringKey {
        switch edge { case .left: "Split left"; case .right: "Split right"
        case .top: "Split above"; case .bottom: "Split below" }
    }
}

/// A dock preview must never attach the real AppKit terminal surface. Doing so
/// reparents the NSView and resizes the live PTY merely because the pointer is
/// hovering over a drop target. This lightweight tree preserves layout cues
/// without touching terminal ownership or remote dimensions.
private struct PaneTreePreview: View {
    let node: PaneNode
    let activeID: UUID

    var body: some View {
        switch node {
        case .terminal(let session):
            RoundedRectangle(cornerRadius: 5)
                .fill(Color.primary.opacity(session.id == activeID ? 0.11 : 0.055))
                .overlay {
                    VStack(spacing: 4) {
                        Image(systemName: "terminal")
                        Text(session.title).lineLimit(1)
                    }
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .padding(5)
                }
        case .split(_, let axis, let ratio, let first, let second):
            GeometryReader { geometry in
                let total = axis == .horizontal ? geometry.size.width : geometry.size.height
                let firstLength = max(1, (total - 3) * min(0.9, max(0.1, ratio)))
                if axis == .horizontal {
                    HStack(spacing: 3) {
                        PaneTreePreview(node: first, activeID: activeID).frame(width: firstLength)
                        PaneTreePreview(node: second, activeID: activeID)
                    }
                } else {
                    VStack(spacing: 3) {
                        PaneTreePreview(node: first, activeID: activeID).frame(height: firstLength)
                        PaneTreePreview(node: second, activeID: activeID)
                    }
                }
            }
        }
    }
}

@MainActor private struct PaneDockDropDelegate: DropDelegate {
    let targetPaneID: UUID
    let size: CGSize
    let model: AppModel

    func validateDrop(info: DropInfo) -> Bool {
        info.hasItemsConforming(to: [UTType.text])
            && model.interaction.isWorkspaceItemDragging
    }

    func dropEntered(info: DropInfo) {
        updatePreview(info)
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        updatePreview(info)
        // Accept the complete pane as a sink so releasing in its center or on
        // the source pane cancels immediately instead of leaving drag UI stuck.
        return DropProposal(operation: .move)
    }

    func dropExited(info: DropInfo) {
        model.updateDockPreview(paneID: targetPaneID, edge: nil)
    }

    func performDrop(info: DropInfo) -> Bool {
        guard let resolution = model.resolveDockDrop(hoveredPaneID: targetPaneID),
              let edge = resolvedEdge(info, previewPaneID: resolution.previewPaneID) else {
            model.cancelDrag()
            return false
        }
        return model.dockDraggedItem(
            edge,
            onto: resolution.targetTabID,
            adjacentTo: resolution.targetPaneID
        )
    }

    @discardableResult private func updatePreview(_ info: DropInfo) -> TabDockEdge? {
        guard let resolution = model.resolveDockDrop(hoveredPaneID: targetPaneID) else {
            model.updateDockPreview(paneID: targetPaneID, edge: nil)
            return nil
        }
        guard let edge = resolvedEdge(info, previewPaneID: resolution.previewPaneID) else {
            model.updateDockPreview(paneID: resolution.previewPaneID, edge: nil)
            return nil
        }
        model.updateDockPreview(paneID: resolution.previewPaneID, edge: edge)
        return edge
    }

    private func resolvedEdge(_ info: DropInfo, previewPaneID: UUID) -> TabDockEdge? {
        let preferred = model.interaction.tabDropPaneID == previewPaneID ? model.interaction.tabDropTarget : nil
        return DockPreviewLayout.edge(at: info.location, in: size, preferred: preferred)
    }
}

private struct PaneTreeView: View {
    @Environment(AppModel.self) private var model
    let node: PaneNode
    let activeID: UUID
    let tabIsVisible: Bool
    var body: some View {
        switch node {
        case .terminal(let session):
            TerminalPaneView(session: session, isActive: session.id == activeID,
                             tabIsVisible: tabIsVisible)
        case .split(let id, let axis, let ratio, let first, let second):
            PersistentSplitView(id: id, axis: axis, ratio: ratio,
                                first: first, second: second, activeID: activeID,
                                tabIsVisible: tabIsVisible) { value in
                model.updateSplitRatio(id, ratio: value)
            }
        }
    }
}

private struct PersistentSplitView: View {
    @Environment(\.sunShellTheme) private var theme
    @Environment(\.colorScheme) private var colorScheme
    let id: UUID
    let axis: SplitAxis
    let ratio: Double
    let first: PaneNode
    let second: PaneNode
    let activeID: UUID
    let tabIsVisible: Bool
    let onRatioChanged: (Double) -> Void
    @State private var dragStart: Double?
    @State private var liveRatio: Double?

    var body: some View {
        GeometryReader { proxy in
            let total = axis == .horizontal ? proxy.size.width : proxy.size.height
            let available = TerminalSplitLayout.availableLength(total: total)
            let minimumLength: CGFloat = axis == .horizontal ? 120 : 80
            let primaryLength = TerminalSplitLayout.primaryLength(
                total: total,
                desiredRatio: liveRatio ?? ratio,
                minimumLength: minimumLength
            )
            if axis == .horizontal {
                HStack(spacing: 0) {
                    PaneTreeView(node: first, activeID: activeID,
                                 tabIsVisible: tabIsVisible)
                        .frame(width: primaryLength)
                    splitDivider(available: available)
                    PaneTreeView(node: second, activeID: activeID,
                                 tabIsVisible: tabIsVisible).frame(maxWidth: .infinity)
                }
            } else {
                VStack(spacing: 0) {
                    PaneTreeView(node: first, activeID: activeID,
                                 tabIsVisible: tabIsVisible)
                        .frame(height: primaryLength)
                    splitDivider(available: available)
                    PaneTreeView(node: second, activeID: activeID,
                                 tabIsVisible: tabIsVisible).frame(maxHeight: .infinity)
                }
            }
        }
    }

    private func splitDivider(available: CGFloat) -> some View {
        ZStack {
            Rectangle()
                .fill(theme.separator(for: colorScheme).opacity(0.72))
                .frame(
                    width: axis == .horizontal ? LayoutMetrics.terminalSplitRuleThickness : nil,
                    height: axis == .vertical ? LayoutMetrics.terminalSplitRuleThickness : nil
                )
        }
        .frame(width: axis == .horizontal ? LayoutMetrics.terminalPaneSpacing : nil,
               height: axis == .vertical ? LayoutMetrics.terminalPaneSpacing : nil)
        .contentShape(Rectangle())
        .onHover { hovering in
            if hovering {
                (axis == .horizontal ? NSCursor.resizeLeftRight : NSCursor.resizeUpDown).push()
            } else {
                NSCursor.pop()
            }
        }
        .gesture(DragGesture(minimumDistance: 0)
            .onChanged { value in
                if dragStart == nil { dragStart = ratio }
                let movement = axis == .horizontal ? value.translation.width : value.translation.height
                liveRatio = min(
                    0.9,
                    max(0.1, (dragStart ?? ratio) + Double(movement / available))
                )
            }
            .onEnded { _ in
                let finalRatio = liveRatio
                dragStart = nil
                liveRatio = nil
                if let finalRatio, abs(finalRatio - ratio) > 0.000_1 {
                    onRatioChanged(finalRatio)
                }
            })
    }
}

private struct TerminalPaneView: View {
    @Environment(\.sunShellTheme) private var theme
    @Environment(AppModel.self) private var model
    @Environment(\.colorScheme) private var colorScheme
    @State private var hovering = false
    let session: TerminalSession
    let isActive: Bool
    let tabIsVisible: Bool
    var body: some View {
        GeometryReader { geometry in
            let edge = model.interaction.tabDropPaneID == session.id
                ? model.interaction.tabDropTarget : nil
            let targetRect = DockPreviewLayout.targetRect(in: geometry.size, edge: edge)
            ZStack {
                paneContent
                    .frame(width: max(1, targetRect.width), height: max(1, targetRect.height))
                    .position(x: targetRect.midX, y: targetRect.midY)
                    // Resize only when the resolved edge changes. The stable
                    // outer drop surface never moves, while SwiftTerm receives
                    // the real half-size and reflows its PTY immediately.
                    .transaction { transaction in transaction.animation = nil }
                if showsDockOverlay, model.interaction.tabDropPaneID == session.id {
                    PaneDockOverlay(targetPaneID: session.id)
                }
            }
            .frame(width: geometry.size.width, height: geometry.size.height)
            .clipShape(paneShape)
            .overlay {
                paneShape
                    .stroke(paneBorderColor, lineWidth: isActive ? 1 : 0.5)
                    .allowsHitTesting(false)
            }
            .onHover { hovering = $0 }
            .onDrop(of: [UTType.text], delegate: PaneDockDropDelegate(
                targetPaneID: session.id, size: geometry.size, model: model
            ))
        }
    }

    private var showsDockOverlay: Bool {
        if model.interaction.draggedTabID != nil || model.interaction.draggedConnectionID != nil {
            return true
        }
        if let sourcePaneID = model.interaction.draggedPaneID {
            return sourcePaneID != session.id
        }
        return false
    }

    private var paneContent: some View {
        VStack(spacing: 0) {
            header
            ZStack {
                if session.state == .disconnected, case .ssh = session.kind {
                    disconnectedOverlay
                } else {
                    TerminalHostView(session: session, host: host, jumpHosts: jumpHosts,
                                     registry: model.runtimes, isVisible: tabIsVisible,
                                     dividerEdges: [],
                                     dividerFillColor: NSColor(terminalBackground),
                                     dividerLineColor: NSColor(
                                        theme.separator(for: colorScheme).opacity(0.72)
                                     )) { id in
                        model.activate(id)
                    }
                    // A terminal owns an AppKit view and PTY for its entire session.
                    // Giving the representable the pane identity prevents SwiftUI
                    // from reusing one container when the active tab changes.
                    .id(session.id)
                }
                if case .stalled(let message) = runtimeState { stalledOverlay(message: message) }
                if case .exited(let code) = runtimeState { exitedOverlay(code: code) }
                if case .connecting(let stage) = runtimeState { connectingOverlay("Connecting · \(stage)") }
                if case .reconnecting(let attempt, let date) = runtimeState {
                    reconnectingOverlay(attempt: attempt, date: date)
                }
                if case .awaitingCredential = runtimeState { connectingOverlay("Waiting for credential") }
                if case .awaitingHostTrust = runtimeState { connectingOverlay("Waiting for host-key approval") }
                if case .blocked(let message) = runtimeState { failedOverlay(message: message) }
                if case .failed(let message) = runtimeState { failedOverlay(message: message) }
                if tabIsVisible, !model.runtimes.isAtBottom(session.id) {
                    scrollToBottomPill
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            // Terminal padding belongs between the glyph grid and its surface.
            // Applying it around the complete pane left the glyph grid
            // flush with SwiftTerm's edge while also creating an outer frame.
            .padding(.horizontal, model.terminalAppearanceProfile.paddingX)
            .padding(.vertical, model.terminalAppearanceProfile.paddingY)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    private var terminalBackground: Color {
        let profile = model.terminalAppearanceProfile
        let terminalTheme = colorScheme == .dark
            ? profile.darkTheme : profile.lightTheme
        return Color(nsColor: NSColor(terminalHex: terminalTheme.background) ?? .black)
            .opacity(TerminalAppearance.effectiveBackgroundOpacity(profile.backgroundOpacity))
    }

    private var paneShape: RoundedRectangle {
        RoundedRectangle(cornerRadius: LayoutMetrics.terminalCanvasCornerRadius, style: .continuous)
    }

    private var paneBorderColor: Color {
        theme.separator(for: colorScheme).opacity(isActive ? 0.94 : 0.58)
    }

    private var header: some View {
        HStack(spacing: 6) {
            Image(systemName: connectionSymbol)
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(markColor)
                .frame(width: 12)
            Text(model.titles.title(for: session))
                .font(.system(size: 10.5, weight: .semibold))
                .lineLimit(1)
                .layoutPriority(1)
            Text(connectionMetadata)
                .font(.system(size: 9, design: .monospaced))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 4)
            statusIndicator
            if hovering || isActive {
                recordingControl
                paneMenu
            }
        }
        .padding(.horizontal, 8)
        .frame(height: LayoutMetrics.paneHeaderHeight)
        .background(paneHeaderBackground)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(theme.separator(for: colorScheme).opacity(0.42))
                .frame(height: 0.5)
        }
        .contentShape(Rectangle())
        .onTapGesture {
            model.activate(session.id)
            model.runtimes.focus(session.id)
        }
        .onDrag {
            model.activate(session.id)
            model.beginPaneDrag(session.id)
            let payload = model.dragPayloadForPane(session.id)
                ?? WorkspaceDragPayload(kind: .pane, id: session.id, sourceTabID: nil)
            return NSItemProvider(object: payload.encodedString as NSString)
        }
        .help("Drag to split beside another terminal or move it into the tab bar")
    }

    private var paneMenu: some View {
        Menu {
            Button("Split right") { model.activate(session.id); model.splitActive(.horizontal) }
            Button("Split down") { model.activate(session.id); model.splitActive(.vertical) }
            Button("Restart terminal") {
                model.activate(session.id)
                if session.state == .disconnected { model.reconnectActive() }
                else { model.runtimes.restart(session: session, host: host, jumpHosts: jumpHosts) }
            }
            if case .ssh = session.kind {
                if session.state == .disconnected {
                    Button("Reconnect") { model.activate(session.id); model.reconnectActive() }
                } else {
                    Button("Disconnect") { model.activate(session.id); model.disconnectActive() }
                }
            }
            Button(isRecording ? "Stop recording" : "Start recording") {
                model.activate(session.id)
                model.toggleActiveRecording()
            }
            Button("Ask AI about selection") {
                model.activate(session.id)
                model.openAIInspector(attachSelection: true)
            }
            Divider()
            Button("Close pane", role: .destructive) {
                model.activate(session.id)
                model.closeActivePane()
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(width: 18, height: 18)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .accessibilityLabel("Terminal actions")
    }

    private var statusIndicator: some View {
        Circle()
            .fill(statusPresentation.tint)
            .frame(width: 6, height: 6)
            .overlay {
                Circle().stroke(terminalBackground.opacity(0.72), lineWidth: 0.5)
            }
            .accessibilityLabel(statusPresentation.label)
            .help(statusPresentation.label)
    }

    private var connectionSymbol: String {
        switch session.kind {
        case .local: "terminal"
        case .ssh: "network"
        }
    }

    private var connectionMetadata: String {
        switch session.kind {
        case .local:
            "local · \(session.directoryIntent ?? "~")"
        case .ssh:
            if let host {
                "ssh · \(host.username)@\(host.host)"
            } else {
                "ssh · —"
            }
        }
    }

    private var paneHeaderBackground: Color {
        isActive ? theme.raisedFill(for: colorScheme) : .clear
    }

    @ViewBuilder private func exitedOverlay(code: Int32?) -> some View {
        VStack(spacing: 10) {
            Image(systemName: "terminal.fill").font(.title2)
            Text(code.map { "Terminal exited with code \($0)" } ?? "Terminal exited")
            Button("Restart") { model.runtimes.restart(session: session, host: host, jumpHosts: jumpHosts) }.buttonStyle(.borderedProminent)
        }.frame(maxWidth: 330).padding(18).sunShellSurface(.raised, radius: 9)
    }
    @ViewBuilder private func failedOverlay(message: String) -> some View {
        VStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            Text(message).multilineTextAlignment(.center)
            Button("Retry") { model.runtimes.restart(session: session, host: host, jumpHosts: jumpHosts) }
        }
        .frame(maxWidth: 330).padding(18).sunShellSurface(.raised, radius: 9)
    }
    @ViewBuilder private func connectingOverlay(_ message: String) -> some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text(message).font(.caption).foregroundStyle(.secondary)
        }
        .padding(.horizontal, 10).frame(height: 30)
        .background(theme.sidebarBackground(for: colorScheme), in: Capsule())
        .overlay(Capsule().stroke(theme.separator(for: colorScheme), lineWidth: 0.5))
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing).padding(9)
    }
    private var scrollToBottomPill: some View {
        Button {
            model.runtimes.scrollToBottom(session.id)
        } label: {
            Image(systemName: "arrow.down.to.line")
                .font(.system(size: 11, weight: .semibold))
                .padding(7)
                .background(theme.sidebarBackground(for: colorScheme), in: Circle())
                .overlay(Circle().stroke(theme.separator(for: colorScheme), lineWidth: 0.5))
        }
        .buttonStyle(.plain)
        .help("Scroll to bottom")
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
        .padding(12)
    }

    @ViewBuilder private func reconnectingOverlay(attempt: Int, date: Date) -> some View {
        // The label shows whole seconds, so 1 Hz renders identically to the
        // old 4 Hz tick; hidden tabs render a static row with no timer at all.
        if tabIsVisible {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                reconnectingContent(attempt: attempt, date: date, now: context.date)
            }
        } else {
            reconnectingContent(attempt: attempt, date: date, now: .now)
        }
    }
    private func reconnectingContent(attempt: Int, date: Date, now: Date) -> some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text("Reconnect \(attempt)/5 · \(max(0, Int(ceil(date.timeIntervalSince(now)))))s")
                .font(.caption).monospacedDigit()
            Button("Retry now") { model.runtimes.retryNow(session.id) }.controlSize(.mini)
            Button("Cancel") { model.runtimes.cancelReconnect(session.id) }.controlSize(.mini)
        }
        .padding(.horizontal, 10).frame(height: 32)
        .background(theme.sidebarBackground(for: colorScheme), in: Capsule())
        .overlay(Capsule().stroke(theme.separator(for: colorScheme), lineWidth: 0.5))
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing).padding(9)
    }
    @ViewBuilder private func stalledOverlay(message: String) -> some View {
        VStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle").font(.title2).foregroundStyle(.orange)
            Text("Shell startup is taking too long").font(.headline)
            Text(message).font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
            Button("Restart without startup files") {
                model.runtimes.restartWithoutStartupFiles(session: session, host: host, jumpHosts: jumpHosts)
            }.buttonStyle(.borderedProminent)
        }.frame(maxWidth: 320).padding(18).sunShellSurface(.raised, radius: 9)
    }
    private var disconnectedOverlay: some View {
        VStack(spacing: 10) {
            Image(systemName: "network.slash").font(.title2).foregroundStyle(.secondary)
            Text("SSH session disconnected").font(.headline)
            Button("Reconnect") { model.reconnectActive() }.buttonStyle(.borderedProminent)
        }
    }

    private var host: HostProfile? { model.hostForSession(session) }
    private var jumpHosts: [HostProfile] { model.jumpHostsForSession(session) }
    private var runtimeState: TerminalRuntimeState { model.runtimes.state(for: session.id) }
    private var recordingState: RecordingState { model.recordings.state(for: session.id) }
    private var isRecording: Bool { if case .recording = recordingState { true } else { false } }
    private var markColor: Color { switch session.colorMark { case "amber": .orange; case "mint": .mint; case "violet": .purple; default: .cyan } }
    @ViewBuilder private var recordingControl: some View {
        switch recordingState {
        case .recording(let startedAt, _):
            TimelineView(.periodic(from: .now, by: 1)) { context in
                Button {
                    model.activate(session.id); model.toggleActiveRecording()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "circle.fill").font(.system(size: 7))
                        Text(recordingDuration(context.date.timeIntervalSince(startedAt))).monospacedDigit()
                    }
                }.buttonStyle(.plain).font(.system(size: 9, weight: .semibold)).foregroundStyle(.red)
                    .help("Stop recording")
            }
        case .finishing:
            ProgressView().controlSize(.mini).help("Finishing recording")
        case .failed:
            Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.red).help("Recording failed")
        case .inactive:
            Button {
                model.activate(session.id); model.toggleActiveRecording()
            } label: { Image(systemName: "record.circle").font(.system(size: 11)) }
            .buttonStyle(.plain).foregroundStyle(.secondary).help("Start output-only recording")
        }
    }
    private func recordingDuration(_ interval: TimeInterval) -> String {
        let seconds = max(0, Int(interval)); return String(format: "%02d:%02d", seconds / 60, seconds % 60)
    }
    private var statusPresentation: PaneStatusPresentation {
        if session.state == .disconnected {
            return .init(label: String(localized: "Disconnected"), symbol: "network.slash", tint: .secondary, isTransient: false)
        }
        return .make(state: runtimeState, session: session, selection: model.runtimes.selection(for: session.id))
    }
}

struct InspectorView: View {
    @Environment(\.sunShellTheme) private var theme
    @Environment(AppModel.self) private var model
    @Environment(\.colorScheme) private var colorScheme
    var body: some View {
        if let workspace = model.selectedWorkspace {
            VStack(spacing: 0) {
                HStack(spacing: 4) {
                    Text(label(workspace.activeInspector))
                        .font(.system(size: 11, weight: .semibold)).padding(.leading, 4)
                    Spacer(minLength: 4)
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 2) {
                            ForEach(InspectorPanel.allCases, id: \.self) { panel in
                                Button { model.selectInspector(panel) } label: {
                                    Label(label(panel), systemImage: icon(panel))
                                        .labelStyle(.iconOnly)
                                        .font(.system(size: 12))
                                        .frame(width: 27, height: 26)
                                        .accessibilityLabel(Text(label(panel)))
                                        .background(
                                            workspace.activeInspector == panel
                                                ? theme.selectionFill(for: colorScheme) : .clear,
                                            in: RoundedRectangle(cornerRadius: 6)
                                        )
                                }
                                .buttonStyle(.plain)
                                .help(Text(label(panel)))
                            }
                        }
                    }
                }
                .padding(.horizontal, 8)
                .frame(height: LayoutMetrics.tabBarHeight)
                Rectangle().fill(theme.separator(for: colorScheme)).frame(height: 0.5)
                switch workspace.activeInspector {
                case .files: FilesInspector()
                case .snippets: SnippetsInspector()
                case .notes:
                    NotesInspector(workspaceID: workspace.id, persistedText: workspace.notesMarkdown)
                        .id(workspace.id)
                case .recordings: RecordingsInspector()
                case .git: GitInspectorView()
                case .assistant: AIInspector()
                case .agent: AgentInspector()
                case .connection: ConnectionInspector()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .background(theme.inspectorBackground(for: colorScheme))
        }
    }
    private func icon(_ p: InspectorPanel) -> String {
        switch p {
        case .files: "folder"
        case .snippets: "chevron.left.forwardslash.chevron.right"
        case .notes: "note.text"
        case .recordings: "record.circle"
        case .git: "arrow.triangle.branch"
        case .assistant: "sparkles"
        case .agent: "cpu"
        case .connection: "wave.3.right"
        }
    }
    private func label(_ p: InspectorPanel) -> LocalizedStringKey {
        switch p {
        case .files: "Files"
        case .snippets: "Snippets"
        case .notes: "Notes"
        case .recordings: "Recordings"
        case .git: "Git"
        case .assistant: "AI"
        case .agent: "Agent"
        case .connection: "Session"
        }
    }
}

private struct FilesInspector: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        if let session = model.activeSession {
            switch session.kind {
            case .local:
                LocalFilesInspector(session: session)
            case .ssh:
                RemoteFilesInspector()
            }
        } else {
            InspectorEmptyState(
                title: "No terminal selected",
                systemImage: "terminal",
                description: "Select a terminal to browse its files."
            )
        }
    }
}

struct InspectorEmptyState: View {
    let title: LocalizedStringKey
    let systemImage: String
    let description: LocalizedStringKey
    var actionTitle: LocalizedStringKey?
    var action: (() -> Void)?

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: systemImage)
                .font(.system(size: 32, weight: .light))
                .foregroundStyle(.tertiary)
            Text(title).font(.title3.weight(.semibold))
            Text(description)
                .font(.caption).foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            if let actionTitle, let action {
                Button(actionTitle, action: action).buttonStyle(.bordered)
            }
        }
        .padding(.horizontal, 20).padding(.top, 34)
        .frame(maxWidth: .infinity, alignment: .top)
    }
}

private struct RemoteFilesInspector: View {
    @Environment(\.sunShellTheme) private var theme
    @Environment(AppModel.self) private var model
    @Environment(\.colorScheme) private var colorScheme
    @State private var pathText = ""
    @State private var searchText = ""
    @State private var selection: Set<String> = []
    @State private var sort: FileBrowserSort = .name
    @State private var sortAscending = true
    @State private var showsHiddenFiles = true
    @State private var createName = ""
    @State private var renameName = ""
    @State private var renameEntry: RemoteFileEntry?
    @State private var deleteEntries: [RemoteFileEntry] = []
    @State private var permissionEntries: [RemoteFileEntry] = []
    @State private var permissionMode = "644"
    @State private var pendingUploadURLs: [URL] = []
    @State private var showCreate = false
    @State private var showPermissions = false
    @State private var showUploadConflict = false

    var body: some View {
        Group {
            if let session, let host, case .ssh = session.kind, session.state != .disconnected,
               model.runtimes.state(for: session.id) == .running {
                VStack(spacing: 0) {
                    browserToolbar(session: session, host: host)
                    if state.isLoading && state.entries.isEmpty { ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity) }
                    else if let error = state.error, state.entries.isEmpty {
                        ContentUnavailableView("Could not load remote files", systemImage: "exclamationmark.triangle",
                                               description: Text(error))
                    } else {
                        fileList(session: session, host: host)
                    }
                    Divider().opacity(0.35)
                    transferQueue
                }
                .task(id: session.id) {
                    await model.sftp.load(session: session, host: host, jumpHosts: jumpHosts)
                    pathText = model.sftp.state(for: session.id).currentPath
                }
                .onChange(of: state.currentPath) { _, value in pathText = value }
                .onChange(of: state.entries) { _, entries in
                    selection.formIntersection(Set(entries.map(\.path)))
                }
                .alert("New folder", isPresented: $showCreate) {
                    TextField("Folder name", text: $createName)
                    Button("Cancel", role: .cancel) {}
                    Button("Create") { createFolder(session: session, host: host) }.disabled(createName.isEmpty)
                }
                .alert("Rename", isPresented: Binding(get: { renameEntry != nil }, set: { if !$0 { renameEntry = nil } })) {
                    TextField("New name", text: $renameName)
                    Button("Cancel", role: .cancel) { renameEntry = nil }
                    Button("Rename") { rename(session: session, host: host) }.disabled(renameName.isEmpty)
                }
                .alert("Change permissions", isPresented: $showPermissions) {
                    TextField("Octal mode (for example 644)", text: $permissionMode)
                    Button("Cancel", role: .cancel) { permissionEntries = [] }
                    Button("Apply") { changePermissions(session: session, host: host) }
                        .disabled(!isPermissionModeValid)
                } message: {
                    Text("Apply the mode to \(permissionEntries.count) selected item(s).")
                }
                .confirmationDialog(deleteTitle, isPresented: Binding(
                    get: { !deleteEntries.isEmpty }, set: { if !$0 { deleteEntries = [] } }
                ), titleVisibility: .visible) {
                    Button("Delete", role: .destructive) { remove(session: session, host: host) }
                    Button("Cancel", role: .cancel) { deleteEntries = [] }
                } message: { Text(deleteMessage) }
                .confirmationDialog("Replace remote items?", isPresented: $showUploadConflict,
                                    titleVisibility: .visible) {
                    Button("Upload and replace", role: .destructive) {
                        model.sftp.enqueueUpload(urls: pendingUploadURLs, session: session, host: host)
                        pendingUploadURLs = []
                    }
                    Button("Cancel", role: .cancel) { pendingUploadURLs = [] }
                } message: {
                    Text("One or more names already exist in this directory. Matching remote files may be overwritten.")
                }
            } else {
                InspectorEmptyState(
                    title: "No SFTP session",
                    systemImage: "externaldrive.badge.xmark",
                    description: "Select a connected SSH terminal to browse remote files."
                )
            }
        }
    }

    private var session: TerminalSession? { model.activeSession }
    private var host: HostProfile? { session.flatMap(model.hostForSession) }
    private var jumpHosts: [HostProfile] { session.map(model.jumpHostsForSession) ?? [] }
    private var state: SFTPBrowserState { session.map { model.sftp.state(for: $0.id) } ?? .init() }

    private func browserToolbar(session: TerminalSession, host: HostProfile) -> some View {
        VStack(spacing: 7) {
            HStack {
                Label("Remote files", systemImage: "folder").font(.headline)
                Spacer()
                Button { uploadPicker(session: session, host: host) } label: { Image(systemName: "square.and.arrow.up") }.help("Upload")
                Button { createName = ""; showCreate = true } label: { Image(systemName: "folder.badge.plus") }.help("New folder")
                Button { refresh(session: session, host: host) } label: { Image(systemName: "arrow.clockwise") }.help("Refresh")
                Menu {
                    Picker("Sort by", selection: $sort) {
                        Text("Name").tag(FileBrowserSort.name)
                        Text("Modified").tag(FileBrowserSort.modified)
                        Text("Size").tag(FileBrowserSort.size)
                    }
                    Button(sortAscending ? "Sort descending" : "Sort ascending") { sortAscending.toggle() }
                    Divider()
                    Toggle("Show hidden files", isOn: $showsHiddenFiles)
                    if !selection.isEmpty {
                        Divider()
                        Button("Download selected") { download(selectedEntries, session: session, host: host) }
                        Button("Copy remote path") { copyPaths(selectedEntries) }
                        Button("Change permissions…") { beginPermissions(selectedEntries) }
                        Button("Delete selected", role: .destructive) { deleteEntries = selectedEntries }
                    }
                } label: { Image(systemName: "ellipsis.circle") }
                .menuStyle(.borderlessButton).frame(width: 20)
            }
            HStack(spacing: 6) {
                Button { goBack(session: session, host: host) } label: { Image(systemName: "chevron.left") }
                    .disabled(!state.canGoBack).help("Back")
                Button { goForward(session: session, host: host) } label: { Image(systemName: "chevron.right") }
                    .disabled(!state.canGoForward).help("Forward")
                Button { navigate(parentPath, session: session, host: host) } label: { Image(systemName: "chevron.up") }
                    .disabled(state.currentPath == "/" || state.currentPath.isEmpty).help("Parent folder")
                Button { goHome(session: session, host: host) } label: { Image(systemName: "house") }
                    .disabled(state.homePath.isEmpty || state.currentPath == state.homePath).help("Home folder")
                TextField("Remote path", text: $pathText).textFieldStyle(.roundedBorder)
                    .onSubmit { navigate(pathText, session: session, host: host) }
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 3) {
                    ForEach(Array(SFTPPathQuoting.breadcrumbPaths(for: state.currentPath).enumerated()), id: \.offset) { index, crumb in
                        if index > 0 { Image(systemName: "chevron.right").font(.system(size: 7)).foregroundStyle(.tertiary) }
                        Button(crumb.name) { navigate(crumb.path, session: session, host: host) }
                            .buttonStyle(.plain).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Filter files", text: $searchText).textFieldStyle(.plain)
                if !searchText.isEmpty {
                    Button { searchText = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain).foregroundStyle(.tertiary)
                }
            }
            .padding(.horizontal, 8).frame(height: 26)
            .background(Color.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 6))
            if let error = state.error, !state.entries.isEmpty {
                Text(error).font(.caption2).foregroundStyle(.red).lineLimit(2).frame(maxWidth: .infinity, alignment: .leading)
            }
        }.padding(12)
    }

    private func fileList(session: TerminalSession, host: HostProfile) -> some View {
        let entries = visibleEntries
        return List(selection: $selection) {
            ForEach(entries) { entry in
            FileBrowserRow(
                icon: icon(entry.kind),
                name: entry.name,
                leadingDetail: "\(size(entry)) · \(entry.permissions)",
                trailingDetail: entry.modifiedDescription,
                isDirectory: entry.kind == .directory
            )
            .tag(entry.path)
            .contentShape(Rectangle())
            .onTapGesture(count: 2) {
                if entry.kind == .directory { navigate(entry.path, session: session, host: host) }
                else { download([entry], session: session, host: host) }
            }
            .contextMenu {
                if entry.kind == .directory { Button("Open") { navigate(entry.path, session: session, host: host) } }
                Button("Download") { download(contextEntries(for: entry), session: session, host: host) }
                Button("Copy remote path") { copyPaths(contextEntries(for: entry)) }
                if entry.kind == .file, contextEntries(for: entry).count == 1 {
                    Button("Attach to AI") {
                        Task { await model.attachRemoteFileToAI(entry, session: session, host: host) }
                    }
                }
                if contextEntries(for: entry).count == 1 {
                    Button("Rename") { renameEntry = entry; renameName = entry.name }
                }
                Button("Change permissions…") { beginPermissions(contextEntries(for: entry)) }
                Divider()
                Button("Delete", role: .destructive) { deleteEntries = contextEntries(for: entry) }
            }
            }
        }
        .listStyle(.plain)
        .overlay {
            if state.entries.isEmpty { ContentUnavailableView("Empty folder", systemImage: "folder") }
            else if entries.isEmpty { ContentUnavailableView("No matching files", systemImage: "magnifyingglass") }
        }
        .dropDestination(for: URL.self) { urls, _ in
            queueUploads(urls, session: session, host: host)
            return !urls.isEmpty
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            HStack {
                Text("\(entries.count) item(s)")
                if !selection.isEmpty { Text("· \(selection.count) selected") }
                Spacer()
                if state.isLoading { ProgressView().controlSize(.mini) }
            }
            .font(.caption2).foregroundStyle(.secondary)
            .padding(.horizontal, 10).frame(height: 24)
            .background(theme.inspectorBackground(for: colorScheme))
        }
    }

    private var transferQueue: some View {
        DisclosureGroup {
            if activeJobs.isEmpty { Text("No transfers").font(.caption).foregroundStyle(.secondary).padding(.vertical, 8) }
            else {
                ForEach(activeJobs) { job in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Image(systemName: job.direction == .upload ? "arrow.up.circle" : "arrow.down.circle")
                            Text(URL(fileURLWithPath: job.direction == .upload ? job.source : job.destination).lastPathComponent).lineLimit(1)
                            Spacer(); Text(job.state.rawValue.uppercased()).font(.system(size: 8, weight: .bold))
                        }
                        if let total = job.totalBytes, total > 0 {
                            ProgressView(value: Double(job.completedBytes), total: Double(total))
                            HStack {
                                Text(ByteCountFormatter.string(fromByteCount: job.completedBytes, countStyle: .file))
                                Spacer()
                                Text("\(Int(min(100, Double(job.completedBytes) / Double(total) * 100)))%")
                            }.font(.caption2).foregroundStyle(.secondary)
                        } else if job.state == .running { ProgressView() }
                        if let error = job.error { Text(error).font(.caption2).foregroundStyle(.red).lineLimit(2) }
                        HStack {
                            if job.state == .failed || job.state == .cancelled { Button("Retry") { model.sftp.retry(job.id) }.controlSize(.mini) }
                            if job.state == .queued || job.state == .running { Button("Cancel") { model.sftp.cancel(job.id) }.controlSize(.mini) }
                            if job.state == .completed, job.direction == .download {
                                Button("Show in Finder") { model.sftp.revealDownload(job) }.controlSize(.mini)
                            }
                            Spacer()
                            if job.state != .running {
                                Button { model.sftp.removeJob(job.id) } label: { Image(systemName: "xmark") }
                                    .buttonStyle(.plain).foregroundStyle(.secondary).help("Remove transfer")
                            }
                        }
                    }.padding(.vertical, 5)
                }
                Button("Clear finished") { model.sftp.clearFinished() }.font(.caption)
            }
        } label: {
            HStack {
                Label("Transfers", systemImage: "arrow.up.arrow.down").font(.subheadline.weight(.semibold))
                if runningTransferCount > 0 {
                    Text("\(runningTransferCount)").font(.caption2.weight(.bold)).padding(.horizontal, 6).padding(.vertical, 2)
                        .background(theme.accent(for: colorScheme).opacity(0.16), in: Capsule())
                }
            }
        }
        .padding(12).frame(maxHeight: 230)
    }

    private var activeJobs: [TransferJob] { guard let session else { return [] }; return model.sftp.jobs.filter { $0.sessionID == session.id } }
    private var runningTransferCount: Int { activeJobs.filter { $0.state == .queued || $0.state == .running }.count }
    private var parentPath: String { SFTPPathQuoting.parent(of: state.currentPath) }

    private var visibleEntries: [RemoteFileEntry] {
        let filtered = state.entries.filter { entry in
            FileBrowserFilter.includes(
                name: entry.name,
                isHidden: entry.name.hasPrefix("."),
                showsHiddenFiles: showsHiddenFiles,
                searchText: searchText
            )
        }
        return filtered.sorted { lhs, rhs in
            if lhs.kind == .directory, rhs.kind != .directory { return true }
            if lhs.kind != .directory, rhs.kind == .directory { return false }
            let result: ComparisonResult
            switch sort {
            case .name: result = lhs.name.localizedStandardCompare(rhs.name)
            case .modified: result = lhs.modifiedDescription.localizedStandardCompare(rhs.modifiedDescription)
            case .size:
                if lhs.size == rhs.size { result = lhs.name.localizedStandardCompare(rhs.name) }
                else { result = lhs.size < rhs.size ? .orderedAscending : .orderedDescending }
            }
            return sortAscending ? result == .orderedAscending : result == .orderedDescending
        }
    }

    private var selectedEntries: [RemoteFileEntry] {
        state.entries.filter { selection.contains($0.path) }
    }

    private var deleteTitle: String {
        deleteEntries.count == 1 ? String(localized: "Delete remote item?") : String(localized: "Delete remote items?")
    }

    private var deleteMessage: String {
        if deleteEntries.count == 1 { return deleteEntries[0].path }
        return String(localized: "This permanently deletes \(deleteEntries.count) selected remote items, including folder contents.")
    }

    private var isPermissionModeValid: Bool { (try? SFTPPermissions.validate(permissionMode)) != nil }

    private func refresh(session: TerminalSession, host: HostProfile) { Task { await model.sftp.load(session: session, host: host, jumpHosts: jumpHosts, force: true) } }
    private func navigate(_ path: String, session: TerminalSession, host: HostProfile) { Task { await model.sftp.navigate(to: path, session: session, host: host, jumpHosts: jumpHosts) } }
    private func goBack(session: TerminalSession, host: HostProfile) {
        Task { await model.sftp.goBack(session: session, host: host, jumpHosts: jumpHosts) }
    }
    private func goForward(session: TerminalSession, host: HostProfile) {
        Task { await model.sftp.goForward(session: session, host: host, jumpHosts: jumpHosts) }
    }
    private func goHome(session: TerminalSession, host: HostProfile) {
        Task { await model.sftp.goHome(session: session, host: host, jumpHosts: jumpHosts) }
    }
    private func createFolder(session: TerminalSession, host: HostProfile) {
        let name = createName; createName = ""
        Task { do { try await model.sftp.createDirectory(name: name, session: session, host: host, jumpHosts: jumpHosts) } catch { model.banner = error.localizedDescription } }
    }
    private func rename(session: TerminalSession, host: HostProfile) {
        guard let entry = renameEntry else { return }; let name = renameName; renameEntry = nil
        Task { do { try await model.sftp.rename(entry, newName: name, session: session, host: host, jumpHosts: jumpHosts) } catch { model.banner = error.localizedDescription } }
    }
    private func remove(session: TerminalSession, host: HostProfile) {
        let entries = deleteEntries
        deleteEntries = []
        selection.subtract(entries.map(\.path))
        Task { do { try await model.sftp.remove(entries, session: session, host: host, jumpHosts: jumpHosts) } catch { model.banner = error.localizedDescription } }
    }
    private func beginPermissions(_ entries: [RemoteFileEntry]) {
        permissionEntries = entries
        if let permissions = entries.first?.permissions, permissions.count == 10 {
            permissionMode = symbolicModeToOctal(String(permissions.dropFirst()))
        } else { permissionMode = "644" }
        showPermissions = true
    }
    private func changePermissions(session: TerminalSession, host: HostProfile) {
        let entries = permissionEntries
        let mode = permissionMode
        permissionEntries = []
        Task {
            do { try await model.sftp.changePermissions(entries, mode: mode, session: session, host: host, jumpHosts: jumpHosts) }
            catch { model.banner = error.localizedDescription }
        }
    }
    private func uploadPicker(session: TerminalSession, host: HostProfile) {
        let panel = NSOpenPanel(); panel.allowsMultipleSelection = true; panel.canChooseFiles = true; panel.canChooseDirectories = true
        guard panel.runModal() == .OK else { return }
        queueUploads(panel.urls, session: session, host: host)
    }
    private func queueUploads(_ urls: [URL], session: TerminalSession, host: HostProfile) {
        guard !urls.isEmpty else { return }
        let existing = Set(state.entries.map { $0.name.precomposedStringWithCanonicalMapping })
        let hasConflict = urls.contains { existing.contains($0.lastPathComponent.precomposedStringWithCanonicalMapping) }
        if hasConflict {
            pendingUploadURLs = urls
            showUploadConflict = true
        } else {
            model.sftp.enqueueUpload(urls: urls, session: session, host: host)
        }
    }
    private func download(_ entries: [RemoteFileEntry], session: TerminalSession, host: HostProfile) {
        guard !entries.isEmpty else { return }
        if entries.count == 1, let entry = entries.first, entry.kind != .directory {
            let panel = NSSavePanel(); panel.nameFieldStringValue = entry.name; panel.canCreateDirectories = true
            guard panel.runModal() == .OK, let destination = panel.url else { return }
            model.sftp.enqueueDownload(entry: entry, destination: destination, session: session, host: host)
        } else {
            let panel = NSOpenPanel(); panel.canChooseFiles = false; panel.canChooseDirectories = true; panel.canCreateDirectories = true
            guard panel.runModal() == .OK, let directory = panel.url else { return }
            let conflicts = entries.filter { FileManager.default.fileExists(atPath: directory.appending(path: $0.name).path) }
            guard conflicts.isEmpty else {
                model.banner = String(localized: "The destination already contains \(conflicts.count) selected item(s). Choose another folder.")
                return
            }
            model.sftp.enqueueDownloads(entries: entries, destinationDirectory: directory, session: session, host: host)
        }
    }
    private func contextEntries(for entry: RemoteFileEntry) -> [RemoteFileEntry] {
        selection.contains(entry.path) ? selectedEntries : [entry]
    }
    private func copyPaths(_ entries: [RemoteFileEntry]) {
        let value = entries.map(\.path).joined(separator: "\n")
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
    }
    private func symbolicModeToOctal(_ value: String) -> String {
        guard value.count >= 9 else { return "644" }
        let characters = Array(value.prefix(9))
        return stride(from: 0, to: 9, by: 3).map { index in
            let bits = characters[index..<(index + 3)]
            let number = (bits[bits.startIndex] == "r" ? 4 : 0) +
                (bits[bits.index(after: bits.startIndex)] == "w" ? 2 : 0) +
                (bits[bits.index(bits.startIndex, offsetBy: 2)] == "-" ? 0 : 1)
            return String(number)
        }.joined()
    }
    private func icon(_ kind: RemoteFileKind) -> String { switch kind { case .directory: "folder"; case .symbolicLink: "link"; case .file: "doc"; case .other: "questionmark.square" } }
    private func size(_ entry: RemoteFileEntry) -> String { entry.kind == .directory ? "Folder" : ByteCountFormatter.string(fromByteCount: entry.size, countStyle: .file) }
}
private struct SnippetsInspector: View {
    @Environment(AppModel.self) private var model
    @Environment(\.colorScheme) private var colorScheme
    @State private var pendingSnippet: Snippet?
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                Text("Command snippets").font(.headline)
                ForEach(model.archive.snippets) { snippet in
                    VStack(alignment: .leading, spacing: 7) {
                        HStack {
                            Text(snippet.name).font(.subheadline.weight(.medium))
                            Spacer()
                            Label(dangerLabel(snippet.danger), systemImage: dangerIcon(snippet.danger))
                                .font(.system(size: 8, weight: .bold)).foregroundStyle(dangerColor(snippet.danger))
                        }
                        Text(snippet.commandTemplate).font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary)
                        Button("Insert into terminal") { insert(snippet) }
                            .buttonStyle(.bordered).controlSize(.small)
                    }
                    .padding(10).frame(maxWidth: .infinity, alignment: .leading)
                    .sunShellSurface(.raised, radius: 7)
                }
            }.padding(14)
        }
        .sheet(item: $pendingSnippet) { SnippetInsertSheet(snippet: $0) }
    }

    private func insert(_ snippet: Snippet) {
        guard snippet.variables.isEmpty, let target = model.activeTab?.activePaneID else {
            pendingSnippet = snippet; return
        }
        do { try model.insertSnippet(snippet, values: [:], targetID: target) }
        catch { model.banner = error.localizedDescription }
    }
    private func dangerLabel(_ danger: SnippetDanger) -> String {
        switch danger { case .safe: String(localized: "SAFE"); case .caution: String(localized: "CAUTION"); case .destructive: String(localized: "DESTRUCTIVE") }
    }
    private func dangerColor(_ danger: SnippetDanger) -> Color {
        switch danger { case .safe: .green; case .caution: .orange; case .destructive: .red }
    }
    private func dangerIcon(_ danger: SnippetDanger) -> String {
        switch danger { case .safe: "checkmark.shield"; case .caution: "exclamationmark.triangle"; case .destructive: "trash" }
    }
}

private struct SnippetInsertSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let snippet: Snippet
    @State private var values: [String: String]
    @State private var targetID: UUID

    init(snippet: Snippet) {
        self.snippet = snippet
        _values = State(initialValue: Dictionary(uniqueKeysWithValues: snippet.variables.map { ($0.name, $0.defaultValue ?? "") }))
        _targetID = State(initialValue: UUID())
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Insert command snippet").font(.title3.weight(.semibold))
            Text(snippet.commandTemplate).font(.system(size: 12, design: .monospaced))
                .padding(10).frame(maxWidth: .infinity, alignment: .leading)
                .sunShellSurface(.field, radius: 7)
            Form {
                ForEach(snippet.variables, id: \.name) { variable in
                    TextField(variable.name, text: binding(for: variable.name))
                }
                Picker("Target terminal", selection: $targetID) {
                    ForEach(model.availableTerminalSessions) { session in
                        Text(session.title).tag(session.id)
                    }
                }
            }.formStyle(.grouped)
            Text("The command is inserted only. SunShell never executes a snippet automatically.")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                Button("Insert") { submit() }.buttonStyle(.borderedProminent)
                    .disabled(!model.availableTerminalSessions.contains { $0.id == targetID })
            }
        }
        .padding(20).frame(width: 480)
        .onAppear { if !model.availableTerminalSessions.contains(where: { $0.id == targetID }) { targetID = model.activeTab?.activePaneID ?? model.availableTerminalSessions.first?.id ?? targetID } }
    }

    private func binding(for name: String) -> Binding<String> {
        Binding(get: { values[name, default: ""] }, set: { values[name] = $0 })
    }
    private func submit() {
        do { try model.insertSnippet(snippet, values: values, targetID: targetID); dismiss() }
        catch { model.banner = error.localizedDescription }
    }
}
private struct NotesInspector: View {
    @Environment(AppModel.self) private var model
    let workspaceID: UUID
    let persistedText: String
    @State private var text: String
    @State private var lastCommittedText: String
    @State private var saveTask: Task<Void, Never>?

    init(workspaceID: UUID, persistedText: String) {
        self.workspaceID = workspaceID
        self.persistedText = persistedText
        _text = State(initialValue: persistedText)
        _lastCommittedText = State(initialValue: persistedText)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack { Label("Workspace notes", systemImage: "note.text").font(.headline); Spacer() }
                .padding(.horizontal, 14).frame(height: 42)
            Divider()
            TextEditor(text: $text)
                .font(.system(size: 13, design: .monospaced))
                .scrollContentBackground(.hidden).padding(9)
                .onChange(of: text) { _, value in scheduleSave(value) }
        }
        .frame(maxHeight: .infinity)
        .onChange(of: persistedText) { _, value in
            guard text == lastCommittedText else { return }
            lastCommittedText = value
            text = value
        }
        .onDisappear { commitPendingText() }
    }

    private func scheduleSave(_ value: String) {
        guard value != lastCommittedText else { return }
        saveTask?.cancel()
        saveTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled else { return }
            model.updateNotes(value, workspaceID: workspaceID)
            lastCommittedText = value
            saveTask = nil
        }
    }

    private func commitPendingText() {
        saveTask?.cancel()
        saveTask = nil
        guard text != lastCommittedText else { return }
        model.updateNotes(text, workspaceID: workspaceID)
        lastCommittedText = text
    }
}
private struct ConnectionInspector: View {
    @Environment(AppModel.self) private var model
    @State private var editingForward: PortForward?
    @State private var exposedForward: PortForward?
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 9) {
                    Text("Session").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    Divider()
                    VStack(spacing: 8) {
                        LabeledContent("State", value: stateText)
                        LabeledContent("Transport", value: transportText)
                        LabeledContent("Directory", value: model.activeSession?.directoryIntent ?? "~")
                        if let info = connectionInfo, sshSession != nil {
                            LabeledContent("Route", value: info.route)
                            if let date = info.lastConnectedAt {
                                LabeledContent("Last connected", value: date.formatted(date: .omitted, time: .standard))
                            }
                            if info.reconnectAttempt > 0 {
                                LabeledContent("Retry", value: "\(info.reconnectAttempt) / 5")
                            }
                            if let reason = info.lastDisconnectReason {
                                LabeledContent("Last disconnect") {
                                    Text(reason).multilineTextAlignment(.trailing).lineLimit(3)
                                }
                            }
                        }
                    }
                    .font(.caption).frame(maxWidth: .infinity)
                }
                if let session = sshSession {
                    forwardsSection(session: session)
                    if session.state == .disconnected {
                        Button("Reconnect") { model.reconnectActive() }.buttonStyle(.borderedProminent)
                    } else {
                        Button("Disconnect", role: .destructive) { model.disconnectActive() }
                    }
                }
            }.padding(12)
        }
        .sheet(item: $editingForward) { forward in
            PortForwardEditor(forward: forward).environment(model)
        }
        .confirmationDialog("Expose this port beyond this Mac?", isPresented: Binding(
            get: { exposedForward != nil }, set: { if !$0 { exposedForward = nil } }
        ), titleVisibility: .visible) {
            Button("Start anyway") {
                if let id = exposedForward?.id { model.startPortForward(id) }
                exposedForward = nil
            }
            Button("Cancel", role: .cancel) { exposedForward = nil }
        } message: {
            Text("A non-loopback bind address may expose this service to other devices. Remote forwards also depend on the server's GatewayPorts policy.")
        }
    }

    private var sshSession: TerminalSession? {
        guard let session = model.activeSession, case .ssh = session.kind else { return nil }
        return session
    }
    private var connectionInfo: TerminalConnectionInfo? {
        guard let id = model.activeSession?.id else { return nil }
        return model.runtimes.connectionInfo(for: id)
    }

    private func forwardsSection(session: TerminalSession) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Label("Port forwards", systemImage: "point.3.connected.trianglepath.dotted")
                    .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                Spacer()
                Button { editingForward = newForward(sessionID: session.id) } label: { Image(systemName: "plus") }
                    .buttonStyle(.plain).help("New port forward")
            }
            Divider()
            let sessionForwards = model.portForwards(for: session.id)
            VStack(spacing: 9) {
                if sessionForwards.isEmpty {
                    Text("No port forwards").font(.caption).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity).padding(.vertical, 10)
                }
                ForEach(sessionForwards) { forward in
                    forwardRow(forward)
                    if forward.id != sessionForwards.last?.id { Divider().opacity(0.3) }
                }
            }.frame(maxWidth: .infinity)
        }
    }

    private func forwardRow(_ forward: PortForward) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Image(systemName: forwardIcon(forward.kind)).foregroundStyle(forwardColor(forward.id))
                VStack(alignment: .leading, spacing: 2) {
                    Text(forward.name).font(.caption.weight(.semibold)).lineLimit(1)
                    Text(endpoint(forward)).font(.system(size: 9, design: .monospaced))
                        .foregroundStyle(.secondary).lineLimit(2)
                }
                Spacer()
                forwardAction(forward)
            }
            TimelineView(.periodic(from: .now, by: 1)) { context in
                Text(status(forward.id, now: context.date)).font(.caption2).foregroundStyle(.secondary)
            }
            if case .failed(let error) = model.forwards.state(for: forward.id) {
                Text(error).font(.caption2).foregroundStyle(.red).lineLimit(3)
            }
        }
        .contextMenu {
            Button("Edit") { editingForward = forward }
            Button("Duplicate") { model.duplicatePortForward(forward) }
            Divider()
            Button("Delete", role: .destructive) { model.deletePortForward(forward.id) }
        }
    }

    @ViewBuilder private func forwardAction(_ forward: PortForward) -> some View {
        switch model.forwards.state(for: forward.id) {
        case .starting:
            ProgressView().controlSize(.small)
            Button("Stop") { model.stopPortForward(forward.id) }.controlSize(.mini)
        case .running:
            Button("Stop") { model.stopPortForward(forward.id) }.controlSize(.mini)
        case .stopped, .failed:
            Button("Start") { requestStart(forward) }.controlSize(.mini)
                .disabled(model.activeSession?.state == .disconnected)
        }
    }

    private func requestStart(_ forward: PortForward) {
        if OpenSSHForwardInvocation.isLoopback(forward.bindAddress) { model.startPortForward(forward.id) }
        else { exposedForward = forward }
    }

    private func newForward(sessionID: UUID) -> PortForward {
        PortForward(name: String(localized: "New local forward"), sessionID: sessionID, kind: .local,
                    bindPort: 8080, targetHost: "127.0.0.1", targetPort: 80)
    }

    private func endpoint(_ forward: PortForward) -> String {
        let listen = "\(forward.bindAddress):\(forward.bindPort)"
        guard forward.kind != .dynamic else { return "SOCKS  \(listen)" }
        return "\(listen)  →  \(forward.targetHost ?? "?"):\(forward.targetPort.map(String.init) ?? "?")"
    }

    private func status(_ id: UUID, now: Date) -> String {
        switch model.forwards.state(for: id) {
        case .stopped: String(localized: "Stopped")
        case .starting: String(localized: "Starting…")
        case .failed: String(localized: "Failed")
        case .running(let since):
            String(localized: "Listening · \(duration(now.timeIntervalSince(since)))")
        }
    }

    private func duration(_ interval: TimeInterval) -> String {
        let seconds = max(0, Int(interval)); let hours = seconds / 3600; let minutes = seconds % 3600 / 60
        return hours > 0 ? String(format: "%d:%02d:%02d", hours, minutes, seconds % 60)
            : String(format: "%02d:%02d", minutes, seconds % 60)
    }

    private func forwardIcon(_ kind: ForwardKind) -> String {
        switch kind { case .local: "arrow.right"; case .remote: "arrow.left"; case .dynamic: "network" }
    }
    private func forwardColor(_ id: UUID) -> Color {
        switch model.forwards.state(for: id) {
        case .running: .green; case .starting: .orange; case .failed: .red; case .stopped: .secondary
        }
    }
    private var stateText: String {
        guard let id = model.activeTab?.activePaneID else { return "Idle" }
        return switch model.runtimes.state(for: id) {
        case .running: "Connected"
        case .awaitingCredential: "Waiting for credential"
        case .awaitingHostTrust: "Waiting for host-key approval"
        case .connecting(let stage): stage
        case .reconnecting(let attempt, _): "Reconnecting (\(attempt))"
        case .stalled: "Startup stalled"
        case .exited: "Exited"
        case .blocked: "Blocked"
        case .failed: "Failed"
        case .idle: "Idle"
        }
    }
    private var transportText: String {
        guard let session = model.activeSession else { return String(localized: "None") }
        if session.kind == .local { return "Local PTY" }
        return model.runtimes.selection(for: session.id)?.engine == .citadel ? "Citadel" : "OpenSSH"
    }
}

private struct PortForwardEditor: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var draft: PortForward

    init(forward: PortForward) { _draft = State(initialValue: forward) }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Port forward").font(.title3.weight(.semibold))
            Form {
                TextField("Name", text: $draft.name)
                Picker("Type", selection: $draft.kind) {
                    Text("Local").tag(ForwardKind.local)
                    Text("Remote").tag(ForwardKind.remote)
                    Text("Dynamic SOCKS").tag(ForwardKind.dynamic)
                }
                TextField("Bind address", text: $draft.bindAddress)
                TextField("Bind port", value: $draft.bindPort, format: .number)
                if draft.kind != .dynamic {
                    TextField("Target host", text: Binding(get: { draft.targetHost ?? "" }, set: { draft.targetHost = $0 }))
                    TextField("Target port", value: Binding(get: { draft.targetPort ?? 0 }, set: { draft.targetPort = $0 }), format: .number)
                }
                if !OpenSSHForwardInvocation.isLoopback(draft.bindAddress) {
                    Text("Non-loopback addresses may expose the forwarded service to other devices.")
                        .font(.caption).foregroundStyle(.orange)
                }
                if draft.kind == .remote {
                    Text("Remote exposure is controlled by the SSH server's GatewayPorts policy.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }.formStyle(.grouped)
            HStack {
                Spacer(); Button("Cancel", role: .cancel) { dismiss() }
                Button("Save") { save() }.buttonStyle(.borderedProminent)
            }
        }.padding(20).frame(width: 470)
    }

    private func save() {
        do {
            if draft.kind == .dynamic { draft.targetHost = nil; draft.targetPort = nil }
            try model.savePortForward(draft); dismiss()
        } catch { model.banner = error.localizedDescription }
    }
}

struct SettingsView: View {
    @Environment(\.sunShellTheme) private var theme
    @Environment(AppModel.self) private var model
    @Environment(AppearanceController.self) private var appearance
    @Environment(\.colorScheme) private var colorScheme
    @AppStorage("terminalFontName") private var fontName = TerminalAppearance.defaultFontName
    @AppStorage("terminalFontSize") private var fontSize = 13.0
    @AppStorage("useMetal") private var useMetal = true
    @AppStorage("terminalAudibleBell") private var terminalAudibleBell = true
    @AppStorage("pasteWarningEnabled") private var pasteWarningEnabled = true
    @AppStorage("defaultShell") private var defaultShell = ""
    @AppStorage("defaultRestorePolicy") private var restorePolicy = RestorePolicy.always.rawValue
    @AppStorage("interfaceLanguage") private var interfaceLanguage = "system"
    @AppStorage("autoReconnectSSH") private var autoReconnectSSH = true
    @State private var showingCustomThemeEditor = false
    @State private var selectingBackgroundImage = false
    @State private var backgroundImageError: String?
    var body: some View {
        TabView {
            settingsPage("General", subtitle: "Workspace and interface behavior") { generalSettings }
                .tabItem { Label("General", systemImage: "gearshape") }
            settingsPage("Terminal", subtitle: "Appearance, renderer and shell") { terminalSettings }
                .tabItem { Label("Terminal", systemImage: "terminal") }
            settingsPage("Connections", subtitle: "SSH reliability and reconnect behavior") { connectionSettings }
                .tabItem { Label("Connections", systemImage: "network") }
            settingsPage("Recordings", subtitle: "Output-only recording storage") { recordingSettings }
                .tabItem { Label("Recordings", systemImage: "record.circle") }
            settingsPage("AI", subtitle: "Providers, models and explicit context sharing") { AISettingsView() }
                .tabItem { Label("AI", systemImage: "sparkles") }
            settingsPage("Privacy", subtitle: "Local data and credential protection") { privacySettings }
                .tabItem { Label("Privacy", systemImage: "lock.shield") }
        }
        .frame(width: 640, height: 520)
        .tint(theme.accent(for: colorScheme))
        .onAppear {
            if NSFont(name: fontName, size: fontSize) == nil {
                if NSFontManager.shared.availableFontFamilies.contains(fontName) == false {
                    fontName = TerminalAppearance.defaultFontName
                }
            }
        }
        .onChange(of: fontName) { _, _ in
            model.applyTerminalAppearance(isDark: colorScheme == .dark)
        }
        .onChange(of: fontSize) { _, _ in
            model.applyTerminalAppearance(isDark: colorScheme == .dark)
        }
        .sheet(isPresented: $showingCustomThemeEditor) {
            CustomThemeEditorView(configuration: appearance.customThemeConfiguration) { configuration in
                appearance.setCustomTheme(configuration)
            }
            .environment(\.sunShellTheme, appearance.theme)
        }
        .fileImporter(
            isPresented: $selectingBackgroundImage,
            allowedContentTypes: [.image],
            allowsMultipleSelection: false
        ) { result in
            do {
                guard let url = try result.get().first else { return }
                try appearance.setBackgroundImage(url)
                backgroundImageError = nil
            } catch {
                backgroundImageError = error.localizedDescription
            }
        }
    }

    private var generalSettings: some View {
        Form {
            Section("Appearance") {
                Picker("Appearance mode", selection: Binding(
                    get: { appearance.mode }, set: { appearance.mode = $0 }
                )) {
                    Text("Follow system").tag(AppAppearanceMode.system)
                    Text("Light").tag(AppAppearanceMode.light)
                    Text("Dark").tag(AppAppearanceMode.dark)
                }
                .pickerStyle(.segmented)

                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 9) {
                    ForEach(appearance.themeDefinitions) { definition in
                        ThemePickerCard(
                            definition: definition,
                            selected: appearance.themeID == definition.id,
                            action: { appearance.selectTheme(definition.id) }
                        )
                    }
                }
                .padding(.vertical, 3)

                HStack {
                    Button("Customize theme…") { showingCustomThemeEditor = true }
                    Spacer()
                    if appearance.themeID == .custom {
                        Label("Custom theme selected", systemImage: "checkmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(theme.accent(for: colorScheme))
                    }
                }

                HStack {
                    ColorPicker("Accent color", selection: accentColorBinding, supportsOpacity: false)
                    if appearance.customAccentHex != nil {
                        Button("Reset accent") { appearance.resetCustomAccent() }
                            .buttonStyle(.link)
                    }
                }
                Text("The accent is adjusted automatically for readable contrast in light and dark appearances.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Workspace") {
                Picker("Restore sessions", selection: $restorePolicy) {
                    Text("Always").tag(RestorePolicy.always.rawValue)
                    Text("Ask").tag(RestorePolicy.ask.rawValue)
                    Text("Never").tag(RestorePolicy.never.rawValue)
                }.pickerStyle(.segmented)
            }
            Section("Language") {
                Picker("Interface language", selection: $interfaceLanguage) {
                    Text("Follow system").tag("system")
                    Text("English").tag("en")
                    Text("Simplified Chinese").tag("zh-Hans")
                }.pickerStyle(.segmented)
            }
        }.formStyle(.grouped).scrollContentBackground(.hidden)
    }

    private var terminalSettings: some View {
        Form {
            Section("Appearance & Terminal") {
                Text("Terminal background, foreground, cursor and ANSI colors follow the selected SunShell theme.")
                    .font(.caption).foregroundStyle(.secondary)
                TextField("Font", text: $fontName)
                HStack {
                    Slider(value: $fontSize, in: 9...24, step: 1) { Text("Font size") }
                    Text("\(Int(fontSize)) pt").monospacedDigit().foregroundStyle(.secondary)
                        .frame(width: 42, alignment: .trailing)
                }
                HStack {
                    Slider(value: backgroundOpacityBinding,
                           in: AppearanceController.minimumBackgroundOpacity...1,
                           step: 0.05) {
                        Text("Terminal background opacity")
                    }
                    Text(appearance.backgroundOpacity, format: .percent.precision(.fractionLength(0)))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .frame(width: 48, alignment: .trailing)
                }
                HStack {
                    Slider(value: backgroundBlurBinding, in: 0...1, step: 0.05) {
                        Text("Background blur")
                    }
                    Text(appearance.backgroundBlur, format: .percent.precision(.fractionLength(0)))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .frame(width: 48, alignment: .trailing)
                }
                Text("Blurs whatever is visible behind the translucent terminal background, which can make low-opacity text easier to read.")
                    .font(.caption).foregroundStyle(.secondary)
                LabeledContent("Background image") {
                    HStack {
                        if let path = appearance.backgroundImagePath {
                            Text(URL(fileURLWithPath: path).lastPathComponent)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .foregroundStyle(.secondary)
                            Button("Change…") { selectingBackgroundImage = true }
                            Button("Remove", role: .destructive) {
                                appearance.removeBackgroundImage()
                                backgroundImageError = nil
                            }
                        } else {
                            Button("Choose…") { selectingBackgroundImage = true }
                        }
                    }
                }
                if appearance.backgroundImagePath != nil {
                    HStack {
                        Slider(value: backgroundImageOpacityBinding, in: 0.1...1, step: 0.05) {
                            Text("Image opacity")
                        }
                        Text(
                            appearance.backgroundImageOpacity,
                            format: .percent.precision(.fractionLength(0))
                        )
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .frame(width: 48, alignment: .trailing)
                    }
                    Picker("Image scaling", selection: backgroundImageModeBinding) {
                        Text("Fill").tag(TerminalBackgroundImageMode.fill)
                        Text("Fit").tag(TerminalBackgroundImageMode.fit)
                        Text("Stretch").tag(TerminalBackgroundImageMode.stretch)
                    }
                    .pickerStyle(.segmented)
                    Text("Terminal background opacity is layered over the image; terminal text remains fully opaque.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if let backgroundImageError {
                    Text(backgroundImageError)
                        .font(.caption)
                        .foregroundStyle(.red)
                }
                Text("liuxun@sunshell ~ % ssh production")
                    .font(Font(TerminalAppearance.font(name: fontName, size: fontSize)))
                    .foregroundStyle(terminalPreviewForeground)
                    .padding(11).frame(maxWidth: .infinity, alignment: .leading)
                    .background {
                        TerminalCanvasBackgroundView(
                            color: terminalPreviewBackground,
                            imagePath: appearance.backgroundImagePath,
                            imageOpacity: appearance.backgroundImageOpacity,
                            imageMode: appearance.backgroundImageMode,
                            blur: TerminalAppearance.effectiveBackgroundBlur(appearance.backgroundBlur)
                        )
                        .clipShape(RoundedRectangle(cornerRadius: 7))
                    }
                VStack(alignment: .leading, spacing: 5) {
                    Text("ANSI palette").font(.caption).foregroundStyle(.secondary)
                    HStack(spacing: 3) {
                        ForEach(Array(terminalPreviewTheme.palette.prefix(16).enumerated()), id: \.offset) { _, value in
                            Color(nsColor: NSColor(terminalHex: value) ?? .systemPink)
                                .frame(maxWidth: .infinity)
                        }
                    }
                    .frame(height: 14)
                    .clipShape(RoundedRectangle(cornerRadius: 3))
                }
                Toggle("Use Metal rendering", isOn: $useMetal).disabled(!MetalRuntimeSupport.isAvailable)
                if !MetalRuntimeSupport.isAvailable {
                    Text("Metal shader library is unavailable; using CoreGraphics rendering.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                TextField("Default shell", text: $defaultShell,
                          prompt: Text(ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"))
            }
            Section("Behavior") {
                Toggle("Audible bell", isOn: $terminalAudibleBell)
                Toggle("Warn before multi-line paste", isOn: $pasteWarningEnabled)
                Text("Non-web links printed by a terminal always ask before opening their handler.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }.formStyle(.grouped).scrollContentBackground(.hidden)
    }

    private var connectionSettings: some View {
        Form {
            Section("Reliability") {
                Toggle("Automatically reconnect SSH sessions", isOn: $autoReconnectSSH)
                Text("Unexpected network and transport failures retry after 1, 2, 4, 8 and 15 seconds. Authentication, host-key, proxy and configuration failures never retry automatically.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }.formStyle(.grouped).scrollContentBackground(.hidden)
    }

    private var recordingSettings: some View {
        Form {
            Section("Storage") {
                LabeledContent("Folder") {
                    HStack {
                        Text(model.recordings.directory.path).lineLimit(1).truncationMode(.middle)
                            .foregroundStyle(.secondary)
                        Button("Choose…") { model.chooseRecordingDirectory() }
                    }
                }
                Text("Recordings are explicit, output-only asciinema .cast files. Keystrokes and credentials are never captured as input events.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }.formStyle(.grouped).scrollContentBackground(.hidden)
    }

    private var privacySettings: some View {
        Form {
            Section("Local data") {
                Label("Terminal contents are saved only during an explicit recording. Credentials are encrypted in SunShell's local vault.",
                      systemImage: "lock.shield")
                Text("Workspace data, connection profiles and recordings stay on this Mac. Workspace exports never include credential values.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }.formStyle(.grouped).scrollContentBackground(.hidden)
    }

    private func settingsPage<Content: View>(_ title: LocalizedStringKey, subtitle: LocalizedStringKey,
                                             @ViewBuilder content: () -> Content) -> some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.title2.weight(.semibold))
                Text(subtitle).font(.caption).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 20).padding(.vertical, 15)
            Rectangle().fill(theme.separator(for: colorScheme)).frame(height: 0.5)
            content().background(theme.canvasBackground(for: colorScheme))
        }
    }

    private var accentColorBinding: Binding<Color> {
        Binding(
            get: {
                let fallback = theme.definition.interfacePalette(for: colorScheme).accent
                return Color(nsColor: NSColor(terminalHex: appearance.customAccentHex ?? fallback) ?? .controlAccentColor)
            },
            set: { appearance.setCustomAccent(NSColor($0)) }
        )
    }

    private var backgroundOpacityBinding: Binding<Double> {
        Binding(
            get: { appearance.backgroundOpacity },
            set: { appearance.setBackgroundOpacity($0) }
        )
    }

    private var backgroundBlurBinding: Binding<Double> {
        Binding(
            get: { appearance.backgroundBlur },
            set: { appearance.setBackgroundBlur($0) }
        )
    }

    private var backgroundImageOpacityBinding: Binding<Double> {
        Binding(
            get: { appearance.backgroundImageOpacity },
            set: { appearance.setBackgroundImageOpacity($0) }
        )
    }

    private var backgroundImageModeBinding: Binding<TerminalBackgroundImageMode> {
        Binding(
            get: { appearance.backgroundImageMode },
            set: { appearance.setBackgroundImageMode($0) }
        )
    }

    private var terminalPreviewTheme: TerminalTheme {
        colorScheme == .dark
            ? model.terminalAppearanceProfile.darkTheme
            : model.terminalAppearanceProfile.lightTheme
    }

    private var terminalPreviewForeground: Color {
        Color(nsColor: NSColor(terminalHex: terminalPreviewTheme.foreground) ?? .textColor)
    }

    private var terminalPreviewBackground: Color {
        Color(nsColor: NSColor(terminalHex: terminalPreviewTheme.background) ?? .black)
            .opacity(TerminalAppearance.effectiveBackgroundOpacity(appearance.backgroundOpacity))
    }
}

private struct ThemePickerCard: View {
    @Environment(\.sunShellTheme) private var currentTheme
    @Environment(\.colorScheme) private var colorScheme
    let definition: AppThemeDefinition
    let selected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 7) {
                HStack(spacing: 6) {
                    Text(LocalizedStringKey(definition.nameKey))
                        .font(.system(size: 11, weight: .semibold))
                    Spacer()
                    if selected {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(currentTheme.accent(for: colorScheme))
                    }
                }
                HStack(spacing: 5) {
                    palettePreview(definition.light, terminal: definition.terminalLight)
                    palettePreview(definition.dark, terminal: definition.terminalDark)
                }
            }
            .padding(9)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                selected ? currentTheme.selectionFill(for: colorScheme) : currentTheme.fieldFill(for: colorScheme),
                in: RoundedRectangle(cornerRadius: 7)
            )
            .overlay {
                RoundedRectangle(cornerRadius: 7)
                    .stroke(
                        selected ? currentTheme.accent(for: colorScheme) : currentTheme.separator(for: colorScheme),
                        lineWidth: selected ? 1.5 : 0.5
                    )
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(LocalizedStringKey(definition.nameKey)))
        .accessibilityValue(Text(selected ? "Selected" : "Not selected"))
    }

    private func palettePreview(_ palette: InterfacePalette,
                                terminal: TerminalPaletteSpecification) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                color(palette.sidebar).frame(width: 18)
                color(palette.canvas)
                    .overlay(alignment: .center) {
                        RoundedRectangle(cornerRadius: 2).fill(color(palette.raised))
                            .frame(width: 25, height: 9)
                    }
            }
            .frame(height: 20)
            HStack(spacing: 2) {
                ForEach(Array(terminal.anchors.enumerated()), id: \.offset) { _, value in
                    color(value)
                }
            }
            .padding(3)
            .frame(height: 12)
            .background(color(terminal.background))
        }
        .clipShape(RoundedRectangle(cornerRadius: 4))
        .overlay(RoundedRectangle(cornerRadius: 4).stroke(color(palette.separator), lineWidth: 0.5))
    }

    private func color(_ value: String) -> Color {
        Color(nsColor: NSColor(terminalHex: value) ?? .systemPink)
    }
}

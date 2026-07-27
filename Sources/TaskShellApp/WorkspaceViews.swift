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
                            imageMode: appearance.backgroundImageMode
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
    @State private var image: NSImage?

    var body: some View {
        ZStack {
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

/// One fixed-strength backdrop for the entire terminal window. It is a sibling
/// beneath every terminal surface rather than an ancestor of terminal glyphs,
/// so the compositor never applies effect opacity or vibrancy to text.
struct TerminalWindowBackdropView: View {
    let enabled: Bool
    let backgroundOpacity: Double
    @State private var accessibilityGeneration = false

    var body: some View {
        TerminalWindowBackdropRepresentable(
            enabled: effectiveEnabled
        )
        .onReceive(
            NotificationCenter.default.publisher(
                for: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification
            )
        ) { _ in
            accessibilityGeneration.toggle()
        }
    }

    private var effectiveEnabled: Bool {
        _ = accessibilityGeneration
        return TerminalAppearance.effectiveBackgroundBlurEnabled(
            enabled,
            backgroundOpacity: backgroundOpacity
        )
    }
}

private struct TerminalWindowBackdropRepresentable: NSViewRepresentable {
    let enabled: Bool

    func makeNSView(context: Context) -> TerminalWindowBackdropHostView {
        let view = TerminalWindowBackdropHostView(frame: .zero)
        view.setEnabled(enabled)
        return view
    }

    func updateNSView(_ nsView: TerminalWindowBackdropHostView, context: Context) {
        nsView.setEnabled(enabled)
    }
}

final class TerminalWindowBackdropHostView: NSView {
    private var effectView: NSView?

    override var isOpaque: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func layout() {
        super.layout()
        if effectView?.frame != bounds {
            effectView?.frame = bounds
        }
    }

    func setEnabled(_ enabled: Bool) {
        guard enabled != (effectView != nil) else { return }
        effectView?.removeFromSuperview()
        effectView = nil
        guard enabled else { return }

        let effect: NSView
        if #available(macOS 26.0, *) {
            let glass = NSGlassEffectView()
            glass.style = .regular
            glass.cornerRadius = 0
            glass.tintColor = .clear
            glass.contentView = NSView(frame: bounds)
            effect = glass
        } else {
            let visualEffect = NSVisualEffectView()
            visualEffect.blendingMode = .behindWindow
            visualEffect.material = .underWindowBackground
            visualEffect.state = .active
            visualEffect.isEmphasized = false
            effect = visualEffect
        }
        effect.alphaValue = 1
        effect.frame = bounds
        effect.autoresizingMask = [.width, .height]
        addSubview(effect)
        effectView = effect
    }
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
    @Environment(AppModel.self) private var model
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
    @State private var resizeToken: TerminalInteractiveResizeCoordinator.Token?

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
        .onDisappear { finishInteractiveResize() }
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
                if dragStart == nil {
                    dragStart = ratio
                    resizeToken = model.runtimes.interactiveResizeCoordinator.begin()
                }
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
                finishInteractiveResize()
                if let finalRatio, abs(finalRatio - ratio) > 0.000_1 {
                    onRatioChanged(finalRatio)
                }
            })
    }

    private func finishInteractiveResize() {
        guard let resizeToken else { return }
        self.resizeToken = nil
        model.runtimes.interactiveResizeCoordinator.end(resizeToken)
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

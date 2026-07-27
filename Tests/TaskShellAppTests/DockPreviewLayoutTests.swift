import CoreGraphics
import Foundation
import Testing
@testable import TaskShellApp
import TaskShellCore

@Test func dockPreviewAndTargetFillTheHoveredPaneWithoutOverlap() {
    let size = CGSize(width: 800, height: 600)

    for edge in TabDockEdge.allCases {
        let preview = DockPreviewLayout.previewRect(in: size, edge: edge)
        let target = DockPreviewLayout.targetRect(in: size, edge: edge)

        let intersection = preview.intersection(target)
        #expect(intersection.width == 0 || intersection.height == 0)
        #expect(preview.width * preview.height + target.width * target.height == size.width * size.height)
        #expect(preview.minX >= 0 && preview.minY >= 0)
        #expect(preview.maxX <= size.width && preview.maxY <= size.height)
    }
}

@Test func dockPreviewKeepsTheExistingPaneOnTheOppositeSide() {
    let size = CGSize(width: 800, height: 600)

    #expect(DockPreviewLayout.targetRect(in: size, edge: .left) == CGRect(x: 400, y: 0, width: 400, height: 600))
    #expect(DockPreviewLayout.targetRect(in: size, edge: .right) == CGRect(x: 0, y: 0, width: 400, height: 600))
    #expect(DockPreviewLayout.targetRect(in: size, edge: .top) == CGRect(x: 0, y: 300, width: 800, height: 300))
    #expect(DockPreviewLayout.targetRect(in: size, edge: .bottom) == CGRect(x: 0, y: 0, width: 800, height: 300))
    #expect(DockPreviewLayout.targetRect(in: size, edge: nil) == CGRect(origin: .zero, size: size))
}

@Test func dockPreviewSelectsTheNearestActiveEdgeContinuously() {
    let size = CGSize(width: 800, height: 600)

    #expect(DockPreviewLayout.edge(at: CGPoint(x: 10, y: 300), in: size) == .left)
    #expect(DockPreviewLayout.edge(at: CGPoint(x: 790, y: 300), in: size) == .right)
    #expect(DockPreviewLayout.edge(at: CGPoint(x: 400, y: 10), in: size) == .top)
    #expect(DockPreviewLayout.edge(at: CGPoint(x: 400, y: 590), in: size) == .bottom)
    #expect(DockPreviewLayout.edge(at: CGPoint(x: 5, y: 5), in: size) == .left)
}

@Test func dockPreviewZonesCoverTheEntirePaneAsHalves() {
    let size = CGSize(width: 800, height: 600)

    // Anywhere in a half — not just near the edge — triggers that split.
    #expect(DockPreviewLayout.edge(at: CGPoint(x: 250, y: 300), in: size) == .left)
    #expect(DockPreviewLayout.edge(at: CGPoint(x: 550, y: 300), in: size) == .right)
    #expect(DockPreviewLayout.edge(at: CGPoint(x: 400, y: 180), in: size) == .top)
    #expect(DockPreviewLayout.edge(at: CGPoint(x: 400, y: 420), in: size) == .bottom)
    // No dead zone: even the exact center resolves to an edge.
    #expect(DockPreviewLayout.edge(at: CGPoint(x: 400, y: 300), in: size) != nil)
}

@Test func dockPreviewKeepsItsCurrentEdgeNearCornerBoundaries() {
    let size = CGSize(width: 800, height: 600)
    let location = CGPoint(x: 20, y: 15)

    #expect(DockPreviewLayout.edge(at: location, in: size) == .left)
    #expect(DockPreviewLayout.edge(at: location, in: size, preferred: .top) == .top)
}

@Test func terminalSplitLayoutReservesThePaneGapBeforeApplyingItsRatio() {
    let total: CGFloat = 808

    #expect(TerminalSplitLayout.availableLength(total: total) == 800)
    #expect(TerminalSplitLayout.primaryLength(
        total: total,
        desiredRatio: 0.5,
        minimumLength: 120
    ) == 400)
    #expect(LayoutMetrics.terminalPaneSpacing >= 8)
    #expect(LayoutMetrics.terminalSplitRuleThickness == 1)
}

@Test func terminalSplitLayoutClampsBothPanesWithoutLosingTheGap() {
    let total: CGFloat = 1_008
    let minimumRatio = TerminalSplitLayout.safeRatio(
        total: total,
        desiredRatio: 0,
        minimumLength: 120
    )
    let maximumRatio = TerminalSplitLayout.safeRatio(
        total: total,
        desiredRatio: 1,
        minimumLength: 120
    )

    #expect(abs(minimumRatio - 0.12) < 0.000_1)
    #expect(abs(maximumRatio - 0.88) < 0.000_1)
    #expect(TerminalSplitLayout.availableLength(total: 4) == 1)
}

@Test func draggingTheVisibleSinglePaneChoosesItsNextTabForLiveDocking() throws {
    let first = WorkspaceTab(title: "first")
    let second = WorkspaceTab(title: "second")
    let third = WorkspaceTab(title: "third")
    let workspace = Workspace(name: "Live dock", tabs: [first, second, third], activeTabID: first.id)

    #expect(DockDragTargetResolver.adjacentTabID(in: workspace, excluding: first.id) == second.id)
    #expect(DockDragTargetResolver.adjacentTabID(in: workspace, excluding: second.id) == third.id)
    #expect(DockDragTargetResolver.adjacentTabID(in: workspace, excluding: third.id) == second.id)
}

@Test func draggingTheOnlyTabDoesNotInventADockTarget() {
    let only = WorkspaceTab(title: "only")
    let workspace = Workspace(name: "Single", tabs: [only], activeTabID: only.id)

    #expect(DockDragTargetResolver.adjacentTabID(in: workspace, excluding: only.id) == nil)
}

@MainActor
@Test func resolveDockDropDoesNotSwitchActiveTabWhileDraggingIt() {
    let first = WorkspaceTab(title: "first")
    let second = WorkspaceTab(title: "second")
    let workspace = Workspace(name: "Stable dock", tabs: [first, second], activeTabID: first.id)
    let model = AppModel()
    model.archive = WorkspaceArchive(workspaces: [workspace])
    model.selectedWorkspaceID = workspace.id
    model.beginTabDrag(first.id)

    let resolution = model.resolveDockDrop(hoveredPaneID: first.activePaneID)
    #expect(resolution?.previewPaneID == first.activePaneID)
    #expect(resolution?.targetTabID == second.id)
    #expect(resolution?.targetPaneID == second.activePaneID)
    #expect(model.selectedWorkspace?.activeTabID == first.id)

    model.cancelDrag()
}

@MainActor
@Test func dockDraggedTabOntoAdjacentWithoutPreselectingTarget() throws {
    let first = WorkspaceTab(title: "first")
    let second = WorkspaceTab(title: "second")
    let workspace = Workspace(name: "Drop dock", tabs: [first, second], activeTabID: first.id)
    let model = AppModel()
    model.archive = WorkspaceArchive(workspaces: [workspace])
    model.selectedWorkspaceID = workspace.id
    model.beginTabDrag(first.id)

    let resolution = try #require(model.resolveDockDrop(hoveredPaneID: first.activePaneID))
    let ok = model.dockDraggedItem(.right, onto: resolution.targetTabID, adjacentTo: resolution.targetPaneID)
    #expect(ok)
    #expect(model.selectedWorkspace?.tabs.count == 1)
    #expect(model.selectedWorkspace?.activeTabID == second.id)
    #expect(model.selectedWorkspace?.activeTab?.paneTree.terminalIDs.count == 2)
    #expect(model.interaction.draggedTabID == nil)
}

@MainActor
@Test func resolveDockDropRejectsDroppingAPaneOntoItself() {
    let left = TerminalSession(title: "left")
    let right = TerminalSession(title: "right")
    let tree = PaneNode.split(id: UUID(), axis: .horizontal, ratio: 0.5,
                              first: .terminal(left), second: .terminal(right))
    let tab = WorkspaceTab(title: "split", paneTree: tree, activePaneID: left.id)
    let workspace = Workspace(name: "Pane dock", tabs: [tab], activeTabID: tab.id)
    let model = AppModel()
    model.archive = WorkspaceArchive(workspaces: [workspace])
    model.selectedWorkspaceID = workspace.id
    model.beginPaneDrag(left.id)

    #expect(model.resolveDockDrop(hoveredPaneID: left.id) == nil)
    let ontoRight = model.resolveDockDrop(hoveredPaneID: right.id)
    #expect(ontoRight?.targetPaneID == right.id)
    #expect(ontoRight?.previewPaneID == right.id)

    model.cancelDrag()
}

@MainActor
@Test func rightSidebarToggleHidesReopensAndLeavesFocusMode() {
    let workspace = Workspace(name: "Sidebar", inspectorVisible: true)
    let model = AppModel()
    model.archive = WorkspaceArchive(workspaces: [workspace])
    model.selectedWorkspaceID = workspace.id

    model.toggleInspector()
    #expect(model.selectedWorkspace?.inspectorVisible == false)

    model.toggleInspector()
    #expect(model.selectedWorkspace?.inspectorVisible == true)

    model.focusMode = true
    model.toggleInspector()
    #expect(model.focusMode == false)
    #expect(model.selectedWorkspace?.inspectorVisible == true)
}

@MainActor
@Test func leftSidebarToggleIsIndependentAndLeavesFocusModeVisible() {
    let defaults = UserDefaults.standard
    let previous = defaults.object(forKey: "window.leftSidebarVisible")
    defer {
        if let previous { defaults.set(previous, forKey: "window.leftSidebarVisible") }
        else { defaults.removeObject(forKey: "window.leftSidebarVisible") }
    }
    let workspace = Workspace(name: "Independent", inspectorVisible: true)
    let model = AppModel()
    model.archive = WorkspaceArchive(workspaces: [workspace])
    model.selectedWorkspaceID = workspace.id
    model.sidebarVisible = true

    model.toggleSidebar()
    #expect(model.sidebarVisible == false)
    #expect(model.focusMode == false)
    #expect(model.selectedWorkspace?.inspectorVisible == true)

    model.toggleSidebar()
    #expect(model.sidebarVisible == true)

    model.sidebarVisible = false
    model.focusMode = true
    model.toggleSidebar()
    #expect(model.focusMode == false)
    #expect(model.sidebarVisible == true)
    #expect(model.selectedWorkspace?.inspectorVisible == true)
}

@MainActor
@Test func selectingInspectorLeavesFocusModeAndMakesPanelVisible() {
    let workspace = Workspace(name: "Inspector", inspectorVisible: false, activeInspector: .files)
    let model = AppModel()
    model.archive = WorkspaceArchive(workspaces: [workspace])
    model.selectedWorkspaceID = workspace.id
    model.focusMode = true

    model.selectInspector(.assistant)

    #expect(model.focusMode == false)
    #expect(model.selectedWorkspace?.inspectorVisible == true)
    #expect(model.selectedWorkspace?.activeInspector == .assistant)
}

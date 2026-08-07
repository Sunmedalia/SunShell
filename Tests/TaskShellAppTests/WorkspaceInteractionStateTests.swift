import Foundation
import Testing
@testable import TaskShellApp
import TaskShellCore

@MainActor
@Test func tabSelectionRemainsTransientUntilPersistenceDelay() async {
    let first = WorkspaceTab(title: "first")
    let second = WorkspaceTab(title: "second")
    let third = WorkspaceTab(title: "third")
    let workspace = Workspace(name: "Selection", tabs: [first, second, third], activeTabID: first.id)
    let model = AppModel()
    model.archive = WorkspaceArchive(workspaces: [workspace])
    model.selectedWorkspaceID = workspace.id

    model.selectTab(second.id)
    model.selectTab(third.id)

    #expect(model.selectedWorkspace?.activeTabID == third.id)
    #expect(model.archive.workspaces[0].activeTabID == first.id)

    for _ in 0..<75 where model.archive.workspaces[0].activeTabID != third.id {
        try? await Task.sleep(for: .milliseconds(20))
    }
    #expect(model.archive.workspaces[0].activeTabID == third.id)
}

@MainActor
@Test func hoveringAnotherTabDuringTabReorderDoesNotActivateIt() async {
    let first = WorkspaceTab(title: "first")
    let second = WorkspaceTab(title: "second")
    let workspace = Workspace(name: "Hover", tabs: [first, second], activeTabID: first.id)
    let model = AppModel()
    model.archive = WorkspaceArchive(workspaces: [workspace])
    model.selectedWorkspaceID = workspace.id

    model.beginTabDrag(first.id)
    model.hoverTabDuringDrag(second.id, hovering: true)
    try? await Task.sleep(for: .milliseconds(550))

    #expect(model.selectedWorkspace?.activeTabID == first.id)
    model.cancelDrag()
}

@MainActor
@Test func tabReorderPreviewDoesNotMutateArchiveAndCancelRestoresOriginalOrder() {
    let first = WorkspaceTab(title: "first")
    let second = WorkspaceTab(title: "second")
    let third = WorkspaceTab(title: "third")
    let workspace = Workspace(name: "Preview", tabs: [first, second, third], activeTabID: first.id)
    let model = AppModel()
    model.archive = WorkspaceArchive(workspaces: [workspace])
    model.selectedWorkspaceID = workspace.id

    model.beginTabDrag(first.id)
    model.previewDraggedTabPosition(over: third.id, placeAfter: true)

    #expect(model.interaction.orderedTabs(in: workspace).map(\.id) == [second.id, third.id, first.id])
    #expect(model.archive.workspaces[0].tabs.map(\.id) == [first.id, second.id, third.id])

    model.cancelDrag()
    #expect(model.interaction.previewTabOrder == nil)
    #expect(model.archive.workspaces[0].tabs.map(\.id) == [first.id, second.id, third.id])
}

@MainActor
@Test func finishingTabReorderCommitsThePreviewExactlyOnce() {
    let first = WorkspaceTab(title: "first")
    let second = WorkspaceTab(title: "second")
    let third = WorkspaceTab(title: "third")
    let workspace = Workspace(name: "Commit", tabs: [first, second, third], activeTabID: first.id)
    let model = AppModel()
    model.archive = WorkspaceArchive(workspaces: [workspace])
    model.selectedWorkspaceID = workspace.id

    model.beginTabDrag(first.id)
    model.previewDraggedTabPosition(over: third.id, placeAfter: true)
    model.previewDraggedTabPosition(over: third.id, placeAfter: true)
    model.finishTabDrag()

    #expect(model.archive.workspaces[0].tabs.map(\.id) == [second.id, third.id, first.id])
    #expect(model.interaction.draggedTabID == nil)
    #expect(model.interaction.previewTabOrder == nil)
}

@MainActor
@Test func tabInsertionPreviewTracksTheCurrentProvisionalOrder() {
    let first = WorkspaceTab(title: "first")
    let second = WorkspaceTab(title: "second")
    let third = WorkspaceTab(title: "third")
    let fourth = WorkspaceTab(title: "fourth")
    let workspace = Workspace(
        name: "Repeated insertion",
        tabs: [first, second, third, fourth],
        activeTabID: first.id
    )
    let model = AppModel()
    model.archive = WorkspaceArchive(workspaces: [workspace])
    model.selectedWorkspaceID = workspace.id

    model.beginTabDrag(first.id)
    model.previewDraggedItemInsertion(at: 4)
    #expect(model.interaction.orderedTabs(in: workspace).map(\.id)
            == [second.id, third.id, fourth.id, first.id])

    model.previewDraggedItemInsertion(at: 2)
    #expect(model.interaction.orderedTabs(in: workspace).map(\.id)
            == [second.id, third.id, first.id, fourth.id])

    model.previewDraggedItemInsertion(at: 0)
    #expect(model.interaction.orderedTabs(in: workspace).map(\.id)
            == [first.id, second.id, third.id, fourth.id])
    model.cancelDrag()
}

@MainActor
@Test func closingTheTransientlyActiveTabSelectsAValidNeighbor() {
    let first = WorkspaceTab(title: "first")
    let second = WorkspaceTab(title: "second")
    let workspace = Workspace(name: "Close", tabs: [first, second], activeTabID: first.id)
    let model = AppModel()
    model.archive = WorkspaceArchive(workspaces: [workspace])
    model.selectedWorkspaceID = workspace.id

    model.selectTab(second.id)
    model.closeTab(second.id)

    #expect(model.selectedWorkspace?.tabs.map(\.id) == [first.id])
    #expect(model.selectedWorkspace?.activeTabID == first.id)
}

@MainActor
@Test func toolbarSplitMatchesTheTerminalTheUserActivated() throws {
    let hostID = UUID()
    let host = HostProfile(id: hostID, name: "Production", host: "prod.example", username: "deploy")
    let local = TerminalSession(kind: .local, title: "Local shell")
    let remote = TerminalSession(
        kind: .ssh(hostID: hostID),
        title: "Production",
        directoryIntent: "/srv/app"
    )
    let paneTree = PaneNode.split(
        id: UUID(),
        axis: .horizontal,
        ratio: 0.5,
        first: .terminal(local),
        second: .terminal(remote)
    )
    let tab = WorkspaceTab(title: "Mixed", paneTree: paneTree, activePaneID: local.id)
    let workspace = Workspace(name: "Split target", tabs: [tab], activeTabID: tab.id)
    let model = AppModel()
    model.archive = WorkspaceArchive(workspaces: [workspace], hosts: [host])
    model.selectedWorkspaceID = workspace.id

    model.activate(remote.id)
    model.splitActive(.vertical)

    let updatedTab = try #require(model.selectedWorkspace?.activeTab)
    let newSession = try #require(updatedTab.paneTree.session(id: updatedTab.activePaneID))
    #expect(newSession.id != remote.id)
    #expect(newSession.kind == .ssh(hostID: hostID))
    #expect(newSession.title == "Production")
    #expect(newSession.directoryIntent == "/srv/app")
    #expect(newSession.launchIntent == .loginShell)
}

@MainActor
@Test func closingTheLastTabReplacesItsWorkspaceWithoutLeavingTheTerminal() throws {
    let tab = WorkspaceTab(title: "only")
    let workspace = Workspace(name: "Disposable", tabs: [tab], activeTabID: tab.id)
    let model = AppModel()
    model.archive = WorkspaceArchive(workspaces: [workspace])
    model.selectedWorkspaceID = workspace.id
    model.destination = .workspace(workspace.id)

    model.closeTab(tab.id)

    let replacement = try #require(model.regularWorkspaces.first)
    #expect(replacement.id != workspace.id)
    #expect(model.selectedWorkspaceID == replacement.id)
    #expect(model.destination == .workspace(replacement.id))
}

@MainActor
@Test func deletingTheOpenWorkspaceSelectsItsNextNeighbor() {
    let first = Workspace(name: "First")
    let selected = Workspace(name: "Selected")
    let next = Workspace(name: "Next")
    let model = AppModel()
    model.archive = WorkspaceArchive(workspaces: [first, selected, next])
    model.selectedWorkspaceID = selected.id
    model.destination = .workspace(selected.id)

    model.deleteWorkspace(selected)

    #expect(model.regularWorkspaces.map(\.id) == [first.id, next.id])
    #expect(model.selectedWorkspaceID == next.id)
    #expect(model.destination == .workspace(next.id))
}

@MainActor
@Test func tabMountPolicyKeepsActiveAndMostRecent() {
    let tabs = (0..<8).map { _ in UUID() }
    let mounted = TabMountPolicy.mounted(
        active: tabs[7],
        recency: [tabs[1], tabs[2], tabs[3], tabs[4], tabs[5], tabs[6]],
        all: tabs,
        cap: 4
    )
    #expect(mounted.count == 4)
    #expect(mounted.contains(tabs[7]))
    #expect(mounted.contains(tabs[6]))
    #expect(mounted.contains(tabs[5]))
    #expect(mounted.contains(tabs[4]))

    // With no recency yet, remaining slots fill in tab order.
    let fresh = TabMountPolicy.mounted(active: tabs[0], recency: [], all: tabs, cap: 3)
    #expect(fresh == Set([tabs[0], tabs[1], tabs[2]]))

    // Stale recency entries for closed tabs are ignored.
    let closed = UUID()
    let pruned = TabMountPolicy.mounted(active: tabs[0], recency: [closed], all: [tabs[0]], cap: 2)
    #expect(pruned == Set([tabs[0]]))
}

@MainActor
@Test func previewTabPositionFlipsAcrossTheSameTargetsMidpointWithoutLeavingIt() {
    let first = WorkspaceTab(title: "first")
    let second = WorkspaceTab(title: "second")
    let third = WorkspaceTab(title: "third")
    let workspace = Workspace(name: "Continuous", tabs: [first, second, third], activeTabID: first.id)
    let model = AppModel()
    model.archive = WorkspaceArchive(workspaces: [workspace])
    model.selectedWorkspaceID = workspace.id

    model.beginTabDrag(first.id)
    // Placing before `second` (first is already immediately before it) is a
    // no-op — the whole point is this fires without ever "entering" a new
    // tab's hit-region, unlike the old discrete settle-guard.
    let noOp = model.interaction.previewTabPosition(over: second.id, placeAfter: false, in: workspace)
    #expect(!noOp)
    #expect(model.interaction.orderedTabs(in: workspace).map(\.id) == [first.id, second.id, third.id])

    // Crossing the same target's midpoint (placeAfter: true) swaps it.
    let flipped = model.interaction.previewTabPosition(over: second.id, placeAfter: true, in: workspace)
    #expect(flipped)
    #expect(model.interaction.orderedTabs(in: workspace).map(\.id) == [second.id, first.id, third.id])
    model.cancelDrag()
}

@MainActor
@Test func previewTabPositionIsIdempotentWhenTheComputedOrderDoesNotChange() {
    let first = WorkspaceTab(title: "first")
    let second = WorkspaceTab(title: "second")
    let third = WorkspaceTab(title: "third")
    let workspace = Workspace(name: "Idempotent", tabs: [first, second, third], activeTabID: first.id)
    let model = AppModel()
    model.archive = WorkspaceArchive(workspaces: [workspace])
    model.selectedWorkspaceID = workspace.id

    model.beginTabDrag(first.id)
    #expect(model.interaction.previewTabPosition(over: third.id, placeAfter: true, in: workspace))
    // Repeating the exact same (target, placeAfter) pair is a no-op.
    #expect(!model.interaction.previewTabPosition(over: third.id, placeAfter: true, in: workspace))
    model.cancelDrag()
}

@MainActor
@Test func restoringADraggedPaneInsertsAtTheRequestedTabPosition() throws {
    let left = TerminalSession(title: "left")
    let right = TerminalSession(title: "right")
    let splitTree = PaneNode.split(id: UUID(), axis: .horizontal, ratio: 0.5,
                                   first: .terminal(left), second: .terminal(right))
    let splitTab = WorkspaceTab(title: "split", paneTree: splitTree, activePaneID: left.id)
    let plainTab = WorkspaceTab(title: "plain")
    let workspace = Workspace(name: "Restore", tabs: [splitTab, plainTab], activeTabID: splitTab.id)
    let model = AppModel()
    model.archive = WorkspaceArchive(workspaces: [workspace])
    model.selectedWorkspaceID = workspace.id

    model.beginPaneDrag(right.id)
    #expect(model.restoreDraggedPaneAsTab(at: 0))

    let tabs = try #require(model.selectedWorkspace?.tabs)
    #expect(tabs.count == 3)
    // The restored pane landed at the requested position — index 0 — not
    // appended or forced next to its source tab.
    #expect(tabs[0].paneTree.terminalIDs == [right.id])
    #expect(model.selectedWorkspace?.activeTabID == tabs[0].id)
    // The source split collapsed to its surviving pane, identity intact.
    #expect(tabs[1].paneTree.terminalIDs == [left.id])
}

@MainActor
@Test func movingADraggedTabToAnotherWorkspaceKeepsSessionIdentity() throws {
    let sourceTab = WorkspaceTab(title: "moving")
    let stayingTab = WorkspaceTab(title: "staying")
    let source = Workspace(name: "Source", tabs: [sourceTab, stayingTab], activeTabID: sourceTab.id)
    let target = Workspace(name: "Target")
    let model = AppModel()
    model.archive = WorkspaceArchive(workspaces: [source, target])
    model.selectedWorkspaceID = source.id
    let movedSessionIDs = sourceTab.paneTree.terminalIDs

    model.beginTabDrag(sourceTab.id)
    #expect(model.moveDraggedItem(toWorkspace: target.id))

    let updatedSource = try #require(model.regularWorkspaces.first { $0.id == source.id })
    let updatedTarget = try #require(model.regularWorkspaces.first { $0.id == target.id })
    #expect(updatedSource.tabs.map(\.id) == [stayingTab.id])
    #expect(updatedSource.activeTabID == stayingTab.id)
    #expect(updatedTarget.tabs.last?.id == sourceTab.id)
    #expect(updatedTarget.tabs.last?.paneTree.terminalIDs == movedSessionIDs)
    #expect(updatedTarget.activeTabID == sourceTab.id)
    #expect(model.interaction.draggedTabID == nil)
}

@MainActor
@Test func movingADraggedPaneToAnotherWorkspaceCollapsesItsSourceSplit() throws {
    let left = TerminalSession(title: "left")
    let right = TerminalSession(title: "right")
    let splitTree = PaneNode.split(id: UUID(), axis: .horizontal, ratio: 0.5,
                                   first: .terminal(left), second: .terminal(right))
    let splitTab = WorkspaceTab(title: "split", paneTree: splitTree, activePaneID: right.id)
    let source = Workspace(name: "Source", tabs: [splitTab], activeTabID: splitTab.id)
    let target = Workspace(name: "Target")
    let model = AppModel()
    model.archive = WorkspaceArchive(workspaces: [source, target])
    model.selectedWorkspaceID = source.id

    model.beginPaneDrag(right.id)
    #expect(model.moveDraggedItem(toWorkspace: target.id))

    let updatedSource = try #require(model.regularWorkspaces.first { $0.id == source.id })
    let updatedTarget = try #require(model.regularWorkspaces.first { $0.id == target.id })
    // Source split collapsed to the surviving pane, same session identity.
    #expect(updatedSource.tabs[0].paneTree.terminalIDs == [left.id])
    // Moved pane arrived as a new tab holding the exact same session ID —
    // its runtime registry entry (PTY, scrollback) is untouched by the move.
    #expect(updatedTarget.tabs.last?.paneTree.terminalIDs == [right.id])
    #expect(updatedTarget.tabs.last?.activePaneID == right.id)
}

@MainActor
@Test func movingTheOnlyTabLeavesTheSourceWorkspaceWithAFreshTab() throws {
    let onlyTab = WorkspaceTab(title: "only")
    let source = Workspace(name: "Source", tabs: [onlyTab], activeTabID: onlyTab.id)
    let target = Workspace(name: "Target")
    let model = AppModel()
    model.archive = WorkspaceArchive(workspaces: [source, target])
    model.selectedWorkspaceID = source.id

    model.beginTabDrag(onlyTab.id)
    #expect(model.moveDraggedItem(toWorkspace: target.id))

    let updatedSource = try #require(model.regularWorkspaces.first { $0.id == source.id })
    // A workspace must always own at least one tab.
    #expect(updatedSource.tabs.count == 1)
    #expect(updatedSource.tabs[0].id != onlyTab.id)
    #expect(updatedSource.activeTabID == updatedSource.tabs[0].id)
}

@MainActor
@Test func moveDraggedItemRejectsTheCurrentWorkspaceAndTemplates() {
    let tab = WorkspaceTab(title: "tab")
    let source = Workspace(name: "Source", tabs: [tab], activeTabID: tab.id)
    let template = Workspace(name: "Template", isTemplate: true)
    let model = AppModel()
    model.archive = WorkspaceArchive(workspaces: [source, template])
    model.selectedWorkspaceID = source.id

    model.beginTabDrag(tab.id)
    #expect(!model.moveDraggedItem(toWorkspace: source.id))
    #expect(!model.moveDraggedItem(toWorkspace: template.id))
    #expect(model.regularWorkspaces.first { $0.id == source.id }?.tabs.map(\.id) == [tab.id])
    model.cancelDrag()
}

@Test func tabReorderLayoutPlacesAfterOnlyPastTheMidpoint() {
    let size = CGSize(width: 100, height: 30)
    #expect(!TabReorderLayout.placesAfter(location: CGPoint(x: 10, y: 15), in: size))
    #expect(!TabReorderLayout.placesAfter(location: CGPoint(x: 49, y: 15), in: size))
    #expect(TabReorderLayout.placesAfter(location: CGPoint(x: 51, y: 15), in: size))
    #expect(TabReorderLayout.placesAfter(location: CGPoint(x: 90, y: 15), in: size))
    #expect(!TabReorderLayout.placesAfter(location: CGPoint(x: 50, y: 15), in: .zero))
}

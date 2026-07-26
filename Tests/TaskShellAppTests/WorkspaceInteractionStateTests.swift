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

    // Generous margin over the 700 ms debounce: the suite runs fully parallel
    // and a 50 ms cushion flaked under load.
    try? await Task.sleep(for: .milliseconds(1_500))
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
    try? await Task.sleep(for: .milliseconds(350))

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
    model.previewDraggedTabPosition(over: third.id)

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
    model.previewDraggedTabPosition(over: third.id)
    model.previewDraggedTabPosition(over: third.id)
    model.finishTabDrag()

    #expect(model.archive.workspaces[0].tabs.map(\.id) == [second.id, third.id, first.id])
    #expect(model.interaction.draggedTabID == nil)
    #expect(model.interaction.previewTabOrder == nil)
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

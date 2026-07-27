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
@Test func hoveringAnotherTabDuringDragActivatesItForDocking() async {
    let first = WorkspaceTab(title: "first")
    let second = WorkspaceTab(title: "second")
    let workspace = Workspace(name: "Hover", tabs: [first, second], activeTabID: first.id)
    let model = AppModel()
    model.archive = WorkspaceArchive(workspaces: [workspace])
    model.selectedWorkspaceID = workspace.id

    model.beginTabDrag(first.id)
    model.hoverTabDuringDrag(second.id, hovering: true)
    for _ in 0..<50 where model.selectedWorkspace?.activeTabID != second.id {
        try? await Task.sleep(for: .milliseconds(20))
    }

    #expect(model.selectedWorkspace?.activeTabID == second.id)
    model.cancelDrag()
    #expect(model.selectedWorkspace?.activeTabID == first.id)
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
    model.previewDraggedItemInsertion(at: 3)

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
    model.previewDraggedItemInsertion(at: 3)
    model.previewDraggedItemInsertion(at: 3)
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

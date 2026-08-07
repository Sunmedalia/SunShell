import Foundation
import Testing
@testable import TaskShellApp
import TaskShellCore

private actor MemoMemoryStore: WorkspaceStoring {
    var archive = WorkspaceArchive(workspaces: [])
    func load() throws -> WorkspaceArchive { archive }
    func save(_ archive: WorkspaceArchive) throws { self.archive = archive }
    func snapshot(_ archive: WorkspaceArchive) throws { self.archive = archive }
}

@MainActor
private func memoModel() -> AppModel {
    let defaults = UserDefaults(suiteName: "ArchiveMemoizationTests-\(UUID().uuidString)")
        ?? .standard
    return AppModel(terminalDefaults: defaults, store: MemoMemoryStore())
}

@MainActor
@Test func archiveGenerationBumpsOnNestedMutation() {
    let model = memoModel()
    let before = model.archiveGeneration

    model.archive.hosts.append(HostProfile(name: "One", host: "one.example", username: "dev"))
    #expect(model.archiveGeneration == before + 1)

    model.archive.workspaces.insert(Workspace(name: "W"), at: 0)
    #expect(model.archiveGeneration == before + 2)

    model.archive.workspaces[0].name = "Renamed"
    #expect(model.archiveGeneration == before + 3)
}

@MainActor
@Test func memoizedCollectionsTrackArchiveMutationsExactly() {
    let model = memoModel()
    let alpha = HostProfile(name: "Alpha", host: "a.example", username: "dev")
    let beta = HostProfile(name: "Beta", host: "b.example", username: "dev", isFavorite: true)
    model.archive.hosts = [alpha, beta]

    // Repeated reads return identical content (memo hit path).
    #expect(model.filteredHosts.map(\.id) == [beta.id, alpha.id])
    #expect(model.filteredHosts.map(\.id) == [beta.id, alpha.id])

    // A mutation invalidates the memo.
    model.archive.hosts[0].isFavorite = true
    #expect(model.filteredHosts.map(\.id) == [alpha.id, beta.id])

    // Search input participates in the memo key.
    model.searchText = "beta"
    #expect(model.filteredHosts.map(\.id) == [beta.id])
    model.searchText = ""
    #expect(model.filteredHosts.count == 2)

    // filteredConnections honors changed inputs on the same generation.
    #expect(model.filteredConnections(query: "", group: .all, tags: []).count == 2)
    #expect(model.filteredConnections(query: "alpha", group: .all, tags: []).map(\.id) == [alpha.id])
    #expect(model.filteredConnections(query: "", group: .favorites, tags: []).count == 2)
}

@MainActor
@Test func recencySortedWorkspacesFollowUpdates() {
    let model = memoModel()
    let older = Workspace(name: "Older", updatedAt: .now.addingTimeInterval(-100))
    let newer = Workspace(name: "Newer", updatedAt: .now)
    model.archive = WorkspaceArchive(workspaces: [older, newer])

    #expect(model.regularWorkspacesByRecency.map(\.id) == [newer.id, older.id])

    model.archive.workspaces[0].updatedAt = .now.addingTimeInterval(100)
    #expect(model.regularWorkspacesByRecency.map(\.id) == [older.id, newer.id])
}

@MainActor
@Test func selectedWorkspaceMemoHitsOnRepeatedReads() {
    let model = memoModel()
    let workspace = Workspace(name: "W")
    model.archive.workspaces = [workspace]
    model.selectedWorkspaceID = workspace.id

    let before = model.selectedWorkspaceDeriveCount
    for _ in 0..<10 { #expect(model.selectedWorkspace?.id == workspace.id) }
    #expect(model.selectedWorkspaceDeriveCount == before + 1)
}

@MainActor
@Test func selectedWorkspaceMemoInvalidatesOnArchiveMutation() {
    let model = memoModel()
    let workspace = Workspace(name: "W")
    model.archive.workspaces = [workspace]
    model.selectedWorkspaceID = workspace.id
    #expect(model.selectedWorkspace?.name == "W")

    let before = model.selectedWorkspaceDeriveCount
    model.archive.workspaces[0].name = "Renamed"
    #expect(model.selectedWorkspace?.name == "Renamed")
    #expect(model.selectedWorkspaceDeriveCount == before + 1)
}

@MainActor
@Test func selectedWorkspaceMemoFollowsTransientSelectionChanges() throws {
    let model = memoModel()
    var workspace = Workspace(name: "W")
    let second = WorkspaceTab(title: "Second")
    workspace.tabs.append(second)
    model.archive.workspaces = [workspace]
    model.selectedWorkspaceID = workspace.id
    let firstTab = try #require(model.selectedWorkspace?.tabs.first)
    #expect(model.selectedWorkspace?.activeTabID == firstTab.id)

    model.interaction.setActiveTabID(second.id, in: workspace)
    #expect(model.selectedWorkspace?.activeTabID == second.id)

    let pane = try #require(second.paneTree.terminalIDs.first)
    model.interaction.setActivePaneID(pane, in: second)
    #expect(model.selectedWorkspace?.tabs.last?.activePaneID == pane)

    model.interaction.clearActiveTabID(for: workspace.id)
    #expect(model.selectedWorkspace?.activeTabID == firstTab.id)
}

@MainActor
@Test func selectedWorkspaceMemoIgnoresDragPreviewState() throws {
    let model = memoModel()
    var workspace = Workspace(name: "W")
    workspace.tabs.append(WorkspaceTab(title: "Second"))
    model.archive.workspaces = [workspace]
    model.selectedWorkspaceID = workspace.id
    _ = model.selectedWorkspace

    let before = model.selectedWorkspaceDeriveCount
    let source = try #require(workspace.tabs.first)
    let target = try #require(workspace.tabs.last)
    model.interaction.beginTabReorder(source.id, in: workspace)
    for _ in 0..<50 {
        model.interaction.previewTabPosition(over: target.id, placeAfter: false, in: workspace)
        _ = model.selectedWorkspace
    }
    // Drag preview state is deliberately outside the memo key: including it
    // would rebuild the whole pane tree on every drag sample.
    #expect(model.selectedWorkspaceDeriveCount == before)
    model.interaction.clearDragState()
}

@MainActor
@Test func selectedWorkspaceMemoHandlesTheNilWorkspace() {
    let model = memoModel()
    model.selectedWorkspaceID = nil

    let before = model.selectedWorkspaceDeriveCount
    #expect(model.selectedWorkspace == nil)
    #expect(model.selectedWorkspace == nil)
    // A nil result must round-trip through the memo store; otherwise this is a
    // permanent miss that silently restores the old per-access cost.
    #expect(model.selectedWorkspaceDeriveCount == before + 1)
}

@MainActor
@Test func selectionGenerationOnlyAdvancesOnRealChanges() throws {
    let interaction = WorkspaceInteractionState()
    var workspace = Workspace(name: "W")
    workspace.tabs.append(WorkspaceTab(title: "Second"))
    let tab = try #require(workspace.tabs.last)

    let start = interaction.selectionGeneration
    interaction.setActiveTabID(tab.id, in: workspace)
    #expect(interaction.selectionGeneration == start + 1)
    interaction.setActiveTabID(tab.id, in: workspace)
    #expect(interaction.selectionGeneration == start + 1)

    interaction.setActiveTabID(UUID(), in: workspace)
    #expect(interaction.selectionGeneration == start + 1)

    interaction.clearActiveTabID(for: workspace.id)
    #expect(interaction.selectionGeneration == start + 2)
    interaction.clearActiveTabID(for: workspace.id)
    #expect(interaction.selectionGeneration == start + 2)
}

@MainActor
@Test func scheduledSaveDoesNotBumpArchiveGeneration() async throws {
    let store = MemoMemoryStore()
    let defaults = UserDefaults(suiteName: "ArchiveMemoizationTests-\(UUID().uuidString)") ?? .standard
    let model = AppModel(terminalDefaults: defaults, store: store)
    model.archive.workspaces = [Workspace(name: "W")]

    model.selectedWorkspaceID = model.archive.workspaces.first?.id
    model.selectInspector(.processes)
    // Baseline after the real mutation, so only the debounced save can move it.
    let before = model.archiveGeneration
    try await Task.sleep(for: .milliseconds(1_200))

    // Stamping the schema version on the snapshot, not the live archive, keeps
    // a save from invalidating every view that reads the document.
    #expect(model.archiveGeneration == before)
    #expect(await store.archive.schemaVersion == WorkspaceArchive.currentSchemaVersion)
}

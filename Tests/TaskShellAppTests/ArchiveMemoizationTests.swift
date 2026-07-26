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

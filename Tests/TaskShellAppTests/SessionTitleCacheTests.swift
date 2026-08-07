import Foundation
import Testing
@testable import TaskShellApp
import TaskShellCore

private actor TitleCacheMemoryStore: WorkspaceStoring {
    var archive: WorkspaceArchive

    init(archive: WorkspaceArchive = .init(workspaces: [])) {
        self.archive = archive
    }

    func load() throws -> WorkspaceArchive { archive }
    func save(_ archive: WorkspaceArchive) throws { self.archive = archive }
    func snapshot(_ archive: WorkspaceArchive) throws { self.archive = archive }
}

@MainActor
private func titleCacheModel() -> AppModel {
    let defaults = UserDefaults(suiteName: "SessionTitleCacheTests-\(UUID().uuidString)")
        ?? .standard
    return AppModel(terminalDefaults: defaults, store: TitleCacheMemoryStore())
}

@MainActor
private func workspaceFixture() -> (Workspace, TerminalSession, TerminalSession) {
    let first = TerminalSession(title: "First")
    let second = TerminalSession(title: "Second")
    let tab = WorkspaceTab(
        title: "Tab",
        paneTree: .split(id: UUID(), axis: .horizontal, ratio: 0.5,
                         first: .terminal(first), second: .terminal(second)),
        activePaneID: first.id
    )
    return (Workspace(name: "Fixture", tabs: [tab]), first, second)
}

@MainActor
@Test func oscTitleDoesNotMutateArchiveImmediately() {
    let model = titleCacheModel()
    let (workspace, first, _) = workspaceFixture()
    model.archive = WorkspaceArchive(workspaces: [workspace])
    let before = model.archive.workspaces

    model.runtimes.onTitleChanged?(first.id, "vim ~/notes.md")

    #expect(model.archive.workspaces == before)
    #expect(model.titles.titles[first.id] == "vim ~/notes.md")

    model.titles.flush(first.id)

    let stored = model.archive.workspaces[0].tabs[0].paneTree.session(id: first.id)
    #expect(stored?.title == "vim ~/notes.md")
    #expect(model.archive.workspaces[0].tabs[0].title == "vim ~/notes.md")
}

@MainActor
@Test func debouncedTitleFlushSettlesIntoTheArchive() async throws {
    let model = titleCacheModel()
    let (workspace, first, _) = workspaceFixture()
    model.archive = WorkspaceArchive(workspaces: [workspace])
    model.titles.flushDelay = .milliseconds(40)

    model.runtimes.onTitleChanged?(first.id, "make test")
    #expect(model.archive.workspaces[0].tabs[0].paneTree.session(id: first.id)?.title == "First")

    for _ in 0..<120 where model.archive.workspaces[0].tabs[0]
        .paneTree.session(id: first.id)?.title != "make test" {
        try await Task.sleep(for: .milliseconds(25))
    }

    #expect(model.archive.workspaces[0].tabs[0].paneTree.session(id: first.id)?.title == "make test")
}

@MainActor
@Test func templateCaptureIncludesLiveSessionTitles() throws {
    let model = titleCacheModel()
    let (workspace, first, _) = workspaceFixture()
    model.archive = WorkspaceArchive(workspaces: [workspace])

    model.runtimes.onTitleChanged?(first.id, "ssh build-box")
    let template = try model.saveWorkspaceAsTemplate(workspace, name: "Snapshot")

    let capturedTitles = template.tabs.flatMap(\.paneTree.terminalSessions).map(\.title)
    #expect(capturedTitles.contains("ssh build-box"))
    #expect(template.tabs[0].title == "ssh build-box")
}

@MainActor
@Test func paneActivationDoesNotWriteArchiveUntilDebounce() async throws {
    let model = titleCacheModel()
    let (workspace, first, second) = workspaceFixture()
    model.archive = WorkspaceArchive(workspaces: [workspace])
    model.selectedWorkspaceID = workspace.id
    model.destination = .workspace(workspace.id)

    model.activate(second.id)

    #expect(model.archive.workspaces[0].tabs[0].activePaneID == first.id)
    #expect(model.selectedWorkspace?.tabs[0].activePaneID == second.id)

    for _ in 0..<120 where model.archive.workspaces[0].tabs[0].activePaneID != second.id {
        try await Task.sleep(for: .milliseconds(25))
    }

    #expect(model.archive.workspaces[0].tabs[0].activePaneID == second.id)
}

@MainActor
@Test func goToNumberedRoutesConsoleSectionsAndWorkspaceTabs() {
    let model = titleCacheModel()
    let tabOne = WorkspaceTab(title: "One")
    let tabTwo = WorkspaceTab(title: "Two")
    let workspace = Workspace(name: "Go", tabs: [tabOne, tabTwo])
    model.archive = WorkspaceArchive(workspaces: [workspace])

    model.goToNumbered(2)
    #expect(model.destination == .console(.connections))
    model.goToNumbered(4)
    #expect(model.destination == .console(.sshKeys))

    model.selectedWorkspaceID = workspace.id
    model.destination = .workspace(workspace.id)
    model.goToNumbered(2)
    #expect(model.selectedWorkspace?.activeTabID == tabTwo.id)
    model.goToNumbered(9)
    #expect(model.selectedWorkspace?.activeTabID == tabTwo.id)
    model.goToNumbered(1)
    #expect(model.selectedWorkspace?.activeTabID == tabOne.id)
}

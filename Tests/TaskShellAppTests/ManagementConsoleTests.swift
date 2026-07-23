import Foundation
import Testing
@testable import TaskShellApp
import TaskShellCore

private actor ManagementMemoryStore: WorkspaceStoring {
    var archive: WorkspaceArchive

    init(archive: WorkspaceArchive = .init(workspaces: [])) {
        self.archive = archive
    }

    func load() throws -> WorkspaceArchive { archive }
    func save(_ archive: WorkspaceArchive) throws { self.archive = archive }
    func snapshot(_ archive: WorkspaceArchive) throws { self.archive = archive }
}

@MainActor
private func managementModel() -> AppModel {
    let defaults = UserDefaults(suiteName: "ManagementConsoleTests-\(UUID().uuidString)")
        ?? .standard
    return AppModel(terminalDefaults: defaults, store: ManagementMemoryStore())
}

@MainActor
@Test func appStartsAtManagementConsoleWithoutSelectingOrStartingAWorkspace() {
    let model = managementModel()
    let workspace = Workspace(name: "Existing")
    model.archive = WorkspaceArchive(workspaces: [workspace])

    #expect(model.destination == .console(.overview))
    #expect(model.selectedWorkspaceID == nil)
    #expect(model.runtimes.runtimes.isEmpty)
}

@MainActor
@Test func connectionGroupsAndTagsComposeAsAndFilters() throws {
    let model = managementModel()
    let production = try model.createConnectionGroup(name: " Production ")
    let database = HostProfile(
        name: "Database",
        host: "db.example",
        username: "deploy",
        tags: ["critical", "postgres"],
        groupID: production.id
    )
    let web = HostProfile(
        name: "Web",
        host: "web.example",
        username: "deploy",
        tags: ["critical"],
        groupID: production.id
    )
    let ungrouped = HostProfile(
        name: "Sandbox",
        host: "sandbox.example",
        username: "dev",
        tags: ["postgres"]
    )
    model.archive.hosts = [database, web, ungrouped]

    #expect(model.connectionGroups.map(\.name) == ["Production"])
    #expect(model.filteredConnections(
        query: "",
        group: .group(production.id),
        tags: ["critical", "postgres"]
    ).map(\.id) == [database.id])
    #expect(model.filteredConnections(
        query: "sand",
        group: .ungrouped,
        tags: ["postgres"]
    ).map(\.id) == [ungrouped.id])

    model.deleteConnectionGroup(production.id)
    #expect(model.archive.hosts.allSatisfy { $0.groupID == nil })
}

@MainActor
@Test func consoleQuickConnectCreatesAnIndependentWorkspaceWithoutImplicitExistingMutation() throws {
    let model = managementModel()
    let existing = Workspace(name: "Existing")
    let host = HostProfile(name: "Production", host: "prod.example", username: "deploy")
    model.archive = WorkspaceArchive(workspaces: [existing], hosts: [host])

    model.connectFromConsole(host, startRuntime: false)

    #expect(model.regularWorkspaces.count == 2)
    let created = try #require(model.regularWorkspaces.first { $0.id != existing.id })
    #expect(created.name == "Production")
    #expect(created.tabs.count == 1)
    #expect(created.tabs.first?.paneTree.terminalSessions.first?.kind == .ssh(hostID: host.id))
    #expect(model.destination == .workspace(created.id))
    #expect(model.runtimes.runtimes.isEmpty)

    let sessionIDs = created.allTerminalIDs
    model.showConsole()
    #expect(model.destination == .console(.overview))
    #expect(created.allTerminalIDs == sessionIDs)
}

@MainActor
@Test func referencedSSHKeyCannotBeRemovedUntilConnectionsReleaseIt() {
    let model = managementModel()
    let key = SSHPrivateKeyReference(name: "Deploy", filePath: "/tmp/id_deploy")
    var host = HostProfile(
        name: "Production",
        host: "prod.example",
        username: "deploy",
        authentication: .init(kind: .privateKey, privateKeyID: key.id)
    )
    model.archive = WorkspaceArchive(
        workspaces: [],
        hosts: [host],
        sshPrivateKeys: [key]
    )

    #expect(!model.deleteSSHPrivateKey(key))
    #expect(model.archive.sshPrivateKeys.map(\.id) == [key.id])

    host.authentication.privateKeyID = nil
    model.archive.hosts = [host]
    #expect(model.deleteSSHPrivateKey(key))
    #expect(model.archive.sshPrivateKeys.isEmpty)
}

@Test func sshPrivateKeyInspectionReadsFingerprintAndRejectsOpenPermissions() throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let keyURL = directory.appending(path: "id_test")
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh-keygen")
    process.arguments = ["-q", "-t", "ed25519", "-N", "", "-f", keyURL.path]
    try process.run()
    process.waitUntilExit()
    #expect(process.terminationStatus == 0)

    let usable = SSHPrivateKeyInspector.inspect(filePath: keyURL.path)
    #expect(usable.health == .usable)
    #expect(usable.algorithm == "ED25519")
    #expect(usable.fingerprint?.hasPrefix("SHA256:") == true)

    try FileManager.default.setAttributes(
        [.posixPermissions: 0o644],
        ofItemAtPath: keyURL.path
    )
    let unsafe = SSHPrivateKeyInspector.inspect(filePath: keyURL.path)
    #expect(unsafe.health == .unsafePermissions(0o644))
}

@MainActor
@Test func workspaceConsoleDuplicateAndDeleteUseIndependentRuntimeIdentities() throws {
    let model = managementModel()
    let remote = TerminalSession(
        kind: .ssh(hostID: UUID()),
        title: "Remote",
        state: .connected
    )
    let workspace = Workspace(
        name: "Deploy",
        paneTree: .terminal(remote),
        activePaneID: remote.id
    )
    model.archive = WorkspaceArchive(workspaces: [workspace])

    let duplicate = try #require(model.duplicateWorkspace(workspace))
    #expect(Set(duplicate.allTerminalIDs).isDisjoint(with: workspace.allTerminalIDs))
    #expect(duplicate.tabs.first?.paneTree.terminalSessions.first?.state == .disconnected)

    model.deleteWorkspace(duplicate)
    #expect(model.regularWorkspaces.map(\.id) == [workspace.id])
}

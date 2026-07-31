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
@Test func showingConsoleLeavesTheWorkspaceRunningAndReturnable() {
    let model = managementModel()
    let workspace = Workspace(name: "Background")
    model.archive = WorkspaceArchive(workspaces: [workspace])
    model.openWorkspace(workspace.id)
    #expect(model.isWorkspaceOpen)
    #expect(model.backgroundWorkspace == nil)

    model.showConsole()

    #expect(!model.isWorkspaceOpen)
    #expect(model.selectedWorkspaceID == workspace.id)
    #expect(model.backgroundWorkspace?.id == workspace.id)

    model.returnToBackgroundWorkspace()

    #expect(model.destination == .workspace(workspace.id))
}

@MainActor
@Test func backgroundWorkspaceIsNilOnceItIsDeleted() {
    let model = managementModel()
    let workspace = Workspace(name: "Deletable")
    model.archive = WorkspaceArchive(workspaces: [workspace])
    model.openWorkspace(workspace.id)
    model.showConsole()
    #expect(model.backgroundWorkspace?.id == workspace.id)

    model.deleteWorkspace(workspace)

    #expect(model.backgroundWorkspace == nil)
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
    #expect(model.filteredConnections(
        query: "data",
        group: .favorites,
        tags: ["critical"]
    ).isEmpty)

    model.toggleHostFavorite(database.id)
    #expect(model.filteredConnections(
        query: "data",
        group: .favorites,
        tags: ["critical", "postgres"]
    ).map(\.id) == [database.id])

    model.deleteConnectionGroup(production.id)
    #expect(model.archive.hosts.allSatisfy { $0.groupID == nil })
}

@Test func consoleSelectionReconcilesFiltersAndChoosesTheNearestDeletionNeighbor() {
    let first = UUID()
    let second = UUID()
    let third = UUID()
    var state = ConsoleSelectionState(
        connectionIDs: [first, second],
        workspaceIDs: [second, third],
        templateID: first,
        privateKeyID: third
    )

    state.reconcileConnections(visibleIDs: [second, third])
    state.reconcileWorkspaces(visibleIDs: [first, third])
    state.reconcileTemplates(visibleIDs: [second])
    state.reconcilePrivateKeys(visibleIDs: [first, second])

    #expect(state.connectionIDs == [second])
    #expect(state.workspaceIDs == [third])
    #expect(state.templateID == nil)
    #expect(state.privateKeyID == nil)
    #expect(ConsoleSelectionState.neighbor(
        afterRemoving: [second],
        from: [first, second, third]
    ) == third)
    #expect(ConsoleSelectionState.neighbor(
        afterRemoving: [second, third],
        from: [first, second, third]
    ) == first)
}

@Test func consoleClickSelectionSupportsReplaceToggleAndContiguousRanges() {
    let first = UUID()
    let second = UUID()
    let third = UUID()
    let fourth = UUID()
    let orderedIDs = [first, second, third, fourth]

    let replaced = ConsoleSelectionState.selectionAfterClick(
        second,
        orderedIDs: orderedIDs,
        currentIDs: [first],
        anchorID: first,
        togglesSelection: false,
        extendsRange: false
    )
    #expect(replaced.ids == [second])
    #expect(replaced.anchorID == second)

    let toggled = ConsoleSelectionState.selectionAfterClick(
        fourth,
        orderedIDs: orderedIDs,
        currentIDs: replaced.ids,
        anchorID: replaced.anchorID,
        togglesSelection: true,
        extendsRange: false
    )
    #expect(toggled.ids == [second, fourth])

    let ranged = ConsoleSelectionState.selectionAfterClick(
        fourth,
        orderedIDs: orderedIDs,
        currentIDs: replaced.ids,
        anchorID: replaced.anchorID,
        togglesSelection: false,
        extendsRange: true
    )
    #expect(ranged.ids == [second, third, fourth])

    let additiveRange = ConsoleSelectionState.selectionAfterClick(
        third,
        orderedIDs: orderedIDs,
        currentIDs: [first],
        anchorID: second,
        togglesSelection: true,
        extendsRange: true
    )
    #expect(additiveRange.ids == [first, second, third])
}

@Test func connectionDragPayloadPreservesSourceAndIdentity() throws {
    let first = UUID()
    let second = UUID()
    let groupID = UUID()
    let allPayload = ConnectionDragPayload(
        hostIDs: [first, second],
        source: .all
    )
    let encodedAll = try #require(allPayload.encoded())
    let decodedAll = try #require(ConnectionDragPayload.decode(encodedAll))
    #expect(decodedAll == allPayload)
    #expect(Set(decodedAll.hostIDs) == [first, second])

    let movePayload = ConnectionDragPayload(
        hostIDs: [first],
        source: .group(groupID)
    )
    let encodedMove = try #require(movePayload.encoded())
    let decodedMove = try #require(ConnectionDragPayload.decode(encodedMove))
    #expect(decodedMove == movePayload)
    #expect(decodedMove.sourceGroupID == groupID)
}

@MainActor
@Test func allConnectionsDeduplicateMachinesAndGroupMovesRetainIdentity() throws {
    let model = managementModel()
    let sourceGroup = ConnectionGroup(name: "Source")
    let targetGroup = ConnectionGroup(name: "Target")
    let host = HostProfile(
        name: "API",
        host: "api.example",
        username: "deploy",
        authentication: .init(kind: .password, secretID: "host-secret"),
        groupID: sourceGroup.id
    )
    var legacyCopy = host
    legacyCopy.id = UUID()
    legacyCopy.name = "API Copy"
    legacyCopy.groupID = targetGroup.id
    model.archive = WorkspaceArchive(
        workspaces: [],
        hosts: [host, legacyCopy],
        connectionGroups: [sourceGroup, targetGroup]
    )

    let all = model.filteredConnections(query: "", group: .all, tags: [])
    #expect(all.map(\.id) == [host.id])
    #expect(model.deduplicatedConnections.count == 1)

    model.moveHosts([host.id], to: targetGroup.id)
    #expect(model.host(host.id)?.groupID == targetGroup.id)
    #expect(model.archive.hosts.count == 2)
    #expect(model.host(host.id)?.name == "API")
}

@MainActor
@Test func batchConnectionOperationsPreserveWorkspaceStructureAndReportImpact() throws {
    let model = managementModel()
    let group = try model.createConnectionGroup(name: "Production")
    let first = HostProfile(name: "API", host: "api.example", username: "deploy")
    let second = HostProfile(name: "DB", host: "db.example", username: "deploy")
    let remote = TerminalSession(kind: .ssh(hostID: first.id), title: "API")
    let workspace = Workspace(
        name: "Deploy",
        paneTree: .terminal(remote),
        activePaneID: remote.id
    )
    model.archive = WorkspaceArchive(
        workspaces: [workspace],
        hosts: [first, second],
        connectionGroups: [group]
    )

    model.moveHosts([first.id, second.id], to: group.id)
    model.setHostsFavorite([first.id, second.id], isFavorite: true)

    #expect(model.archive.hosts.allSatisfy { $0.groupID == group.id && $0.isFavorite })
    let impact = model.connectionDeletionImpact([first.id, second.id])
    #expect(impact.resourceCount == 2)
    #expect(impact.affectedWorkspaceIDs == [workspace.id])

    _ = model.deleteHosts([first.id, second.id])
    #expect(model.archive.hosts.isEmpty)
    #expect(model.regularWorkspaces.first?.allTerminalIDs == workspace.allTerminalIDs)
}

@Test func workspaceActivitySummaryAggregatesRuntimeAgentForwardAndRecordingState() {
    let hostID = UUID()
    let session = TerminalSession(kind: .ssh(hostID: hostID), title: "Production")
    let workspace = Workspace(
        name: "Deploy",
        paneTree: .terminal(session),
        activePaneID: session.id
    )
    let forward = PortForward(
        name: "Web",
        sessionID: session.id,
        kind: .local,
        bindPort: 8080,
        targetHost: "127.0.0.1",
        targetPort: 80
    )
    let summary = WorkspaceActivitySummary.make(
        workspace: workspace,
        runtimeStates: [session.id: .running],
        forwardStates: [forward.id: .running(.now)],
        recordingStates: [
            session.id: .recording(
                startedAt: .now,
                fileURL: URL(fileURLWithPath: "/tmp/test.cast")
            )
        ],
        agentStates: [.running],
        forwards: [forward]
    )

    #expect(summary.isActive)
    #expect(summary.runningTerminalCount == 1)
    #expect(summary.runningSSHCount == 1)
    #expect(summary.runningAgentCount == 1)
    #expect(summary.runningForwardCount == 1)
    #expect(summary.recordingCount == 1)
    #expect(ConsoleActivityTotals(summaries: [summary]).workspaces == 1)
}

@MainActor
@Test func workspaceActivityIndexBuildsOncePerGenerationAndInvalidatesForLiveState() {
    let model = managementModel()
    let session = TerminalSession(title: "Indexed")
    let workspace = Workspace(
        name: "Indexed workspace",
        paneTree: .terminal(session),
        activePaneID: session.id
    )
    let forward = PortForward(
        name: "Indexed forward",
        sessionID: session.id,
        kind: .local,
        bindPort: 9090,
        targetHost: "127.0.0.1",
        targetPort: 90
    )
    model.archive = WorkspaceArchive(
        workspaces: [workspace],
        portForwards: [forward]
    )

    let initialCount = model.workspaceActivityIndexDeriveCount
    _ = model.workspaceActivity(workspace)
    _ = model.consoleActivityTotals
    _ = model.workspaceActivities
    #expect(model.workspaceActivityIndexDeriveCount == initialCount + 1)

    model.forwards.markFailed(forward.id, message: "forward failed")
    let updated = model.workspaceActivity(workspace)
    #expect(model.workspaceActivityIndexDeriveCount == initialCount + 2)
    #expect(updated.failureMessages == ["forward failed"])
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

@MainActor
@Test func displayHostResolutionDoesNotRunPrivateKeyHealthChecks() throws {
    let model = managementModel()
    let missingPath = "/tmp/sunshell-missing-\(UUID().uuidString)"
    let key = SSHPrivateKeyReference(name: "Missing", filePath: missingPath)
    let host = HostProfile(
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

    let resolved = try #require(model.resolvedHost(host.id))
    #expect(resolved.authentication.privateKeyPath == missingPath)
    #expect(throws: (any Error).self) {
        try model.usableMaterializedHost(host)
    }
}

@MainActor
@Test func privateKeyQuickConnectCompletesMainActorPreflightWithoutReentry() async throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let keyURL = directory.appending(path: "id_connect")
    let terminationStatus = try await Task.detached {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh-keygen")
        process.arguments = ["-q", "-t", "ed25519", "-N", "", "-f", keyURL.path]
        try process.run()
        process.waitUntilExit()
        return process.terminationStatus
    }.value
    #expect(terminationStatus == 0)

    let model = managementModel()
    let key = SSHPrivateKeyReference(name: "Deploy", filePath: keyURL.path)
    let host = HostProfile(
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

    model.connectFromConsole(host, startRuntime: false)

    let workspace = try #require(model.regularWorkspaces.first)
    let session = try #require(workspace.tabs.first?.paneTree.terminalSessions.first)
    #expect(model.hostForSession(session)?.authentication.privateKeyPath == keyURL.path)
    #expect(model.destination == .workspace(workspace.id))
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

@Test func manuallyEnteredSSHKeyIsValidatedAndStoredWithPrivatePermissions() throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let sourceURL = directory.appending(path: "source-key")
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh-keygen")
    process.arguments = ["-q", "-t", "ed25519", "-N", "", "-f", sourceURL.path]
    try process.run()
    process.waitUntilExit()
    #expect(process.terminationStatus == 0)

    let privateKeyText = try String(contentsOf: sourceURL, encoding: .utf8)
    let inspection = SSHPrivateKeyInspector.inspect(privateKeyText: privateKeyText)
    #expect(inspection.health == .usable)
    #expect(inspection.fingerprint?.hasPrefix("SHA256:") == true)
    #expect(SSHPrivateKeyInspector.inspect(privateKeyText: "not a key").health.isUsable == false)

    let keyID = UUID()
    let storedURL = try SSHManagedPrivateKeyStore.importKey(
        privateKeyText,
        id: keyID,
        baseDirectory: directory
    )
    let reference = SSHPrivateKeyReference(
        id: keyID,
        name: "Pasted",
        filePath: storedURL.path
    )
    #expect(SSHManagedPrivateKeyStore.owns(reference, baseDirectory: directory))
    let attributes = try FileManager.default.attributesOfItem(atPath: storedURL.path)
    #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
    #expect(SSHPrivateKeyInspector.inspect(filePath: storedURL.path).health == .usable)

    let archive = WorkspaceArchive(workspaces: [], sshPrivateKeys: [reference])
    let encoded = try JSONEncoder().encode(archive)
    #expect(!String(decoding: encoded, as: UTF8.self).contains("BEGIN OPENSSH PRIVATE KEY"))

    try SSHManagedPrivateKeyStore.removeManagedKey(
        reference,
        baseDirectory: directory
    )
    #expect(!FileManager.default.fileExists(atPath: storedURL.path))
}

@Test func sshPrivateKeyInspectionServiceCachesAndInvalidatesWhenPermissionsChange() async throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let keyURL = directory.appending(path: "id_cached")
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh-keygen")
    process.arguments = ["-q", "-t", "ed25519", "-N", "", "-f", keyURL.path]
    try process.run()
    process.waitUntilExit()
    #expect(process.terminationStatus == 0)

    let service = SSHPrivateKeyInspectionService()
    let first = await service.inspection(filePath: keyURL.path)
    let cached = await service.inspection(filePath: keyURL.path)
    #expect(first.health == .usable)
    #expect(cached == first)
    #expect(await service.executionCount == 1)

    try FileManager.default.setAttributes(
        [.posixPermissions: 0o644],
        ofItemAtPath: keyURL.path
    )
    let invalidated = await service.inspection(filePath: keyURL.path)
    #expect(invalidated.health == .unsafePermissions(0o644))
    #expect(await service.executionCount == 2)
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

@MainActor
@Test func deletingAPreviouslyOpenWorkspaceFromTheConsoleStaysInTheConsole() {
    let workspace = Workspace(name: "Deploy")
    let model = managementModel()
    model.archive = WorkspaceArchive(workspaces: [workspace])
    model.selectedWorkspaceID = workspace.id
    model.destination = .console(.workspaces)

    model.deleteWorkspace(workspace)

    #expect(model.regularWorkspaces.isEmpty)
    #expect(model.selectedWorkspaceID == nil)
    #expect(model.destination == .console(.workspaces))
}

@MainActor
@Test func creatingAndInstantiatingFromConsoleDoNotStartOrOpenRuntimes() throws {
    let model = managementModel()
    let created = model.createWorkspace(named: "Blank")
    #expect(model.destination == .console(.overview))
    #expect(model.selectedWorkspaceID == nil)
    #expect(model.runtimes.runtimes.isEmpty)

    let template = try model.saveWorkspaceAsTemplate(created, name: "Reusable")
    let instantiated = try #require(model.instantiateTemplate(template, open: false))
    #expect(instantiated.id != created.id)
    #expect(model.destination == .console(.overview))
    #expect(model.selectedWorkspaceID == nil)
    #expect(model.runtimes.runtimes.isEmpty)
}

@MainActor
@Test func stoppingWorkspaceKeepsLayoutAndMarksSessionsDisconnected() async throws {
    let model = managementModel()
    let session = TerminalSession(
        kind: .ssh(hostID: UUID()),
        title: "Server",
        state: .connected
    )
    let workspace = Workspace(
        name: "Running",
        paneTree: .terminal(session),
        activePaneID: session.id
    )
    model.archive = WorkspaceArchive(workspaces: [workspace])

    await model.stopWorkspace(workspace.id)

    let saved = try #require(model.regularWorkspaces.first)
    #expect(saved.id == workspace.id)
    #expect(saved.allTerminalIDs == workspace.allTerminalIDs)
    #expect(saved.tabs.first?.paneTree.terminalSessions.first?.state == .disconnected)
    #expect(model.destination == .console(.overview))
}

@Test func agentInstallerUsesOfficialPackagesAndNoEmbeddedCredentials() throws {
    let codex = try AgentInstallationService.installationScript(for: .codexCLI)
    let claude = try AgentInstallationService.installationScript(for: .claudeCode)

    #expect(codex.contains("npm install --global @openai/codex"))
    #expect(codex.contains("command -v codex"))
    #expect(claude.contains("npm install --global @anthropic-ai/claude-code"))
    #expect(claude.contains("command -v claude"))
    #expect(!codex.localizedCaseInsensitiveContains("api_key"))
    #expect(!claude.localizedCaseInsensitiveContains("api_key"))
    #expect(throws: (any Error).self) {
        try AgentInstallationService.installationScript(for: .custom)
    }
}

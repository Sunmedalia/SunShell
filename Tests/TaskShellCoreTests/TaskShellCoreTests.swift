import Foundation
import Testing
@testable import TaskShellCore
#if canImport(Darwin)
import Darwin
#endif

@Test func paneTreeCanSplitAndCollapse() {
    let initial = TerminalSession(title: "one")
    let second = TerminalSession(title: "two")
    let split = PaneNode.terminal(initial).splitting(terminalID: initial.id, axis: .horizontal, newSession: second)
    #expect(split.terminalIDs == [initial.id, second.id])
    #expect(split.removing(terminalID: initial.id)?.terminalIDs == [second.id])
}

@Test func removingDraggedPanePromotesItsNeighborIntoTheVacatedSpace() {
    let leading = TerminalSession(title: "leading")
    let dragged = TerminalSession(title: "dragged")
    let trailing = TerminalSession(title: "trailing")
    let branch = PaneNode.split(id: UUID(), axis: .vertical, ratio: 0.5,
                                first: .terminal(dragged), second: .terminal(trailing))
    let tree = PaneNode.split(id: UUID(), axis: .horizontal, ratio: 0.4,
                              first: .terminal(leading), second: branch)

    let preview = tree.removing(terminalID: dragged.id)

    #expect(preview?.terminalIDs == [leading.id, trailing.id])
    guard case .split(_, .horizontal, 0.4, .terminal(let retained), .terminal(let promoted)) = preview else {
        Issue.record("Expected the trailing sibling to fill the dragged pane's branch")
        return
    }
    #expect(retained.id == leading.id)
    #expect(promoted.id == trailing.id)
}

@Test func workspaceTabsCanBeDraggedToEitherEndWithoutChangingIdentity() throws {
    let first = WorkspaceTab(title: "one")
    let second = WorkspaceTab(title: "two")
    let third = WorkspaceTab(title: "three")
    var workspace = Workspace(name: "tabs", tabs: [first, second, third], activeTabID: second.id)
    workspace.moveTab(first.id, to: third.id)
    #expect(workspace.tabs.map(\.id) == [second.id, third.id, first.id])
    #expect(workspace.activeTabID == second.id)
    workspace.moveTab(first.id, to: second.id)
    #expect(workspace.tabs.map(\.id) == [first.id, second.id, third.id])
}

@Test func workspaceTabCanDockAsAWholeTreeWithoutChangingTerminalIdentity() throws {
    let left = TerminalSession(title: "left")
    let nestedA = TerminalSession(title: "nested-a")
    let nestedB = TerminalSession(title: "nested-b")
    let sourceTree = PaneNode.split(id: UUID(), axis: .vertical, ratio: 0.4,
                                    first: .terminal(nestedA), second: .terminal(nestedB))
    let target = WorkspaceTab(title: "target", paneTree: .terminal(left), activePaneID: left.id)
    let source = WorkspaceTab(title: "source", paneTree: sourceTree, activePaneID: nestedB.id)
    var workspace = Workspace(name: "dock", tabs: [target, source], activeTabID: target.id)
    let docked = workspace.dockTab(source.id, onto: target.id, edge: .right)
    #expect(docked)
    #expect(workspace.tabs.count == 1)
    #expect(workspace.activeTabID == target.id)
    #expect(workspace.activeTab?.activePaneID == nestedB.id)
    #expect(workspace.activeTab?.paneTree.terminalIDs == [left.id, nestedA.id, nestedB.id])
    guard case .split(_, let axis, let ratio, let first, let second) = workspace.activeTab?.paneTree else {
        Issue.record("Expected docked split"); return
    }
    #expect(axis == .horizontal)
    #expect(ratio == 0.5)
    #expect(first.terminalIDs == [left.id])
    #expect(second.terminalIDs == [nestedA.id, nestedB.id])
}

@Test func tabDockEdgesControlSplitAxisAndOrdering() {
    for edge in TabDockEdge.allCases {
        let targetSession = TerminalSession(title: "target")
        let sourceSession = TerminalSession(title: "source")
        let target = WorkspaceTab(title: "target", paneTree: .terminal(targetSession))
        let source = WorkspaceTab(title: "source", paneTree: .terminal(sourceSession))
        var workspace = Workspace(name: "dock", tabs: [source, target], activeTabID: target.id)
        let docked = workspace.dockTab(source.id, onto: target.id, edge: edge)
        #expect(docked)
        guard case .split(_, let axis, _, let first, let second) = workspace.activeTab?.paneTree else {
            Issue.record("Expected split for \(edge)"); continue
        }
        #expect(axis == (edge == .left || edge == .right ? .horizontal : .vertical))
        let expectedFirst = edge == .left || edge == .top ? sourceSession.id : targetSession.id
        #expect(first.firstTerminalID == expectedFirst)
        #expect(Set(first.terminalIDs + second.terminalIDs) == Set([sourceSession.id, targetSession.id]))
    }
}

@Test func tabDocksBesideTheExactHoveredPane() {
    let left = TerminalSession(title: "left")
    let right = TerminalSession(title: "right")
    let incoming = TerminalSession(title: "incoming")
    let target = WorkspaceTab(title: "target",
                              paneTree: .split(id: UUID(), axis: .horizontal, ratio: 0.5,
                                               first: .terminal(left), second: .terminal(right)),
                              activePaneID: left.id)
    let source = WorkspaceTab(title: "source", paneTree: .terminal(incoming), activePaneID: incoming.id)
    var workspace = Workspace(name: "Dock", tabs: [target, source], activeTabID: target.id)

    let dockedSuccessfully = workspace.dockTab(source.id, onto: target.id, adjacentTo: right.id, edge: .bottom)
    #expect(dockedSuccessfully)
    guard case .split(_, .horizontal, _, .terminal(let retainedLeft), let rightBranch) = workspace.tabs[0].paneTree,
          case .split(_, .vertical, _, .terminal(let retainedRight), .terminal(let docked)) = rightBranch else {
        Issue.record("Expected the source tab below the hovered right pane")
        return
    }
    #expect(retainedLeft.id == left.id)
    #expect(retainedRight.id == right.id)
    #expect(docked.id == incoming.id)
}

@Test func splitPaneCanBeRestoredToTabWithoutChangingRuntimeIdentity() {
    let first = TerminalSession(title: "first")
    let second = TerminalSession(title: "second")
    let tab = WorkspaceTab(title: "combined",
                           paneTree: .split(id: UUID(), axis: .vertical, ratio: 0.4,
                                            first: .terminal(first), second: .terminal(second)),
                           activePaneID: second.id)
    var workspace = Workspace(name: "Restore", tabs: [tab], activeTabID: tab.id)

    let restoredSuccessfully = workspace.restorePaneAsTab(second.id, from: tab.id)
    #expect(restoredSuccessfully)
    #expect(workspace.tabs.count == 2)
    #expect(workspace.tabs[0].paneTree.terminalIDs == [first.id])
    #expect(workspace.tabs[1].paneTree.terminalIDs == [second.id])
    #expect(workspace.activeTabID == workspace.tabs[1].id)
}

@Test func splitPaneRestoresAtTheExactRequestedTabInsertionSlot() {
    let before = WorkspaceTab(title: "before")
    let first = TerminalSession(title: "first")
    let second = TerminalSession(title: "second")
    let split = WorkspaceTab(
        title: "split",
        paneTree: .split(
            id: UUID(),
            axis: .horizontal,
            ratio: 0.5,
            first: .terminal(first),
            second: .terminal(second)
        ),
        activePaneID: second.id
    )
    let after = WorkspaceTab(title: "after")
    var workspace = Workspace(
        name: "Exact insertion",
        tabs: [before, split, after],
        activeTabID: split.id
    )

    let restored = workspace.restorePaneAsTab(second.id, from: split.id, at: 0)
    #expect(restored)
    #expect(workspace.tabs[0].paneTree.terminalIDs == [second.id])
    #expect(workspace.tabs[1].id == before.id)
    #expect(workspace.tabs[2].paneTree.terminalIDs == [first.id])
    #expect(workspace.tabs[3].id == after.id)
}

@Test func splitPaneCanBeRedockedDirectlyWithoutUsingTheTabBar() {
    let top = TerminalSession(title: "top")
    let bottom = TerminalSession(title: "bottom")
    let tab = WorkspaceTab(title: "layout",
                           paneTree: .split(id: UUID(), axis: .vertical, ratio: 0.5,
                                            first: .terminal(top), second: .terminal(bottom)),
                           activePaneID: bottom.id)
    var workspace = Workspace(name: "Direct redock", tabs: [tab], activeTabID: tab.id)

    let redocked = workspace.dockPane(bottom.id, from: tab.id, onto: tab.id,
                                      adjacentTo: top.id, edge: .left)

    #expect(redocked)
    #expect(workspace.tabs.count == 1)
    #expect(workspace.activeTab?.activePaneID == bottom.id)
    #expect(workspace.activeTab?.paneTree.terminalIDs == [bottom.id, top.id])
    guard case .split(_, .horizontal, 0.5, .terminal(let moved), .terminal(let retained)) =
            workspace.activeTab?.paneTree else {
        Issue.record("Expected a direct left/right re-dock")
        return
    }
    #expect(moved.id == bottom.id)
    #expect(retained.id == top.id)
}

@Test func restoredPaneTabCanBeDockedAgainWithoutChangingRuntimeIdentity() throws {
    let first = TerminalSession(title: "first")
    let second = TerminalSession(title: "second")
    let combined = WorkspaceTab(title: "combined",
                                paneTree: .split(id: UUID(), axis: .horizontal, ratio: 0.5,
                                                 first: .terminal(first), second: .terminal(second)),
                                activePaneID: second.id)
    var workspace = Workspace(name: "Redock", tabs: [combined], activeTabID: combined.id)

    let restored = workspace.restorePaneAsTab(second.id, from: combined.id)
    #expect(restored)
    let restoredTabID = try #require(workspace.tabs.first { $0.paneTree.terminalIDs == [second.id] }?.id)
    let redocked = workspace.dockTab(restoredTabID, onto: combined.id,
                                     adjacentTo: first.id, edge: .right)
    #expect(redocked)

    #expect(workspace.tabs.count == 1)
    #expect(workspace.activeTabID == combined.id)
    #expect(workspace.activeTab?.paneTree.terminalIDs == [first.id, second.id])
}

@Test func terminalAppearanceProfileUsesSunShellDefaults() {
    let profile = TerminalAppearanceProfile()
    #expect(profile.fontFamily == "Menlo")
    #expect(profile.fontSize == 13)
    #expect(!profile.fontThicken)
    #expect(profile.backgroundOpacity == 1)
    #expect(profile.backgroundBlur == 0)
    #expect(profile.scrollbackLines == 7_812)
    #expect(profile.cursorStyle == "block")
    #expect(!profile.cursorBlink)
    #expect(!profile.copyOnSelect)
    #expect(profile.optionAsAlt)
    #expect(profile.paddingX == 4)
    #expect(profile.paddingY == 4)
}

@Test func paneTreeSupportsDirectionalNavigationRatioAndEqualize() throws {
    let left = TerminalSession(title: "left")
    let upper = TerminalSession(title: "upper")
    let lower = TerminalSession(title: "lower")
    let nestedID = UUID(), rootID = UUID()
    let right = PaneNode.split(id: nestedID, axis: .vertical, ratio: 0.7,
                               first: .terminal(upper), second: .terminal(lower))
    let tree = PaneNode.split(id: rootID, axis: .horizontal, ratio: 0.6,
                              first: .terminal(left), second: right)
    #expect(tree.neighbor(of: left.id, direction: .right) == upper.id)
    #expect(tree.neighbor(of: upper.id, direction: .down) == lower.id)
    let updated = tree.updatingSplit(id: rootID, ratio: 0.75)
    let rect = try #require(updated.terminalRects()[left.id])
    #expect(abs(rect.width - 0.75) < 0.0001)
    let equalized = updated.equalizingSplits().terminalRects()
    #expect(abs(try #require(equalized[left.id]).width - 0.5) < 0.0001)
    #expect(abs(try #require(equalized[upper.id]).height - 0.5) < 0.0001)
}

@Test func workspaceTemplateCapturePreservesContextAndRemapsEveryIdentity() throws {
    let local = TerminalSession(title: "Local", directoryIntent: "/tmp/project", colorMark: "amber",
                                linkedSnippetIDs: [UUID()], sftpDirectory: "/remote", state: .connected,
                                isRecording: true)
    let hostID = UUID()
    let remote = TerminalSession(kind: .ssh(hostID: hostID), title: "Deploy", directoryIntent: "/srv/app",
                                 colorMark: "mint", state: .connected, isRecording: true)
    let tree = PaneNode.split(id: UUID(), axis: .horizontal, ratio: 0.63,
                              first: .terminal(local), second: .terminal(remote))
    let tab = WorkspaceTab(title: "Release", paneTree: tree, activePaneID: remote.id)
    let source = Workspace(name: "Release", tabs: [tab], activeTabID: tab.id,
                           inspectorVisible: true, activeInspector: .processes,
                           notesMarkdown: "# Checklist", restorePolicy: .ask)
    let forward = PortForward(name: "database", sessionID: remote.id, kind: .local,
                              bindPort: 15432, targetHost: "db", targetPort: 5432,
                              restoreRequested: true)
    let result = WorkspaceTemplateService.capture(workspace: source, portForwards: [forward], name: "Release template")

    #expect(result.workspace.isTemplate)
    #expect(result.workspace.name == "Release template")
    #expect(result.workspace.notesMarkdown == source.notesMarkdown)
    #expect(result.workspace.activeInspector == .processes)
    #expect(result.workspace.restorePolicy == .ask)
    #expect(Set(result.workspace.allTerminalIDs).isDisjoint(with: source.allTerminalIDs))
    #expect(result.workspace.activeTab?.paneTree.id != source.activeTab?.paneTree.id)
    #expect(result.workspace.activeTab?.activePaneID == result.sessionIDMap[remote.id])
    let sessions = result.workspace.activeTab?.paneTree.terminalSessions ?? []
    #expect(sessions.allSatisfy { $0.state == .idle && !$0.isRecording })
    #expect(sessions.first(where: { $0.title == "Deploy" })?.directoryIntent == "/srv/app")
    #expect(result.portForwards.first?.sessionID == result.sessionIDMap[remote.id])
    #expect(result.portForwards.first?.restoreRequested == false)
    #expect(result.portForwards.first?.id != forward.id)
}

@Test func workspaceTemplateInstantiationIsIndependentAndReconnectsSSH() throws {
    let local = TerminalSession(title: "Local")
    let remote = TerminalSession(kind: .ssh(hostID: UUID()), title: "Remote", state: .disconnected)
    let tree = PaneNode.split(id: UUID(), axis: .vertical, ratio: 0.4,
                              first: .terminal(local), second: .terminal(remote))
    let template = Workspace(name: "Maintenance", paneTree: tree, activePaneID: remote.id,
                             notesMarkdown: "starter", isTemplate: true)
    let forward = PortForward(name: "SOCKS", sessionID: remote.id, kind: .dynamic,
                              bindPort: 1080, restoreRequested: true)
    let first = WorkspaceTemplateService.instantiate(template: template, portForwards: [forward], name: "Maintenance")
    let second = WorkspaceTemplateService.instantiate(template: template, portForwards: [forward], name: "Maintenance 2")

    #expect(!first.workspace.isTemplate)
    #expect(Set(first.workspace.allTerminalIDs).isDisjoint(with: second.workspace.allTerminalIDs))
    #expect(first.workspace.id != second.workspace.id)
    #expect(first.workspace.tabs.first?.id != second.workspace.tabs.first?.id)
    let firstSessions = first.workspace.activeTab?.paneTree.terminalSessions ?? []
    #expect(firstSessions.first(where: { $0.title == "Local" })?.state == .idle)
    #expect(firstSessions.first(where: { $0.title == "Remote" })?.state == .connecting)
    #expect(first.portForwards.first?.restoreRequested == false)
    #expect(first.portForwards.first?.sessionID == first.sessionIDMap[remote.id])
    #expect(template.isTemplate)
    #expect(remote.state == .disconnected)
}

@Test func workspaceDuplicationDisconnectsSSHAndRemapsEveryIdentity() throws {
    let local = TerminalSession(title: "Local", state: .connected)
    let remote = TerminalSession(
        kind: .ssh(hostID: UUID()),
        title: "Remote",
        state: .connected
    )
    let tree = PaneNode.split(
        id: UUID(),
        axis: .horizontal,
        ratio: 0.5,
        first: .terminal(local),
        second: .terminal(remote)
    )
    let source = Workspace(name: "Deploy", paneTree: tree, activePaneID: remote.id)
    let forward = PortForward(
        name: "Web",
        sessionID: remote.id,
        kind: .local,
        bindPort: 8080,
        targetHost: "127.0.0.1",
        targetPort: 80,
        restoreRequested: true
    )

    let result = WorkspaceTemplateService.duplicate(
        workspace: source,
        portForwards: [forward],
        name: "Deploy Copy"
    )

    #expect(!result.workspace.isTemplate)
    #expect(Set(result.workspace.allTerminalIDs).isDisjoint(with: source.allTerminalIDs))
    let sessions = result.workspace.tabs.flatMap(\.paneTree.terminalSessions)
    #expect(sessions.first(where: { $0.title == "Local" })?.state == .idle)
    #expect(sessions.first(where: { $0.title == "Remote" })?.state == .disconnected)
    #expect(result.portForwards.first?.restoreRequested == false)
    #expect(result.portForwards.first?.sessionID == result.sessionIDMap[remote.id])
}

@Test func workspaceTemplateNamesUseStableNumericSuffixes() {
    #expect(WorkspaceTemplateService.availableName("Release", existingNames: []) == "Release")
    #expect(WorkspaceTemplateService.availableName("Release", existingNames: ["release"]) == "Release 2")
    #expect(WorkspaceTemplateService.availableName("Release", existingNames: ["Release", "Release 2"]) == "Release 3")
}

@Test func schemaV7MigratesConnectionGroupsAndPrivateKeyReferences() async throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    let store = WorkspaceStore(baseDirectory: directory)
    let sharedSecretID = "host.shared-key"
    let first = HostProfile(
        name: "Production",
        host: "prod.example",
        username: "deploy",
        authentication: .init(
            kind: .privateKey,
            secretID: sharedSecretID,
            privateKeyPath: "~/.ssh/id_ed25519",
            secretStorage: .keychain
        ),
        group: " Operations "
    )
    let second = HostProfile(
        name: "Staging",
        host: "staging.example",
        username: "deploy",
        authentication: .init(
            kind: .privateKey,
            secretID: sharedSecretID,
            privateKeyPath: "~/.ssh/id_ed25519",
            secretStorage: .keychain
        ),
        group: "operations"
    )
    let distinctSecret = HostProfile(
        name: "Recovery",
        host: "recovery.example",
        username: "root",
        authentication: .init(
            kind: .privateKey,
            secretID: "host.recovery-key",
            privateKeyPath: "~/.ssh/id_ed25519"
        ),
        group: "Recovery"
    )
    let archive = WorkspaceArchive(
        schemaVersion: 7,
        workspaces: [],
        hosts: [first, second, distinctSecret]
    )
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    let dataURL = await store.dataURL
    try FileManager.default.createDirectory(
        at: dataURL.deletingLastPathComponent(),
        withIntermediateDirectories: true
    )
    try encoder.encode(archive).write(to: dataURL)

    let migrated = try await store.load()

    #expect(migrated.schemaVersion == WorkspaceArchive.currentSchemaVersion)
    #expect(migrated.connectionGroups.map(\.name) == ["Operations", "Recovery"])
    #expect(migrated.hosts[0].groupID == migrated.hosts[1].groupID)
    #expect(migrated.hosts[0].groupID != migrated.hosts[2].groupID)
    #expect(migrated.sshPrivateKeys.count == 2)
    #expect(migrated.hosts[0].authentication.privateKeyID
        == migrated.hosts[1].authentication.privateKeyID)
    #expect(migrated.hosts[0].authentication.privateKeyID
        != migrated.hosts[2].authentication.privateKeyID)

    let resolved = try migrated.hosts[0].resolvingPrivateKey(in: migrated.sshPrivateKeys)
    #expect(resolved.authentication.privateKeyPath?
        .hasSuffix("/.ssh/id_ed25519") == true)
    #expect(resolved.authentication.secretID == sharedSecretID)
    #expect(resolved.authentication.secretStorage == .keychain)
    let privateKeyID = try #require(resolved.authentication.privateKeyID)
    #expect(resolved.credentialOwner == .privateKey(privateKeyID))

    let persisted = try String(contentsOf: dataURL, encoding: .utf8)
    #expect(!persisted.contains("PRIVATE KEY-----"))
}

@Test func shellQuotingDoesNotAllowCommandInjection() {
    #expect(ShellQuoting.directoryRestoreCommand("/tmp/a'b; rm -rf /") == "cd -- '/tmp/a'\\''b; rm -rf /'")
}

@Test func terminalFileEditorPrefersVimAndSafelyQuotesThePath() {
    let command = ShellQuoting.preferredTextEditorCommand("/tmp/a'b; touch /tmp/injected")
    #expect(command == "if command -v vim >/dev/null 2>&1; then vim -- '/tmp/a'\\''b; touch /tmp/injected'; "
        + "else vi -- '/tmp/a'\\''b; touch /tmp/injected'; fi")
}

@Test func terminalFileEditorCanReplaceItsDedicatedShellProcess() {
    let command = ShellQuoting.preferredTextEditorExecCommand("/tmp/a'b; touch /tmp/injected")
    #expect(command == "if command -v vim >/dev/null 2>&1; then exec vim -- '/tmp/a'\\''b; touch /tmp/injected'; "
        + "else exec vi -- '/tmp/a'\\''b; touch /tmp/injected'; fi")
}

@Test func removedInspectorPanelsMigrateToProcesses() throws {
    let decoder = JSONDecoder()
    let snippets = try decoder.decode(InspectorPanel.self, from: Data(#""snippets""#.utf8))
    let notes = try decoder.decode(InspectorPanel.self, from: Data(#""notes""#.utf8))
    #expect(snippets == .processes)
    #expect(notes == .processes)
}

@Test func archiveRoundTripsWithoutSecrets() async throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    let store = WorkspaceStore(baseDirectory: directory)
    let passwordReference = AuthenticationReference(kind: .password, secretID: "keychain-only")
    let host = HostProfile(name: "prod", host: "prod.example", username: "dev", authentication: passwordReference)
    let workspace = Workspace(name: "Deploy")
    let sessionID = workspace.activeTab?.activePaneID ?? UUID()
    let forward = PortForward(name: "database", sessionID: sessionID, kind: .local,
                              bindPort: 15432, targetHost: "127.0.0.1", targetPort: 5432,
                              restoreRequested: true)
    let archive = WorkspaceArchive(workspaces: [workspace], hosts: [host], portForwards: [forward])
    try await store.save(archive)
    let restored = try await store.load()
    #expect(restored.hosts.first?.authentication.secretID == "keychain-only")
    #expect(restored.portForwards.first?.id == forward.id)
    #expect(restored.portForwards.first?.restoreRequested == true)
    let dataURL = await store.dataURL
    let raw = try String(contentsOf: dataURL, encoding: .utf8)
    #expect(!raw.contains("passwordValue"))
}

@Test func workspaceStoreRecoversFromCorruptPrimaryAndUsesPrivatePermissions() async throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: "sunshell-store-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = WorkspaceStore(baseDirectory: directory)
    try await store.save(WorkspaceArchive(workspaces: [Workspace(name: "Recovery")]))
    try await store.save(WorkspaceArchive(workspaces: [Workspace(name: "Current")]))
    let dataURL = await store.dataURL
    try Data("not-json".utf8).write(to: dataURL, options: .atomic)

    let restored = try await store.load()
    #expect(restored.workspaces.first?.name == "Recovery")
    let directoryMode = try #require(
        FileManager.default.attributesOfItem(atPath: directory.path)[.posixPermissions] as? NSNumber
    )
    let snapshotURL = await store.snapshotURL
    let snapshotMode = try #require(
        FileManager.default.attributesOfItem(atPath: snapshotURL.path)[.posixPermissions] as? NSNumber
    )
    #expect(directoryMode.intValue & 0o777 == 0o700)
    #expect(snapshotMode.intValue & 0o777 == 0o600)
}

@Test func importsConcreteSSHHostsOnly() {
    let config = """
    Host web
      HostName 10.0.0.4
      User deploy
      Port 2202
      IdentityFile ~/.ssh/id_ed25519
    Host *.internal
      User admin
    """
    let hosts = OpenSSHConfigImporter.parse(config)
    #expect(hosts.count == 1)
    #expect(hosts[0].host == "10.0.0.4")
    #expect(hosts[0].port == 2202)
    #expect(hosts[0].engine == .openSSH)
}

@Test func importsMultipleAliasesAndIncludedFiles() throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    let includes = root.appending(path: "conf.d")
    try FileManager.default.createDirectory(at: includes, withIntermediateDirectories: true)
    try "Host api web\n  HostName shared.internal\n  User deploy\n".write(
        to: includes.appending(path: "services.conf"), atomically: true, encoding: .utf8)
    try "Include conf.d/*\nMatch host blocked\n  User ignored\n".write(
        to: root.appending(path: "config"), atomically: true, encoding: .utf8)
    let hosts = try OpenSSHConfigImporter.load(url: root.appending(path: "config"))
    #expect(hosts.map(\.name) == ["api", "web"])
    #expect(hosts.allSatisfy { $0.host == "shared.internal" && $0.username == "deploy" })
}

@Test func openSSHInvocationUsesSafeStructuredArguments() throws {
    let jump = HostProfile(name: "jump", host: "jump.example", username: "ops")
    let target = HostProfile(name: "db", host: "db.internal", port: 2222, username: "dba")
    let invocation = try OpenSSHInvocation.make(profile: target, jumpHosts: [jump])
    #expect(invocation.executable == "/usr/bin/ssh")
    #expect(invocation.arguments.contains(where: {
        $0.contains("ProxyCommand=")
            && $0.contains("ops@jump.example")
            && $0.contains("db.internal:2222")
    }))
    #expect(invocation.arguments.last == "dba@db.internal")
}

@Test func manualJumpRouteCarriesEachHostsManagedAuthentication() throws {
    let gateway = HostProfile(
        name: "gateway",
        host: "gateway.example",
        port: 2201,
        username: "gateway-user",
        authentication: .init(
            kind: .privateKey,
            privateKeyPath: "/managed keys/gateway"
        )
    )
    let relay = HostProfile(
        name: "relay",
        host: "relay.internal",
        port: 2202,
        username: "relay-user",
        authentication: .init(kind: .password)
    )
    let target = HostProfile(
        name: "target",
        host: "target.internal",
        port: 2203,
        username: "target-user",
        authentication: .init(kind: .password)
    )

    let invocation = try OpenSSHInvocation.makeRemoteCommand(
        profile: target,
        jumpHosts: [gateway, relay],
        command: "true",
        allocateTTY: false
    )
    let route = try #require(invocation.arguments.first(where: {
        $0.hasPrefix("ProxyCommand=")
    }))

    #expect(route.contains("/managed keys/gateway"))
    #expect(route.contains("IdentitiesOnly=yes"))
    #expect(route.contains("gateway-user@gateway.example"))
    #expect(route.contains("relay-user@relay.internal"))
    #expect(route.contains("PreferredAuthentications=keyboard-interactive,password"))
    #expect(route.contains("relay.internal:2202"))
    #expect(route.contains("target.internal:2203"))
    #expect(!invocation.arguments.contains("-J"))
}

@Test func hostProfileNormalizationRepairsInvisibleConnectionWhitespace() throws {
    let profile = HostProfile(
        name: "  Production  ", host: "  example.com \n", port: 2200, username: " deploy\t",
        authentication: .init(kind: .privateKey, privateKeyPath: " ~/.ssh/id_ed25519 \n"),
        tags: [" prod ", "  "], group: " ops ", openSSHSource: .manual
    )
    let normalized = profile.normalizedForConnection()
    #expect(normalized.id == profile.id)
    #expect(normalized.name == "Production")
    #expect(normalized.host == "example.com")
    #expect(normalized.username == "deploy")
    #expect(normalized.authentication.privateKeyPath == "~/.ssh/id_ed25519")
    #expect(normalized.tags == ["prod"])
    #expect(normalized.group == "ops")

    let invocation = try OpenSSHInvocation.make(profile: profile)
    #expect(invocation.arguments.last == "deploy@example.com")
}

@Test func transportSelectionKeepsOpenSSHCompatibilityBoundaries() {
    let password = AuthenticationReference(kind: .password)
    let managed = HostProfile(name: "managed", host: "host", username: "dev",
                              authentication: password, engine: .citadel)
    #expect(TransportSelectionPolicy.select(profile: managed, isCitadelAvailable: true)
        == .init(engine: .citadel, reason: .requested))
    #expect(TransportSelectionPolicy.select(profile: managed, isCitadelAvailable: false)
        == .init(engine: .openSSH, reason: .macOS14Compatibility))

    let agent = HostProfile(name: "agent", host: "host", username: "dev",
                            authentication: .init(kind: .agent), engine: .citadel)
    #expect(TransportSelectionPolicy.select(profile: agent, isCitadelAvailable: true)
        == .init(engine: .openSSH, reason: .agentAuthentication))

    let alias = HostProfile(name: "alias", host: "ignored", username: "ignored",
                            authentication: password, engine: .citadel,
                            openSSHSource: .configAlias("production"))
    #expect(TransportSelectionPolicy.select(profile: alias, isCitadelAvailable: true)
        == .init(engine: .openSSH, reason: .configAlias))
}

@Test func reconnectPolicyUsesBoundedExponentialDelays() {
    let policy = ReconnectPolicy()
    #expect(policy.delays == [1, 2, 4, 8, 15])
    #expect(policy.decision(for: .timeout, attempt: 0) == .retry(after: 1))
    #expect(policy.decision(for: .transport, attempt: 4) == .retry(after: 15))
    #expect(policy.decision(for: .transport, attempt: 5) == .stop(.transport))
    #expect(policy.decision(for: .authentication, attempt: 0) == .stop(.authentication))
    #expect(policy.decision(for: .hostKey, attempt: 0) == .stop(.hostKey))
    #expect(policy.decision(for: .proxy, attempt: 0) == .stop(.proxy))
    #expect(policy.decision(for: .timeout, attempt: 0, wasRequested: true) == .stop(.timeout))
}

@Test func sshFailureClassifierSeparatesRetryableAndPermanentFailures() {
    #expect(SSHFailureClassifier.classify(output: "ssh: Could not resolve hostname demo") == .dns)
    #expect(SSHFailureClassifier.classify(output: "connect to host demo port 22: Connection timed out") == .timeout)
    #expect(SSHFailureClassifier.classify(output: "Permission denied (publickey,password).") == .authentication)
    #expect(SSHFailureClassifier.classify(output: "REMOTE HOST IDENTIFICATION HAS CHANGED!") == .hostKey)
    #expect(SSHFailureClassifier.classify(output: "Bad configuration option: example") == .configuration)
    #expect(SSHFailureClassifier.classify(
        output: "Connection closed by relay.example port 22\nConnection closed by UNKNOWN port 65535"
    ) == .proxy)
    #expect(SSHFailureClassifier.classify(output: "client_loop: send disconnect: Broken pipe") == .transport)
    #expect(SSHFailureClassifier.classify(output: "", wasCancelled: true) == .cancelled)
}

@Test func openSSHDirectoryIntentIsAnAuthenticatedRemoteCommand() throws {
    let profile = HostProfile(name: "server", host: "example.com", username: "root")
    let invocation = try OpenSSHInvocation.make(profile: profile, directoryIntent: "/srv/a'b; touch /tmp/no")
    let command = try #require(invocation.arguments.last)
    #expect(command.contains("cd -- '/srv/a'\\''b; touch /tmp/no'"))
    #expect(command.contains("exec \"${SHELL:-/bin/sh}\" -l"))
    #expect(invocation.arguments[invocation.arguments.count - 2] == "root@example.com")
}

@Test func hostKeyStoreImplementsTOFUAndChangeDetection() async throws {
    let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        .appending(path: "known-hosts.json")
    let store = HostKeyStore(url: url)
    #expect(try await store.check(host: "Example.COM", port: 22, fingerprint: "SHA256:first") == .firstUse)
    try await store.trust(host: "Example.COM", port: 22, fingerprint: "SHA256:first")
    #expect(try await store.check(host: "example.com", port: 22, fingerprint: "SHA256:first") == .trusted)
    #expect(try await store.check(host: "example.com", port: 22, fingerprint: "SHA256:changed")
        == .changed(previousFingerprint: "SHA256:first"))
    let record = try #require(try await store.trustedRecords().first)
    #expect(record.host == "example.com")
    #expect(record.fingerprint == "SHA256:first")
    let directoryMode = try #require(
        FileManager.default.attributesOfItem(
            atPath: url.deletingLastPathComponent().path
        )[.posixPermissions] as? NSNumber
    )
    let fileMode = try #require(
        FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions]
            as? NSNumber
    )
    #expect(directoryMode.intValue == 0o700)
    #expect(fileMode.intValue == 0o600)
}

@Test func emptyHostKeyStoreLoadsOnlyOnce() async throws {
    let directory = FileManager.default.temporaryDirectory
        .appending(path: "host-key-empty-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: directory) }
    try FileManager.default.createDirectory(
        at: directory,
        withIntermediateDirectories: false
    )
    let url = directory.appending(path: "known-hosts.json")
    try Data("{}".utf8).write(to: url)
    let store = HostKeyStore(url: url)

    #expect(try await store.trustedRecords().isEmpty)
    try Data("not valid JSON".utf8).write(to: url)
    #expect(try await store.trustedRecords().isEmpty)
}

@Test func resolvesNestedJumpHostsInDependencyOrder() throws {
    let gateway = HostProfile(name: "gateway", host: "gateway.example", username: "ops")
    let relay = HostProfile(name: "relay", host: "relay.internal", username: "ops", jumpHostIDs: [gateway.id])
    let target = HostProfile(name: "target", host: "db.internal", username: "dba", jumpHostIDs: [relay.id])
    let chain = try JumpHostResolver.resolve(for: target, hosts: [target, relay, gateway])
    #expect(chain.map(\.id) == [gateway.id, relay.id])
    let invocation = try OpenSSHInvocation.make(profile: target, jumpHosts: chain)
    let route = try #require(invocation.arguments.first(where: {
        $0.hasPrefix("ProxyCommand=")
    }))
    #expect(route.contains("ops@gateway.example"))
    #expect(route.contains("ops@relay.internal"))
    #expect(route.contains("relay.internal:22"))
    #expect(route.contains("db.internal:22"))
}

@Test func rejectsJumpHostCycles() throws {
    var first = HostProfile(name: "first", host: "first", username: "ops")
    let second = HostProfile(name: "second", host: "second", username: "ops", jumpHostIDs: [first.id])
    first.jumpHostIDs = [second.id]
    do {
        _ = try JumpHostResolver.resolve(for: first, hosts: [first, second])
        Issue.record("Expected a cycle error")
    } catch let error as JumpHostResolutionError {
        #expect(error == .cycle(first.id) || error == .cycle(second.id))
    }
}

@Test func configAliasInvocationDelegatesParsingToOpenSSH() throws {
    let host = HostProfile(name: "Production", host: "ignored", username: "ignored",
                           openSSHSource: .configAlias("prod-via-jump"))
    let invocation = try OpenSSHInvocation.make(profile: host)
    #expect(invocation.arguments == ["-tt", "prod-via-jump"])
    #expect(invocation.environment["TERM"] == "xterm-256color")
    #expect(invocation.environment["COLORTERM"] == "truecolor")
}

@Test func openSSHInvocationsCarryTrueColorTerminalEnvironment() throws {
    let host = HostProfile(name: "shell", host: "example.com", username: "root")
    let invocation = try OpenSSHInvocation.make(profile: host)
    #expect(invocation.environment["TERM"] == "xterm-256color")
    #expect(invocation.environment["COLORTERM"] == "truecolor")
    #expect(invocation.environment["TERM_PROGRAM"] == "SunShell")
}

@Test func proxyConfigurationUsesStructuredOpenSSHNetcatCommand() throws {
    let proxy = ProxyConfiguration(kind: .socks5, host: "127.0.0.1", port: 7890)
    let host = HostProfile(name: "proxied", host: "example.com", username: "root", proxy: proxy)
    let ssh = try OpenSSHInvocation.make(profile: host)
    let expected = "ProxyCommand=/usr/bin/nc -X 5 -x 127.0.0.1:7890 %h %p"
    #expect(ssh.arguments.contains(expected))
    #expect(try SFTPInvocation.make(profile: host).arguments.contains(expected))
    let sessionID = UUID()
    let forward = PortForward(name: "web", sessionID: sessionID, kind: .local,
                              bindPort: 8080, targetHost: "127.0.0.1", targetPort: 80)
    #expect(try OpenSSHForwardInvocation.make(forward: forward, profile: host).arguments.contains(expected))
    #expect(TransportSelectionPolicy.select(profile: host, isCitadelAvailable: true)
        == .init(engine: .openSSH, reason: .proxyCompatibility))
}

@Test func proxyConfigurationRejectsCommandInjection() throws {
    let proxy = ProxyConfiguration(kind: .http, host: "proxy;touch /tmp/pwned", port: 8080)
    let host = HostProfile(name: "unsafe", host: "example.com", username: "root", proxy: proxy)
    #expect(throws: (any Error).self) { try OpenSSHInvocation.make(profile: host) }
}

@Test func proxyAndJumpChainCannotSilentlyOverrideEachOther() throws {
    let jump = HostProfile(name: "jump", host: "jump.example", username: "root")
    let host = HostProfile(name: "target", host: "target.example", username: "root",
                           proxy: .init(kind: .socks5, host: "127.0.0.1", port: 1080))
    #expect(throws: (any Error).self) { try OpenSSHInvocation.make(profile: host, jumpHosts: [jump]) }
}

@Test func authenticationStorageDefaultsToSunShellForLegacyData() throws {
    let json = try #require(#"{"kind":"password","secretID":"legacy"}"#.data(using: .utf8))
    let decoded = try JSONDecoder().decode(AuthenticationReference.self, from: json)
    #expect(decoded.secretStorage == .sunShell)
    let keychain = AuthenticationReference(kind: .password, secretID: "new", secretStorage: .keychain)
    #expect(try JSONDecoder().decode(AuthenticationReference.self,
                                    from: JSONEncoder().encode(keychain)).secretStorage == .keychain)
}

@Test func importedSSHHostDefaultsToRootUsername() throws {
    let host = try #require(OpenSSHConfigImporter.parse("Host server\n  HostName example.com").first)
    #expect(host.username == "root")
}

@Test func snippetExpansionRequiresValuesAndNeverAddsReturn() throws {
    let snippet = Snippet(name: "logs", commandTemplate: "tail -n {{lines}} {{path}}",
                          variables: [.init(name: "lines", defaultValue: "50"), .init(name: "path")])
    #expect(try snippet.expanded(values: ["path": "/var/log/system.log"]) == "tail -n 50 /var/log/system.log")
    do {
        _ = try snippet.expanded(values: [:])
        Issue.record("Expected a missing value error")
    } catch let error as SnippetExpansionError {
        #expect(error == .missingValue("path"))
    }
}

@Test func workspaceV1MigratesToCurrentSchema() async throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    let store = WorkspaceStore(baseDirectory: directory)
    let original = Workspace(name: "Legacy", notesMarkdown: "keep me")
    let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
    let encoded = try encoder.encode(WorkspaceArchive(schemaVersion: WorkspaceArchive.currentSchemaVersion, workspaces: [original]))
    var root = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
    var workspaces = try #require(root["workspaces"] as? [[String: Any]])
    var legacy = workspaces[0]
    let tabs = try #require(legacy.removeValue(forKey: "tabs") as? [[String: Any]])
    legacy.removeValue(forKey: "activeTabID")
    legacy["paneTree"] = tabs[0]["paneTree"]
    legacy["activePaneID"] = tabs[0]["activePaneID"]
    workspaces[0] = legacy; root["workspaces"] = workspaces; root["schemaVersion"] = 1
    let data = try JSONSerialization.data(withJSONObject: root)
    let dataURL = await store.dataURL
    try FileManager.default.createDirectory(at: dataURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    try data.write(to: dataURL)
    let migrated = try await store.load()
    #expect(migrated.schemaVersion == WorkspaceArchive.currentSchemaVersion)
    #expect(migrated.workspaces[0].tabs.count == 1)
    #expect(migrated.workspaces[0].notesMarkdown == "keep me")
    #expect(migrated.workspaces[0].activeTab?.paneTree.terminalIDs == original.activeTab?.paneTree.terminalIDs)
}

@Test func schemaV2AddsAndNormalizesTransferQueue() async throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    let store = WorkspaceStore(baseDirectory: directory)
    let session = TerminalSession()
    let host = HostProfile(name: "host", host: "example", username: "user")
    let running = TransferJob(hostID: host.id, sessionID: session.id, direction: .download,
                              source: "/remote", destination: "/local", state: .running)
    var archive = WorkspaceArchive(schemaVersion: 2, workspaces: [Workspace(name: "old")], hosts: [host], transferJobs: [running])
    let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
    let dataURL = await store.dataURL
    try FileManager.default.createDirectory(at: dataURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    try encoder.encode(archive).write(to: dataURL)
    archive = try await store.load()
    #expect(archive.schemaVersion == WorkspaceArchive.currentSchemaVersion)
    #expect(archive.transferJobs.first?.state == .failed)
    #expect(archive.transferJobs.first?.error?.contains("interrupted") == true)
}

@Test func schemaV3AddsPortForwards() async throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    let store = WorkspaceStore(baseDirectory: directory)
    let archive = WorkspaceArchive(schemaVersion: 3, workspaces: [Workspace(name: "v3")])
    let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
    let dataURL = await store.dataURL
    try FileManager.default.createDirectory(at: dataURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    try encoder.encode(archive).write(to: dataURL)
    let migrated = try await store.load()
    #expect(migrated.schemaVersion == WorkspaceArchive.currentSchemaVersion)
    #expect(migrated.portForwards.isEmpty)
}

@Test func openSSHForwardInvocationBuildsAllKindsSafely() throws {
    let sessionID = UUID()
    let jump = HostProfile(name: "jump", host: "jump.example", username: "ops")
    let host = HostProfile(name: "target", host: "target.example", port: 2202, username: "dev",
                           authentication: .init(kind: .privateKey, privateKeyPath: "/tmp/id key"))
    let local = PortForward(name: "web", sessionID: sessionID, kind: .local, bindAddress: "::1",
                            bindPort: 8080, targetHost: "127.0.0.1", targetPort: 80)
    let localInvocation = try OpenSSHForwardInvocation.make(forward: local, profile: host, jumpHosts: [jump])
    #expect(localInvocation.arguments.contains("[::1]:8080:127.0.0.1:80"))
    #expect(localInvocation.arguments.contains("BatchMode=yes"))
    #expect(localInvocation.arguments.last == "dev@target.example")
    // A fully manual chain is expanded per hop, the same way the terminal does
    // it, so each bastion keeps its own credentials instead of a bare -J.
    let route = try #require(localInvocation.arguments.first { $0.hasPrefix("ProxyCommand=") })
    #expect(route.contains("'ops@jump.example'"))
    #expect(route.contains("'-W' 'target.example:2202'"))
    #expect(!localInvocation.arguments.contains("-J"))

    let remote = PortForward(name: "callback", sessionID: sessionID, kind: .remote,
                             bindPort: 9000, targetHost: "localhost", targetPort: 3000)
    #expect(try OpenSSHForwardInvocation.make(forward: remote, profile: host).arguments.contains("127.0.0.1:9000:localhost:3000"))

    let dynamic = PortForward(name: "proxy", sessionID: sessionID, kind: .dynamic,
                              bindAddress: "localhost", bindPort: 1080)
    #expect(try OpenSSHForwardInvocation.make(forward: dynamic, profile: host).arguments.contains("localhost:1080"))
}

@Test func openSSHForwardInvocationSupportsAliasAndAskPass() throws {
    let forward = PortForward(name: "db", sessionID: UUID(), kind: .local,
                              bindPort: 15432, targetHost: "db.internal", targetPort: 5432)
    let host = HostProfile(name: "prod", host: "ignored", username: "ignored",
                           authentication: .init(kind: .password, secretID: "opaque"),
                           openSSHSource: .configAlias("prod-via-jump"))
    let invocation = try OpenSSHForwardInvocation.make(forward: forward, profile: host)
    #expect(invocation.arguments.contains("BatchMode=no"))
    #expect(invocation.arguments.last == "prod-via-jump")
    #expect(!invocation.arguments.joined().contains("opaque"))
}

@Test func askPassEnablesPromptsWithoutOverridingHostKeyPolicy() {
    let environment = AskPassEnvironment(socketPath: "/tmp/test.sock", token: "token")
    var arguments = ["-tt", "root@example.com"]
    environment.prepareOpenSSH(arguments: &arguments)
    #expect(arguments.prefix(2) == ["-o", "BatchMode=no"])
    #expect(!arguments.contains("StrictHostKeyChecking=accept-new"))
    #expect(!arguments.contains("StrictHostKeyChecking=no"))
    #expect(!arguments.contains("UserKnownHostsFile=/dev/null"))
}

@Test func openSSHAcceptNewPolicyCoversTerminalCommandsSFTPAndForwarding() throws {
    let host = HostProfile(
        name: "new server",
        host: "192.0.2.88",
        username: "root",
        automaticallyTrustNewHostKeys: true
    )
    let terminal = try OpenSSHInvocation.make(profile: host)
    let command = try OpenSSHInvocation.makeRemoteCommand(
        profile: host, command: "true", allocateTTY: false
    )
    let sftp = try SFTPInvocation.make(profile: host)
    let forward = try OpenSSHForwardInvocation.make(
        forward: .init(
            name: "test", sessionID: UUID(), kind: .dynamic,
            bindAddress: "127.0.0.1", bindPort: 1080
        ),
        profile: host
    )

    for arguments in [terminal.arguments, command.arguments, sftp.arguments, forward.arguments] {
        #expect(arguments.contains("StrictHostKeyChecking=accept-new"))
        #expect(!arguments.contains("StrictHostKeyChecking=no"))
        #expect(!arguments.contains("UserKnownHostsFile=/dev/null"))
    }
}

@Test func openSSHAcceptNewPolicyIsScopedToEachHostInAJumpChain() throws {
    let target = HostProfile(
        name: "target",
        host: "target.example.test",
        username: "deploy",
        automaticallyTrustNewHostKeys: false
    )
    let trustingJump = HostProfile(
        name: "jump",
        host: "jump.example.test",
        username: "bastion",
        automaticallyTrustNewHostKeys: true
    )

    #expect(OpenSSHArguments.hostKeyArguments(profile: target).isEmpty)
    let jumpOnly = try OpenSSHInvocation.make(
        profile: target,
        jumpHosts: [trustingJump]
    )
    #expect(!jumpOnly.arguments.contains("StrictHostKeyChecking=accept-new"))
    #expect(jumpOnly.arguments.joined(separator: " ").contains(
        "StrictHostKeyChecking=accept-new"
    ))

    var trustingTarget = target
    trustingTarget.automaticallyTrustNewHostKeys = true
    var strictJump = trustingJump
    strictJump.automaticallyTrustNewHostKeys = false
    let targetOnly = try OpenSSHInvocation.make(
        profile: trustingTarget,
        jumpHosts: [strictJump]
    )
    #expect(targetOnly.arguments.contains("StrictHostKeyChecking=accept-new"))
    let proxyCommand = targetOnly.arguments.first(where: { $0.hasPrefix("ProxyCommand=") }) ?? ""
    #expect(!proxyCommand.contains("StrictHostKeyChecking=accept-new"))
}

@Test func firstUseOpenSSHPromptIsClassifiedAsAHostKeyRequest() {
    let output = """
    The authenticity of host '192.0.2.88 (192.0.2.88)' can't be established.
    ED25519 key fingerprint is SHA256:exampleHostKeyFingerprint000000000000000000.
    Are you sure you want to continue connecting (yes/no/[fingerprint])?
    """
    #expect(OpenSSHHostKeyPrompt.requiresFirstUseConfirmation(output))
    #expect(SSHFailureClassifier.classify(output: output, exitStatus: 255) == .hostKey)
}

@Test func legacyHostDefaultsToExplicitTrustAndAcceptNewRoundTrips() throws {
    let data = Data("""
    {
      "id": "00000000-0000-0000-0000-000000000123",
      "name": "legacy",
      "host": "example.test",
      "username": "user"
    }
    """.utf8)
    let legacy = try JSONDecoder().decode(HostProfile.self, from: data)
    #expect(!legacy.automaticallyTrustNewHostKeys)

    var enabled = legacy
    enabled.automaticallyTrustNewHostKeys = true
    let restored = try JSONDecoder().decode(
        HostProfile.self, from: JSONEncoder().encode(enabled)
    )
    #expect(restored.automaticallyTrustNewHostKeys)
}

@Test func openSSHForwardValidationRejectsUnsafeOrIncompleteValues() throws {
    let sessionID = UUID()
    #expect(throws: ForwardValidationError.invalidPort(0)) {
        try OpenSSHForwardInvocation.validate(.init(name: "bad", sessionID: sessionID, kind: .dynamic, bindPort: 0))
    }
    #expect(throws: ForwardValidationError.missingTarget) {
        try OpenSSHForwardInvocation.validate(.init(name: "bad", sessionID: sessionID, kind: .local, bindPort: 8080))
    }
    #expect(throws: ForwardValidationError.invalidAddress("127.0.0.1\n-o ProxyCommand=bad")) {
        try OpenSSHForwardInvocation.validate(.init(name: "bad", sessionID: sessionID, kind: .dynamic,
                                                    bindAddress: "127.0.0.1\n-o ProxyCommand=bad", bindPort: 1080))
    }
    #expect(throws: ForwardValidationError.invalidAddress("bad host")) {
        try OpenSSHForwardInvocation.validate(.init(name: "bad", sessionID: sessionID, kind: .dynamic,
                                                    bindAddress: "bad host", bindPort: 1080))
    }
    #expect(OpenSSHForwardInvocation.isLoopback("::1"))
    #expect(!OpenSSHForwardInvocation.isLoopback("0.0.0.0"))
}

@Test func sftpPathsRejectNewlineInjection() throws {
    #expect(throws: SFTPError.invalidPath) { try SFTPPathQuoting.quote("/tmp/good\nrm /bad") }
    #expect(throws: SFTPError.invalidPath) { try SFTPPathQuoting.validateLeafName("../outside") }
    #expect(throws: SFTPError.invalidPath) { try SFTPPathQuoting.validateLeafName("nested/name") }
    let line = try SFTPCommand.rename(from: "/tmp/a file", to: "/tmp/b\"file").batchLine()
    #expect(line == "rename \"/tmp/a file\" \"/tmp/b\\\"file\"")
}

@Test func boundedPipeCaptureEnforcesCompleteAndTailModes() throws {
    let complete = BoundedPipeCapture(mode: .complete(maximumBytes: 4))
    try complete.pipe.fileHandleForWriting.write(contentsOf: Data("abcdef".utf8))
    complete.closeParentWriter()
    let completeResult = complete.finish()
    #expect(String(decoding: completeResult.data, as: UTF8.self) == "abcd")
    #expect(completeResult.exceededLimit)

    let tail = BoundedPipeCapture(mode: .tail(capacity: 4))
    try tail.pipe.fileHandleForWriting.write(contentsOf: Data("abcdef".utf8))
    tail.closeParentWriter()
    let tailResult = tail.finish()
    #expect(String(decoding: tailResult.data, as: UTF8.self) == "cdef")
    #expect(!tailResult.exceededLimit)
}

@Test func sftpPathNavigationAndPermissionsAreValidated() throws {
    #expect(SFTPPathQuoting.parent(of: "/srv/releases/current") == "/srv/releases")
    #expect(SFTPPathQuoting.parent(of: "/srv") == "/")
    #expect(SFTPPathQuoting.parent(of: "/") == "/")
    let breadcrumbs = SFTPPathQuoting.breadcrumbPaths(for: "/srv/发布 files")
    #expect(breadcrumbs.map(\.name) == ["/", "srv", "发布 files"])
    #expect(breadcrumbs.map(\.path) == ["/", "/srv", "/srv/发布 files"])
    #expect(try SFTPPermissions.validate(" 0755 ") == "0755")
    #expect(throws: SFTPError.invalidPermissions) { try SFTPPermissions.validate("888") }
    #expect(throws: SFTPError.invalidPermissions) { try SFTPPermissions.validate("u+rw") }
    let line = try SFTPCommand.changePermissions(mode: "640", path: "/srv/a file").batchLine()
    #expect(line == "chmod 640 \"/srv/a file\"")
}

@Test func sftpListingKeepsSymbolicLinkPathInsteadOfTarget() throws {
    let listing = """
    drwxr-xr-x 3 user staff 96 Jul 15 12:00 .
    drwxr-xr-x 8 user staff 256 Jul 15 12:00 ..
    lrwxr-xr-x 1 user staff 11 Jul 15 12:00 current log -> /var/log/app.log
    """
    let entries = try SFTPListingParser.parse(listing, requestedPath: "/srv")
    #expect(entries.count == 1)
    let entry = try #require(entries.first)
    #expect(entry.name == "current log")
    #expect(entry.path == "/srv/current log")
    #expect(entry.kind == .symbolicLink)
}

@Test func sftpInvocationPreservesAliasAndJumpChain() throws {
    let jump = HostProfile(name: "jump", host: "ignored", username: "ignored", openSSHSource: .configAlias("gateway"))
    let target = HostProfile(name: "target", host: "target", port: 2202, username: "ops")
    let invocation = try SFTPInvocation.make(profile: target, jumpHosts: [jump])
    #expect(invocation.arguments.contains("gateway"))
    #expect(invocation.arguments.contains("2202"))
    #expect(invocation.arguments.last == "ops@target")
    // An alias hop's live HostName and ProxyJump belong to ssh_config, so the
    // chain must stay on -J rather than being expanded locally.
    #expect(!invocation.arguments.contains { $0.hasPrefix("ProxyCommand=") })
}

@Test func sftpInvocationUsesAskPassWhenAnyHopNeedsACredential() throws {
    let agent = HostProfile(name: "agent", host: "example.com", username: "ops")
    let agentInvocation = try SFTPInvocation.make(profile: agent)
    #expect(agentInvocation.arguments.contains("-b"))
    #expect(agentInvocation.arguments.contains("NumberOfPasswordPrompts=1"))

    let password = HostProfile(
        name: "password",
        host: "example.com",
        username: "ops",
        authentication: AuthenticationReference(kind: .password, secretID: "keychain-reference")
    )
    let passwordInvocation = try SFTPInvocation.make(profile: password)
    #expect(!passwordInvocation.arguments.contains("-b"))
    // A saved value can be stale; the responder needs a second prompt to retry.
    #expect(passwordInvocation.arguments.contains("NumberOfPasswordPrompts=2"))

    // A password bastion in front of an agent target used to be silenced by
    // sftp's batch mode, because only the target's secret was considered.
    let bastion = HostProfile(
        name: "bastion", host: "gateway.internal", username: "ops",
        authentication: AuthenticationReference(kind: .password)
    )
    let viaBastion = try SFTPInvocation.make(profile: agent, jumpHosts: [bastion])
    #expect(!viaBastion.arguments.contains("-b"))
    #expect(viaBastion.arguments.contains("NumberOfPasswordPrompts=1"))

    // An explicit AskPass policy never uses batch mode, even for a chain that
    // could not prompt on its own.
    let forced = try SFTPInvocation.make(profile: agent, credentialPolicy: .askPass)
    #expect(!forced.arguments.contains("-b"))
}

@Test func localSFTPServerSupportsUnicodeFileWorkflow() async throws {
    guard FileManager.default.isExecutableFile(atPath: "/usr/libexec/sftp-server") else { return }
    let root = FileManager.default.temporaryDirectory.appending(path: "taskshell-sftp-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let source = root.appending(path: "本地 😀.txt")
    try Data("hello".utf8).write(to: source)
    let remoteDirectory = root.appending(path: "remote dir")
    let remoteFile = remoteDirectory.appending(path: "远程 file.txt")
    let downloaded = root.appending(path: "downloaded.txt")
    let client = OpenSSHSFTPClient(invocation: .localServer())
    try await client.createDirectory(path: remoteDirectory.path)
    try await client.upload(localURL: source, remotePath: remoteFile.path, recursive: false)
    let entries = try await client.list(path: remoteDirectory.path)
    #expect(entries.map(\.name) == ["远程 file.txt"])
    #expect(entries.first?.size == 5)
    try await client.download(remotePath: remoteFile.path, localURL: downloaded, recursive: false)
    #expect(try String(contentsOf: downloaded, encoding: .utf8) == "hello")
    try await client.changePermissions(path: remoteFile.path, mode: "600")
    let permissions = try #require(FileManager.default.attributesOfItem(atPath: remoteFile.path)[.posixPermissions] as? NSNumber)
    #expect(permissions.intValue & 0o777 == 0o600)
    try await client.rename(from: remoteFile.path, to: remoteDirectory.appending(path: "renamed.txt").path)
    try await client.remove(path: remoteDirectory.path, recursive: true)
    #expect(!FileManager.default.fileExists(atPath: remoteDirectory.path))
}

@Test func sftpTerminatesMetadataResponsesAboveTheSafetyLimit() async throws {
    guard FileManager.default.isExecutableFile(atPath: "/usr/bin/python3") else { return }
    let invocation = SFTPInvocation(
        executable: "/usr/bin/python3",
        arguments: [
            "-c",
            "import sys; sys.stdin.read(); sys.stdout.buffer.write(b'x' * 16777217)"
        ]
    )
    let client = OpenSSHSFTPClient(invocation: invocation)

    do {
        _ = try await client.workingDirectory()
        Issue.record("Expected the SFTP output limit")
    } catch {
        #expect(error.localizedDescription.contains("16777216-byte safety limit"))
    }
}

@Test func sftpKeepsOnlyABoundedDiagnosticTail() async throws {
    guard FileManager.default.isExecutableFile(atPath: "/usr/bin/python3") else { return }
    let invocation = SFTPInvocation(
        executable: "/usr/bin/python3",
        arguments: [
            "-c",
            "import sys; sys.stdin.read(); sys.stderr.write('x' * 70000 + '\\nfinal failure'); sys.exit(1)"
        ]
    )
    let client = OpenSSHSFTPClient(invocation: invocation)

    do {
        _ = try await client.workingDirectory()
        Issue.record("Expected the SFTP command failure")
    } catch {
        #expect(error.localizedDescription.count <= 4_000)
        #expect(error.localizedDescription.hasSuffix("final failure"))
    }
}

@Test func sftpRenewsExecutionContextForEveryProcess() async throws {
    guard FileManager.default.isExecutableFile(atPath: "/usr/libexec/sftp-server") else { return }
    let counter = InvocationProviderCounter()
    let client = OpenSSHSFTPClient {
        counter.increment()
        return SFTPExecutionContext(invocation: .localServer())
    }
    _ = try await client.workingDirectory()
    _ = try await client.list(path: FileManager.default.temporaryDirectory.path)
    #expect(counter.value == 2)
}

@Test func sftpInitialDirectoryUsesOneProcessAndBatchedPermissionsUseOneProcess() async throws {
    guard FileManager.default.isExecutableFile(atPath: "/usr/libexec/sftp-server") else { return }
    let root = FileManager.default.temporaryDirectory
        .appending(path: "sunshell-sftp-batch-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let first = root.appending(path: "one.txt")
    let second = root.appending(path: "two.txt")
    try Data("1".utf8).write(to: first)
    try Data("2".utf8).write(to: second)
    let counter = InvocationProviderCounter()
    let client = OpenSSHSFTPClient {
        counter.increment()
        return SFTPExecutionContext(invocation: .localServer())
    }

    let initial = try await client.initialDirectory(path: root.path)
    #expect(initial.path == root.path)
    #expect(initial.entries.map(\.name) == ["one.txt", "two.txt"])
    #expect(counter.value == 1)

    try await client.changePermissions(paths: [first.path, second.path], mode: "600")
    #expect(counter.value == 2)
}

#if canImport(Darwin)
private final class InvocationProviderCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    func increment() { lock.withLock { count += 1 } }
}

private struct TestSecretStore: SecretStoring {
    let value: Data
    func write(_ data: Data, id: String) throws {}
    func read(id: String) throws -> Data? { value }
    func delete(id: String) throws {}
}

private final class CountingSecretStore: SecretStoring, @unchecked Sendable {
    var values: [String: Data]
    private(set) var reads = 0
    init(values: [String: Data]) { self.values = values }
    func write(_ data: Data, id: String) throws { values[id] = data }
    func read(id: String) throws -> Data? { reads += 1; return values[id] }
    func delete(id: String) throws { values.removeValue(forKey: id) }
}

@Test func encryptedCredentialVaultRoundTripsWithoutPlaintextAndUsesPrivatePermissions() throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: "sunshell-vault-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: directory) }
    let secret = Data("not-visible-in-the-vault".utf8)
    let store = EncryptedFileSecretStore(baseDirectory: directory)
    try store.write(secret, id: "host.test")

    #expect(try store.read(id: "host.test") == secret)
    #expect(!String(decoding: try Data(contentsOf: store.vaultURL), as: UTF8.self).contains("not-visible-in-the-vault"))
    let keyMode = try #require(FileManager.default.attributesOfItem(atPath: store.keyURL.path)[.posixPermissions] as? NSNumber)
    let vaultMode = try #require(FileManager.default.attributesOfItem(atPath: store.vaultURL.path)[.posixPermissions] as? NSNumber)
    #expect(keyMode.intValue == 0o600)
    #expect(vaultMode.intValue == 0o600)
    #expect(try EncryptedFileSecretStore(baseDirectory: directory).read(id: "host.test") == secret)

    try store.delete(id: "host.test")
    #expect(try store.read(id: "host.test") == nil)
}

@Test func applicationCredentialStoreMigratesLegacySecretOnlyOnce() throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: "sunshell-migration-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: directory) }
    let secret = Data("legacy-value".utf8)
    let legacy = CountingSecretStore(values: ["host.legacy": secret])
    let store = ApplicationSecretStore(baseDirectory: directory, legacy: legacy)

    #expect(try store.read(id: "host.legacy") == secret)
    #expect(try store.read(id: "host.legacy") == secret)
    #expect(legacy.reads == 1)
    #expect(try EncryptedFileSecretStore(baseDirectory: directory).read(id: "host.legacy") == secret)
    #expect(legacy.values["host.legacy"] == nil)

    legacy.values["host.deleted"] = secret
    try store.delete(id: "host.deleted")
    #expect(try store.read(id: "host.deleted") == nil)
}

@Test func sshFailureClassifierRecognizesRejectedCitadelHostKeys() {
    #expect(SSHFailureClassifier.classify(output: "Host key was not trusted.") == .hostKey)
}

@Test func askPassBrokerSeparatesHostTrustFromCredentialRetries() async throws {
    let secret = "correct horse battery staple"
    let responder = TestAskPassResponder()
    let broker = AskPassBroker(
        secretID: "test",
        secretStore: TestSecretStore(value: Data(secret.utf8)),
        promptResponder: responder
    )
    let channel = try broker.start(timeout: 5)
    let permissions = try FileManager.default.attributesOfItem(atPath: channel.socketPath)[.posixPermissions] as? NSNumber
    #expect(permissions?.intValue == 0o600)
    let variables = channel.variables(helperPath: "/helper")
    #expect(!variables.values.contains(secret))
    #expect(try requestAskPass(
        path: channel.socketPath,
        token: "wrong-token",
        prompt: "root@example.test's password:"
    ).isEmpty)
    #expect(try requestAskPass(
        path: channel.socketPath,
        token: channel.token,
        prompt: """
        The authenticity of host 'example.test' can't be established.
        ED25519 key fingerprint is SHA256:first.
        Are you sure you want to continue connecting (yes/no/[fingerprint])?
        """
    ) == "yes")
    #expect(try requestAskPass(
        path: channel.socketPath,
        token: channel.token,
        prompt: "root@example.test's password:"
    ) == secret)
    #expect(try requestAskPass(
        path: channel.socketPath,
        token: channel.token,
        prompt: "root@example.test's password:"
    ) == "replacement")
    #expect(FileManager.default.fileExists(atPath: channel.socketPath))
    #expect(await responder.kinds == [.hostKeyConfirmation, .password])

    broker.cancel()
    for _ in 0..<50 where FileManager.default.fileExists(atPath: channel.socketPath) {
        usleep(10_000)
    }
    #expect(!FileManager.default.fileExists(atPath: channel.socketPath))
}

@Test func askPassBrokerTimeoutIsNotBlockedByAccept() throws {
    let broker = AskPassBroker(secretID: nil)
    let channel = try broker.start(timeout: 0.05)
    for _ in 0..<100 where FileManager.default.fileExists(atPath: channel.socketPath) {
        usleep(10_000)
    }
    #expect(!FileManager.default.fileExists(atPath: channel.socketPath))
}

@Test func askPassBrokerRejectsASecondStartUntilCancelled() throws {
    let broker = AskPassBroker(secretID: nil)
    _ = try broker.start(timeout: 0.05)
    #expect(throws: (any Error).self) {
        try broker.start(timeout: 5)
    }
    broker.cancel()
    let restarted = try broker.start(timeout: 5)
    usleep(100_000)
    #expect(FileManager.default.fileExists(atPath: restarted.socketPath))
    broker.cancel()
}

private actor TestAskPassResponder: AskPassPromptResponding {
    private(set) var kinds: [AskPassPromptKind] = []

    func response(to prompt: AskPassPrompt) -> Data {
        kinds.append(prompt.kind)
        switch prompt.kind {
        case .hostKeyConfirmation:
            return Data("yes".utf8)
        case .password, .privateKeyPassphrase, .other:
            return Data("replacement".utf8)
        }
    }
}

private func requestAskPass(path: String, token: String, prompt: String) throws -> String {
    let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { throw TaskShellError.processFailed("socket") }
    defer { Darwin.close(fd) }
    var address = sockaddr_un(); address.sun_family = sa_family_t(AF_UNIX)
    withUnsafeMutablePointer(to: &address.sun_path) { pointer in
        pointer.withMemoryRebound(to: CChar.self, capacity: path.utf8.count + 1) { destination in
            _ = path.withCString { strncpy(destination, $0, path.utf8.count + 1) }
        }
    }
    let result = withUnsafePointer(to: &address) { pointer in
        pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
    }
    guard result == 0 else { throw TaskShellError.processFailed("connect") }
    let request = try JSONEncoder().encode(AskPassRequestEnvelope(token: token, prompt: prompt))
    _ = request.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
    Darwin.shutdown(fd, SHUT_WR)
    var response = Data(); var buffer = [UInt8](repeating: 0, count: 1024)
    while true { let count = Darwin.read(fd, &buffer, buffer.count); if count <= 0 { break }; response.append(contentsOf: buffer.prefix(Int(count))) }
    return String(decoding: response, as: UTF8.self)
}
#endif

@Test func hostKeyStoreBlocksFingerprintChanges() async throws {
    let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    let store = HostKeyStore(url: url)
    let firstUse = try await store.check(host: "EXAMPLE.com", port: 22, fingerprint: "SHA256:one")
    #expect(firstUse == .firstUse)
    try await store.trust(host: "example.com", port: 22, fingerprint: "SHA256:one")
    let trusted = try await store.check(host: "example.com", port: 22, fingerprint: "SHA256:one")
    let changed = try await store.check(host: "example.com", port: 22, fingerprint: "SHA256:two")
    #expect(trusted == .trusted)
    #expect(changed == .changed(previousFingerprint: "SHA256:one"))
}

@Test func utf8StreamDecoderPreservesScalarsAcrossPTYChunks() {
    var decoder = UTF8StreamDecoder()
    let value = Data("中文 😀".utf8)
    #expect(decoder.decode(value.prefix(2)) == "")
    let middle = decoder.decode(value.dropFirst(2).prefix(7))
    let tail = decoder.decode(value.dropFirst(9)) + decoder.finish()
    #expect(middle + tail == "中文 😀")
}

@Test func terminalRecordingWritesOutputOnlyAsciinemaV2() async throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: "sunshell-recording-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: directory) }
    let service = TerminalRecordingService(directory: directory)
    let sessionID = UUID()
    let sensitiveInput = "password-from-keyboard"
    _ = try await service.start(sessionID: sessionID, title: "Local / shell", columns: 100, rows: 32,
                                shell: "/bin/zsh")
    let unicode = Data("\u{001B}[38;2;1;2;3m中文 😀\u{001B}[0m\n".utf8)
    await service.recordOutput(sessionID: sessionID, data: unicode.prefix(unicode.count - 2))
    await service.recordOutput(sessionID: sessionID, data: unicode.suffix(2))
    await service.recordResize(sessionID: sessionID, columns: 120, rows: 40)
    let metadata = try #require(try await service.stop(sessionID: sessionID))
    let document = try AsciicastDocument.read(from: metadata.fileURL)
    #expect(document.header.version == 2)
    #expect(document.header.width == 100 && document.header.height == 32)
    #expect(document.header.env == ["TERM": "xterm-256color", "SHELL": "zsh"])
    #expect(document.events.contains { $0.kind == .resize && $0.data == "120x40" })
    #expect(document.events.filter { $0.kind == .output }.map(\.data).joined() == String(decoding: unicode, as: UTF8.self))
    #expect(!document.events.contains { $0.kind == .input })
    let raw = try String(contentsOf: metadata.fileURL, encoding: .utf8)
    #expect(!raw.contains(sensitiveInput))
    #expect(!raw.contains("Local / shell"))
}

@Test func terminalRecordingPreservesLargeOutputAndTrailingPrompt() async throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: "sunshell-recording-load-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: directory) }
    let service = TerminalRecordingService(directory: directory)
    let sessionID = UUID()
    _ = try await service.start(sessionID: sessionID, title: "Load test", columns: 120, rows: 40,
                                shell: "/bin/zsh")

    let line = Data("stream-output-中文-😀-0123456789\n".utf8)
    var expected = Data()
    for _ in 0..<20_000 {
        expected.append(line)
        await service.recordOutput(sessionID: sessionID, data: line)
    }
    let trailingPrompt = Data("/Users/test/project % ".utf8)
    expected.append(trailingPrompt)
    await service.recordOutput(sessionID: sessionID, data: trailingPrompt)

    let metadata = try #require(try await service.stop(sessionID: sessionID))
    let document = try AsciicastDocument.read(from: metadata.fileURL)
    let captured = document.events.filter { $0.kind == .output }.map(\.data).joined()
    #expect(Data(captured.utf8) == expected)
    #expect(captured.hasSuffix("/Users/test/project % "))
}

@Test func recordingCatalogRepairsCompleteLinesFromPartialCast() async throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: "sunshell-recovery-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: directory) }
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let partial = directory.appending(path: "Interrupted.cast.partial")
    let encoder = JSONEncoder()
    var data = try encoder.encode(AsciicastHeader(width: 80, height: 24, timestamp: 1_700_000_000,
                                                  env: ["TERM": "xterm-256color", "SHELL": "zsh"]))
    data.append(0x0A)
    data.append(try encoder.encode(AsciicastEvent(time: 0.1, kind: .output, data: "hello\n")))
    data.append(0x0A); data.append(Data("[0.2,\"o\"".utf8))
    try data.write(to: partial)
    let catalog = RecordingCatalog(directory: directory)
    let recovered = try await catalog.recoverPartials()
    let item = try #require(recovered.first)
    #expect(item.wasRecovered)
    #expect(item.fileURL.pathExtension == "cast")
    #expect(try AsciicastDocument.read(from: item.fileURL).events.map(\.data) == ["hello\n"])
    #expect(!FileManager.default.fileExists(atPath: partial.path))
}

@Test func invalidAndNonMonotonicCastFilesAreRejected() throws {
    let url = FileManager.default.temporaryDirectory.appending(path: "invalid-\(UUID().uuidString).cast")
    defer { try? FileManager.default.removeItem(at: url) }
    let raw = """
    {"version":2,"width":80,"height":24,"timestamp":0,"env":{}}
    [2,"o","later"]
    [1,"o","earlier"]
    """
    try raw.write(to: url, atomically: true, encoding: .utf8)
    #expect(throws: RecordingError.self) { try AsciicastDocument.read(from: url) }
}

@Test func schemaV4ClearsStaleRecordingRuntimeState() async throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    let store = WorkspaceStore(baseDirectory: directory)
    let session = TerminalSession(title: "Legacy", isRecording: true)
    let workspace = Workspace(name: "v4", paneTree: .terminal(session), activePaneID: session.id,
                              activeInspector: .processes)
    let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
    let encoded = try encoder.encode(WorkspaceArchive(schemaVersion: 4, workspaces: [workspace]))
    var root = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
    var workspaces = try #require(root["workspaces"] as? [[String: Any]])
    var tabs = try #require(workspaces[0]["tabs"] as? [[String: Any]])
    var pane = try #require(tabs[0]["paneTree"] as? [String: Any])
    var terminal = try #require(pane["terminal"] as? [String: Any])
    terminal["isRecording"] = true; pane["terminal"] = terminal; tabs[0]["paneTree"] = pane
    workspaces[0]["tabs"] = tabs
    workspaces[0]["activeInspector"] = "notes"
    root["workspaces"] = workspaces
    root["schemaVersion"] = 4
    let dataURL = await store.dataURL
    try FileManager.default.createDirectory(at: dataURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    try JSONSerialization.data(withJSONObject: root).write(to: dataURL)
    let migrated = try await store.load()
    #expect(migrated.schemaVersion == WorkspaceArchive.currentSchemaVersion)
    #expect(migrated.workspaces[0].activeTab?.paneTree.terminalSessions.first?.isRecording == false)
    #expect(migrated.workspaces[0].activeInspector == .processes)
}
@Test func ptyOutputStreamPreservesOrderAcrossBackpressureBoundary() async throws {
    let stream = PTYOutputStream(highWaterMark: 4, lowWaterMark: 1)
    try await stream.yield(Data([1, 2, 3, 4]))
    let blockedProducer = Task { try await stream.yield(Data([5, 6])) }
    var iterator = stream.makeAsyncIterator()

    #expect(try await iterator.next() == Data([1, 2, 3, 4]))
    try await blockedProducer.value
    #expect(try await iterator.next() == Data([5, 6]))
    await stream.finish()
    #expect(try await iterator.next() == nil)
}

@Test func transportSelectionPolicyEnforcesJumpChainCompatibilityAndUnifiedOSGate() {
    let citadelTarget = HostProfile(
        name: "target",
        host: "target.internal",
        username: "deploy",
        authentication: .init(kind: .password, secretID: "sec-1"),
        engine: .citadel
    )
    let citadelJump = HostProfile(
        name: "jump",
        host: "jump.internal",
        username: "bastion",
        authentication: .init(kind: .password, secretID: "sec-2"),
        engine: .citadel
    )
    let openSSHJump = HostProfile(
        name: "openssh-jump",
        host: "jump2.internal",
        username: "bastion",
        authentication: .init(kind: .password),
        engine: .openSSH
    )
    let aliasJump = HostProfile(
        name: "alias-jump",
        host: "ignored",
        username: "ignored",
        engine: .citadel,
        openSSHSource: .configAlias("bastion-alias")
    )
    let agentJump = HostProfile(
        name: "agent-jump",
        host: "jump3.internal",
        username: "bastion",
        authentication: .init(kind: .agent),
        engine: .citadel
    )
    let proxyJump = HostProfile(
        name: "proxy-jump",
        host: "jump4.internal",
        username: "bastion",
        authentication: .init(kind: .password),
        engine: .citadel,
        proxy: .init(kind: .socks5, host: "127.0.0.1", port: 1080)
    )

    for capability in [TransportCapability.pty, .sftp, .forwarding] {
        #expect(
            TransportSelectionPolicy.select(
                profile: citadelTarget,
                jumpHosts: [citadelJump],
                capability: capability,
                isCitadelAvailable: true
            ) == .init(engine: .citadel, reason: .requested)
        )
        #expect(
            TransportSelectionPolicy.select(
                profile: citadelTarget,
                jumpHosts: [citadelJump],
                capability: capability,
                isCitadelAvailable: false
            ) == .init(engine: .openSSH, reason: .macOS14Compatibility)
        )
    }

    #expect(
        TransportSelectionPolicy.select(
            profile: citadelTarget,
            jumpHosts: [openSSHJump],
            capability: .sftp,
            isCitadelAvailable: true
        ) == .init(engine: .openSSH, reason: .mixedJumpChain)
    )
    #expect(
        TransportSelectionPolicy.select(
            profile: citadelTarget,
            jumpHosts: [aliasJump],
            capability: .forwarding,
            isCitadelAvailable: true
        ) == .init(engine: .openSSH, reason: .configAlias)
    )
    #expect(
        TransportSelectionPolicy.select(
            profile: citadelTarget,
            jumpHosts: [agentJump],
            capability: .sftp,
            isCitadelAvailable: true
        ) == .init(engine: .openSSH, reason: .agentAuthentication)
    )
    #expect(
        TransportSelectionPolicy.select(
            profile: citadelTarget,
            jumpHosts: [proxyJump],
            capability: .forwarding,
            isCitadelAvailable: true
        ) == .init(engine: .openSSH, reason: .proxyCompatibility)
    )
}

@Test func sshConnectionKeyNormalizesRouteAndTracksHostIDsWithoutSecrets() {
    let jumpID = UUID()
    let targetID = UUID()
    let jump = HostProfile(
        id: jumpID,
        name: "Bastion",
        host: "BASTION.EXAMPLE.COM ",
        port: 2222,
        username: "ops",
        authentication: .init(kind: .password, secretID: "opaque-jump"),
        engine: .citadel
    )
    let firstTarget = HostProfile(
        id: targetID,
        name: "App",
        host: "APP.INTERNAL",
        port: 22,
        username: "deploy",
        authentication: .init(kind: .password, secretID: "opaque-target"),
        engine: .citadel
    )
    var normalizedTarget = firstTarget
    normalizedTarget.host = "app.internal"
    var autoTrustTarget = firstTarget
    autoTrustTarget.automaticallyTrustNewHostKeys = true

    let keyA = SSHConnectionKey(profile: firstTarget, jumpHosts: [jump])
    let keyB = SSHConnectionKey(profile: normalizedTarget, jumpHosts: [jump])
    let keyC = SSHConnectionKey(profile: autoTrustTarget, jumpHosts: [jump])

    #expect(keyA == keyB)
    #expect(keyA != keyC)
    #expect(keyA.hostIDs == Set([jumpID, targetID]))
}

@Test func sftpModeFormatterFormatsPOSIXPermissionsKindsAndLongnameMetadata() {
    #expect(SFTPModeFormatter.kind(from: 0o040755, longname: "") == .directory)
    #expect(SFTPModeFormatter.kind(from: 0o100644, longname: "") == .file)
    #expect(SFTPModeFormatter.kind(from: 0o120777, longname: "") == .symbolicLink)
    #expect(SFTPModeFormatter.kind(from: nil, longname: "drwxr-x--- 2 root wheel 64 Jan 1 12:00 logs") == .directory)

    #expect(SFTPModeFormatter.permissionsString(from: 0o040755, longname: "", kind: .directory) == "drwxr-xr-x")
    #expect(SFTPModeFormatter.permissionsString(from: 0o104755, longname: "", kind: .file) == "-rwsr-xr-x")
    #expect(SFTPModeFormatter.permissionsString(from: 0o042750, longname: "", kind: .directory) == "drwxr-s---")
    #expect(SFTPModeFormatter.permissionsString(from: 0o041777, longname: "", kind: .directory) == "drwxrwxrwt")

    let parsed = SFTPModeFormatter.parseLongname("-rw-r--r--   1 alice staff  1024 Jul 15 10:30 notes.txt")
    #expect(parsed.permissions == "-rw-r--r--")
    #expect(parsed.owner == "alice")
    #expect(parsed.group == "staff")
    #expect(parsed.modifiedDescription == "Jul 15 10:30")
}

@Test func socks5ProtocolParsesGreetingsIPv4DomainIPv6AndRejectsInvalidFrames() {
    #expect(SOCKS5Protocol.parseGreeting(Data([0x05])) == .incomplete)
    #expect(SOCKS5Protocol.parseGreeting(Data([0x04, 0x01, 0x00])) == .invalid(.generalFailure))
    #expect(
        SOCKS5Protocol.parseGreeting(Data([0x05, 0x02, 0x02, 0x00, 0xAA]))
            == .complete([0x02, 0x00], consumedBytes: 4)
    )
    let accepted = SOCKS5Protocol.selectNoAuthReply(methods: [0x02, 0x00])
    #expect(accepted.accepted)
    #expect(accepted.reply == Data([0x05, 0x00]))
    let rejected = SOCKS5Protocol.selectNoAuthReply(methods: [0x02])
    #expect(!rejected.accepted)
    #expect(rejected.reply == Data([0x05, 0xFF]))

    // IPv4 CONNECT with trailing pipelined payload
    let ipv4Request = Data([0x05, 0x01, 0x00, 0x01, 127, 0, 0, 1, 0x1F, 0x90, 0x48, 0x69])
    #expect(
        SOCKS5Protocol.parseConnectRequest(ipv4Request)
            == .complete(.init(host: "127.0.0.1", port: 8080), consumedBytes: 10)
    )

    // Domain CONNECT
    let domain = Data("example.com".utf8)
    var domainRequest = Data([0x05, 0x01, 0x00, 0x03, UInt8(domain.count)])
    domainRequest.append(domain)
    domainRequest.append(contentsOf: [0x01, 0xBB])
    #expect(
        SOCKS5Protocol.parseConnectRequest(domainRequest)
            == .complete(.init(host: "example.com", port: 443), consumedBytes: domainRequest.count)
    )

    // IPv6 ::1 CONNECT
    var ipv6Request = Data([0x05, 0x01, 0x00, 0x04])
    ipv6Request.append(contentsOf: [UInt8](repeating: 0, count: 15))
    ipv6Request.append(1)
    ipv6Request.append(contentsOf: [0x23, 0x28]) // 9000
    #expect(
        SOCKS5Protocol.parseConnectRequest(ipv6Request)
            == .complete(.init(host: "::1", port: 9000), consumedBytes: 22)
    )

    // Invalid command and address type
    #expect(
        SOCKS5Protocol.parseConnectRequest(Data([0x05, 0x02, 0x00, 0x01, 127, 0, 0, 1, 0, 80]))
            == .invalid(.commandNotSupported)
    )
    #expect(
        SOCKS5Protocol.parseConnectRequest(Data([0x05, 0x01, 0x00, 0x09, 0, 0, 0, 0]))
            == .invalid(.addressTypeNotSupported)
    )
    #expect(
        SOCKS5Protocol.parseConnectRequest(Data([0x05, 0x01, 0x00, 0x03, 0x04, 0x61, 0x00, 0x62, 0x63, 0x00, 0x50]))
            == .invalid(.generalFailure)
    )

    let reply = SOCKS5Protocol.encodeReply(status: .succeeded, boundPort: 1080)
    #expect(reply == Data([0x05, 0x00, 0x00, 0x01, 0, 0, 0, 0, 0x04, 0x38]))
}

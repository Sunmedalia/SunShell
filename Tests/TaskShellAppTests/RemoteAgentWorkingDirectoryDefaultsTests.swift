import Foundation
import Testing
@testable import TaskShellApp
import TaskShellCore

private func directoryIdentity(
    sessionID: UUID = UUID(),
    target: RemoteAgentWorkingDirectoryTarget,
    generation: UUID = UUID()
) -> TerminalDirectoryIdentity {
    TerminalDirectoryIdentity(
        sessionID: sessionID,
        target: target,
        connectionGeneration: generation
    )
}

private func directorySources(
    identity: TerminalDirectoryIdentity,
    directory: String? = nil,
    cachedDirectory: String? = nil
) -> RemoteAgentWorkingDirectorySources {
    RemoteAgentWorkingDirectorySources(
        activeSessionID: identity.sessionID,
        activePaneTarget: identity.target,
        runtimeState: TerminalRuntimeDirectoryState(
            identity: identity,
            confirmedDirectory: directory
        ),
        cachedDirectory: cachedDirectory.map {
            TerminalDirectorySnapshot(identity: identity, directory: $0)
        }
    )
}

@Test func remoteAgentWorkingDirectoryUsesCurrentSSHRuntimeDirectory() {
    let identity = directoryIdentity(target: .ssh(UUID()))
    let sources = directorySources(identity: identity, directory: "/srv/remote/project")

    #expect(RemoteAgentWorkingDirectoryDefaultResolver.resolve(
        sources: sources,
        target: identity.target
    ) == "/srv/remote/project")
}

@Test func remoteAgentWorkingDirectoryUsesCurrentLocalRuntimeDirectoryVerbatim() {
    let identity = directoryIdentity(target: .local)
    let directory = "/Users/example/本地 项目/"

    #expect(RemoteAgentWorkingDirectoryDefaultResolver.resolve(
        sources: directorySources(identity: identity, directory: directory),
        target: .local
    ) == directory)
}

@Test func remoteAgentWorkingDirectoryUsesCacheOnlyForExactRuntimeIdentity() {
    let identity = directoryIdentity(target: .ssh(UUID()))

    #expect(RemoteAgentWorkingDirectoryDefaultResolver.resolve(
        sources: directorySources(identity: identity, cachedDirectory: "/srv/cache"),
        target: identity.target
    ) == "/srv/cache")
}

@Test func remoteAgentWorkingDirectoryRejectsCacheFromDifferentGeneration() {
    let identity = directoryIdentity(target: .ssh(UUID()))
    var sources = directorySources(identity: identity)
    sources.cachedDirectory = TerminalDirectorySnapshot(
        identity: directoryIdentity(
            sessionID: identity.sessionID,
            target: identity.target,
            generation: UUID()
        ),
        directory: "/stale"
    )

    #expect(RemoteAgentWorkingDirectoryDefaultResolver.resolve(
        sources: sources,
        target: identity.target
    ).isEmpty)
}

@Test func remoteAgentWorkingDirectoryRejectsLocalCacheForSSHPaneWithReusedID() {
    let sessionID = UUID()
    let sshIdentity = directoryIdentity(sessionID: sessionID, target: .ssh(UUID()))
    var sources = directorySources(identity: sshIdentity)
    sources.cachedDirectory = TerminalDirectorySnapshot(
        identity: directoryIdentity(sessionID: sessionID, target: .local),
        directory: "/Users/local"
    )

    #expect(RemoteAgentWorkingDirectoryDefaultResolver.resolve(
        sources: sources,
        target: sshIdentity.target
    ).isEmpty)
}

@Test func remoteAgentWorkingDirectoryRejectsHostACacheForHostBWithReusedID() {
    let sessionID = UUID()
    let hostA = UUID()
    let hostB = UUID()
    let current = directoryIdentity(sessionID: sessionID, target: .ssh(hostB))
    var sources = directorySources(identity: current)
    sources.cachedDirectory = TerminalDirectorySnapshot(
        identity: directoryIdentity(sessionID: sessionID, target: .ssh(hostA)),
        directory: "/host-a"
    )

    #expect(RemoteAgentWorkingDirectoryDefaultResolver.resolve(
        sources: sources,
        target: .ssh(hostB)
    ).isEmpty)
}

@Test func remoteAgentWorkingDirectoryDistinguishesProfilesWithSameConnectionFields() {
    let sessionID = UUID()
    let first = HostProfile(
        name: "First",
        host: "shared.example.test",
        port: 22,
        username: "first"
    )
    let second = HostProfile(
        name: "Second",
        host: "shared.example.test",
        port: 2222,
        username: "second"
    )
    let current = directoryIdentity(sessionID: sessionID, target: .ssh(second.id))
    var sources = directorySources(identity: current)
    sources.cachedDirectory = TerminalDirectorySnapshot(
        identity: directoryIdentity(sessionID: sessionID, target: .ssh(first.id)),
        directory: "/first-profile"
    )

    #expect(RemoteAgentWorkingDirectoryDefaultResolver.resolve(
        sources: sources,
        target: .ssh(second.id)
    ).isEmpty)
}

@Test func remoteAgentWorkingDirectoryFallsBackToMatchingGitRoot() {
    let hostID = UUID()
    let sessionID = UUID()
    let sources = RemoteAgentWorkingDirectorySources(
        activeSessionID: sessionID,
        gitProjectDirectory: "/srv/repository",
        gitProjectSessionID: sessionID,
        gitProjectTarget: .ssh(hostID)
    )

    #expect(RemoteAgentWorkingDirectoryDefaultResolver.resolve(
        sources: sources,
        target: .ssh(hostID)
    ) == "/srv/repository")
}

@Test func remoteAgentWorkingDirectoryRejectsGitRootFromDifferentTarget() {
    let sessionID = UUID()
    let sources = RemoteAgentWorkingDirectorySources(
        activeSessionID: sessionID,
        gitProjectDirectory: "/Users/local/repository",
        gitProjectSessionID: sessionID,
        gitProjectTarget: .local
    )

    #expect(RemoteAgentWorkingDirectoryDefaultResolver.resolve(
        sources: sources,
        target: .ssh(UUID())
    ).isEmpty)
}

@Test func remoteAgentWorkingDirectoryRejectsRepositoryFromOldSessionContext() {
    let sources = RemoteAgentWorkingDirectorySources(
        activeSessionID: UUID(),
        gitProjectDirectory: "/old/repository",
        gitProjectSessionID: UUID(),
        gitProjectTarget: .local
    )

    #expect(RemoteAgentWorkingDirectoryDefaultResolver.resolve(
        sources: sources,
        target: .local
    ).isEmpty)
}

@Test func matchingGitRootIsVisibleWhileCompatibleTerminalCWDIsPending() {
    let sessionID = UUID()
    var state = RemoteAgentWorkingDirectoryInputState()
    state.applyInitialDefault(
        sources: .init(
            activeSessionID: sessionID,
            activePaneTarget: .local,
            gitProjectDirectory: "/srv/repository",
            gitProjectSessionID: sessionID,
            gitProjectTarget: .local
        ),
        target: .local
    )

    #expect(state.value == "/srv/repository")
    #expect(state.pendingSource != nil)
}

@Test func compatibleTerminalWaitsForCWDInsteadOfFinalizingGitFallback() {
    let identity = directoryIdentity(target: .local)
    var sources = directorySources(identity: identity)
    sources.gitProjectDirectory = "/git/fallback"
    sources.gitProjectSessionID = identity.sessionID
    sources.gitProjectTarget = .local
    var state = RemoteAgentWorkingDirectoryInputState()

    state.applyInitialDefault(sources: sources, target: .local)
    #expect(state.value == "/git/fallback")
    #expect(state.pendingSource != nil)

    sources.runtimeState?.confirmedDirectory = "/runtime/current"
    state.sourcesChanged(sources, target: .local)
    #expect(state.value == "/runtime/current")
}

@MainActor
@Test(arguments: ["~", "relative/path", "/saved/absolute/path"])
func directoryIntentIsNotAWorkingDirectoryDefault(_ directoryIntent: String) {
    let session = TerminalSession(
        kind: .local,
        title: "local",
        directoryIntent: directoryIntent
    )
    let workspace = Workspace(
        name: "Local",
        paneTree: .terminal(session),
        activePaneID: session.id
    )
    let model = AppModel()
    model.archive = WorkspaceArchive(workspaces: [workspace])
    model.selectedWorkspaceID = workspace.id

    #expect(RemoteAgentWorkingDirectoryDefaultResolver.resolve(
        sources: model.remoteAgentWorkingDirectorySources(),
        target: .local
    ).isEmpty)
}

@Test func runtimeRegistrationAfterWizardAppearanceFillsOnlyOnce() {
    let identity = directoryIdentity(target: .ssh(UUID()))
    var state = RemoteAgentWorkingDirectoryInputState()
    state.applyInitialDefault(
        sources: .init(
            activeSessionID: identity.sessionID,
            activePaneTarget: identity.target
        ),
        target: identity.target
    )
    #expect(state.pendingSource?.connectionGeneration == nil)

    state.sourcesChanged(
        directorySources(identity: identity, directory: "/first"),
        target: identity.target
    )
    state.sourcesChanged(
        directorySources(identity: identity, directory: "/second"),
        target: identity.target
    )

    #expect(state.value == "/first")
    #expect(state.pendingSource == nil)
}

@Test func oscDirectoryAfterWizardAppearanceFillsOnlyOnce() {
    let identity = directoryIdentity(target: .local)
    var state = RemoteAgentWorkingDirectoryInputState()
    state.applyInitialDefault(
        sources: directorySources(identity: identity),
        target: .local
    )
    #expect(state.pendingSource?.connectionGeneration == identity.connectionGeneration)

    state.sourcesChanged(
        directorySources(identity: identity, directory: "/osc/first"),
        target: .local
    )
    state.sourcesChanged(
        directorySources(identity: identity, directory: "/osc/second"),
        target: .local
    )

    #expect(state.value == "/osc/first")
}

@Test func userInputOrClearCancelsLateFill() {
    let identity = directoryIdentity(target: .local)
    for enteredValue in ["/manual", ""] {
        var state = RemoteAgentWorkingDirectoryInputState()
        state.applyInitialDefault(sources: directorySources(identity: identity), target: .local)
        state.userChangedValue(enteredValue)
        state.sourcesChanged(
            directorySources(identity: identity, directory: "/late"),
            target: .local
        )

        #expect(state.value == enteredValue)
        #expect(state.wasEditedByUser)
        #expect(state.pendingSource == nil)
    }
}

@Test func targetChangeRejectsOldTargetLateDirectory() {
    let hostA = UUID()
    let hostB = UUID()
    let first = directoryIdentity(target: .ssh(hostA))
    let second = directoryIdentity(target: .ssh(hostB))
    var state = RemoteAgentWorkingDirectoryInputState()
    state.applyInitialDefault(sources: directorySources(identity: first), target: first.target)
    state.targetChanged(sources: directorySources(identity: second), target: second.target)
    state.sourcesChanged(
        directorySources(identity: first, directory: "/host-a/late"),
        target: second.target
    )

    #expect(state.value.isEmpty)
    #expect(state.pendingSource == nil)
}

@Test func targetChangeRecomputesOnlyWhileUnedited() {
    let first = directoryIdentity(target: .ssh(UUID()))
    let second = directoryIdentity(target: .ssh(UUID()))
    var state = RemoteAgentWorkingDirectoryInputState()
    state.applyInitialDefault(
        sources: directorySources(identity: first, directory: "/first"),
        target: first.target
    )
    state.targetChanged(
        sources: directorySources(identity: second, directory: "/second"),
        target: second.target
    )
    #expect(state.value == "/second")

    state.userChangedValue("/custom")
    state.targetChanged(
        sources: directorySources(identity: first, directory: "/new-default"),
        target: first.target
    )
    #expect(state.value == "/custom")
}

@Test func wizardClosureCancelsLateFill() {
    let identity = directoryIdentity(target: .local)
    var state = RemoteAgentWorkingDirectoryInputState()
    state.applyInitialDefault(sources: directorySources(identity: identity), target: .local)
    state.cancelPending()
    state.sourcesChanged(
        directorySources(identity: identity, directory: "/after-close"),
        target: .local
    )

    #expect(state.value.isEmpty)
    #expect(state.pendingSource == nil)
}

@Test func backNavigationDoesNotReapplyDefault() {
    let identity = directoryIdentity(target: .local)
    var state = RemoteAgentWorkingDirectoryInputState()
    state.applyInitialDefault(
        sources: directorySources(identity: identity, directory: "/initial"),
        target: .local
    )
    state.userChangedValue("/entered/on/access")
    state.applyInitialDefault(
        sources: directorySources(identity: identity, directory: "/later"),
        target: .local
    )

    #expect(state.value == "/entered/on/access")
}

@MainActor
@Test func newConnectionGenerationInvalidatesOldRuntimeDirectory() throws {
    let hostID = UUID()
    let runtime = TerminalRuntime(
        sessionID: UUID(),
        title: "SSH",
        managed: true,
        selection: nil,
        hostID: hostID
    )
    runtime.beginConnectionGeneration()
    let first = try #require(runtime.acceptCurrentDirectory("/directory-a"))
    #expect(runtime.confirmedDirectorySnapshot == first)

    runtime.beginConnectionGeneration()

    #expect(runtime.currentDirectory == nil)
    #expect(runtime.confirmedDirectorySnapshot == nil)
    #expect(runtime.directoryIdentity.connectionGeneration != first.identity.connectionGeneration)
}

@MainActor
@Test func newConnectionDirectoryBecomesCurrentAndSameConnectionCanUpdate() throws {
    let runtime = TerminalRuntime(
        sessionID: UUID(),
        title: "SSH",
        managed: true,
        selection: nil,
        hostID: UUID()
    )
    runtime.beginConnectionGeneration()
    let first = try #require(runtime.acceptCurrentDirectory("/directory-b"))
    let second = try #require(runtime.acceptCurrentDirectory("/directory-c"))

    #expect(first.identity == second.identity)
    #expect(runtime.confirmedDirectorySnapshot?.directory == "/directory-c")
}

@MainActor
@Test func replacingPaneClearsDirectoryCacheForReusedPaneID() {
    let session = TerminalSession(kind: .local, title: "local")
    let workspace = Workspace(
        name: "Replace",
        paneTree: .terminal(session),
        activePaneID: session.id
    )
    let host = HostProfile(name: "Remote", host: "example.test", username: "runner")
    let model = AppModel()
    model.archive = WorkspaceArchive(workspaces: [workspace], hosts: [host])
    model.selectedWorkspaceID = workspace.id
    model.titles.setDirectory(TerminalDirectorySnapshot(
        identity: directoryIdentity(sessionID: session.id, target: .local),
        directory: "/local"
    ))

    model.replaceActivePane(with: host)

    #expect(model.titles.directoryEntry(for: session.id) == nil)
}

@MainActor
@Test func deletingWorkspaceClearsDirectoryCache() {
    let session = TerminalSession(kind: .local, title: "local")
    let workspace = Workspace(
        name: "Delete",
        paneTree: .terminal(session),
        activePaneID: session.id
    )
    let model = AppModel()
    model.archive = WorkspaceArchive(workspaces: [workspace])
    model.titles.setDirectory(TerminalDirectorySnapshot(
        identity: directoryIdentity(sessionID: session.id, target: .local),
        directory: "/local"
    ))

    model.deleteWorkspace(workspace)

    #expect(model.titles.directoryEntry(for: session.id) == nil)
}

@MainActor
@Test func sessionTitleCacheDoesNotRelabelDirectoryAcrossTargetChange() {
    let sessionID = UUID()
    let cache = SessionTitleCache()
    cache.setDirectory(TerminalDirectorySnapshot(
        identity: directoryIdentity(sessionID: sessionID, target: .local),
        directory: "/local"
    ))
    let replacement = TerminalSession(
        id: sessionID,
        kind: .ssh(hostID: UUID()),
        title: "remote"
    )

    #expect(cache.directory(for: replacement) == nil)
}

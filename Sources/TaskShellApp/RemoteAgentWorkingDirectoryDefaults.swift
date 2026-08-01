import Foundation
import TaskShellCore

typealias RemoteAgentWorkingDirectoryTarget = TerminalDirectoryTarget

extension RemoteAgentWorkingDirectoryTarget {
    static func make(backend: AgentBackendKind, hostID: UUID?) -> Self? {
        if let hostID { return .ssh(hostID) }
        return backend == .sunShellNative ? .local : nil
    }
}

struct RemoteAgentWorkingDirectorySources: Equatable, Sendable {
    var activeSessionID: UUID?
    var activePaneTarget: RemoteAgentWorkingDirectoryTarget?
    var runtimeState: TerminalRuntimeDirectoryState?
    var cachedDirectory: TerminalDirectorySnapshot?
    var gitProjectDirectory: String?
    var gitProjectSessionID: UUID?
    var gitProjectTarget: RemoteAgentWorkingDirectoryTarget?
    var targetHostDefaultDirectory: String?
    var targetHostDefaultTarget: RemoteAgentWorkingDirectoryTarget?

    init(
        activeSessionID: UUID? = nil,
        activePaneTarget: RemoteAgentWorkingDirectoryTarget? = nil,
        runtimeState: TerminalRuntimeDirectoryState? = nil,
        cachedDirectory: TerminalDirectorySnapshot? = nil,
        gitProjectDirectory: String? = nil,
        gitProjectSessionID: UUID? = nil,
        gitProjectTarget: RemoteAgentWorkingDirectoryTarget? = nil,
        targetHostDefaultDirectory: String? = nil,
        targetHostDefaultTarget: RemoteAgentWorkingDirectoryTarget? = nil
    ) {
        self.activeSessionID = activeSessionID
        self.activePaneTarget = activePaneTarget
        self.runtimeState = runtimeState
        self.cachedDirectory = cachedDirectory
        self.gitProjectDirectory = gitProjectDirectory
        self.gitProjectSessionID = gitProjectSessionID
        self.gitProjectTarget = gitProjectTarget
        self.targetHostDefaultDirectory = targetHostDefaultDirectory
        self.targetHostDefaultTarget = targetHostDefaultTarget
    }
}

enum RemoteAgentWorkingDirectoryDefaultResolver {
    static func resolve(
        sources: RemoteAgentWorkingDirectorySources,
        target: RemoteAgentWorkingDirectoryTarget?
    ) -> String {
        currentDirectory(sources: sources, target: target)
            ?? matchingGitDirectory(sources: sources, target: target)
            ?? matchingHostDefaultDirectory(sources: sources, target: target)
            ?? ""
    }

    static func currentDirectory(
        sources: RemoteAgentWorkingDirectorySources,
        target: RemoteAgentWorkingDirectoryTarget?
    ) -> String? {
        guard let target,
              sources.activePaneTarget == target,
              let sessionID = sources.activeSessionID else { return nil }
        if let runtime = sources.runtimeState,
           runtime.identity.sessionID == sessionID,
           runtime.identity.target == target,
           let directory = nonEmpty(runtime.confirmedDirectory) {
            return directory
        }
        if let runtime = sources.runtimeState,
           let cached = sources.cachedDirectory,
           cached.identity == runtime.identity,
           cached.identity.sessionID == sessionID,
           cached.identity.target == target {
            return nonEmpty(cached.directory)
        }
        return nil
    }

    private static func matchingGitDirectory(
        sources: RemoteAgentWorkingDirectorySources,
        target: RemoteAgentWorkingDirectoryTarget?
    ) -> String? {
        guard let target,
              let activeSessionID = sources.activeSessionID,
              sources.gitProjectSessionID == activeSessionID,
              sources.gitProjectTarget == target else { return nil }
        return nonEmpty(sources.gitProjectDirectory)
    }

    private static func matchingHostDefaultDirectory(
        sources: RemoteAgentWorkingDirectorySources,
        target: RemoteAgentWorkingDirectoryTarget?
    ) -> String? {
        guard let target,
              sources.targetHostDefaultTarget == target else { return nil }
        return nonEmpty(sources.targetHostDefaultDirectory)
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let value, !value.isEmpty else { return nil }
        return value
    }
}

struct RemoteAgentWorkingDirectoryInputState: Equatable, Sendable {
    struct PendingSource: Equatable, Sendable {
        var sessionID: UUID
        var target: RemoteAgentWorkingDirectoryTarget
        var connectionGeneration: UUID?
    }

    private enum Phase: Equatable, Sendable {
        case initial
        case pending(PendingSource)
        case completed
    }

    private(set) var value = ""
    private(set) var wasEditedByUser = false
    private(set) var pendingSource: PendingSource?
    private var phase = Phase.initial

    mutating func applyInitialDefault(
        sources: RemoteAgentWorkingDirectorySources,
        target: RemoteAgentWorkingDirectoryTarget?
    ) {
        guard phase == .initial else { return }
        applyDefaultOrWait(sources: sources, target: target)
    }

    mutating func targetChanged(
        sources: RemoteAgentWorkingDirectorySources,
        target: RemoteAgentWorkingDirectoryTarget?
    ) {
        guard !wasEditedByUser else {
            cancelPending()
            return
        }
        phase = .initial
        pendingSource = nil
        applyDefaultOrWait(sources: sources, target: target)
    }

    mutating func sourcesChanged(
        _ sources: RemoteAgentWorkingDirectorySources,
        target: RemoteAgentWorkingDirectoryTarget?
    ) {
        guard !wasEditedByUser,
              case .pending(var pending) = phase,
              target == pending.target,
              sources.activeSessionID == pending.sessionID,
              sources.activePaneTarget == pending.target else {
            if case .pending = phase { cancelPending() }
            return
        }
        guard let runtime = sources.runtimeState,
              runtime.identity.sessionID == pending.sessionID,
              runtime.identity.target == pending.target else { return }
        if let generation = pending.connectionGeneration {
            guard runtime.identity.connectionGeneration == generation else {
                cancelPending()
                return
            }
        } else {
            pending.connectionGeneration = runtime.identity.connectionGeneration
            pendingSource = pending
            phase = .pending(pending)
        }
        guard let directory = RemoteAgentWorkingDirectoryDefaultResolver.currentDirectory(
            sources: sources,
            target: target
        ) else { return }
        value = directory
        finishPending()
    }

    mutating func userChangedValue(_ value: String) {
        self.value = value
        wasEditedByUser = true
        cancelPending()
    }

    mutating func cancelPending() {
        pendingSource = nil
        phase = .completed
    }

    private mutating func applyDefaultOrWait(
        sources: RemoteAgentWorkingDirectorySources,
        target: RemoteAgentWorkingDirectoryTarget?
    ) {
        guard !wasEditedByUser else { return }
        if let directory = RemoteAgentWorkingDirectoryDefaultResolver.currentDirectory(
            sources: sources,
            target: target
        ) {
            value = directory
            finishPending()
            return
        }
        guard let sessionID = sources.activeSessionID,
              let target,
              sources.activePaneTarget == target else {
            value = RemoteAgentWorkingDirectoryDefaultResolver.resolve(
                sources: sources,
                target: target
            )
            finishPending()
            return
        }
        let generation = sources.runtimeState.flatMap { runtime in
            runtime.identity.sessionID == sessionID && runtime.identity.target == target
                ? runtime.identity.connectionGeneration
                : nil
        }
        value = RemoteAgentWorkingDirectoryDefaultResolver.resolve(
            sources: sources,
            target: target
        )
        let pending = PendingSource(
            sessionID: sessionID,
            target: target,
            connectionGeneration: generation
        )
        pendingSource = pending
        phase = .pending(pending)
    }

    private mutating func finishPending() {
        pendingSource = nil
        phase = .completed
    }
}

@MainActor
extension AppModel {
    func remoteAgentWorkingDirectorySources() -> RemoteAgentWorkingDirectorySources {
        guard let session = activeSession else {
            return RemoteAgentWorkingDirectorySources()
        }
        let paneTarget = remoteAgentWorkingDirectoryTarget(for: session)
        let runtimeState = runtimes.directoryState(for: session.id)
        let cachedDirectory = titles.directoryEntry(for: session.id)
        let repository = git.repository
        let context = git.context
        let hasCurrentRepository = !git.isDiscovering
            && repository?.sessionID == session.id
            && context?.sessionID == session.id
            && repository?.transport == context?.transport
        return RemoteAgentWorkingDirectorySources(
            activeSessionID: session.id,
            activePaneTarget: paneTarget,
            runtimeState: runtimeState,
            cachedDirectory: cachedDirectory,
            gitProjectDirectory: hasCurrentRepository ? repository?.root : nil,
            gitProjectSessionID: hasCurrentRepository ? repository?.sessionID : nil,
            gitProjectTarget: hasCurrentRepository ? repository.map {
                remoteAgentWorkingDirectoryTarget(for: $0.transport)
            } : nil,
            targetHostDefaultDirectory: nil,
            targetHostDefaultTarget: nil
        )
    }

    private func remoteAgentWorkingDirectoryTarget(
        for session: TerminalSession
    ) -> RemoteAgentWorkingDirectoryTarget {
        switch session.kind {
        case .local:
            .local
        case .ssh(let hostID):
            .ssh(hostID)
        }
    }

    private func remoteAgentWorkingDirectoryTarget(
        for transport: GitRepositoryTransport
    ) -> RemoteAgentWorkingDirectoryTarget {
        switch transport {
        case .local:
            .local
        case .remote(let host, _):
            .ssh(host.id)
        }
    }
}

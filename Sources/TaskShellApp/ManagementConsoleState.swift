import Foundation
import TaskShellCore

enum WorkspaceConsoleMode: String, CaseIterable, Identifiable, Sendable {
    case workspaces
    case templates

    var id: String { rawValue }
}

struct ConnectionDragPayload: Codable, Equatable, Sendable {
    enum Source: String, Codable, Sendable {
        case all
        case favorites
        case ungrouped
        case group
    }

    private static let prefix = "sunshell-connection:"

    var hostIDs: [UUID]
    var source: Source
    var sourceGroupID: UUID?

    init(hostIDs: Set<UUID>, source filter: ConnectionGroupFilter) {
        self.hostIDs = hostIDs.sorted { $0.uuidString < $1.uuidString }
        switch filter {
        case .all:
            source = .all
            sourceGroupID = nil
        case .favorites:
            source = .favorites
            sourceGroupID = nil
        case .ungrouped:
            source = .ungrouped
            sourceGroupID = nil
        case .group(let id):
            source = .group
            sourceGroupID = id
        }
    }

    func encoded() -> String? {
        guard let data = try? JSONEncoder().encode(self),
              let value = String(data: data, encoding: .utf8) else {
            return nil
        }
        return Self.prefix + value
    }

    static func decode(_ value: String) -> Self? {
        guard value.hasPrefix(prefix),
              let data = String(value.dropFirst(prefix.count)).data(using: .utf8) else {
            return nil
        }
        return try? JSONDecoder().decode(Self.self, from: data)
    }
}

struct ConsoleSelectionState: Equatable {
    var connectionIDs: Set<UUID> = []
    var workspaceIDs: Set<UUID> = []
    var templateID: UUID?
    var privateKeyID: UUID?

    var primaryConnectionID: UUID? { connectionIDs.sorted(by: uuidSort).first }
    var primaryWorkspaceID: UUID? { workspaceIDs.sorted(by: uuidSort).first }

    mutating func reconcileConnections(visibleIDs: [UUID]) {
        connectionIDs.formIntersection(visibleIDs)
    }

    mutating func reconcileWorkspaces(visibleIDs: [UUID]) {
        workspaceIDs.formIntersection(visibleIDs)
    }

    mutating func reconcileTemplates(visibleIDs: [UUID]) {
        if let templateID, !visibleIDs.contains(templateID) { self.templateID = nil }
    }

    mutating func reconcilePrivateKeys(visibleIDs: [UUID]) {
        if let privateKeyID, !visibleIDs.contains(privateKeyID) { self.privateKeyID = nil }
    }

    static func neighbor(afterRemoving removedIDs: Set<UUID>, from orderedIDs: [UUID]) -> UUID? {
        guard let removedIndex = orderedIDs.firstIndex(where: removedIDs.contains) else {
            return orderedIDs.first(where: { !removedIDs.contains($0) })
        }
        let remaining = orderedIDs.enumerated().filter { !removedIDs.contains($0.element) }
        return remaining.first(where: { $0.offset >= removedIndex })?.element
            ?? remaining.last?.element
    }

    static func selectionAfterClick(
        _ id: UUID,
        orderedIDs: [UUID],
        currentIDs: Set<UUID>,
        anchorID: UUID?,
        togglesSelection: Bool,
        extendsRange: Bool
    ) -> (ids: Set<UUID>, anchorID: UUID?) {
        if extendsRange {
            let resolvedAnchorID = anchorID.flatMap { orderedIDs.contains($0) ? $0 : nil }
                ?? orderedIDs.first(where: currentIDs.contains)
                ?? id
            guard let anchorIndex = orderedIDs.firstIndex(of: resolvedAnchorID),
                  let clickedIndex = orderedIDs.firstIndex(of: id) else {
                return ([id], id)
            }
            let bounds = min(anchorIndex, clickedIndex)...max(anchorIndex, clickedIndex)
            let rangeIDs = Set(orderedIDs[bounds])
            return (togglesSelection ? currentIDs.union(rangeIDs) : rangeIDs, resolvedAnchorID)
        }

        if togglesSelection {
            var updatedIDs = currentIDs
            if !updatedIDs.insert(id).inserted { updatedIDs.remove(id) }
            return (updatedIDs, id)
        }

        return ([id], id)
    }

    private func uuidSort(_ lhs: UUID, _ rhs: UUID) -> Bool {
        lhs.uuidString < rhs.uuidString
    }
}

struct WorkspaceActivitySummary: Identifiable, Equatable {
    var workspaceID: UUID
    var terminalCount: Int
    var runningTerminalCount: Int
    var sshCount: Int
    var runningSSHCount: Int
    var agentCount: Int
    var runningAgentCount: Int
    var forwardCount: Int
    var runningForwardCount: Int
    var recordingCount: Int
    var failureMessages: [String]

    var id: UUID { workspaceID }
    var isActive: Bool {
        runningTerminalCount > 0
            || runningAgentCount > 0
            || runningForwardCount > 0
            || recordingCount > 0
    }
    var needsAttention: Bool { !failureMessages.isEmpty }

    static func make(
        workspace: Workspace,
        runtimeStates: [UUID: TerminalRuntimeState],
        forwardStates: [UUID: ForwardRuntimeState],
        recordingStates: [UUID: RecordingState],
        agentStates: [AgentSessionState],
        forwards: [PortForward],
        sessions suppliedSessions: [TerminalSession]? = nil
    ) -> Self {
        let sessions = suppliedSessions
            ?? workspace.tabs.flatMap(\.paneTree.terminalSessions)
        let sessionIDs = Set(sessions.map(\.id))
        let workspaceForwards = forwards.filter { sessionIDs.contains($0.sessionID) }
        var failures: [String] = []

        let runningTerminalCount = sessions.count { session in
            guard let state = runtimeStates[session.id] else { return false }
            switch state {
            case .awaitingCredential, .awaitingHostTrust, .connecting, .reconnecting, .running, .stalled:
                return true
            case .idle, .exited, .blocked, .failed:
                return false
            }
        }
        for state in sessions.compactMap({ runtimeStates[$0.id] }) {
            switch state {
            case .stalled(let message), .blocked(let message), .failed(let message):
                failures.append(message)
            case .idle, .awaitingCredential, .awaitingHostTrust, .connecting, .reconnecting, .running, .exited:
                break
            }
        }

        let runningForwardCount = workspaceForwards.count { forward in
            switch forwardStates[forward.id] ?? .stopped {
            case .starting, .running:
                return true
            case .stopped, .failed:
                return false
            }
        }
        for forward in workspaceForwards {
            if case .failed(let message) = forwardStates[forward.id] {
                failures.append(message)
            }
        }

        let recordingCount = sessions.count { session in
            switch recordingStates[session.id] ?? .inactive {
            case .recording, .finishing:
                return true
            case .inactive, .failed:
                return false
            }
        }
        for session in sessions {
            if case .failed(let message) = recordingStates[session.id] {
                failures.append(message)
            }
        }

        let runningAgentCount = agentStates.count { state in
            switch state {
            case .starting, .running, .awaitingApproval, .awaitingUserInput, .cancelling:
                return true
            case .idle, .completed, .cancelled, .failed, .interrupted:
                return false
            }
        }
        if agentStates.contains(.failed) {
            failures.append(String(localized: "An Agent in this workspace failed."))
        }

        let sshSessions = sessions.filter {
            if case .ssh = $0.kind { return true }
            return false
        }
        let runningSSHCount = sshSessions.count { session in
            guard let state = runtimeStates[session.id] else { return false }
            switch state {
            case .awaitingCredential, .awaitingHostTrust, .connecting, .reconnecting, .running, .stalled:
                return true
            case .idle, .exited, .blocked, .failed:
                return false
            }
        }

        return .init(
            workspaceID: workspace.id,
            terminalCount: sessions.count,
            runningTerminalCount: runningTerminalCount,
            sshCount: sshSessions.count,
            runningSSHCount: runningSSHCount,
            agentCount: agentStates.count,
            runningAgentCount: runningAgentCount,
            forwardCount: workspaceForwards.count,
            runningForwardCount: runningForwardCount,
            recordingCount: recordingCount,
            failureMessages: Array(Set(failures)).sorted()
        )
    }
}

struct WorkspaceActivityIndex: Equatable {
    var summariesByWorkspaceID: [UUID: WorkspaceActivitySummary]
    var regularSummaries: [WorkspaceActivitySummary]
    var totals: ConsoleActivityTotals

    func summary(for workspace: Workspace) -> WorkspaceActivitySummary {
        summariesByWorkspaceID[workspace.id] ?? WorkspaceActivitySummary.make(
            workspace: workspace,
            runtimeStates: [:],
            forwardStates: [:],
            recordingStates: [:],
            agentStates: [],
            forwards: []
        )
    }
}

struct ConsoleActivityTotals: Equatable {
    var workspaces = 0
    var terminals = 0
    var ssh = 0
    var agents = 0
    var forwards = 0
    var recordings = 0

    init(summaries: [WorkspaceActivitySummary]) {
        let active = summaries.filter(\.isActive)
        workspaces = active.count
        terminals = active.reduce(0) { $0 + $1.runningTerminalCount }
        ssh = active.reduce(0) { $0 + $1.runningSSHCount }
        agents = active.reduce(0) { $0 + $1.runningAgentCount }
        forwards = active.reduce(0) { $0 + $1.runningForwardCount }
        recordings = active.reduce(0) { $0 + $1.recordingCount }
    }
}

struct ConsoleDeletionImpact: Equatable {
    var resourceCount: Int
    var affectedWorkspaceIDs: Set<UUID>
    var activeWorkspaceIDs: Set<UUID>
    var terminalCount: Int
    var runningTerminalCount: Int
    var runningAgentCount: Int
    var runningForwardCount: Int
    var recordingCount: Int

    static let empty = Self(
        resourceCount: 0,
        affectedWorkspaceIDs: [],
        activeWorkspaceIDs: [],
        terminalCount: 0,
        runningTerminalCount: 0,
        runningAgentCount: 0,
        runningForwardCount: 0,
        recordingCount: 0
    )
}

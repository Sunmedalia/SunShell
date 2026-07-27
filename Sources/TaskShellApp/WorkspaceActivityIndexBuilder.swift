import Foundation
import TaskShellCore

@MainActor
enum WorkspaceActivityIndexBuilder {
    static func build(
        archive: WorkspaceArchive,
        regularWorkspaceIDs: Set<UUID>,
        sessionsByWorkspaceID: [UUID: [TerminalSession]],
        forwardsBySessionID: [UUID: [PortForward]],
        runtimes: TerminalRuntimeRegistry,
        forwards: ForwardManager,
        recordings: RecordingCoordinator,
        agents: AgentManager
    ) -> WorkspaceActivityIndex {
        let allSessions = sessionsByWorkspaceID.values.flatMap { $0 }
        let runtimeStates = Dictionary(
            allSessions.map { ($0.id, runtimes.state(for: $0.id)) },
            uniquingKeysWith: { _, latest in latest }
        )
        let recordingStates = Dictionary(
            allSessions.map { ($0.id, recordings.state(for: $0.id)) },
            uniquingKeysWith: { _, latest in latest }
        )
        let forwardStates = Dictionary(
            archive.portForwards.map { ($0.id, forwards.state(for: $0.id)) },
            uniquingKeysWith: { _, latest in latest }
        )
        let agentStatesByWorkspace = Dictionary(
            grouping: agents.sessions.lazy.filter { !$0.isArchived },
            by: \.workspaceID
        ).mapValues { $0.map(\.state) }

        let summaries = archive.workspaces.map { workspace in
            let sessions = sessionsByWorkspaceID[workspace.id] ?? []
            let workspaceForwards = sessions.flatMap {
                forwardsBySessionID[$0.id] ?? []
            }
            return WorkspaceActivitySummary.make(
                workspace: workspace,
                runtimeStates: runtimeStates,
                forwardStates: forwardStates,
                recordingStates: recordingStates,
                agentStates: agentStatesByWorkspace[workspace.id] ?? [],
                forwards: workspaceForwards,
                sessions: sessions
            )
        }
        let byID = Dictionary(
            summaries.map { ($0.workspaceID, $0) },
            uniquingKeysWith: { _, latest in latest }
        )
        let regularSummaries = summaries.filter {
            regularWorkspaceIDs.contains($0.workspaceID)
        }
        return WorkspaceActivityIndex(
            summariesByWorkspaceID: byID,
            regularSummaries: regularSummaries,
            totals: ConsoleActivityTotals(summaries: regularSummaries)
        )
    }
}

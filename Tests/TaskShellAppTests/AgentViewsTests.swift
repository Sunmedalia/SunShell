import Foundation
import Testing
@testable import TaskShellApp
import TaskShellCore

@Test func remoteAgentWizardRequiresARealHostAndPrompt() {
    let hostID = UUID()
    var draft = RemoteAgentWizardDraft()

    #expect(draft.sandboxPolicy == .readOnly)
    #expect(draft.experience == .native)

    #expect(!draft.canAdvance(from: .target, availableHostIDs: [hostID]))
    draft.hostID = hostID
    #expect(draft.canAdvance(from: .target, availableHostIDs: [hostID]))
    #expect(!draft.canAdvance(from: .target, availableHostIDs: []))
    #expect(!draft.canAdvance(from: .task, availableHostIDs: [hostID]))

    draft.prompt = "  inspect the service  \n"
    #expect(draft.canAdvance(from: .task, availableHostIDs: [hostID]))
    #expect(draft.normalizedPrompt == "inspect the service")
}

@Test func claudeWriteAccessRequiresAnInteractiveTerminal() {
    var draft = RemoteAgentWizardDraft(backend: .claudeCode)
    #expect(!draft.requiresInteractiveTerminal)
    #expect(draft.resolvedExperience == .native)

    draft.sandboxPolicy = .workspaceWrite
    #expect(draft.requiresInteractiveTerminal)
    #expect(draft.resolvedExperience == .terminal)
    draft.enforceExperienceConstraints()
    #expect(draft.experience == .terminal)

    draft.backend = .codexCLI
    #expect(!draft.requiresInteractiveTerminal)
}

@Test func remoteAgentWizardBuildsATrimmedLaunchConfiguration() {
    let draft = RemoteAgentWizardDraft(
        backend: .claudeCode,
        hostID: UUID(),
        workingDirectory: "  /srv/app  ",
        model: "  sonnet  ",
        effort: "   ",
        approvalPolicy: .untrusted,
        sandboxPolicy: .readOnly,
        prompt: "test",
        experience: .terminal
    )

    let configuration = draft.launchConfiguration()
    #expect(configuration.backend == .claudeCode)
    #expect(configuration.workingDirectory == "/srv/app")
    #expect(configuration.model == "sonnet")
    #expect(configuration.effort == nil)
    #expect(configuration.approvalPolicy == .untrusted)
    #expect(configuration.sandboxPolicy == .readOnly)

    var homeDraft = RemoteAgentWizardDraft()
    #expect(homeDraft.launchConfiguration().workingDirectory == ".")
    homeDraft.workingDirectory = " ~ "
    #expect(homeDraft.launchConfiguration().workingDirectory == ".")
}

@Test func remoteAgentWizardCapturesAPIProfileWithoutPlaintextCredential() {
    let reference = AgentSecretReference(id: "agent.api.profile", storage: .sunShell)
    let profile = AgentAPIProfile(
        name: "Claude gateway",
        backend: .claudeCode,
        baseURL: "https://gateway.example/anthropic",
        modelID: "profile-model",
        secretReference: reference
    )
    var draft = RemoteAgentWizardDraft(backend: .claudeCode)
    draft.apiProfileID = profile.id
    draft.model = "turn-model"

    let configuration = draft.launchConfiguration(apiProfile: profile)

    #expect(configuration.model == "turn-model")
    #expect(configuration.apiProfile?.profileID == profile.id)
    #expect(configuration.apiProfile?.modelID == "turn-model")
    #expect(configuration.apiProfile?.secretReference == reference)
    #expect(configuration.environment.isEmpty)
}

@Test func agentTimelineCoalescesStreamingDeltasIntoStableRows() {
    let sessionID = UUID()
    let events = [
        AgentEvent(sessionID: sessionID, sequence: 1, kind: .assistantTextDelta("hello")),
        AgentEvent(sessionID: sessionID, sequence: 2, kind: .assistantTextDelta(" world")),
        AgentEvent(sessionID: sessionID, sequence: 3, kind: .reasoningDelta("checking")),
        AgentEvent(sessionID: sessionID, sequence: 4, kind: .reasoningDelta(" files")),
        AgentEvent(sessionID: sessionID, sequence: 5, kind: .turnCompleted)
    ]

    let items = AgentTimelineReducer.items(from: events)

    #expect(items.count == 3)
    #expect(items[0].payload == .markdown("hello world"))
    #expect(items[0].sequence == 2)
    #expect(items[1].payload == .text("checking files", monospaced: false))
    #expect(items[2].title == "Turn completed")
}

@Test func agentMarkdownParsesCommonBlocksAndIncompleteCodeFence() {
    let source = """
    ## Tools

    **Read** a file and `edit` it.

    - Read
    - Write

    3. Inspect
    4. Fix

    > Keep changes focused.

    ---

    ```swift
    print("hello")
    """

    let blocks = AgentMarkdownParser.blocks(from: source)

    #expect(blocks == [
        .heading(level: 2, content: "Tools"),
        .paragraph("**Read** a file and `edit` it."),
        .list(ordered: false, items: [
            AgentMarkdownListItem(ordinal: nil, content: "Read"),
            AgentMarkdownListItem(ordinal: nil, content: "Write")
        ]),
        .list(ordered: true, items: [
            AgentMarkdownListItem(ordinal: 3, content: "Inspect"),
            AgentMarkdownListItem(ordinal: 4, content: "Fix")
        ]),
        .quote("Keep changes focused."),
        .divider,
        .code(language: "swift", content: "print(\"hello\")")
    ])
}

@Test func agentMarkdownReclassifiesAStreamingParagraphWhenListMarkerArrives() {
    #expect(AgentMarkdownParser.blocks(from: "Summary") == [.paragraph("Summary")])
    #expect(AgentMarkdownParser.blocks(from: "Summary\n- first") == [
        .paragraph("Summary"),
        .list(ordered: false, items: [
            AgentMarkdownListItem(ordinal: nil, content: "first")
        ])
    ])
}

@Test func agentMarkdownOnlyKeepsSafeLinkSchemes() {
    let result = AgentMarkdownParser.inline(
        "[site](https://example.test) [local](file:///tmp/private) [script](javascript:alert(1))"
    )
    let links = result.runs.compactMap(\.link)

    #expect(links.map(\.scheme) == ["https"])
}

@Test func agentTimelineLimitsInputBeforeBuildingRows() {
    let sessionID = UUID()
    let events = (0..<2_000).map {
        AgentEvent(sessionID: sessionID, sequence: $0, kind: .turnCompleted)
    }

    #expect(AgentTimelineReducer.items(from: events).count == AgentTimelineReducer.defaultEventLimit)
    #expect(AgentTimelineReducer.items(from: events, eventLimit: 0).isEmpty)
}

@Test func agentTimelineOnlyLeavesUnresolvedApprovalsActionable() {
    let sessionID = UUID()
    let first = AgentApprovalRequest(kind: .command, title: "First", detail: "first")
    let second = AgentApprovalRequest(kind: .network, title: "Second", detail: "second")
    let events = [
        AgentEvent(sessionID: sessionID, sequence: 1, kind: .approvalRequested(first)),
        AgentEvent(sessionID: sessionID, sequence: 2, kind: .approvalRequested(second)),
        AgentEvent(sessionID: sessionID, sequence: 3,
                   kind: .approvalResolved(requestID: second.id, decision: .deny))
    ]

    #expect(AgentTimelineReducer.pendingApprovalID(in: events) == first.id)
    #expect(AgentTimelineReducer.pendingApprovalID(in: events + [
        AgentEvent(sessionID: sessionID, sequence: 4,
                   kind: .approvalResolved(requestID: first.id, decision: .approveOnce))
    ]) == nil)
}

@Test func onlyIdleAgentCanSendAFollowUp() {
    let completed = AgentSessionActionAvailability.make(state: .completed)
    let failed = AgentSessionActionAvailability.make(state: .failed)
    let running = AgentSessionActionAvailability.make(state: .running)
    let idle = AgentSessionActionAvailability.make(state: .idle)
    let awaitingApproval = AgentSessionActionAvailability.make(state: .awaitingApproval)
    let cancelling = AgentSessionActionAvailability.make(state: .cancelling)

    #expect(completed.canResume)
    #expect(failed.canResume)
    #expect(!completed.canSend)
    #expect(!completed.canStop)
    #expect(!running.canSend && running.canStop && !running.canResume)
    #expect(idle.canSend && idle.canStop && !idle.canResume)
    #expect(!awaitingApproval.canSend && awaitingApproval.canStop)
    #expect(!cancelling.canOpenTerminal)
}

@MainActor
@Test func openingAnAgentTerminalPersistsTheVerifiedRemoteLaunchIntent() throws {
    let host = HostProfile(name: "Build host", host: "example.test", username: "runner")
    let workspace = Workspace(name: "Agent workspace")
    let model = AppModel()
    model.archive = WorkspaceArchive(workspaces: [workspace], hosts: [host])
    model.selectedWorkspaceID = workspace.id
    let configuration = AgentLaunchConfiguration(
        backend: .codexCLI, workingDirectory: "/srv/app", sandboxPolicy: .readOnly
    )
    let agent = AgentSession(workspaceID: workspace.id, hostID: host.id, configuration: configuration)
    let launch = RemoteAgentLaunch(
        backend: .codexCLI,
        command: RemoteAgentCommand(executable: "/opt/homebrew/bin/codex", arguments: ["resume"]),
        workingDirectory: "/srv/app"
    )

    model.openAgentTerminal(agent, launch: launch)

    let tab = try #require(model.selectedWorkspace?.activeTab)
    let terminal = try #require(tab.paneTree.session(id: tab.activePaneID))
    #expect(terminal.kind == .ssh(hostID: host.id))
    #expect(terminal.directoryIntent == "/srv/app")
    guard case .remoteAgent(let persistedLaunch) = terminal.launchIntent else {
        Issue.record("Expected a remote agent launch intent")
        return
    }
    #expect(persistedLaunch == launch)
}

@MainActor
@Test func openingAnAgentTerminalRejectsAnUnverifiedExecutable() {
    let host = HostProfile(name: "Build host", host: "example.test", username: "runner")
    let workspace = Workspace(name: "Agent workspace")
    let model = AppModel()
    model.archive = WorkspaceArchive(workspaces: [workspace], hosts: [host])
    model.selectedWorkspaceID = workspace.id
    let configuration = AgentLaunchConfiguration(backend: .codexCLI, workingDirectory: "~")
    let agent = AgentSession(workspaceID: workspace.id, hostID: host.id, configuration: configuration)
    let launch = RemoteAgentLaunch(
        backend: .codexCLI, command: RemoteAgentCommand(executable: "codex")
    )

    model.openAgentTerminal(agent, launch: launch)

    #expect(model.selectedWorkspace?.tabs.count == 1)
    #expect(model.notice?.level == .error)
}

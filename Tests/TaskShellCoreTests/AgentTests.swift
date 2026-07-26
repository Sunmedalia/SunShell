import Foundation
import Testing
@testable import TaskShellCore

@Test func legacyAgentLaunchConfigurationDefaultsAPIProfileToNil() throws {
    let data = Data("""
    {
      "backend": "claudeCode",
      "workingDirectory": ".",
      "approvalPolicy": "onRequest",
      "sandboxPolicy": "readOnly",
      "additionalDirectories": [],
      "environment": {}
    }
    """.utf8)

    let configuration = try JSONDecoder().decode(AgentLaunchConfiguration.self, from: data)

    #expect(configuration.apiProfile == nil)
}

@Test func agentLaunchConfigurationRoundTripsItsAPIProfileSnapshot() throws {
    let snapshot = AgentAPIProfileSnapshot(
        profileID: UUID(),
        name: "Team Gateway",
        backend: .claudeCode,
        baseURL: "https://gateway.example/anthropic",
        modelID: "claude-compatible",
        secretReference: AgentSecretReference(id: "agent.api.test", storage: .keychain)
    )
    let configuration = AgentLaunchConfiguration(
        backend: .claudeCode,
        workingDirectory: "/srv/project",
        model: snapshot.modelID,
        apiProfile: snapshot
    )

    let decoded = try JSONDecoder().decode(
        AgentLaunchConfiguration.self,
        from: JSONEncoder().encode(configuration)
    )

    #expect(decoded.apiProfile?.name == "Team Gateway")
    #expect(decoded.apiProfile?.baseURL == "https://gateway.example/anthropic")
}

@Test func terminalSessionWithoutLaunchIntentDefaultsToLoginShell() throws {
    let original = TerminalSession(title: "Legacy")
    let data = try JSONEncoder().encode(original)
    var object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    object.removeValue(forKey: "launchIntent")
    let legacy = try JSONSerialization.data(withJSONObject: object)

    let decoded = try JSONDecoder().decode(TerminalSession.self, from: legacy)
    #expect(decoded.launchIntent == .loginShell)
}

@Test func agentInspectorCaseRoundTripsInWorkspace() throws {
    let workspace = Workspace(name: "Agent", activeInspector: .agent)
    let data = try JSONEncoder().encode(workspace)
    #expect(try JSONDecoder().decode(Workspace.self, from: data).activeInspector == .agent)
}

@Test func legacyAgentSessionDefaultsToNativeWithoutATerminalLaunch() throws {
    let session = AgentSession(
        workspaceID: UUID(),
        configuration: .init(backend: .codexCLI, workingDirectory: "/srv/project")
    )
    let data = try JSONEncoder().encode(session)
    var object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    object.removeValue(forKey: "experience")
    object.removeValue(forKey: "isArchived")
    object.removeValue(forKey: "driverInfo")
    object.removeValue(forKey: "terminalLaunch")
    let legacy = try JSONSerialization.data(withJSONObject: object)

    let decoded = try JSONDecoder().decode(AgentSession.self, from: legacy)
    #expect(decoded.experience == .native)
    #expect(!decoded.isArchived)
    #expect(decoded.driverInfo == nil)
    #expect(decoded.terminalLaunch == nil)
}

@Test func workspaceV5MigratesAgentLaunchIntentToLoginShell() async throws {
    let directory = FileManager.default.temporaryDirectory
        .appending(path: "sunshell-agent-migration-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = WorkspaceStore(baseDirectory: directory)
    let workspace = Workspace(name: "Legacy")
    let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
    let encoded = try encoder.encode(WorkspaceArchive(schemaVersion: 5, workspaces: [workspace]))
    var root = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
    var workspaces = try #require(root["workspaces"] as? [[String: Any]])
    var tabs = try #require(workspaces[0]["tabs"] as? [[String: Any]])
    var pane = try #require(tabs[0]["paneTree"] as? [String: Any])
    var terminal = try #require(pane["terminal"] as? [String: Any])
    terminal.removeValue(forKey: "launchIntent")
    pane["terminal"] = terminal; tabs[0]["paneTree"] = pane
    workspaces[0]["tabs"] = tabs; root["workspaces"] = workspaces
    root["schemaVersion"] = 5
    let fileURL = await store.dataURL
    try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(),
                                            withIntermediateDirectories: true)
    try JSONSerialization.data(withJSONObject: root).write(to: fileURL)

    let migrated = try await store.load()
    #expect(migrated.schemaVersion == WorkspaceArchive.currentSchemaVersion)
    #expect(migrated.workspaces[0].activeTab?.paneTree.terminalSessions.first?.launchIntent == .loginShell)
}

@Test func remoteAgentLaunchModelRoundTripsWithoutSecretValues() throws {
    let secret = "sk-agent-super-secret"
    let identity = TmuxSessionIdentity()
    let command = RemoteAgentCommand(
        executable: "/opt/homebrew/bin/codex",
        arguments: ["--no-alt-screen"],
        environment: [
            "CODEX_TOKEN": .secretReference(.init(id: "opaque-agent-key", storage: .keychain)),
            "TERM": .literal("xterm-256color")
        ]
    )
    let launch = RemoteAgentLaunch(backend: .codexCLI, command: command,
                                   workingDirectory: "/srv/project",
                                   persistence: .tmux(identity), restoreBehavior: .reattach)
    let session = TerminalSession(kind: .ssh(hostID: UUID()), title: "Codex",
                                  launchIntent: .remoteAgent(launch))
    let encoded = try JSONEncoder().encode(session)
    let serialized = String(decoding: encoded, as: UTF8.self)
    let decoded = try JSONDecoder().decode(TerminalSession.self, from: encoded)

    #expect(decoded == session)
    #expect(serialized.contains("opaque-agent-key"))
    #expect(!serialized.contains(secret))
    #expect(command.environment["CODEX_TOKEN"]?.redactedDescription == AgentSecretRedactor.placeholder)
    #expect(identity.sessionName.hasPrefix("sunshell-agent-"))
}

@Test func workspaceTemplateClonesRemapTmuxIdentity() throws {
    let sourceIdentity = TmuxSessionIdentity()
    let command = RemoteAgentCommand(executable: "claude", arguments: ["--bare"])
    let launch = RemoteAgentLaunch(backend: .claudeCode, command: command,
                                   persistence: .tmux(sourceIdentity), restoreBehavior: .reattach)
    let sourceSession = TerminalSession(kind: .ssh(hostID: UUID()), title: "Claude",
                                        launchIntent: .remoteAgent(launch))
    let source = Workspace(name: "Agent", paneTree: .terminal(sourceSession),
                           activePaneID: sourceSession.id)

    let captured = WorkspaceTemplateService.capture(workspace: source, portForwards: [], name: "Agent template")
    let capturedSession = try #require(captured.workspace.activeTab?.paneTree.terminalSessions.first)
    let capturedIdentity = try #require(tmuxIdentity(from: capturedSession.launchIntent))
    let instantiated = WorkspaceTemplateService.instantiate(template: captured.workspace,
                                                            portForwards: [], name: "Agent copy")
    let instantiatedSession = try #require(instantiated.workspace.activeTab?.paneTree.terminalSessions.first)
    let instantiatedIdentity = try #require(tmuxIdentity(from: instantiatedSession.launchIntent))

    #expect(capturedIdentity != sourceIdentity)
    #expect(instantiatedIdentity != capturedIdentity)
    #expect(instantiatedIdentity != sourceIdentity)
    #expect(remoteCommand(from: instantiatedSession.launchIntent) == command)
    if case .remoteAgent(let instantiatedLaunch) = instantiatedSession.launchIntent {
        #expect(instantiatedLaunch.agentSessionID == nil)
    }
}

@Test func agentSessionStorePersistsVersionedSessionsAndAppendOnlyEvents() async throws {
    let directory = FileManager.default.temporaryDirectory
        .appending(path: "sunshell-agent-store-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = AgentSessionStore(baseDirectory: directory)
    let configuration = AgentLaunchConfiguration(backend: .codexCLI,
                                                 workingDirectory: "/tmp/repository")
    #expect(configuration.sandboxPolicy == .readOnly)
    #expect(configuration.approvalPolicy == .onRequest)
    let hostID = UUID()
    let session = AgentSession(workspaceID: UUID(), hostID: hostID, externalSessionID: "thread-1",
                               configuration: configuration, state: .running)
    try await store.save(.init(sessions: [session]))

    let loaded = try await store.load()
    #expect(loaded.schemaVersion == AgentSessionArchive.currentSchemaVersion)
    #expect(loaded.sessions == [session])
    #expect(loaded.sessions.first?.hostID == hostID)
    let fileURL = await store.fileURL
    let attributes = try FileManager.default.attributesOfItem(atPath: fileURL.path)
    #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)

    let first = AgentEvent(sessionID: session.id, sequence: 1,
                           kind: .assistantTextDelta("hello"))
    let second = AgentEvent(sessionID: session.id, sequence: 2,
                            kind: .usage(.init(inputTokens: 10, outputTokens: 5)))
    try await store.appendEvent(first)
    try await store.appendEvent(second)
    #expect(try await store.loadEvents(sessionID: session.id) == [first, second])
    let eventDirectory = await store.eventDirectoryURL
    let eventURL = eventDirectory.appending(path: "\(session.id.uuidString.lowercased()).jsonl")
    let eventAttributes = try FileManager.default.attributesOfItem(atPath: eventURL.path)
    #expect((eventAttributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)

    var completed = session; completed.state = .completed; completed.updatedAt = .now
    let updated = try await store.upsert(completed)
    #expect(updated.sessions.first?.state == .completed)
    _ = try await store.delete(session.id)
    #expect(try await store.load().sessions.isEmpty)
    #expect(!FileManager.default.fileExists(atPath: eventURL.path))
}

@Test func agentSessionStoreBatchesEventsAndLoadsOnlyTheRecentTail() async throws {
    let directory = FileManager.default.temporaryDirectory
        .appending(path: "sunshell-agent-tail-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = AgentSessionStore(baseDirectory: directory)
    let sessionID = UUID()
    let events = (0..<12).map { sequence in
        AgentEvent(sessionID: sessionID, sequence: sequence,
                   kind: .assistantTextDelta("event-\(sequence)"))
    }

    try await store.appendEvents(events)

    #expect(try await store.loadEvents(sessionID: sessionID, limit: 3) == Array(events.suffix(3)))
    #expect(try await store.loadEvents(sessionID: sessionID) == events)
}

@Test func agentSessionStoreFallsBackToLastValidSnapshot() async throws {
    let directory = FileManager.default.temporaryDirectory
        .appending(path: "sunshell-agent-recovery-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = AgentSessionStore(baseDirectory: directory)
    let configuration = AgentLaunchConfiguration(backend: .claudeCode,
                                                 workingDirectory: "/tmp/project")
    let first = AgentSession(workspaceID: UUID(), configuration: configuration)
    var second = first; second.state = .running
    try await store.save(.init(sessions: [first]))
    try await store.save(.init(sessions: [second]))
    let fileURL = await store.fileURL
    try Data("not-json".utf8).write(to: fileURL)

    let recovered = try await store.load()
    #expect(recovered.sessions == [first])
}

@Test func agentSessionStoreRejectsFutureSchema() async throws {
    let directory = FileManager.default.temporaryDirectory
        .appending(path: "sunshell-agent-future-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = AgentSessionStore(baseDirectory: directory)
    do {
        try await store.save(.init(schemaVersion: AgentSessionArchive.currentSchemaVersion + 1))
        Issue.record("Expected a future-schema error")
    } catch let error as AgentSessionStoreError {
        #expect(error == .unsupportedSchema(AgentSessionArchive.currentSchemaVersion + 1))
    }
}

@Test func agentEventModelsRoundTripAndSecretRedactorHandlesOverlaps() throws {
    let sessionID = UUID(), turnID = UUID()
    let secret = "token-long-value"
    let display = AgentSecretRedactor.redact("Authorization: token-long-value token", secrets: ["token", secret])
    #expect(display == "Authorization: <redacted> <redacted>")
    let command = AgentCommandExecution(id: "command-1", redactedCommand: display,
                                        workingDirectory: "/tmp/project")
    let approval = AgentApprovalRequest(kind: .command, title: "Run command",
                                        detail: "Review before running", command: command)
    let events = [
        AgentEvent(sessionID: sessionID, turnID: turnID, sequence: 0,
                   kind: .commandStarted(command)),
        AgentEvent(sessionID: sessionID, turnID: turnID, sequence: 1,
                   kind: .approvalRequested(approval)),
        AgentEvent(sessionID: sessionID, turnID: turnID, sequence: 2,
                   kind: .approvalResolved(requestID: approval.id, decision: .approveOnce))
    ]
    let data = try JSONEncoder().encode(events)
    let serialized = String(decoding: data, as: UTF8.self)

    #expect(try JSONDecoder().decode([AgentEvent].self, from: data) == events)
    #expect(!serialized.contains(secret))
    #expect(serialized.contains(AgentSecretRedactor.placeholder))
}

private func tmuxIdentity(from intent: TerminalLaunchIntent) -> TmuxSessionIdentity? {
    guard case .remoteAgent(let launch) = intent,
          case .tmux(let identity) = launch.persistence else { return nil }
    return identity
}

private func remoteCommand(from intent: TerminalLaunchIntent) -> RemoteAgentCommand? {
    guard case .remoteAgent(let launch) = intent else { return nil }
    return launch.command
}

import Darwin
import Foundation
import Testing
@testable import TaskShellCore

@Test func legacyAIProviderProfileDefaultsNativeContextWindow() throws {
    let data = Data(
        """
        {
          "id": "00000000-0000-0000-0000-000000000001",
          "name": "Legacy",
          "baseURL": "https://example.test/v1",
          "dialect": "responses",
          "modelID": "model",
          "timeoutSeconds": 60,
          "isDefault": false
        }
        """.utf8
    )
    let profile = try JSONDecoder().decode(AIProviderProfile.self, from: data)
    #expect(profile.contextWindowTokens == 128_000)
    #expect(profile.agentSnapshot.contextWindowTokens == 128_000)
}

@Test func nativeLaunchAndDriverInfoRemainBackwardCompatible() throws {
    let launchData = Data(
        """
        {
          "backend": "codexCLI",
          "workingDirectory": "/srv/app",
          "approvalPolicy": "onRequest",
          "sandboxPolicy": "readOnly",
          "additionalDirectories": [],
          "environment": {}
        }
        """.utf8
    )
    let launch = try JSONDecoder().decode(
        AgentLaunchConfiguration.self,
        from: launchData
    )
    #expect(launch.aiProviderProfile == nil)

    let oldInfoData = Data(
        """
        {
          "backend": "codexCLI",
          "executableURL": "file:///usr/local/bin/codex",
          "version": "1.0",
          "capabilities": 1
        }
        """.utf8
    )
    let oldInfo = try JSONDecoder().decode(AgentDriverInfo.self, from: oldInfoData)
    #expect(oldInfo.executableURL?.path == "/usr/local/bin/codex")

    let native = AgentDriverInfo(backend: .sunShellNative, version: "1")
    let roundTrip = try JSONDecoder().decode(
        AgentDriverInfo.self,
        from: JSONEncoder().encode(native)
    )
    #expect(roundTrip.executableURL == nil)
}

@Test func nativeJSONValuesAndModelMessagesRoundTrip() throws {
    let call = AgentModelToolCall(
        id: "call-1",
        name: "read",
        arguments: .object([
            "path": .string("README.md"),
            "lineCount": .number(20),
            "flags": .array([.bool(true), .null])
        ])
    )
    let source = AgentModelMessage(
        role: .assistant,
        content: [.reasoning("checking"), .text("Reading."), .toolCall(call)]
    )
    let data = try JSONEncoder().encode(source)
    let decoded = try JSONDecoder().decode(AgentModelMessage.self, from: data)
    #expect(decoded == source)
    #expect(decoded.toolCalls == [call])
    #expect(decoded.text == "Reading.")
}

@Test func nativeContextPolicyKeepsCompleteTurnsAndToolResults() {
    let oldUser = AgentModelMessage(
        role: .user,
        text: String(repeating: "x", count: 200)
    )
    let oldAssistant = AgentModelMessage(role: .assistant, text: "old answer")
    let user = AgentModelMessage(role: .user, text: "new request")
    let call = AgentModelToolCall(id: "call", name: "read", arguments: .object([:]))
    let assistant = AgentModelMessage(role: .assistant, content: [.toolCall(call)])
    let result = AgentModelMessage(
        role: .tool,
        content: [
            .toolResult(
                .init(toolCallID: "call", toolName: "read", content: "result")
            )
        ]
    )
    let tail = AgentModelMessage(role: .assistant, text: "done")
    let suffix = Array(
        NativeAgentContextPolicy.recentSuffix(
            from: [oldUser, oldAssistant, user, assistant, result, tail],
            tokenBudget: 75
        )
    )
    #expect(suffix == [user, assistant, result, tail])

    let oversizedTurn = [
        AgentModelMessage(
            role: .user,
            text: String(repeating: "oversized", count: 1_000)
        ),
        AgentModelMessage(role: .assistant, text: "still paired")
    ]
    #expect(
        Array(
            NativeAgentContextPolicy.recentSuffix(
                from: oversizedTurn,
                tokenBudget: 1
            )
        ) == oversizedTurn
    )
}

@Test func localAgentDirectoryListingSortsResultsAtTheEntryLimit() async throws {
    let root = try nativeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    for name in ["charlie", "alpha", "bravo"] {
        _ = FileManager.default.createFile(
            atPath: root.appending(path: name).path,
            contents: Data()
        )
    }

    let values = try await LocalAgentExecutionTarget().listDirectory(
        at: root.path,
        maximumEntries: 3
    )

    #expect(values.map(\.name) == ["alpha", "bravo", "charlie"])
}

@Test func localAgentDirectoryListingUsesOneExtraEntryToDetectOverflow() async throws {
    let root = try nativeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    for name in ["one", "two", "three", "four"] {
        _ = FileManager.default.createFile(
            atPath: root.appending(path: name).path,
            contents: Data()
        )
    }

    do {
        _ = try await LocalAgentExecutionTarget().listDirectory(
            at: root.path,
            maximumEntries: 3
        )
        Issue.record("Expected the directory result limit")
    } catch let error as NativeAgentError {
        #expect(error == .tooManyResults(limit: 3))
    }
}

@Test func projectContextDiscoveryPrioritizesCloserFiles() throws {
    let root = try nativeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let child = root.appending(path: "Sources/Feature", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(
        at: child,
        withIntermediateDirectories: true
    )
    try FileManager.default.createDirectory(
        at: root.appending(path: ".git"),
        withIntermediateDirectories: false
    )
    try String(repeating: "root ", count: 10_000).write(
        to: root.appending(path: "AGENTS.md"),
        atomically: true,
        encoding: .utf8
    )
    try "closest instructions".write(
        to: child.appending(path: "CLAUDE.md"),
        atomically: true,
        encoding: .utf8
    )

    let snapshot = AgentProjectContextLoader().load(
        workingDirectory: child.path,
        contextWindowTokens: 128
    )
    #expect(snapshot.sources.contains { $0.path == child.appending(path: "CLAUDE.md").path })
    #expect(
        snapshot.sources.first(where: {
            $0.path == child.appending(path: "CLAUDE.md").path
        })?.content.contains("closest instructions") == true
    )
    #expect(
        snapshot.omittedPaths.contains(root.appending(path: "AGENTS.md").path)
            || snapshot.sources.first(where: {
                $0.path == root.appending(path: "AGENTS.md").path
            })?.wasTruncated == true
    )
}

@Test func projectContextDiscoveryDoesNotFollowInstructionSymlinks() throws {
    let root = try nativeTemporaryDirectory()
    let outside = try nativeTemporaryDirectory()
    defer {
        try? FileManager.default.removeItem(at: root)
        try? FileManager.default.removeItem(at: outside)
    }
    let secret = outside.appending(path: "secret.txt")
    try "must not be sent".write(to: secret, atomically: true, encoding: .utf8)
    let instruction = root.appending(path: "AGENTS.md")
    try FileManager.default.createSymbolicLink(
        at: instruction,
        withDestinationURL: secret
    )

    let snapshot = AgentProjectContextLoader().load(
        workingDirectory: root.path,
        contextWindowTokens: 128_000
    )

    #expect(snapshot.sources.isEmpty)
    #expect(snapshot.omittedPaths.contains(instruction.path))
}

@Test func projectContextDiscoveryResolvesASymlinkedWorkingDirectory() throws {
    let root = try nativeTemporaryDirectory()
    let aliases = try nativeTemporaryDirectory()
    defer {
        try? FileManager.default.removeItem(at: root)
        try? FileManager.default.removeItem(at: aliases)
    }
    let child = root.appending(path: "Sources", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(
        at: child,
        withIntermediateDirectories: true
    )
    try FileManager.default.createDirectory(
        at: root.appending(path: ".git"),
        withIntermediateDirectories: false
    )
    let instruction = root.appending(path: "AGENTS.md")
    try "repository guidance".write(
        to: instruction,
        atomically: true,
        encoding: .utf8
    )
    let alias = aliases.appending(path: "workspace")
    try FileManager.default.createSymbolicLink(
        at: alias,
        withDestinationURL: child
    )

    let snapshot = AgentProjectContextLoader().load(
        workingDirectory: alias.path,
        contextWindowTokens: 128_000
    )

    #expect(
        snapshot.workingDirectory
            == child.resolvingSymlinksInPath().standardizedFileURL.path
    )
    #expect(
        snapshot.sources.map(\.path)
            == [instruction.resolvingSymlinksInPath().standardizedFileURL.path]
    )
}

@Test func canonicalStoreRecoversCompleteLinesAndMarksInterruptedTools() async throws {
    let root = try nativeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = NativeAgentSessionStore(baseDirectory: root)
    let sessionID = UUID()
    let call = AgentModelToolCall(
        id: "unfinished",
        name: "write",
        arguments: .object(["path": .string("file")])
    )
    try await store.append(
        .init(kind: .message(.init(role: .user, text: "hello"))),
        sessionID: sessionID
    )
    try await store.append(
        .init(kind: .toolStarted(.init(toolCall: call))),
        sessionID: sessionID
    )
    let url = await store.url(sessionID: sessionID)
    let handle = try FileHandle(forWritingTo: url)
    try handle.seekToEnd()
    try handle.write(contentsOf: Data("{\"partial\":".utf8))
    try handle.close()

    let recovery = try await store.load(sessionID: sessionID)
    #expect(recovery.records.count == 2)
    #expect(recovery.ignoredIncompleteTail)
    #expect(recovery.interruptedToolResults.count == 1)
    #expect(recovery.interruptedToolResults[0].isError)
    let permissions = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions]
        as? NSNumber
    #expect(permissions?.intValue == 0o600)

    let recoveredMessage = AgentModelMessage(role: .user, text: "continue")
    try await store.append(
        .init(kind: .message(recoveredMessage)),
        sessionID: sessionID
    )
    let reloaded = try await store.load(sessionID: sessionID)
    #expect(reloaded.records.count == 3)
    #expect(!reloaded.ignoredIncompleteTail)
    guard case .message(let reloadedMessage) = reloaded.records.last?.kind else {
        Issue.record("Expected the recovered message to remain appendable")
        return
    }
    #expect(reloadedMessage.id == recoveredMessage.id)
    #expect(reloadedMessage.text == recoveredMessage.text)
}

@Test func canonicalStoreRepairsAMissingFinalDelimiterBeforeAppend() async throws {
    let root = try nativeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = NativeAgentSessionStore(baseDirectory: root)
    let sessionID = UUID()
    let first = AgentModelMessage(role: .user, text: "first")
    let second = AgentModelMessage(role: .assistant, text: "second")
    try await store.append(
        .init(kind: .message(first)),
        sessionID: sessionID
    )
    let url = await store.url(sessionID: sessionID)
    var data = try Data(contentsOf: url)
    #expect(data.last == 0x0A)
    data.removeLast()
    try data.write(to: url)

    let recovery = try await store.load(sessionID: sessionID)
    #expect(recovery.records.count == 1)
    #expect(!recovery.ignoredIncompleteTail)
    try await store.append(
        .init(kind: .message(second)),
        sessionID: sessionID
    )

    let reloaded = try await store.load(sessionID: sessionID)
    #expect(reloaded.records.count == 2)
    let messages = reloaded.records.compactMap { record -> AgentModelMessage? in
        guard case .message(let message) = record.kind else { return nil }
        return message
    }
    #expect(messages.map(\.id) == [first.id, second.id])
    #expect(messages.map(\.text) == [first.text, second.text])
}

@Test func canonicalStoreRejectsAnEmptyRecordInsideTheJournal() async throws {
    let root = try nativeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = NativeAgentSessionStore(baseDirectory: root)
    let sessionID = UUID()
    try await store.append(
        .init(kind: .message(.init(role: .user, text: "first"))),
        sessionID: sessionID
    )
    let url = await store.url(sessionID: sessionID)
    let existing = try Data(contentsOf: url)
    try (existing + Data("\n".utf8)).write(to: url)

    do {
        _ = try await store.load(sessionID: sessionID)
        Issue.record("Expected an empty journal record to be rejected")
    } catch let error as NativeAgentError {
        #expect(error == .corruptSessionRecord)
    }
}

@Test func canonicalStoreRejectsInvalidCompactionCounts() async throws {
    let root = try nativeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = NativeAgentSessionStore(baseDirectory: root)
    let sessionID = UUID()
    try await store.append(
        .init(
            kind: .compaction(
                .init(
                    summarizedMessageCount: 1,
                    retainedMessageCount: -1,
                    estimatedTokensBefore: 10,
                    estimatedTokensAfter: 5,
                    summary: "invalid",
                    isManual: false
                )
            )
        ),
        sessionID: sessionID
    )

    do {
        _ = try await store.load(sessionID: sessionID)
        Issue.record("Expected invalid compaction metadata to be rejected")
    } catch let error as NativeAgentError {
        #expect(error == .corruptSessionRecord)
    }
}

@Test func canonicalStoreRecoversFinishedToolResultWithoutReplayingIt() async throws {
    let root = try nativeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = NativeAgentSessionStore(baseDirectory: root)
    let sessionID = UUID()
    let call = AgentModelToolCall(
        id: "finished",
        name: "write",
        arguments: .object(["path": .string("file")])
    )
    let result = AgentModelToolResult(
        toolCallID: call.id,
        toolName: call.name,
        content: #"{"sha256":"known"}"#
    )
    try await store.append(
        .init(
            kind: .message(
                .init(role: .assistant, content: [.toolCall(call)])
            )
        ),
        sessionID: sessionID
    )
    try await store.append(
        .init(kind: .toolStarted(.init(toolCall: call))),
        sessionID: sessionID
    )
    try await store.append(
        .init(
            kind: .toolFinished(
                .init(toolCall: call, result: result)
            )
        ),
        sessionID: sessionID
    )

    let recovery = try await store.load(sessionID: sessionID)
    #expect(recovery.completedToolResults == [result])
    #expect(recovery.interruptedToolResults.isEmpty)

    let harness = try await NativeAgentHarness(
        sessionID: sessionID,
        configuration: nativeConfiguration(root: root),
        provider: NativeScriptedProvider(responses: []),
        executionTarget: LocalAgentExecutionTarget(),
        store: store,
        contextProvider: { configuration, _ in
            .init(workingDirectory: configuration.workingDirectory, sources: [])
        }
    )
    try await harness.prepare()
    let messages = await harness.modelMessages()
    #expect(messages.last?.toolResults == [result])
    let reloaded = try await store.load(sessionID: sessionID)
    #expect(reloaded.completedToolResults.isEmpty)
    #expect(reloaded.interruptedToolResults.isEmpty)
}

@Test func canonicalStoreMarksPersistedButUnstartedToolsAsNotExecuted() async throws {
    let root = try nativeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = NativeAgentSessionStore(baseDirectory: root)
    let sessionID = UUID()
    let calls = [
        AgentModelToolCall(
            id: "first",
            name: "write",
            arguments: .object(["path": .string("first.txt")])
        ),
        AgentModelToolCall(
            id: "second",
            name: "shell",
            arguments: .object(["command": .string("touch second.txt")])
        )
    ]
    try await store.append(
        .init(
            kind: .message(
                .init(
                    role: .assistant,
                    content: calls.map(AgentModelContent.toolCall)
                )
            )
        ),
        sessionID: sessionID
    )

    let recovery = try await store.load(sessionID: sessionID)
    #expect(recovery.completedToolResults.isEmpty)
    #expect(recovery.interruptedToolResults.map(\.toolCallID) == ["first", "second"])
    #expect(recovery.interruptedToolResults.allSatisfy {
        $0.content.contains("Not executed")
    })

    let harness = try await NativeAgentHarness(
        sessionID: sessionID,
        configuration: nativeConfiguration(root: root),
        provider: NativeScriptedProvider(responses: []),
        executionTarget: LocalAgentExecutionTarget(),
        store: store,
        contextProvider: { configuration, _ in
            .init(workingDirectory: configuration.workingDirectory, sources: [])
        }
    )
    try await harness.prepare()
    let results = await harness.modelMessages().flatMap(\.toolResults)
    #expect(results.map(\.toolCallID) == ["first", "second"])
    #expect(!FileManager.default.fileExists(atPath: root.appending(path: "first.txt").path))
    #expect(!FileManager.default.fileExists(atPath: root.appending(path: "second.txt").path))
}

@Test func localNativeToolsEnforceDigestAndSandbox() async throws {
    let root = try nativeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appending(path: "note.txt")
    try "old value\n".write(to: file, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes(
        [.posixPermissions: 0o600],
        ofItemAtPath: file.path
    )
    let configuration = AgentLaunchConfiguration(
        backend: .sunShellNative,
        workingDirectory: root.path,
        approvalPolicy: .never,
        sandboxPolicy: .workspaceWrite
    )
    let executor = try await NativeAgentToolExecutor(
        configuration: configuration,
        target: LocalAgentExecutionTarget()
    )
    let read = await executor.execute(
        .init(
            id: "read",
            name: "read",
            arguments: .object(["path": .string("note.txt")])
        )
    )
    #expect(!read.result.isError)
    let payload = try JSONDecoder().decode(
        JSONValue.self,
        from: Data(read.result.content.utf8)
    )
    let digest = try #require(payload["sha256"]?.stringValue)

    let edit = await executor.execute(
        .init(
            id: "edit",
            name: "edit",
            arguments: .object([
                "path": .string("note.txt"),
                "oldText": .string("old"),
                "newText": .string("new"),
                "expectedSHA256": .string(digest)
            ])
        )
    )
    #expect(!edit.result.isError)
    #expect(try String(contentsOf: file, encoding: .utf8) == "new value\n")
    let permissions = try FileManager.default.attributesOfItem(
        atPath: file.path
    )[.posixPermissions] as? NSNumber
    #expect(permissions?.intValue == 0o600)

    let search = await executor.execute(
        .init(
            id: "search",
            name: "search",
            arguments: .object([
                "pattern": .string(#"new\s+value"#),
                "path": .string("."),
                "maxResults": .number(10)
            ])
        )
    )
    #expect(!search.result.isError)
    let matches = try JSONDecoder().decode(
        JSONValue.self,
        from: Data(search.result.content.utf8)
    ).arrayValue
    #expect(matches?.first?["path"]?.stringValue == file.path)

    let stale = await executor.execute(
        .init(
            id: "stale",
            name: "write",
            arguments: .object([
                "path": .string("note.txt"),
                "content": .string("overwrite"),
                "expectedSHA256": .string(digest)
            ])
        )
    )
    #expect(stale.result.isError)

    let outside = await executor.execute(
        .init(
            id: "outside",
            name: "read",
            arguments: .object(["path": .string(root.deletingLastPathComponent().path)])
        )
    )
    #expect(outside.result.isError)
}

@Test func localNativeToolsRejectSymlinkEscape() async throws {
    let root = try nativeTemporaryDirectory()
    let outside = try nativeTemporaryDirectory()
    defer {
        try? FileManager.default.removeItem(at: root)
        try? FileManager.default.removeItem(at: outside)
    }
    let secret = outside.appending(path: "secret.txt")
    try "secret".write(to: secret, atomically: true, encoding: .utf8)
    try FileManager.default.createSymbolicLink(
        at: root.appending(path: "escape"),
        withDestinationURL: outside
    )
    let executor = try await NativeAgentToolExecutor(
        configuration: .init(
            backend: .sunShellNative,
            workingDirectory: root.path,
            sandboxPolicy: .readOnly
        ),
        target: LocalAgentExecutionTarget()
    )
    let result = await executor.execute(
        .init(
            id: "read",
            name: "read",
            arguments: .object(["path": .string("escape/secret.txt")])
        )
    )
    #expect(result.result.isError)
}

@Test func localNativeToolsRejectATargetChangedAfterAuthorization() async throws {
    let root = try nativeTemporaryDirectory()
    let outside = try nativeTemporaryDirectory()
    defer {
        try? FileManager.default.removeItem(at: root)
        try? FileManager.default.removeItem(at: outside)
    }
    let inside = root.appending(path: "inside", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(
        at: inside,
        withIntermediateDirectories: false
    )
    let link = root.appending(path: "current", directoryHint: .isDirectory)
    try FileManager.default.createSymbolicLink(
        at: link,
        withDestinationURL: inside
    )
    let executor = try await NativeAgentToolExecutor(
        configuration: .init(
            backend: .sunShellNative,
            workingDirectory: root.path,
            approvalPolicy: .never,
            sandboxPolicy: .dangerFullAccess
        ),
        target: LocalAgentExecutionTarget()
    )
    let call = AgentModelToolCall(
        id: "shell",
        name: "shell",
        arguments: .object([
            "command": .string("touch marker"),
            "cwd": .string("current")
        ])
    )
    let authorization: NativeAgentToolAuthorization
    switch await executor.authorization(for: call) {
    case .success(let value):
        authorization = value
    case .failure(let error):
        Issue.record("Unexpected authorization failure: \(error)")
        return
    }

    try FileManager.default.removeItem(at: link)
    try FileManager.default.createSymbolicLink(
        at: link,
        withDestinationURL: outside
    )
    let outcome = await executor.execute(
        call,
        expectedAuthorizationKey: authorization.cacheKey
    )

    #expect(outcome.result.isError)
    #expect(outcome.result.content.contains("changed after authorization"))
    #expect(
        !FileManager.default.fileExists(
            atPath: outside.appending(path: "marker").path
        )
    )
}

@Test func localNativeToolsRejectMalformedAndUnknownCalls() async throws {
    let root = try nativeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    try "value".write(
        to: root.appending(path: "value.txt"),
        atomically: true,
        encoding: .utf8
    )
    let executor = try await NativeAgentToolExecutor(
        configuration: .init(
            backend: .sunShellNative,
            workingDirectory: root.path,
            sandboxPolicy: .readOnly
        ),
        target: LocalAgentExecutionTarget()
    )
    let wrongType = await executor.execute(
        .init(
            id: "wrong-type",
            name: "read",
            arguments: .object([
                "path": .string("value.txt"),
                "lineCount": .string("many")
            ])
        )
    )
    #expect(wrongType.result.isError)
    #expect(wrongType.result.content.contains("lineCount must be an integer"))

    let unexpected = await executor.execute(
        .init(
            id: "unexpected",
            name: "list",
            arguments: .object(["surprise": .bool(true)])
        )
    )
    #expect(unexpected.result.isError)
    #expect(unexpected.result.content.contains("unexpected properties"))

    let unknown = await executor.execute(
        .init(id: "unknown", name: "delete", arguments: .object([:]))
    )
    #expect(unknown.result.isError)
    #expect(unknown.result.content.contains("Unknown tool"))
}

@Test func localNativeShellStopsAtTheOutputLimit() async throws {
    let root = try nativeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let childPIDURL = root.appending(path: "child.pid")
    let executor = try await NativeAgentToolExecutor(
        configuration: .init(
            backend: .sunShellNative,
            workingDirectory: root.path,
            approvalPolicy: .never,
            sandboxPolicy: .dangerFullAccess
        ),
        target: LocalAgentExecutionTarget()
    )
    let outcome = await executor.execute(
        .init(
            id: "noisy",
            name: "shell",
            arguments: .object([
                "command": .string(
                    "yes output & child=$!; echo $child > child.pid; wait $child"
                ),
                "timeoutSeconds": .number(10)
            ])
        )
    )
    #expect(outcome.result.isError)
    let payload = try JSONDecoder().decode(
        JSONValue.self,
        from: Data(outcome.result.content.utf8)
    )
    #expect(payload["outputTruncated"]?.boolValue == true)
    #expect((payload["stdout"]?.stringValue?.utf8.count ?? 0) <= 1_048_576)
    let childPIDText = try String(contentsOf: childPIDURL, encoding: .utf8)
        .trimmingCharacters(in: .whitespacesAndNewlines)
    let childPID = try #require(pid_t(childPIDText))
    var childWasReaped = false
    for _ in 0..<100 {
        if Darwin.kill(childPID, 0) == -1, errno == ESRCH {
            childWasReaped = true
            break
        }
        try await Task.sleep(for: .milliseconds(10))
    }
    #expect(childWasReaped)
}

@Test func nativeHarnessRunsMultipleToolRoundsAndPreservesResultOrder() async throws {
    let root = try nativeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    try "one".write(
        to: root.appending(path: "one.txt"),
        atomically: true,
        encoding: .utf8
    )
    try "two".write(
        to: root.appending(path: "two.txt"),
        atomically: true,
        encoding: .utf8
    )
    let provider = NativeScriptedProvider(responses: [
        .init(events: [
            .toolCallStarted(index: 0, id: "first", name: "read"),
            .toolCallArgumentsDelta(index: 0, delta: #"{"path":"one.txt"}"#),
            .toolCallStarted(index: 1, id: "second", name: "read"),
            .toolCallArgumentsDelta(index: 1, delta: #"{"path":"two.txt"}"#),
            .stopped(.toolUse)
        ]),
        .init(events: [.textDelta("done"), .stopped(.completed)])
    ])
    let store = NativeAgentSessionStore(baseDirectory: root.appending(path: "records"))
    let driver = SunShellNativeAgentDriver(
        provider: provider,
        executionTarget: LocalAgentExecutionTarget(),
        store: store,
        contextProvider: { configuration, _ in
            .init(workingDirectory: configuration.workingDirectory, sources: [])
        }
    )
    let configuration = nativeConfiguration(root: root)
    var session = AgentSession(
        workspaceID: UUID(),
        configuration: configuration,
        state: .running
    )
    session.turns = [.init(prompt: "read both", state: .running)]
    let driverSession = try await driver.start(session: session)
    let events = await driver.events(for: driverSession)
    var received: [AgentEvent] = []
    for try await event in events {
        received.append(event)
        if case .turnCompleted = event.kind { break }
    }
    let finished = received.compactMap { event -> String? in
        guard case .toolFinished(let id, _, _) = event.kind else { return nil }
        return id
    }
    #expect(finished == ["first", "second"])
    let requests = provider.recordedRequests()
    #expect(requests.count == 2)
    #expect(requests[1].messages.last?.toolResults.map(\.toolCallID) == ["first", "second"])
}

@Test func nativeHarnessCapsConcurrentReadToolsAtFour() async throws {
    let root = try nativeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let calls = (0..<6).flatMap { index in
        [
            AgentModelStreamEvent.toolCallStarted(
                index: index,
                id: "read-\(index)",
                name: "read"
            ),
            .toolCallCompleted(
                index: index,
                arguments: .object(["path": .string("file-\(index)")])
            )
        ]
    } + [.stopped(.toolUse)]
    let provider = NativeScriptedProvider(responses: [
        .init(events: calls),
        .init(events: [.textDelta("done"), .stopped(.completed)])
    ])
    let target = ConcurrentReadTarget()
    let driver = SunShellNativeAgentDriver(
        provider: provider,
        executionTarget: target,
        store: NativeAgentSessionStore(baseDirectory: root.appending(path: "records")),
        contextProvider: { configuration, _ in
            .init(workingDirectory: configuration.workingDirectory, sources: [])
        }
    )
    var configuration = nativeConfiguration(root: root)
    configuration.workingDirectory = "/workspace"
    var session = AgentSession(
        workspaceID: UUID(),
        configuration: configuration,
        state: .running
    )
    session.turns = [.init(prompt: "read six", state: .running)]
    let handle = try await driver.start(session: session)
    for try await event in await driver.events(for: handle) {
        if case .turnCompleted = event.kind { break }
    }

    #expect(await target.maximumConcurrentReads() == 4)
    let results = provider.recordedRequests()[1].messages.last?.toolResults
        .map(\.toolCallID)
    #expect(results == (0..<6).map { "read-\($0)" })
}

@Test func nativeHarnessSerializesAnEntireMutatingToolBatch() async throws {
    let root = try nativeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let target = MutationOrderTarget()
    let calls = ["first", "second"].enumerated().flatMap { index, command in
        [
            AgentModelStreamEvent.toolCallStarted(
                index: index,
                id: command,
                name: "shell"
            ),
            .toolCallCompleted(
                index: index,
                arguments: .object(["command": .string(command)])
            )
        ]
    } + [.stopped(.toolUse)]
    var configuration = nativeConfiguration(root: root)
    configuration.workingDirectory = "/workspace"
    configuration.sandboxPolicy = .dangerFullAccess
    let harness = try await NativeAgentHarness(
        sessionID: UUID(),
        configuration: configuration,
        provider: NativeScriptedProvider(responses: [
            .init(events: calls),
            .init(events: [.textDelta("done"), .stopped(.completed)])
        ]),
        executionTarget: target,
        store: NativeAgentSessionStore(baseDirectory: root.appending(path: "records")),
        contextProvider: { configuration, _ in
            .init(workingDirectory: configuration.workingDirectory, sources: [])
        }
    )

    try await harness.submitPrompt("run commands")
    for try await event in await harness.events() {
        if case .turnCompleted = event.kind { break }
    }

    #expect(await target.startedCommands() == ["first", "second"])
    #expect(await target.maximumConcurrentCommands() == 1)
}

@Test func nativeHarnessPairsToolResultsWhenTheLoopLimitIsExceeded() async throws {
    let root = try nativeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let calls = (0...NativeAgentHarness.maximumToolCalls).flatMap { index in
        [
            AgentModelStreamEvent.toolCallStarted(
                index: index,
                id: "read-\(index)",
                name: "read"
            ),
            .toolCallCompleted(
                index: index,
                arguments: .object(["path": .string("file-\(index)")])
            )
        ]
    } + [.stopped(.toolUse)]
    let harness = try await NativeAgentHarness(
        sessionID: UUID(),
        configuration: nativeConfiguration(root: root),
        provider: NativeScriptedProvider(responses: [.init(events: calls)]),
        executionTarget: LocalAgentExecutionTarget(),
        store: NativeAgentSessionStore(baseDirectory: root.appending(path: "records")),
        contextProvider: { configuration, _ in
            .init(workingDirectory: configuration.workingDirectory, sources: [])
        }
    )

    try await harness.submitPrompt("read too many files")
    var failed = false
    for try await event in await harness.events() {
        if case .failed(let message) = event.kind {
            failed = message.contains("128-tool-call")
            break
        }
    }
    let messages = await harness.modelMessages()
    let assistantCalls = messages.dropFirst().first?.toolCalls ?? []
    let results = messages.last?.toolResults ?? []
    #expect(failed)
    #expect(assistantCalls.count == NativeAgentHarness.maximumToolCalls + 1)
    #expect(results.count == assistantCalls.count)
    #expect(results.allSatisfy { $0.isError })
}

@Test func nativeHarnessStopsAtThePerRunModelRequestLimit() async throws {
    let root = try nativeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let responses = (0..<NativeAgentHarness.maximumModelRequests).map { index in
        NativeScriptedResponse(events: [
            .toolCallStarted(
                index: 0,
                id: "unknown-\(index)",
                name: "unknown"
            ),
            .toolCallCompleted(index: 0, arguments: .object([:])),
            .stopped(.toolUse)
        ])
    }
    let provider = NativeScriptedProvider(responses: responses)
    let harness = try await NativeAgentHarness(
        sessionID: UUID(),
        configuration: nativeConfiguration(root: root),
        provider: provider,
        executionTarget: LocalAgentExecutionTarget(),
        store: NativeAgentSessionStore(baseDirectory: root.appending(path: "records")),
        contextProvider: { configuration, _ in
            .init(workingDirectory: configuration.workingDirectory, sources: [])
        }
    )

    try await harness.submitPrompt("keep trying")
    var reachedLimit = false
    for try await event in await harness.events() {
        if case .failed(let message) = event.kind {
            reachedLimit = message.contains("64-request")
            break
        }
    }

    let messages = await harness.modelMessages()
    #expect(reachedLimit)
    #expect(provider.recordedRequests().count == NativeAgentHarness.maximumModelRequests)
    #expect(messages.flatMap(\.toolCalls).count == NativeAgentHarness.maximumModelRequests)
    #expect(messages.flatMap(\.toolResults).count == NativeAgentHarness.maximumModelRequests)
}

@Test func nativeHarnessConsumesSteerBeforeFollowUp() async throws {
    let root = try nativeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let provider = NativeScriptedProvider(responses: [
        .init(delayMilliseconds: 100, events: [.textDelta("first"), .stopped(.completed)]),
        .init(events: [.textDelta("second"), .stopped(.completed)]),
        .init(events: [.textDelta("third"), .stopped(.completed)])
    ])
    let driver = SunShellNativeAgentDriver(
        provider: provider,
        executionTarget: LocalAgentExecutionTarget(),
        store: NativeAgentSessionStore(baseDirectory: root.appending(path: "records")),
        contextProvider: { configuration, _ in
            .init(workingDirectory: configuration.workingDirectory, sources: [])
        }
    )
    var session = AgentSession(
        workspaceID: UUID(),
        configuration: nativeConfiguration(root: root),
        state: .running
    )
    session.turns = [.init(prompt: "initial", state: .running)]
    let handle = try await driver.start(session: session)
    try await driver.send(
        .enqueue(.init(kind: .followUp, prompt: "follow")),
        to: handle
    )
    try await driver.send(
        .enqueue(.init(kind: .steer, prompt: "steer")),
        to: handle
    )
    let events = await driver.events(for: handle)
    for try await event in events {
        if case .turnCompleted = event.kind { break }
    }
    let prompts = provider.recordedRequests().compactMap {
        $0.messages.last(where: { $0.role == .user })?.text
    }
    #expect(prompts == ["initial", "steer", "follow"])
}

@Test func nativeHarnessWaitsForAQueueEntryBeingPersistedAtTurnEnd() async throws {
    let root = try nativeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let provider = NativeScriptedProvider(responses: [
        .init(
            delayMilliseconds: 50,
            events: [.textDelta("first"), .stopped(.completed)]
        ),
        .init(events: [.textDelta("second"), .stopped(.completed)])
    ])
    let backingStore = NativeAgentSessionStore(
        baseDirectory: root.appending(path: "records")
    )
    let store = DelayedNativeSessionStore(backing: backingStore)
    let harness = try await NativeAgentHarness(
        sessionID: UUID(),
        configuration: nativeConfiguration(root: root),
        provider: provider,
        executionTarget: LocalAgentExecutionTarget(),
        store: store,
        contextProvider: { configuration, _ in
            .init(workingDirectory: configuration.workingDirectory, sources: [])
        }
    )

    try await harness.submitPrompt("initial")
    let enqueue = Task {
        try await harness.send(
            .enqueue(.init(kind: .steer, prompt: "persisting steer"))
        )
    }
    #expect(await store.waitUntilQueueAppendStarted())
    try await Task.sleep(for: .milliseconds(100))
    #expect(await harness.isRunning)
    #expect(provider.recordedRequests().count == 1)

    await store.finishQueueAppend()
    try await enqueue.value
    for try await event in await harness.events() {
        if case .turnCompleted = event.kind { break }
    }

    let prompts = provider.recordedRequests().compactMap {
        $0.messages.last(where: { $0.role == .user })?.text
    }
    #expect(prompts == ["initial", "persisting steer"])
}

@Test func nativeHarnessCancelsAnInFlightProviderRequest() async throws {
    let root = try nativeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = NativeAgentSessionStore(
        baseDirectory: root.appending(path: "records")
    )
    let provider = NativeScriptedProvider(responses: [
        .init(
            delayMilliseconds: 60_000,
            events: [.textDelta("late"), .stopped(.completed)]
        )
    ])
    let sessionID = UUID()
    let harness = try await NativeAgentHarness(
        sessionID: sessionID,
        configuration: nativeConfiguration(root: root),
        provider: provider,
        executionTarget: LocalAgentExecutionTarget(),
        store: store,
        contextProvider: { configuration, _ in
            .init(workingDirectory: configuration.workingDirectory, sources: [])
        }
    )

    try await harness.submitPrompt("cancel this request")
    for _ in 0..<100 where provider.recordedRequests().isEmpty {
        try await Task.sleep(for: .milliseconds(5))
    }
    await harness.shutdown()

    #expect(provider.recordedRequests().count == 1)
    let isRunning = await harness.isRunning
    #expect(!isRunning)
    let recovery = try await store.load(sessionID: sessionID)
    let messages = recovery.records.compactMap { record -> AgentModelMessage? in
        guard case .message(let message) = record.kind else { return nil }
        return message
    }
    #expect(messages.map(\.role) == [.user])
}

@Test func nativeDriverCancelsAProvisionalStartDuringContextLoad() async throws {
    let root = try nativeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let context = CancellableProjectContextProvider()
    let provider = NativeScriptedProvider(responses: [])
    let driver = SunShellNativeAgentDriver(
        provider: provider,
        executionTarget: LocalAgentExecutionTarget(),
        store: NativeAgentSessionStore(baseDirectory: root.appending(path: "records")),
        contextProvider: { configuration, _ in
            await context.load(workingDirectory: configuration.workingDirectory)
        }
    )
    var pendingSession = AgentSession(
        workspaceID: UUID(),
        configuration: nativeConfiguration(root: root),
        state: .starting
    )
    pendingSession.turns = [.init(prompt: "do not launch", state: .running)]
    let session = pendingSession
    let start = Task {
        try await driver.start(session: session)
    }

    #expect(await context.waitUntilStarted())
    await driver.close(
        .init(id: session.id, hostID: nil),
        force: true
    )
    do {
        _ = try await start.value
        Issue.record("Expected the provisional Native Agent start to be cancelled")
    } catch {
        #expect(error as? NativeAgentError == .cancelled)
    }

    #expect(await context.cancellationCount() == 1)
    #expect(provider.recordedRequests().isEmpty)
}

@Test func nativeHarnessCompactsIntoStructuredCheckpointWithoutTools() async throws {
    let root = try nativeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let longFirst = String(repeating: "a", count: 8_000)
    let longSecond = String(repeating: "b", count: 8_000)
    let provider = NativeScriptedProvider(responses: [
        .init(events: [.textDelta(longFirst), .stopped(.completed)]),
        .init(events: [.textDelta(longSecond), .stopped(.completed)]),
        .init(events: [
            .textDelta(
                """
                Goal: continue
                Constraints: preserve behavior
                Progress: two turns
                Decisions: none
                Next steps: verify
                Critical context: retained
                Files read: none
                Files changed: none
                """
            ),
            .stopped(.completed)
        ])
    ])
    let store = NativeAgentSessionStore(baseDirectory: root.appending(path: "records"))
    let driver = SunShellNativeAgentDriver(
        provider: provider,
        executionTarget: LocalAgentExecutionTarget(),
        store: store,
        contextProvider: { configuration, _ in
            .init(workingDirectory: configuration.workingDirectory, sources: [])
        }
    )
    var configuration = nativeConfiguration(root: root)
    configuration.aiProviderProfile?.contextWindowTokens = 50_000
    var session = AgentSession(
        workspaceID: UUID(),
        configuration: configuration,
        state: .running
    )
    session.turns = [.init(prompt: longFirst, state: .running)]
    let handle = try await driver.start(session: session)
    var iterator = await driver.events(for: handle).makeAsyncIterator()
    while let event = try await iterator.next() {
        if case .turnCompleted = event.kind { break }
    }
    try await driver.send(.prompt(longSecond), to: handle)
    while let event = try await iterator.next() {
        if case .turnCompleted = event.kind { break }
    }
    try await driver.send(.compactContext, to: handle)
    var summaryAppearedAsAssistantOutput = false
    while let event = try await iterator.next() {
        if case .assistantTextDelta(let text) = event.kind,
           text.contains("Goal: continue") {
            summaryAppearedAsAssistantOutput = true
        }
        if case .contextCompacted = event.kind { break }
    }
    #expect(!summaryAppearedAsAssistantOutput)

    let requests = provider.recordedRequests()
    #expect(requests.count == 3)
    #expect(requests[2].tools.isEmpty)
    #expect(requests[2].toolChoice == .none)
    let recovery = try await store.load(sessionID: session.id)
    #expect(recovery.records.contains {
        if case .compaction = $0.kind { return true }
        return false
    })
    let compaction = try #require(recovery.records.compactMap { record
        -> AgentContextCompaction? in
        guard case .compaction(let value) = record.kind else { return nil }
        return value
    }.last)
    guard let lastRecord = recovery.records.last,
          case .compaction = lastRecord.kind else {
        Issue.record("Compaction must commit as one final canonical record")
        return
    }
    let resumedHarness = try await NativeAgentHarness(
        sessionID: session.id,
        configuration: configuration,
        provider: NativeScriptedProvider(responses: []),
        executionTarget: LocalAgentExecutionTarget(),
        store: store,
        contextProvider: { configuration, _ in
            .init(workingDirectory: configuration.workingDirectory, sources: [])
        }
    )
    try await resumedHarness.prepare()
    let resumedMessages = await resumedHarness.modelMessages()
    #expect(resumedMessages.count == compaction.retainedMessageCount + 1)
    #expect(resumedMessages.first?.id == compaction.id)
    #expect(resumedMessages.first?.text.contains("Goal: continue") == true)
}

@Test func nativeHarnessNeverExecutesLengthTruncatedToolCall() async throws {
    let root = try nativeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let provider = NativeScriptedProvider(responses: [
        .init(events: [
            .toolCallStarted(index: 0, id: "write-1", name: "write"),
            .toolCallCompleted(
                index: 0,
                arguments: .object([
                    "path": .string("created.txt"),
                    "content": .string("must not exist")
                ])
            ),
            .stopped(.length)
        ]),
        .init(events: [.textDelta("recovered"), .stopped(.completed)])
    ])
    var configuration = nativeConfiguration(root: root)
    configuration.sandboxPolicy = .workspaceWrite
    let driver = SunShellNativeAgentDriver(
        provider: provider,
        executionTarget: LocalAgentExecutionTarget(),
        store: NativeAgentSessionStore(baseDirectory: root.appending(path: "records")),
        contextProvider: { configuration, _ in
            .init(workingDirectory: configuration.workingDirectory, sources: [])
        }
    )
    var session = AgentSession(
        workspaceID: UUID(),
        configuration: configuration,
        state: .running
    )
    session.turns = [.init(prompt: "write", state: .running)]
    let handle = try await driver.start(session: session)
    let events = await driver.events(for: handle)
    for try await event in events {
        if case .turnCompleted = event.kind { break }
    }
    #expect(!FileManager.default.fileExists(atPath: root.appending(path: "created.txt").path))
    let result = try #require(provider.recordedRequests()[1].messages.last?.toolResults.first)
    #expect(result.isError)
    #expect(result.content.contains("truncated"))
}

@Test func nativeHarnessNeverExecutesToolCallWithoutAStopReason() async throws {
    let root = try nativeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let provider = NativeScriptedProvider(responses: [
        .init(events: [
            .toolCallStarted(index: 0, id: "write-1", name: "write"),
            .toolCallCompleted(
                index: 0,
                arguments: .object([
                    "path": .string("created.txt"),
                    "content": .string("must not exist")
                ])
            )
        ])
    ])
    var configuration = nativeConfiguration(root: root)
    configuration.sandboxPolicy = .workspaceWrite
    let harness = try await NativeAgentHarness(
        sessionID: UUID(),
        configuration: configuration,
        provider: provider,
        executionTarget: LocalAgentExecutionTarget(),
        store: NativeAgentSessionStore(baseDirectory: root.appending(path: "records")),
        contextProvider: { configuration, _ in
            .init(workingDirectory: configuration.workingDirectory, sources: [])
        }
    )

    try await harness.submitPrompt("write")
    var failed = false
    for try await event in await harness.events() {
        if case .failed = event.kind {
            failed = true
            break
        }
    }

    #expect(failed)
    #expect(!FileManager.default.fileExists(atPath: root.appending(path: "created.txt").path))
    #expect(await harness.modelMessages().count == 1)
}

@Test func nativeHarnessRejectsAnUnknownProviderStop() async throws {
    let root = try nativeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let harness = try await NativeAgentHarness(
        sessionID: UUID(),
        configuration: nativeConfiguration(root: root),
        provider: NativeScriptedProvider(responses: [
            .init(events: [.textDelta("partial"), .stopped(.unknown)])
        ]),
        executionTarget: LocalAgentExecutionTarget(),
        store: NativeAgentSessionStore(baseDirectory: root.appending(path: "records")),
        contextProvider: { configuration, _ in
            .init(workingDirectory: configuration.workingDirectory, sources: [])
        }
    )

    try await harness.submitPrompt("answer")
    var failed = false
    for try await event in await harness.events() {
        if case .failed = event.kind {
            failed = true
            break
        }
    }
    #expect(failed)
    #expect(await harness.modelMessages().count == 1)
}

@Test func nativeHarnessRejectsOutputAfterAProviderStop() async throws {
    let root = try nativeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let harness = try await NativeAgentHarness(
        sessionID: UUID(),
        configuration: nativeConfiguration(root: root),
        provider: NativeScriptedProvider(responses: [
            .init(events: [
                .stopped(.completed),
                .textDelta("late output")
            ])
        ]),
        executionTarget: LocalAgentExecutionTarget(),
        store: NativeAgentSessionStore(baseDirectory: root.appending(path: "records")),
        contextProvider: { configuration, _ in
            .init(workingDirectory: configuration.workingDirectory, sources: [])
        }
    )

    try await harness.submitPrompt("test terminal ordering")
    var failed = false
    for try await event in await harness.events() {
        if case .failed(let message) = event.kind {
            failed = message.contains("invalid response")
            break
        }
    }
    #expect(failed)
    #expect(await harness.modelMessages().count == 1)
}

@Test func nativeHarnessDoesNotTreatMissingToolArgumentsAsAnEmptyObject() async throws {
    let root = try nativeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let provider = NativeScriptedProvider(responses: [
        .init(events: [
            .toolCallStarted(index: 0, id: "missing-arguments", name: "list"),
            .stopped(.toolUse)
        ]),
        .init(events: [.textDelta("recovered"), .stopped(.completed)])
    ])
    let harness = try await NativeAgentHarness(
        sessionID: UUID(),
        configuration: nativeConfiguration(root: root),
        provider: provider,
        executionTarget: LocalAgentExecutionTarget(),
        store: NativeAgentSessionStore(baseDirectory: root.appending(path: "records")),
        contextProvider: { configuration, _ in
            .init(workingDirectory: configuration.workingDirectory, sources: [])
        }
    )

    try await harness.submitPrompt("list files")
    for try await event in await harness.events() {
        if case .turnCompleted = event.kind { break }
    }

    let results = await harness.modelMessages().flatMap(\.toolResults)
    #expect(results.count == 1)
    #expect(results[0].isError)
    #expect(results[0].content.contains("not executed"))
    #expect(provider.recordedRequests().count == 2)
}

@Test func nativeHarnessGeneratesUniqueIDsForMissingProviderCallIDs() async throws {
    let root = try nativeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    try "one".write(
        to: root.appending(path: "one.txt"),
        atomically: true,
        encoding: .utf8
    )
    try "two".write(
        to: root.appending(path: "two.txt"),
        atomically: true,
        encoding: .utf8
    )
    let provider = NativeScriptedProvider(responses: [
        .init(events: [
            .toolCallStarted(index: 0, id: "", name: "read"),
            .toolCallCompleted(
                index: 0,
                arguments: .object(["path": .string("one.txt")])
            ),
            .stopped(.toolUse)
        ]),
        .init(events: [
            .toolCallStarted(index: 0, id: "", name: "read"),
            .toolCallCompleted(
                index: 0,
                arguments: .object(["path": .string("two.txt")])
            ),
            .stopped(.toolUse)
        ]),
        .init(events: [.textDelta("done"), .stopped(.completed)])
    ])
    let harness = try await NativeAgentHarness(
        sessionID: UUID(),
        configuration: nativeConfiguration(root: root),
        provider: provider,
        executionTarget: LocalAgentExecutionTarget(),
        store: NativeAgentSessionStore(baseDirectory: root.appending(path: "records")),
        contextProvider: { configuration, _ in
            .init(workingDirectory: configuration.workingDirectory, sources: [])
        }
    )

    try await harness.submitPrompt("read both")
    for try await event in await harness.events() {
        if case .turnCompleted = event.kind { break }
    }

    let identifiers = await harness.modelMessages().flatMap {
        $0.toolCalls.map(\.id)
    }
    #expect(identifiers.count == 2)
    #expect(Set(identifiers).count == 2)
    #expect(identifiers.allSatisfy { $0.hasPrefix("tool-") })
}

@Test func nativeHarnessRejectsToolCallIDReusedBeforeACompaction() async throws {
    let root = try nativeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let sessionID = UUID()
    let store = NativeAgentSessionStore(
        baseDirectory: root.appending(path: "records")
    )
    let call = AgentModelToolCall(
        id: "historical-call",
        name: "read",
        arguments: .object(["path": .string("old.txt")])
    )
    try await store.append(
        .init(
            kind: .message(
                .init(role: .assistant, content: [.toolCall(call)])
            )
        ),
        sessionID: sessionID
    )
    try await store.append(
        .init(
            kind: .message(
                .init(
                    role: .tool,
                    content: [
                        .toolResult(
                            .init(
                                toolCallID: call.id,
                                toolName: call.name,
                                content: "old result"
                            )
                        )
                    ]
                )
            )
        ),
        sessionID: sessionID
    )
    try await store.append(
        .init(
            kind: .compaction(
                .init(
                    summarizedMessageCount: 2,
                    retainedMessageCount: 0,
                    estimatedTokensBefore: 100,
                    estimatedTokensAfter: 20,
                    summary: "Earlier work",
                    isManual: false
                )
            )
        ),
        sessionID: sessionID
    )
    let provider = NativeScriptedProvider(responses: [
        .init(events: [
            .toolCallStarted(
                index: 0,
                id: call.id,
                name: "read"
            ),
            .toolCallCompleted(
                index: 0,
                arguments: .object(["path": .string("new.txt")])
            ),
            .stopped(.toolUse)
        ])
    ])
    let harness = try await NativeAgentHarness(
        sessionID: sessionID,
        configuration: nativeConfiguration(root: root),
        provider: provider,
        executionTarget: LocalAgentExecutionTarget(),
        store: store,
        contextProvider: { configuration, _ in
            .init(workingDirectory: configuration.workingDirectory, sources: [])
        }
    )

    try await harness.submitPrompt("continue")
    var rejected = false
    for try await event in await harness.events() {
        if case .failed(let message) = event.kind {
            rejected = message.contains("invalid response")
            break
        }
    }
    #expect(rejected)
    let activeCalls = await harness.modelMessages().flatMap(\.toolCalls)
    #expect(activeCalls.isEmpty)
}

@Test func nativeHarnessRejectsQueuedInputWhileIdle() async throws {
    let root = try nativeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let harness = try await NativeAgentHarness(
        sessionID: UUID(),
        configuration: nativeConfiguration(root: root),
        provider: NativeScriptedProvider(responses: []),
        executionTarget: LocalAgentExecutionTarget(),
        store: NativeAgentSessionStore(baseDirectory: root.appending(path: "records")),
        contextProvider: { configuration, _ in
            .init(workingDirectory: configuration.workingDirectory, sources: [])
        }
    )

    do {
        try await harness.send(
            .enqueue(.init(kind: .followUp, prompt: "later"))
        )
        Issue.record("Expected idle queued input to be rejected")
    } catch let error as NativeAgentError {
        #expect(error == .invalidArguments(
            "queued input requires an active Native Agent turn"
        ))
    }
    #expect(await harness.queuedInputs().isEmpty)
}

@Test func nativeHarnessDoesNotStartATurnDuringProjectContextReload() async throws {
    let root = try nativeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let context = DelayedProjectContextProvider()
    let harness = try await NativeAgentHarness(
        sessionID: UUID(),
        configuration: nativeConfiguration(root: root),
        provider: NativeScriptedProvider(responses: [
            .init(events: [.textDelta("unexpected"), .stopped(.completed)])
        ]),
        executionTarget: LocalAgentExecutionTarget(),
        store: NativeAgentSessionStore(baseDirectory: root.appending(path: "records")),
        contextProvider: { configuration, _ in
            await context.load(workingDirectory: configuration.workingDirectory)
        }
    )
    try await harness.prepare()
    let reload = Task {
        try await harness.send(.reloadProjectContext)
    }
    #expect(await context.waitUntilReloadStarted())

    do {
        try await harness.submitPrompt("must wait")
        Issue.record("Expected reload to exclude a concurrent turn")
    } catch let error as NativeAgentError {
        #expect(error == .busy)
    }
    await context.finishReload()
    try await reload.value
    #expect(await harness.modelMessages().isEmpty)
}

@Test func nativeHarnessTurnsApprovalDenialIntoRecoverableToolResult() async throws {
    let root = try nativeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let provider = NativeScriptedProvider(responses: [
        .init(events: [
            .toolCallStarted(index: 0, id: "write-1", name: "write"),
            .toolCallCompleted(
                index: 0,
                arguments: .object([
                    "path": .string("denied.txt"),
                    "content": .string("must not exist")
                ])
            ),
            .stopped(.toolUse)
        ]),
        .init(events: [.textDelta("understood"), .stopped(.completed)])
    ])
    var configuration = nativeConfiguration(root: root)
    configuration.sandboxPolicy = .workspaceWrite
    configuration.approvalPolicy = .untrusted
    let driver = SunShellNativeAgentDriver(
        provider: provider,
        executionTarget: LocalAgentExecutionTarget(),
        store: NativeAgentSessionStore(baseDirectory: root.appending(path: "records")),
        contextProvider: { configuration, _ in
            .init(workingDirectory: configuration.workingDirectory, sources: [])
        }
    )
    var session = AgentSession(
        workspaceID: UUID(),
        configuration: configuration,
        state: .running
    )
    session.turns = [.init(prompt: "write", state: .running)]
    let handle = try await driver.start(session: session)
    var iterator = await driver.events(for: handle).makeAsyncIterator()
    var approvalID: UUID?
    while let event = try await iterator.next() {
        if case .approvalRequested(let request) = event.kind {
            approvalID = request.id
            break
        }
    }
    try await driver.send(
        .approval(requestID: try #require(approvalID), decision: .deny),
        to: handle
    )
    while let event = try await iterator.next() {
        if case .turnCompleted = event.kind { break }
    }
    #expect(!FileManager.default.fileExists(atPath: root.appending(path: "denied.txt").path))
    let result = try #require(provider.recordedRequests()[1].messages.last?.toolResults.first)
    #expect(result.isError)
    #expect(result.content.contains("denied"))
}

@Test func nativeHarnessCompactsAndRetriesOneProviderOverflow() async throws {
    let root = try nativeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let provider = NativeScriptedProvider(responses: [
        .init(events: [
            .textDelta(String(repeating: "history ", count: 5_000)),
            .stopped(.completed)
        ]),
        .init(events: [], error: .contextOverflow),
        .init(events: [
            .textDelta(
                """
                Goal: retry
                Constraints: none
                Progress: compacted
                Decisions: retry once
                Next steps: finish
                Critical context: preserved
                Files read: none
                Files changed: none
                """
            ),
            .stopped(.completed)
        ]),
        .init(events: [.textDelta("recovered"), .stopped(.completed)])
    ])
    var configuration = nativeConfiguration(root: root)
    configuration.aiProviderProfile?.contextWindowTokens = 100_000
    let driver = SunShellNativeAgentDriver(
        provider: provider,
        executionTarget: LocalAgentExecutionTarget(),
        store: NativeAgentSessionStore(baseDirectory: root.appending(path: "records")),
        contextProvider: { configuration, _ in
            .init(workingDirectory: configuration.workingDirectory, sources: [])
        }
    )
    var session = AgentSession(
        workspaceID: UUID(),
        configuration: configuration,
        state: .running
    )
    session.turns = [.init(prompt: "first", state: .running)]
    let handle = try await driver.start(session: session)
    var iterator = await driver.events(for: handle).makeAsyncIterator()
    while let event = try await iterator.next() {
        if case .turnCompleted = event.kind { break }
    }
    try await driver.send(.prompt("second"), to: handle)
    while let event = try await iterator.next() {
        if case .turnCompleted = event.kind { break }
    }

    let requests = provider.recordedRequests()
    #expect(requests.count == 4)
    #expect(requests[2].tools.isEmpty)
    #expect(requests[2].toolChoice == .none)
    #expect(requests[3].messages.first?.text.contains("checkpoint") == true)
}

@Test func nativeHarnessKeepsOriginalContextWhenSummaryFails() async throws {
    let root = try nativeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let provider = NativeScriptedProvider(responses: [
        .init(events: [
            .textDelta(String(repeating: "large ", count: 5_000)),
            .stopped(.completed)
        ]),
        .init(events: [
            .textDelta(String(repeating: "recent ", count: 5_000)),
            .stopped(.completed)
        ]),
        .init(events: [.stopped(.completed)])
    ])
    var configuration = nativeConfiguration(root: root)
    configuration.aiProviderProfile?.contextWindowTokens = 100_000
    let harness = try await NativeAgentHarness(
        sessionID: UUID(),
        configuration: configuration,
        provider: provider,
        executionTarget: LocalAgentExecutionTarget(),
        store: NativeAgentSessionStore(baseDirectory: root.appending(path: "records")),
        contextProvider: { configuration, _ in
            .init(workingDirectory: configuration.workingDirectory, sources: [])
        }
    )
    try await harness.submitPrompt("remember this")
    var iterator = await harness.events().makeAsyncIterator()
    while let event = try await iterator.next() {
        if case .turnCompleted = event.kind { break }
    }
    try await harness.submitPrompt("keep this turn")
    while let event = try await iterator.next() {
        if case .turnCompleted = event.kind { break }
    }
    let before = await harness.modelMessages()
    do {
        try await harness.send(.compactContext)
        Issue.record("Expected an empty summary to fail")
    } catch {
        #expect(error as? AgentModelProviderError == .invalidResponse)
    }
    #expect(await harness.modelMessages() == before)
}

@Test func nativeDriverResumesCanonicalMessagesAfterRestart() async throws {
    let root = try nativeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = NativeAgentSessionStore(baseDirectory: root.appending(path: "records"))
    let firstProvider = NativeScriptedProvider(responses: [
        .init(events: [.textDelta("first answer"), .stopped(.completed)])
    ])
    var session = AgentSession(
        workspaceID: UUID(),
        configuration: nativeConfiguration(root: root),
        state: .running
    )
    session.turns = [.init(prompt: "first question", state: .running)]
    let firstDriver = SunShellNativeAgentDriver(
        provider: firstProvider,
        executionTarget: LocalAgentExecutionTarget(),
        store: store,
        contextProvider: { configuration, _ in
            .init(workingDirectory: configuration.workingDirectory, sources: [])
        }
    )
    let firstHandle = try await firstDriver.start(session: session)
    for try await event in await firstDriver.events(for: firstHandle) {
        if case .turnCompleted = event.kind { break }
    }
    await firstDriver.close(firstHandle, force: true)

    let secondProvider = NativeScriptedProvider(responses: [
        .init(events: [.textDelta("second answer"), .stopped(.completed)])
    ])
    let secondDriver = SunShellNativeAgentDriver(
        provider: secondProvider,
        executionTarget: LocalAgentExecutionTarget(),
        store: store,
        contextProvider: { configuration, _ in
            .init(workingDirectory: configuration.workingDirectory, sources: [])
        }
    )
    session.externalSessionID = firstHandle.externalSessionID
    let resumed = try await secondDriver.resume(session: session)
    try await secondDriver.send(.prompt("second question"), to: resumed)
    for try await event in await secondDriver.events(for: resumed) {
        if case .turnCompleted = event.kind { break }
    }
    let messages = try #require(secondProvider.recordedRequests().first?.messages)
    #expect(messages.contains { $0.role == .user && $0.text == "first question" })
    #expect(messages.contains { $0.role == .assistant && $0.text == "first answer" })
    #expect(messages.contains { $0.role == .user && $0.text == "second question" })
}

@Test func nativeContextUsageAddsAssistantContentAfterProviderUsage() async throws {
    let root = try nativeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let provider = NativeScriptedProvider(responses: [
        .init(events: [
            .textDelta(String(repeating: "answer ", count: 200)),
            .usage(.init(inputTokens: 100, outputTokens: 200)),
            .stopped(.completed)
        ]),
        .init(events: [.textDelta("done"), .stopped(.completed)])
    ])
    let driver = SunShellNativeAgentDriver(
        provider: provider,
        executionTarget: LocalAgentExecutionTarget(),
        store: NativeAgentSessionStore(baseDirectory: root.appending(path: "records")),
        contextProvider: { configuration, _ in
            .init(workingDirectory: configuration.workingDirectory, sources: [])
        }
    )
    var session = AgentSession(
        workspaceID: UUID(),
        configuration: nativeConfiguration(root: root),
        state: .running
    )
    session.turns = [.init(prompt: "first", state: .running)]
    let handle = try await driver.start(session: session)
    var iterator = await driver.events(for: handle).makeAsyncIterator()
    while let event = try await iterator.next() {
        if case .turnCompleted = event.kind { break }
    }
    try await driver.send(.prompt("second"), to: handle)
    var secondUsage: AgentContextUsage?
    while let event = try await iterator.next() {
        if case .contextUsage(let usage) = event.kind {
            secondUsage = usage
        }
        if case .turnCompleted = event.kind { break }
    }
    #expect((secondUsage?.estimatedTokens ?? 0) > 1_000)
}

private struct NativeScriptedResponse: Sendable {
    var delayMilliseconds = 0
    var events: [AgentModelStreamEvent]
    var error: AgentModelProviderError? = nil
}

private final class NativeScriptedProvider: AgentModelProvider, @unchecked Sendable {
    private let lock = NSLock()
    private var responses: [NativeScriptedResponse]
    private var requests: [AgentModelRequest] = []

    init(responses: [NativeScriptedResponse]) {
        self.responses = responses
    }

    func stream(
        request: AgentModelRequest
    ) -> AsyncThrowingStream<AgentModelStreamEvent, Error> {
        lock.lock()
        requests.append(request)
        let response = responses.isEmpty
            ? NativeScriptedResponse(events: [.stopped(.completed)])
            : responses.removeFirst()
        lock.unlock()
        return AsyncThrowingStream { continuation in
            let task = Task {
                if response.delayMilliseconds > 0 {
                    try? await Task.sleep(
                        for: .milliseconds(response.delayMilliseconds)
                    )
                }
                if let error = response.error {
                    continuation.finish(throwing: error)
                    return
                }
                for event in response.events {
                    if Task.isCancelled { break }
                    continuation.yield(event)
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    func recordedRequests() -> [AgentModelRequest] {
        lock.lock()
        defer { lock.unlock() }
        return requests
    }
}

private actor DelayedProjectContextProvider {
    private var invocationCount = 0
    private var reloadStarted = false
    private var reloadAllowed = false
    private var reloadContinuation: CheckedContinuation<Void, Never>?

    func load(workingDirectory: String) async -> AgentProjectContextSnapshot {
        invocationCount += 1
        if invocationCount > 1 {
            reloadStarted = true
            if !reloadAllowed {
                await withCheckedContinuation {
                    reloadContinuation = $0
                }
            }
        }
        return .init(workingDirectory: workingDirectory, sources: [])
    }

    func waitUntilReloadStarted() async -> Bool {
        for _ in 0..<100 {
            if reloadStarted { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return reloadStarted
    }

    func finishReload() {
        reloadAllowed = true
        reloadContinuation?.resume()
        reloadContinuation = nil
    }
}

private actor CancellableProjectContextProvider {
    private var started = false
    private var cancellations = 0

    func load(workingDirectory: String) async -> AgentProjectContextSnapshot {
        started = true
        do {
            try await Task.sleep(for: .seconds(60))
        } catch is CancellationError {
            cancellations += 1
        } catch {
            cancellations += 1
        }
        return .init(workingDirectory: workingDirectory, sources: [])
    }

    func waitUntilStarted() async -> Bool {
        for _ in 0..<100 {
            if started { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return started
    }

    func cancellationCount() -> Int {
        cancellations
    }
}

private actor DelayedNativeSessionStore: NativeAgentSessionStoring {
    private let backing: NativeAgentSessionStore
    private var queueAppendStarted = false
    private var queueAppendAllowed = false
    private var queueAppendContinuation: CheckedContinuation<Void, Never>?

    init(backing: NativeAgentSessionStore) {
        self.backing = backing
    }

    func append(
        _ record: NativeAgentSessionRecord,
        sessionID: UUID
    ) async throws {
        if case .queued = record.kind, !queueAppendAllowed {
            queueAppendStarted = true
            await withCheckedContinuation {
                queueAppendContinuation = $0
            }
        }
        try await backing.append(record, sessionID: sessionID)
    }

    func load(sessionID: UUID) async throws -> NativeAgentRecovery {
        try await backing.load(sessionID: sessionID)
    }

    func waitUntilQueueAppendStarted() async -> Bool {
        for _ in 0..<100 {
            if queueAppendStarted { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return queueAppendStarted
    }

    func finishQueueAppend() {
        queueAppendAllowed = true
        queueAppendContinuation?.resume()
        queueAppendContinuation = nil
    }
}

private actor ConcurrentReadTarget: AgentExecutionTarget {
    nonisolated let kind = AgentExecutionTargetKind.local
    private var activeReads = 0
    private var maximumReads = 0

    func canonicalPath(
        _ path: String,
        relativeTo workingDirectory: String,
        allowMissingLeaf _: Bool
    ) async throws -> String {
        path.hasPrefix("/") ? path : "\(workingDirectory)/\(path)"
    }

    func readFile(at path: String, maximumBytes _: Int) async throws -> Data {
        activeReads += 1
        maximumReads = max(maximumReads, activeReads)
        try await Task.sleep(for: .milliseconds(30))
        activeReads -= 1
        return Data(path.utf8)
    }

    func listDirectory(
        at _: String,
        maximumEntries _: Int
    ) async throws -> [AgentDirectoryEntry] {
        []
    }

    func search(
        pattern _: String,
        path _: String,
        glob _: String?,
        maximumResults _: Int
    ) async throws -> [AgentSearchMatch] {
        []
    }

    func writeFileAtomically(
        at _: String,
        data _: Data,
        expectedSHA256 _: String?
    ) async throws {}

    func runShell(
        command _: String,
        workingDirectory _: String,
        timeoutSeconds _: Int,
        maximumOutputBytes _: Int
    ) async throws -> AgentShellResult {
        .init(exitCode: 0, stdout: "", stderr: "")
    }

    func maximumConcurrentReads() -> Int {
        maximumReads
    }
}

private actor MutationOrderTarget: AgentExecutionTarget {
    nonisolated let kind = AgentExecutionTargetKind.local
    private var commands: [String] = []
    private var activeCommands = 0
    private var maximumCommands = 0

    func canonicalPath(
        _ path: String,
        relativeTo workingDirectory: String,
        allowMissingLeaf _: Bool
    ) async throws -> String {
        path.hasPrefix("/") ? path : "\(workingDirectory)/\(path)"
    }

    func readFile(at _: String, maximumBytes _: Int) async throws -> Data {
        Data()
    }

    func listDirectory(
        at _: String,
        maximumEntries _: Int
    ) async throws -> [AgentDirectoryEntry] {
        []
    }

    func search(
        pattern _: String,
        path _: String,
        glob _: String?,
        maximumResults _: Int
    ) async throws -> [AgentSearchMatch] {
        []
    }

    func writeFileAtomically(
        at _: String,
        data _: Data,
        expectedSHA256 _: String?
    ) async throws {}

    func runShell(
        command: String,
        workingDirectory _: String,
        timeoutSeconds _: Int,
        maximumOutputBytes _: Int
    ) async throws -> AgentShellResult {
        commands.append(command)
        activeCommands += 1
        maximumCommands = max(maximumCommands, activeCommands)
        try await Task.sleep(for: .milliseconds(20))
        activeCommands -= 1
        return .init(exitCode: 0, stdout: command, stderr: "")
    }

    func startedCommands() -> [String] {
        commands
    }

    func maximumConcurrentCommands() -> Int {
        maximumCommands
    }
}

private func nativeConfiguration(root: URL) -> AgentLaunchConfiguration {
    .init(
        backend: .sunShellNative,
        workingDirectory: root.path,
        model: "test-model",
        approvalPolicy: .never,
        sandboxPolicy: .readOnly,
        aiProviderProfile: .init(
            profileID: UUID(),
            name: "Test",
            baseURL: URL(string: "https://example.test/v1")
                ?? URL(fileURLWithPath: "/"),
            dialect: .responses,
            modelID: "test-model"
        )
    )
}

private func nativeTemporaryDirectory() throws -> URL {
    let value = FileManager.default.temporaryDirectory.appending(
        path: "sunshell-native-tests-\(UUID().uuidString)",
        directoryHint: .isDirectory
    )
    try FileManager.default.createDirectory(
        at: value,
        withIntermediateDirectories: true,
        attributes: [.posixPermissions: 0o700]
    )
    return value
}

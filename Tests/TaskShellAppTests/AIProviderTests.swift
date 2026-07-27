import Foundation
import Testing
@testable import TaskShellApp
import TaskShellCore

private final class MockURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var response: (status: Int, contentType: String, data: Data) =
        (200, "application/json", Data())
    nonisolated(unsafe) static var responseQueue: [
        (status: Int, contentType: String, data: Data)
    ] = []
    nonisolated(unsafe) static var requestCount = 0
    nonisolated(unsafe) static var lastRequest: URLRequest?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        var captured = request
        if captured.httpBody == nil, let stream = captured.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var data = Data()
            var buffer = [UInt8](repeating: 0, count: 4_096)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                if count <= 0 { break }
                data.append(contentsOf: buffer.prefix(count))
            }
            captured.httpBody = data
        }
        Self.lastRequest = captured
        Self.requestCount += 1
        let value = Self.responseQueue.isEmpty
            ? Self.response
            : Self.responseQueue.removeFirst()
        guard let url = request.url,
              let response = HTTPURLResponse(url: url, statusCode: value.status,
                                             httpVersion: "HTTP/1.1",
                                             headerFields: ["Content-Type": value.contentType]) else {
            client?.urlProtocol(self, didFailWithError: AIError.invalidResponse); return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: value.data)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

private func mockSession() -> URLSession {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [MockURLProtocol.self]
    return URLSession(configuration: configuration)
}

@Suite(.serialized) struct AIProviderTests {
@Test func aiProviderDiscoversModelsAndUsesBearerAuthorization() async throws {
    MockURLProtocol.response = (200, "application/json", Data(#"{"data":[{"id":"b"},{"id":"a"}]}"#.utf8))
    let profile = AIProviderProfile(name: "Test", baseURL: URL(string: "https://example.test/v1")!,
                                    dialect: .chatCompletions, modelID: "a")
    let provider = try OpenAICompatibleProvider(profile: profile, apiKey: "secret", session: mockSession())
    #expect(try await provider.fetchModels().map(\.id) == ["a", "b"])
    #expect(MockURLProtocol.lastRequest?.value(forHTTPHeaderField: "Authorization") == "Bearer secret")
}

@Test func aiProviderParsesFragmentSafeSSEEvents() async throws {
    let sse = """
    event: response.output_text.delta
    data: {"type":"response.output_text.delta","delta":"中文 😀"}

    event: response.completed
    data: {"type":"response.completed"}

    """
    MockURLProtocol.response = (200, "text/event-stream", Data(sse.utf8))
    let profile = AIProviderProfile(name: "Test", baseURL: URL(string: "https://example.test/v1")!,
                                    dialect: .responses, modelID: "model")
    let provider = try OpenAICompatibleProvider(profile: profile, apiKey: "secret", session: mockSession())
    var output = ""
    for try await event in provider.stream(request: .init(model: "model", messages: [], systemPrompt: "safe")) {
        if case .textDelta(let value) = event { output += value }
    }
    #expect(output == "中文 😀")
}

@Test func chatCompletionsReportsReasoningProgressBeforeVisibleText() async throws {
    let sse = """
    data: {"choices":[{"delta":{"reasoning_content":"thinking"}}]}

    data: {"choices":[{"delta":{"content":"OK"}}]}

    data: [DONE]

    """
    MockURLProtocol.response = (200, "text/event-stream", Data(sse.utf8))
    let profile = AIProviderProfile(name: "Reasoning", baseURL: URL(string: "https://example.test/v1")!,
                                    dialect: .chatCompletions, modelID: "model")
    let provider = try OpenAICompatibleProvider(profile: profile, apiKey: "secret", session: mockSession())
    var events: [AIStreamEvent] = []

    for try await event in provider.stream(request: .init(model: "model", messages: [], systemPrompt: "safe")) {
        events.append(event)
    }

    #expect(events == [.reasoningDelta("thinking"), .textDelta("OK"), .completed])
}

@Test func aiProviderParsesFullResponsesAndChatCompletionsFallbacks() async throws {
    let messages = [AIMessage(role: .user, content: "hello")]
    for (dialect, data, expected) in [
        (AIAPIDialect.responses, Data(#"{"output_text":"response text"}"#.utf8), "response text"),
        (.chatCompletions, Data(#"{"choices":[{"message":{"content":"chat text"}}]}"#.utf8), "chat text")
    ] {
        MockURLProtocol.response = (200, "application/json", data)
        let profile = AIProviderProfile(name: "Test", baseURL: URL(string: "https://example.test/v1")!,
                                        dialect: dialect, modelID: "model")
        let provider = try OpenAICompatibleProvider(profile: profile, apiKey: "secret", session: mockSession())
        var output = ""
        for try await event in provider.stream(request: .init(model: "model", messages: messages, systemPrompt: "safe")) {
            if case .textDelta(let value) = event { output += value }
        }
        #expect(output == expected)
    }
}

@Test func aiProviderRejectsRemotePlainHTTPButAllowsLoopback() throws {
    #expect(throws: AIError.insecureEndpoint) {
        try OpenAICompatibleProvider.validate(URL(string: "http://example.com/v1")!)
    }
    try OpenAICompatibleProvider.validate(URL(string: "http://127.0.0.1:11434/v1")!)
}

@Test func aiProviderValidationNowSharesTheStricterAgentAPIRules() throws {
    // Unified validator: also reject embedded credentials, query, fragment.
    #expect(throws: AIError.invalidEndpoint) {
        try OpenAICompatibleProvider.validate(URL(string: "https://user:pass@example.com/v1")!)
    }
    #expect(throws: AIError.invalidEndpoint) {
        try OpenAICompatibleProvider.validate(URL(string: "https://example.com/v1?key=1")!)
    }
    #expect(throws: AIError.invalidEndpoint) {
        try OpenAICompatibleProvider.validate(URL(string: "https://example.com/v1#frag")!)
    }
}

@Test func shellCodeExtractorNeverAddsReturn() {
    let commands = ShellCodeExtractor.commands(in: "Use:\n```sh\nprintf 'hello'\n```\n")
    #expect(commands == ["printf 'hello'"])
    #expect(commands[0].last != "\n")
}

@MainActor
@Test func pendingAIContextIsIsolatedByWorkspace() throws {
    let manager = AIManager()
    let firstWorkspace = UUID()
    let secondWorkspace = UUID()
    let first = AIContextAttachment(source: .workspaceNotes, title: "first", content: "private-a")
    let second = AIContextAttachment(source: .workspaceNotes, title: "second", content: "private-b")

    try manager.addAttachment(first, workspaceID: firstWorkspace)
    try manager.addAttachment(second, workspaceID: secondWorkspace)
    manager.removeAttachment(first.id, workspaceID: firstWorkspace)

    #expect(manager.pendingAttachments(workspaceID: firstWorkspace).isEmpty)
    #expect(manager.pendingAttachments(workspaceID: secondWorkspace) == [second])
}

@MainActor
@Test func terminalContextRequiresExplicitOptInAfterMigration() {
    let defaults = UserDefaults.standard
    let optInKey = "aiLiveTerminalContext"
    let migrationKey = "aiTerminalContextExplicitOptIn.v1"
    let oldOptIn = defaults.object(forKey: optInKey)
    let oldMigration = defaults.object(forKey: migrationKey)
    defer {
        if let oldOptIn { defaults.set(oldOptIn, forKey: optInKey) } else { defaults.removeObject(forKey: optInKey) }
        if let oldMigration { defaults.set(oldMigration, forKey: migrationKey) }
        else { defaults.removeObject(forKey: migrationKey) }
    }
    defaults.set(true, forKey: optInKey)
    defaults.removeObject(forKey: migrationKey)

    _ = AIManager()

    #expect(!defaults.bool(forKey: optInKey))
    #expect(defaults.bool(forKey: migrationKey))
}

@Test func nativeResponsesProviderNormalizesFragmentedToolsUsageAndStopReason() async throws {
    let sse = """
    event: response.output_item.added
    data: {"type":"response.output_item.added","output_index":0,"item":{"type":"function_call","call_id":"call-1","name":"read"}}

    event: response.function_call_arguments.delta
    data: {"type":"response.function_call_arguments.delta","output_index":0,"delta":"{\\"path\\":"}

    event: response.function_call_arguments.delta
    data: {"type":"response.function_call_arguments.delta","output_index":0,"delta":"\\"README.md\\"}"}

    event: response.function_call_arguments.done
    data: {"type":"response.function_call_arguments.done","output_index":0,"arguments":"{\\"path\\":\\"README.md\\"}"}

    event: response.completed
    data: {"type":"response.completed","response":{"usage":{"input_tokens":12,"output_tokens":4,"input_tokens_details":{"cached_tokens":2}}}}

    """
    MockURLProtocol.response = (200, "text/event-stream", Data(sse.utf8))
    let provider = try OpenAICompatibleAgentModelProvider(
        profile: nativeProfile(dialect: .responses),
        apiKey: "native-secret",
        session: mockSession()
    )
    var events: [AgentModelStreamEvent] = []
    for try await event in provider.stream(request: nativeModelRequest()) {
        events.append(event)
    }

    #expect(events.contains {
        if case .toolCallStarted(index: 0, id: "call-1", name: "read") = $0 {
            return true
        }
        return false
    })
    #expect(events.contains {
        guard case .toolCallCompleted(index: 0, let arguments) = $0 else {
            return false
        }
        return arguments["path"]?.stringValue == "README.md"
    })
    #expect(events.contains {
        guard case .usage(let usage) = $0 else { return false }
        return usage.inputTokens == 12
            && usage.outputTokens == 4
            && usage.cachedInputTokens == 2
    })
    #expect(events.last == .stopped(.toolUse))
    #expect(MockURLProtocol.lastRequest?.url?.path == "/v1/responses")
    #expect(
        MockURLProtocol.lastRequest?.value(forHTTPHeaderField: "Authorization")
            == "Bearer native-secret"
    )
    let body = try #require(MockURLProtocol.lastRequest?.httpBody)
    #expect(!String(decoding: body, as: UTF8.self).contains("native-secret"))
    let requestObject = try #require(
        JSONSerialization.jsonObject(with: body) as? [String: Any]
    )
    let requestTool = try #require(
        (requestObject["tools"] as? [[String: Any]])?.first
    )
    #expect(requestTool["strict"] == nil)
}

@Test func nativeChatProviderNormalizesReasoningAndFragmentedToolArguments() async throws {
    let sse = """
    data: {"choices":[{"delta":{"reasoning_content":"think"}}]}

    data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"shell-1","function":{"name":"shell","arguments":"{\\"command\\":"}}]}}]}

    data: {"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"arguments":"\\"pwd\\"}"}}]},"finish_reason":"tool_calls"}],"usage":{"prompt_tokens":20,"completion_tokens":5}}

    data: [DONE]

    """
    MockURLProtocol.response = (200, "text/event-stream", Data(sse.utf8))
    let provider = try OpenAICompatibleAgentModelProvider(
        profile: nativeProfile(dialect: .chatCompletions),
        apiKey: nil,
        session: mockSession()
    )
    var arguments = ""
    var sawReasoning = false
    var stop: AgentModelStopReason?
    for try await event in provider.stream(request: nativeModelRequest()) {
        switch event {
        case .reasoningDelta("think"):
            sawReasoning = true
        case .toolCallArgumentsDelta(_, let delta):
            arguments += delta
        case .stopped(let value):
            stop = value
        default:
            break
        }
    }
    #expect(sawReasoning)
    #expect(arguments == #"{"command":"pwd"}"#)
    #expect(stop == .toolUse)
    let body = try #require(MockURLProtocol.lastRequest?.httpBody)
    let object = try #require(
        JSONSerialization.jsonObject(with: body) as? [String: Any]
    )
    #expect((object["tools"] as? [Any])?.count == 1)
}

@Test func nativeProviderClassifiesContextOverflowWithoutRetryingOutput() async throws {
    MockURLProtocol.response = (
        400,
        "application/json",
        Data(#"{"error":{"message":"maximum context length exceeded"}}"#.utf8)
    )
    let provider = try OpenAICompatibleAgentModelProvider(
        profile: nativeProfile(dialect: .responses),
        apiKey: nil,
        session: mockSession()
    )
    do {
        for try await _ in provider.stream(request: nativeModelRequest()) {}
        Issue.record("Expected context overflow")
    } catch {
        #expect(error as? AgentModelProviderError == .contextOverflow)
    }
}

@Test func nativeProviderRetriesServerFailureOnlyBeforeStreamingOutput() async throws {
    MockURLProtocol.responseQueue = [
        (
            503,
            "application/json",
            Data(#"{"error":{"message":"temporarily unavailable"}}"#.utf8)
        ),
        (
            200,
            "application/json",
            Data(
                #"{"output":[{"type":"message","content":[{"type":"output_text","text":"ok"}]}]}"#
                    .utf8
            )
        )
    ]
    let initialCount = MockURLProtocol.requestCount
    let provider = try OpenAICompatibleAgentModelProvider(
        profile: nativeProfile(dialect: .responses),
        apiKey: nil,
        session: mockSession()
    )
    var text = ""
    for try await event in provider.stream(request: nativeModelRequest()) {
        if case .textDelta(let value) = event { text += value }
    }
    #expect(text == "ok")
    #expect(MockURLProtocol.requestCount - initialCount == 2)
    #expect(MockURLProtocol.responseQueue.isEmpty)
}

@Test func nativeProviderRejectsMalformedStreamEvents() async throws {
    let sse = """
    event: response.output_text.delta
    data: {"type":

    """
    MockURLProtocol.response = (200, "text/event-stream", Data(sse.utf8))
    let provider = try OpenAICompatibleAgentModelProvider(
        profile: nativeProfile(dialect: .responses),
        apiKey: nil,
        session: mockSession()
    )
    do {
        for try await _ in provider.stream(request: nativeModelRequest()) {}
        Issue.record("Expected malformed SSE to fail")
    } catch {
        #expect(error as? AgentModelProviderError == .invalidResponse)
    }
}

@Test func nativeProviderRejectsSSEThatEndsWithoutATerminalEvent() async throws {
    let sse = """
    event: response.output_item.added
    data: {"type":"response.output_item.added","output_index":0,"item":{"type":"function_call","call_id":"call-1","name":"write"}}

    event: response.function_call_arguments.done
    data: {"type":"response.function_call_arguments.done","output_index":0,"arguments":"{\\"path\\":\\"created.txt\\",\\"content\\":\\"unsafe\\"}"}

    """
    MockURLProtocol.response = (200, "text/event-stream", Data(sse.utf8))
    let provider = try OpenAICompatibleAgentModelProvider(
        profile: nativeProfile(dialect: .responses),
        apiKey: nil,
        session: mockSession()
    )
    do {
        for try await _ in provider.stream(request: nativeModelRequest()) {}
        Issue.record("Expected incomplete SSE to fail")
    } catch {
        #expect(error as? AgentModelProviderError == .invalidResponse)
    }
}

@Test func nativeProviderClassifiesStreamedContextOverflow() async throws {
    let sse = """
    event: error
    data: {"type":"error","error":{"message":"maximum context length exceeded"}}

    """
    MockURLProtocol.response = (200, "text/event-stream", Data(sse.utf8))
    let provider = try OpenAICompatibleAgentModelProvider(
        profile: nativeProfile(dialect: .responses),
        apiKey: nil,
        session: mockSession()
    )
    do {
        for try await _ in provider.stream(request: nativeModelRequest()) {}
        Issue.record("Expected streamed context overflow")
    } catch {
        #expect(error as? AgentModelProviderError == .contextOverflow)
    }
}

@Test func nativeProviderRejectsMalformedFullToolArguments() async throws {
    MockURLProtocol.response = (
        200,
        "application/json",
        Data(
            """
            {
              "status": "completed",
              "output": [{
                "type": "function_call",
                "call_id": "call-1",
                "name": "read",
                "arguments": []
              }]
            }
            """.utf8
        )
    )
    let provider = try OpenAICompatibleAgentModelProvider(
        profile: nativeProfile(dialect: .responses),
        apiKey: nil,
        session: mockSession()
    )

    do {
        for try await _ in provider.stream(request: nativeModelRequest()) {}
        Issue.record("Expected malformed full tool arguments to fail")
    } catch {
        #expect(error as? AgentModelProviderError == .invalidResponse)
    }
}

@Test func nativeProviderRedactsCredentialAcrossStreamFragments() async throws {
    let sse = """
    event: response.output_text.delta
    data: {"type":"response.output_text.delta","delta":"before native-"}

    event: response.output_text.delta
    data: {"type":"response.output_text.delta","delta":"secret after"}

    event: response.completed
    data: {"type":"response.completed","response":{"status":"completed"}}

    """
    MockURLProtocol.response = (200, "text/event-stream", Data(sse.utf8))
    let provider = try OpenAICompatibleAgentModelProvider(
        profile: nativeProfile(dialect: .responses),
        apiKey: "native-secret",
        session: mockSession()
    )
    var text = ""
    for try await event in provider.stream(request: nativeModelRequest()) {
        if case .textDelta(let value) = event { text += value }
    }

    #expect(text == "before \(AgentSecretRedactor.placeholder) after")
    #expect(!text.contains("native-secret"))
}

@Test func nativeProviderRedactsCredentialFromToolArgumentsAndErrors() async throws {
    MockURLProtocol.response = (
        200,
        "application/json",
        Data(
            """
            {
              "status": "completed",
              "output": [{
                "type": "function_call",
                "call_id": "call-1",
                "name": "read",
                "arguments": "{\\"path\\":\\"native-secret\\"}"
              }]
            }
            """.utf8
        )
    )
    let provider = try OpenAICompatibleAgentModelProvider(
        profile: nativeProfile(dialect: .responses),
        apiKey: "native-secret",
        session: mockSession()
    )
    var arguments: JSONValue?
    for try await event in provider.stream(request: nativeModelRequest()) {
        if case .toolCallCompleted(_, let value) = event {
            arguments = value
        }
    }
    #expect(arguments?["path"]?.stringValue == AgentSecretRedactor.placeholder)

    MockURLProtocol.response = (
        400,
        "application/json",
        Data(
            #"{"error":{"message":"credential native-secret was rejected"}}"#
                .utf8
        )
    )
    do {
        for try await _ in provider.stream(request: nativeModelRequest()) {}
        Issue.record("Expected the provider error")
    } catch {
        let message = error.localizedDescription
        #expect(message.contains(AgentSecretRedactor.placeholder))
        #expect(!message.contains("native-secret"))
    }
}

@Test func nativeChatProviderRedactsJSONEscapedCredentialArguments() async throws {
    let sse = #"""
    data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"call-1","function":{"name":"read","arguments":"{\"path\":\"native-\\u0073ecret\"}"}}]},"finish_reason":"tool_calls"}]}

    """#
    MockURLProtocol.response = (200, "text/event-stream", Data(sse.utf8))
    let provider = try OpenAICompatibleAgentModelProvider(
        profile: nativeProfile(dialect: .chatCompletions),
        apiKey: "native-secret",
        session: mockSession()
    )
    var arguments: JSONValue?
    for try await event in provider.stream(request: nativeModelRequest()) {
        if case .toolCallCompleted(_, let value) = event {
            arguments = value
        }
    }

    #expect(arguments?["path"]?.stringValue == AgentSecretRedactor.placeholder)
}

@Test func nativeProviderRejectsOutputAfterATerminalEvent() async throws {
    let sse = """
    event: response.completed
    data: {"type":"response.completed","response":{"status":"completed"}}

    event: response.output_text.delta
    data: {"type":"response.output_text.delta","delta":"late"}

    """
    MockURLProtocol.response = (200, "text/event-stream", Data(sse.utf8))
    let provider = try OpenAICompatibleAgentModelProvider(
        profile: nativeProfile(dialect: .responses),
        apiKey: nil,
        session: mockSession()
    )

    do {
        for try await _ in provider.stream(request: nativeModelRequest()) {}
        Issue.record("Expected output after the terminal event to fail")
    } catch {
        #expect(error as? AgentModelProviderError == .invalidResponse)
    }
}
}

private func nativeProfile(dialect: AIAPIDialect) -> AIProviderProfileSnapshot {
    .init(
        profileID: UUID(),
        name: "Native test",
        baseURL: URL(string: "https://example.test/v1")
            ?? URL(fileURLWithPath: "/"),
        dialect: dialect,
        modelID: "test-model"
    )
}

private func nativeModelRequest() -> AgentModelRequest {
    .init(
        model: "test-model",
        systemPrompt: "system",
        messages: [.init(role: .user, text: "hello")],
        tools: [
            .init(
                name: "read",
                description: "Read a file",
                inputSchema: .object([
                    "type": .string("object"),
                    "properties": .object([
                        "path": .object(["type": .string("string")])
                    ])
                ])
            )
        ]
    )
}

import Foundation
import Testing
@testable import TaskShellApp
import TaskShellCore

private final class MockURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var response: (status: Int, contentType: String, data: Data) =
        (200, "application/json", Data())
    nonisolated(unsafe) static var lastRequest: URLRequest?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.lastRequest = request
        let value = Self.response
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
}

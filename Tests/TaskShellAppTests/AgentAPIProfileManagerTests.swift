import Foundation
import Testing
@testable import TaskShellApp
import TaskShellCore

private final class AgentAPIMockURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var response = (
        status: 200,
        data: Data(#"{"content":[{"type":"text","text":"OK"}]}"#.utf8)
    )
    nonisolated(unsafe) static var lastRequest: URLRequest?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lastRequest = request
        guard let url = request.url,
              let response = HTTPURLResponse(
                url: url,
                statusCode: Self.response.status,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
              ) else {
            client?.urlProtocol(self, didFailWithError: AgentAPIProfileError.invalidResponse)
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Self.response.data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private final class AgentAPIMemorySecretStore: SecretStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Data] = [:]

    func write(_ data: Data, id: String) {
        lock.lock()
        values[id] = data
        lock.unlock()
    }

    func read(id: String) -> Data? {
        lock.lock()
        defer { lock.unlock() }
        return values[id]
    }

    func delete(id: String) {
        lock.lock()
        values[id] = nil
        lock.unlock()
    }
}

private func agentAPIMockSession() -> URLSession {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [AgentAPIMockURLProtocol.self]
    return URLSession(configuration: configuration)
}

@Suite(.serialized)
struct AgentAPIProfileManagerTests {
    @Test func claudeConnectionTestUsesAnthropicMessagesAndBearerToken() async throws {
        AgentAPIMockURLProtocol.response = (
            200,
            Data(#"{"content":[{"type":"text","text":"OK"}]}"#.utf8)
        )
        let profile = AgentAPIProfile(
            name: "Claude gateway",
            backend: .claudeCode,
            baseURL: "https://gateway.example/anthropic/",
            modelID: "claude-compatible"
        )
        let tester = URLSessionAgentAPIConnectivityTester(session: agentAPIMockSession())
        let preparedRequest = try AgentAPIRequestFactory.make(
            profile: profile,
            apiKey: "test-token-claude"
        )

        let result = try await tester.test(profile: profile, apiKey: "test-token-claude")

        #expect(result.responseSummary == "OK")
        #expect(AgentAPIMockURLProtocol.lastRequest?.url?.absoluteString
                == "https://gateway.example/anthropic/v1/messages")
        #expect(AgentAPIMockURLProtocol.lastRequest?.value(forHTTPHeaderField: "Authorization")
                == "Bearer test-token-claude")
        #expect(AgentAPIMockURLProtocol.lastRequest?.value(forHTTPHeaderField: "anthropic-version")
                == "2023-06-01")
        let body = try #require(preparedRequest.httpBody)
        let object = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        #expect(object["model"] as? String == "claude-compatible")
    }

    @Test func codexConnectionTestUsesResponsesEndpoint() async throws {
        AgentAPIMockURLProtocol.response = (
            200,
            Data(#"{"output":[{"content":[{"type":"output_text","text":"OK"}]}]}"#.utf8)
        )
        let profile = AgentAPIProfile(
            name: "Codex gateway",
            backend: .codexCLI,
            baseURL: "https://gateway.example/v1",
            modelID: "responses-model"
        )
        let tester = URLSessionAgentAPIConnectivityTester(session: agentAPIMockSession())
        let preparedRequest = try AgentAPIRequestFactory.make(
            profile: profile,
            apiKey: "test-token-codex"
        )

        let result = try await tester.test(profile: profile, apiKey: "test-token-codex")

        #expect(result.responseSummary == "OK")
        #expect(AgentAPIMockURLProtocol.lastRequest?.url?.absoluteString
                == "https://gateway.example/v1/responses")
        let body = try #require(preparedRequest.httpBody)
        let object = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        #expect(object["model"] as? String == "responses-model")
        #expect(object["store"] as? Bool == false)
    }

    @Test func connectionTestRejectsRemotePlainHTTPAndCredentialNewlines() {
        let profile = AgentAPIProfile(
            name: "Unsafe",
            backend: .claudeCode,
            baseURL: "http://gateway.example/anthropic",
            modelID: "model"
        )
        #expect(throws: AgentAPIProfileError.insecureBaseURL) {
            try AgentAPIRequestFactory.make(profile: profile, apiKey: "safe")
        }
        var loopback = profile
        loopback.baseURL = "http://127.0.0.1:8080/anthropic"
        #expect(throws: AgentAPIProfileError.invalidCredential) {
            try AgentAPIRequestFactory.make(profile: loopback, apiKey: "line-one\nline-two")
        }
    }

    @Test func connectionTestRedactsCredentialEchoedByProvider() async throws {
        let token = "test-redaction-token-74c2"
        AgentAPIMockURLProtocol.response = (
            401,
            Data(#"{"error":{"message":"rejected test-redaction-token-74c2"}}"#.utf8)
        )
        let profile = AgentAPIProfile(
            name: "Claude gateway",
            backend: .claudeCode,
            baseURL: "https://gateway.example/anthropic",
            modelID: "model"
        )
        let tester = URLSessionAgentAPIConnectivityTester(session: agentAPIMockSession())

        do {
            _ = try await tester.test(profile: profile, apiKey: token)
            Issue.record("Expected the provider test to fail")
        } catch {
            #expect(!error.localizedDescription.contains(token))
            #expect(error.localizedDescription.contains(AgentSecretRedactor.placeholder))
        }
    }

    @MainActor
    @Test func managerPersistsOnlyOpaqueSecretReferenceAndMigratesStorage() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "agent-api-manager-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: directory) }
        let local = AgentAPIMemorySecretStore()
        let keychain = AgentAPIMemorySecretStore()
        let manager = AgentAPIProfileManager(
            store: AgentAPIProfileStore(baseDirectory: directory),
            storeResolver: { storage in storage == .sunShell ? local : keychain }
        )
        await manager.load()
        var profile = AgentAPIProfile.deepSeekClaude
        profile.id = UUID()
        profile.name = "Private profile"
        let token = "test-only-secret-93a71"

        try await manager.saveProfile(
            profile,
            apiKey: token,
            storage: .sunShell
        )
        let saved = try #require(manager.profile(id: profile.id))
        let reference = try #require(saved.secretReference)
        #expect(local.read(id: reference.id) == Data(token.utf8))
        let archiveData = try Data(contentsOf: directory.appending(path: "api-profiles-v1.json"))
        #expect(!String(decoding: archiveData, as: UTF8.self).contains(token))

        try await manager.saveProfile(saved, apiKey: nil, storage: .keychain)
        #expect(local.read(id: reference.id) == nil)
        #expect(keychain.read(id: reference.id) == Data(token.utf8))
        #expect(manager.profile(id: profile.id)?.secretReference?.storage == .keychain)

        await manager.deleteProfile(profile.id)
        #expect(keychain.read(id: reference.id) == nil)
    }

    /// The New Remote Agent wizard's inline "+" profile creation relies on
    /// `saveProfile` making the new profile visible in `manager.profiles`
    /// synchronously on return, with no separate `load()`/reload needed.
    @MainActor
    @Test func savingANewProfileAppendsToInMemoryProfilesSynchronously() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "agent-api-sync-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: directory) }
        let local = AgentAPIMemorySecretStore()
        let keychain = AgentAPIMemorySecretStore()
        let manager = AgentAPIProfileManager(
            store: AgentAPIProfileStore(baseDirectory: directory),
            storeResolver: { storage in storage == .sunShell ? local : keychain }
        )
        await manager.load()
        var profile = AgentAPIProfile.codexResponses
        profile.id = UUID()
        profile.name = "Inline-created profile"
        profile.modelID = "responses-compatible-model"

        try await manager.saveProfile(profile, apiKey: "inline-token", storage: .sunShell)

        #expect(manager.profiles.contains { $0.id == profile.id })
        #expect(manager.profile(id: profile.id)?.name == "Inline-created profile")
    }

    @MainActor
    @Test func testDraftDoesNotPersistProfileOrCredentialOnSuccess() async throws {
        AgentAPIMockURLProtocol.response = (
            200,
            Data(#"{"content":[{"type":"text","text":"OK"}]}"#.utf8)
        )
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "agent-api-draft-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: directory) }
        let local = AgentAPIMemorySecretStore()
        let keychain = AgentAPIMemorySecretStore()
        let manager = AgentAPIProfileManager(
            store: AgentAPIProfileStore(baseDirectory: directory),
            storeResolver: { storage in storage == .sunShell ? local : keychain },
            tester: URLSessionAgentAPIConnectivityTester(session: agentAPIMockSession())
        )
        await manager.load()
        let profilesBeforeTest = manager.profiles
        var draft = AgentAPIProfile.deepSeekClaude
        draft.id = UUID()
        draft.name = "Unsaved draft"

        await manager.testDraft(draft, apiKeyOverride: "draft-only-token")

        #expect(manager.profile(id: draft.id) == nil)
        #expect(manager.profiles == profilesBeforeTest)
        #expect(!manager.hasCredential(draft))
        #expect(manager.statusByProfileID[draft.id]?.hasPrefix("Connection failed") == false)
        #expect(!FileManager.default.fileExists(atPath: directory.appending(path: "api-profiles-v1.json").path))
    }

    @MainActor
    @Test func testDraftDoesNotPersistProfileOrCredentialOnFailure() async throws {
        AgentAPIMockURLProtocol.response = (
            401,
            Data(#"{"error":{"message":"unauthorized"}}"#.utf8)
        )
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "agent-api-draft-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: directory) }
        let local = AgentAPIMemorySecretStore()
        let keychain = AgentAPIMemorySecretStore()
        let manager = AgentAPIProfileManager(
            store: AgentAPIProfileStore(baseDirectory: directory),
            storeResolver: { storage in storage == .sunShell ? local : keychain },
            tester: URLSessionAgentAPIConnectivityTester(session: agentAPIMockSession())
        )
        await manager.load()
        let profilesBeforeTest = manager.profiles
        var draft = AgentAPIProfile.deepSeekClaude
        draft.id = UUID()
        draft.name = "Failing draft"

        await manager.testDraft(draft, apiKeyOverride: "draft-only-token")

        #expect(manager.profile(id: draft.id) == nil)
        #expect(manager.profiles == profilesBeforeTest)
        #expect(!manager.hasCredential(draft))
        #expect(manager.statusByProfileID[draft.id]?.hasPrefix("Connection failed") == true)
    }

    @MainActor
    @Test func testDraftFallsBackToSavedCredentialWhenAPIKeyFieldBlank() async throws {
        AgentAPIMockURLProtocol.response = (
            200,
            Data(#"{"content":[{"type":"text","text":"OK"}]}"#.utf8)
        )
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "agent-api-draft-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: directory) }
        let local = AgentAPIMemorySecretStore()
        let keychain = AgentAPIMemorySecretStore()
        let manager = AgentAPIProfileManager(
            store: AgentAPIProfileStore(baseDirectory: directory),
            storeResolver: { storage in storage == .sunShell ? local : keychain },
            tester: URLSessionAgentAPIConnectivityTester(session: agentAPIMockSession())
        )
        await manager.load()
        var profile = AgentAPIProfile.deepSeekClaude
        profile.id = UUID()
        profile.name = "Saved profile"
        try await manager.saveProfile(profile, apiKey: "already-saved-token", storage: .sunShell)
        let saved = try #require(manager.profile(id: profile.id))

        // Mutated copy (different name) mirrors an edited-but-unsaved draft;
        // blank override must still resolve the existing saved credential.
        var mutatedDraft = saved
        mutatedDraft.name = "Renamed, not yet saved"

        await manager.testDraft(mutatedDraft, apiKeyOverride: nil)

        #expect(manager.statusByProfileID[saved.id]?.hasPrefix("Connection failed") == false)
        #expect(manager.profile(id: profile.id)?.name == "Saved profile")
    }

    @Test func commandConfigurationMapsProfilesWithoutPlaintextSecrets() throws {
        let reference = AgentSecretReference(id: "agent.api.test", storage: .keychain)
        let codexProfile = AgentAPIProfile(
            name: "Gateway \"A\"",
            backend: .codexCLI,
            baseURL: "https://gateway.example/v1",
            modelID: "responses-model",
            secretReference: reference
        )
        let codex = AgentLaunchConfiguration(
            backend: .codexCLI,
            workingDirectory: "/srv/project",
            model: codexProfile.modelID,
            apiProfile: codexProfile.snapshot
        )
        let arguments = try AgentAPICommandConfiguration.codexGlobalArguments(for: codex)
        let environment = try AgentAPICommandConfiguration.environment(for: codex)

        #expect(arguments.contains(where: { $0.contains("model_provider=") }))
        #expect(arguments.contains(where: { $0.contains("wire_api=\"responses\"") }))
        #expect(arguments.contains(where: { $0.contains("base_url=\"https://gateway.example/v1\"") }))
        #expect(environment["SUNSHELL_CODEX_API_KEY"] == .secretReference(reference))
        #expect(!arguments.joined().contains(reference.id))

        let claudeProfile = AgentAPIProfile.deepSeekClaude
        var configuredClaude = claudeProfile
        configuredClaude.secretReference = reference
        let claude = AgentLaunchConfiguration(
            backend: .claudeCode,
            workingDirectory: ".",
            model: configuredClaude.modelID,
            apiProfile: configuredClaude.snapshot
        )
        let claudeEnvironment = try AgentAPICommandConfiguration.environment(for: claude)
        #expect(claudeEnvironment["ANTHROPIC_BASE_URL"] == .literal(configuredClaude.baseURL))
        #expect(claudeEnvironment["ANTHROPIC_MODEL"] == .literal(configuredClaude.modelID))
        #expect(claudeEnvironment["ANTHROPIC_AUTH_TOKEN"] == .secretReference(reference))
    }
}

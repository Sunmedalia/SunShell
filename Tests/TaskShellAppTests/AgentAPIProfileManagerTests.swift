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

private enum AgentAPISecretStoreTestError: Error {
    case writeFailed
    case deleteFailed
}

private final class AgentAPIFailingSecretStore: SecretStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Data] = [:]
    private var failNextWriteAfterMutation = false
    private var failDeletes = false

    func write(_ data: Data, id: String) throws {
        lock.lock()
        values[id] = data
        let shouldFail = failNextWriteAfterMutation
        failNextWriteAfterMutation = false
        lock.unlock()
        if shouldFail { throw AgentAPISecretStoreTestError.writeFailed }
    }

    func read(id: String) -> Data? {
        lock.lock()
        defer { lock.unlock() }
        return values[id]
    }

    func delete(id: String) throws {
        lock.lock()
        let shouldFail = failDeletes
        if !shouldFail { values[id] = nil }
        lock.unlock()
        if shouldFail { throw AgentAPISecretStoreTestError.deleteFailed }
    }

    func seed(_ data: Data, id: String) {
        lock.lock()
        values[id] = data
        lock.unlock()
    }

    func failNextWrite() {
        lock.lock()
        failNextWriteAfterMutation = true
        lock.unlock()
    }

    func setFailDeletes(_ value: Bool) {
        lock.lock()
        failDeletes = value
        lock.unlock()
    }
}

private enum AgentAPIProfileTestStoreError: Error {
    case saveFailed
}

private actor AgentAPIMemoryProfileStore: AgentAPIProfileStoring {
    private var archive: AgentAPIProfileArchive
    private var shouldFailSave = false

    init(archive: AgentAPIProfileArchive) {
        self.archive = archive
    }

    func load() -> AgentAPIProfileArchive { archive }

    func save(_ archive: AgentAPIProfileArchive) throws {
        if shouldFailSave { throw AgentAPIProfileTestStoreError.saveFailed }
        self.archive = archive
    }

    func failFutureSaves() {
        shouldFailSave = true
    }

    func savedArchive() -> AgentAPIProfileArchive { archive }
}

private func agentAPIMockSession() -> URLSession {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [AgentAPIMockURLProtocol.self]
    return URLSession(configuration: configuration)
}

private struct EchoingAgentAPIConnectivityTester: AgentAPIConnectivityTesting {
    func test(
        profile: AgentAPIProfile,
        apiKey: String
    ) async throws -> AgentAPIConnectionTestResult {
        AgentAPIConnectionTestResult(
            elapsed: .milliseconds(1),
            responseSummary: "echo \(apiKey)"
        )
    }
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

    @Test func claudeAPIKeyModeUsesXAPIKeyWithoutBearerAuthorization() async throws {
        AgentAPIMockURLProtocol.response = (
            200,
            Data(#"{"content":[{"type":"text","text":"OK"}]}"#.utf8)
        )
        let profile = AgentAPIProfile(
            name: "Anthropic direct",
            backend: .claudeCode,
            baseURL: "https://api.anthropic.com",
            modelID: "claude-model",
            authenticationMode: .apiKey
        )
        let tester = URLSessionAgentAPIConnectivityTester(session: agentAPIMockSession())

        _ = try await tester.test(profile: profile, apiKey: "test-api-key")

        #expect(AgentAPIMockURLProtocol.lastRequest?.value(forHTTPHeaderField: "x-api-key")
                == "test-api-key")
        #expect(AgentAPIMockURLProtocol.lastRequest?.value(forHTTPHeaderField: "Authorization")
                == nil)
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

    @Test func successfulConnectionTestRedactsCredentialEchoedByProvider() async throws {
        let token = "test-success-redaction-token-19d8"
        AgentAPIMockURLProtocol.response = (
            200,
            Data(
                #"{"content":[{"type":"text","text":"test-success-redaction-token-19d8"}]}"#
                    .utf8
            )
        )
        let profile = AgentAPIProfile(
            name: "Claude gateway",
            backend: .claudeCode,
            baseURL: "https://gateway.example/anthropic",
            modelID: "model"
        )
        let tester = URLSessionAgentAPIConnectivityTester(session: agentAPIMockSession())

        let result = try await tester.test(profile: profile, apiKey: token)

        #expect(result.responseSummary == AgentSecretRedactor.placeholder)
        #expect(!result.responseSummary.contains(token))
    }

    @Test func connectionTestAllowsExactResponseLimitAndRejectsOneByteMore() async throws {
        let profile = AgentAPIProfile(
            name: "Claude gateway",
            backend: .claudeCode,
            baseURL: "https://gateway.example/anthropic",
            modelID: "model"
        )
        let tester = URLSessionAgentAPIConnectivityTester(session: agentAPIMockSession())
        AgentAPIMockURLProtocol.response = (
            200,
            Data(repeating: 0x20, count: URLSessionAgentAPIConnectivityTester.maximumResponseBytes)
        )

        _ = try await tester.test(profile: profile, apiKey: "test-token")

        AgentAPIMockURLProtocol.response = (
            200,
            Data(
                repeating: 0x20,
                count: URLSessionAgentAPIConnectivityTester.maximumResponseBytes + 1
            )
        )
        await #expect(throws: AgentAPIProfileError.responseTooLarge) {
            try await tester.test(profile: profile, apiKey: "test-token")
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

        try await manager.deleteProfile(profile.id)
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
    @Test func loadNormalizesExactlyOneDefaultForEachBackendAndPersistsIt() async throws {
        var claudeA = AgentAPIProfile.deepSeekClaude
        claudeA.id = UUID()
        claudeA.name = "Claude A"
        var claudeB = claudeA
        claudeB.id = UUID()
        claudeB.name = "Claude B"
        var codex = AgentAPIProfile.codexResponses
        codex.id = UUID()
        codex.isDefault = false
        let store = AgentAPIMemoryProfileStore(
            archive: .init(schemaVersion: 1, profiles: [claudeA, claudeB, codex])
        )
        let manager = AgentAPIProfileManager(store: store)

        await manager.load()

        #expect(manager.profiles.filter { $0.backend == .claudeCode && $0.isDefault }.count == 1)
        #expect(manager.profiles.filter { $0.backend == .codexCLI && $0.isDefault }.count == 1)
        let saved = await store.savedArchive()
        #expect(saved.schemaVersion == AgentAPIProfileArchive.currentSchemaVersion)
        #expect(saved.profiles == manager.profiles)
    }

    @MainActor
    @Test func managerMigratesSchemaOneArchiveInPlaceWithoutRenamingFile() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "agent-api-schema-one-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let profileID = UUID()
        let fileURL = directory.appending(path: "api-profiles-v1.json")
        let legacy = try JSONSerialization.data(withJSONObject: [
            "schemaVersion": 1,
            "profiles": [[
                "id": profileID.uuidString,
                "name": "Legacy Claude",
                "backend": AgentBackendKind.claudeCode.rawValue,
                "baseURL": "https://legacy.example/anthropic",
                "modelID": "legacy-model",
                "isDefault": true
            ]]
        ])
        try legacy.write(to: fileURL)
        let manager = AgentAPIProfileManager(
            store: AgentAPIProfileStore(baseDirectory: directory)
        )

        await manager.load()

        let migratedData = try Data(contentsOf: fileURL)
        let migrated = try JSONDecoder().decode(AgentAPIProfileArchive.self, from: migratedData)
        #expect(migrated.schemaVersion == 2)
        #expect(migrated.profiles.first?.authenticationMode == .bearerToken)
        #expect(manager.profile(id: profileID)?.authenticationMode == .bearerToken)
        #expect(!FileManager.default.fileExists(
            atPath: directory.appending(path: "api-profiles-v2.json").path
        ))
    }

    @MainActor
    @Test func failedProfileSaveRestoresCredentialAndLeavesMemoryUnchanged() async throws {
        let local = AgentAPIMemorySecretStore()
        let keychain = AgentAPIMemorySecretStore()
        var profile = AgentAPIProfile.deepSeekClaude
        profile.id = UUID()
        profile.name = "Original"
        profile.secretReference = .init(id: "agent.api.rollback", storage: .sunShell)
        local.write(Data("old-token".utf8), id: "agent.api.rollback")
        let store = AgentAPIMemoryProfileStore(archive: .init(profiles: [profile]))
        let manager = AgentAPIProfileManager(
            store: store,
            storeResolver: { storage -> any SecretStoring in
                storage == .sunShell ? local : keychain
            }
        )
        await manager.load()
        await store.failFutureSaves()
        var edited = profile
        edited.name = "Unsaved edit"

        await #expect(throws: AgentAPIProfileTestStoreError.saveFailed) {
            try await manager.saveProfile(
                edited,
                apiKey: "new-token",
                storage: .sunShell
            )
        }

        #expect(manager.profile(id: profile.id)?.name == "Original")
        #expect(local.read(id: "agent.api.rollback") == Data("old-token".utf8))
    }

    @MainActor
    @Test func credentialWriteFailureRollsBackPartialSecretMutation() async throws {
        let local = AgentAPIFailingSecretStore()
        let keychain = AgentAPIMemorySecretStore()
        var profile = AgentAPIProfile.deepSeekClaude
        profile.id = UUID()
        profile.secretReference = .init(id: "agent.api.partial-write", storage: .sunShell)
        local.seed(Data("old-token".utf8), id: "agent.api.partial-write")
        let store = AgentAPIMemoryProfileStore(archive: .init(profiles: [profile]))
        let manager = AgentAPIProfileManager(
            store: store,
            storeResolver: { storage -> any SecretStoring in
                storage == .sunShell ? local : keychain
            }
        )
        await manager.load()
        local.failNextWrite()

        await #expect(throws: AgentAPISecretStoreTestError.writeFailed) {
            try await manager.saveProfile(
                profile,
                apiKey: "partially-written-token",
                storage: .sunShell
            )
        }

        #expect(local.read(id: "agent.api.partial-write") == Data("old-token".utf8))
        #expect(manager.profile(id: profile.id)?.secretReference == profile.secretReference)
    }

    @MainActor
    @Test func failedArchiveSaveRollsBackCredentialStorageMigration() async throws {
        let local = AgentAPIMemorySecretStore()
        let keychain = AgentAPIMemorySecretStore()
        var profile = AgentAPIProfile.deepSeekClaude
        profile.id = UUID()
        profile.secretReference = .init(id: "agent.api.migration", storage: .sunShell)
        local.write(Data("old-token".utf8), id: "agent.api.migration")
        let store = AgentAPIMemoryProfileStore(archive: .init(profiles: [profile]))
        let manager = AgentAPIProfileManager(
            store: store,
            storeResolver: { storage -> any SecretStoring in
                storage == .sunShell ? local : keychain
            }
        )
        await manager.load()
        await store.failFutureSaves()

        await #expect(throws: AgentAPIProfileTestStoreError.saveFailed) {
            try await manager.saveProfile(profile, apiKey: nil, storage: .keychain)
        }

        #expect(local.read(id: "agent.api.migration") == Data("old-token".utf8))
        #expect(keychain.read(id: "agent.api.migration") == nil)
        #expect(manager.profile(id: profile.id)?.secretReference?.storage == .sunShell)
    }

    @MainActor
    @Test func failedCredentialRollbackReturnsRecognizableTransactionError() async throws {
        let local = AgentAPIFailingSecretStore()
        var profile = AgentAPIProfile.deepSeekClaude
        profile.id = UUID()
        profile.isDefault = false
        let manager = AgentAPIProfileManager(
            store: AgentAPIMemoryProfileStore(archive: .init(profiles: [])),
            storeResolver: { _ in local }
        )
        await manager.load()
        local.failNextWrite()
        local.setFailDeletes(true)

        await #expect(throws: AgentAPIProfileError.self) {
            try await manager.saveProfile(
                profile,
                apiKey: "partially-written-token",
                storage: .sunShell
            )
        }

        #expect(manager.profile(id: profile.id) == nil)
        #expect(manager.lastError?.contains("credential rollback also failed") == true)
    }

    @MainActor
    @Test func failedDefaultUpdateLeavesAllInMemoryDefaultsUnchanged() async throws {
        var first = AgentAPIProfile.deepSeekClaude
        first.id = UUID()
        first.isDefault = true
        var second = first
        second.id = UUID()
        second.isDefault = false
        let store = AgentAPIMemoryProfileStore(archive: .init(profiles: [first, second]))
        let manager = AgentAPIProfileManager(store: store)
        await manager.load()
        await store.failFutureSaves()

        await #expect(throws: AgentAPIProfileTestStoreError.saveFailed) {
            try await manager.setDefaultProfile(second.id)
        }

        #expect(manager.profile(id: first.id)?.isDefault == true)
        #expect(manager.profile(id: second.id)?.isDefault == false)
    }

    @MainActor
    @Test func failedDeleteSaveKeepsProfileAndCredentialReferenced() async throws {
        let local = AgentAPIMemorySecretStore()
        let keychain = AgentAPIMemorySecretStore()
        var profile = AgentAPIProfile.deepSeekClaude
        profile.id = UUID()
        profile.secretReference = .init(id: "agent.api.delete-rollback", storage: .sunShell)
        local.write(Data("old-token".utf8), id: "agent.api.delete-rollback")
        let store = AgentAPIMemoryProfileStore(archive: .init(profiles: [profile]))
        let manager = AgentAPIProfileManager(
            store: store,
            storeResolver: { storage in storage == .sunShell ? local : keychain }
        )
        await manager.load()
        await store.failFutureSaves()

        await #expect(throws: AgentAPIProfileTestStoreError.saveFailed) {
            try await manager.deleteProfile(profile.id)
        }

        #expect(manager.profile(id: profile.id) != nil)
        #expect(local.read(id: "agent.api.delete-rollback") == Data("old-token".utf8))
    }

    @MainActor
    @Test func credentialCleanupFailureDoesNotRestoreDeletedProfile() async throws {
        let local = AgentAPIFailingSecretStore()
        let keychain = AgentAPIMemorySecretStore()
        var profile = AgentAPIProfile.deepSeekClaude
        profile.id = UUID()
        profile.secretReference = .init(id: "agent.api.orphan", storage: .sunShell)
        local.seed(Data("orphan-token".utf8), id: "agent.api.orphan")
        let store = AgentAPIMemoryProfileStore(archive: .init(profiles: [profile]))
        let manager = AgentAPIProfileManager(
            store: store,
            storeResolver: { storage -> any SecretStoring in
                storage == .sunShell ? local : keychain
            }
        )
        await manager.load()
        local.setFailDeletes(true)

        try await manager.deleteProfile(profile.id)

        #expect(manager.profile(id: profile.id) == nil)
        #expect(local.read(id: "agent.api.orphan") == Data("orphan-token".utf8))
        #expect(manager.lastError?.contains("unused credential") == true)
    }

    @MainActor
    @Test func savingCodexProfileAlwaysForcesAPIKeyAuthenticationMode() async throws {
        let store = AgentAPIMemoryProfileStore(archive: .init(profiles: []))
        let manager = AgentAPIProfileManager(store: store)
        await manager.load()
        var profile = AgentAPIProfile.codexResponses
        profile.id = UUID()
        profile.modelID = "responses-model"
        profile.authenticationMode = .bearerToken

        try await manager.saveProfile(profile, apiKey: nil, storage: .sunShell)

        #expect(manager.profile(id: profile.id)?.authenticationMode == .apiKey)
        #expect(await store.savedArchive().profiles.first?.authenticationMode == .apiKey)
    }

    @MainActor
    @Test func duplicateProfileCopiesMetadataWithoutCredentialOrDefaultStatus() async throws {
        let store = AgentAPIMemoryProfileStore(
            archive: .init(profiles: AgentAPIProfile.defaultProfiles)
        )
        let manager = AgentAPIProfileManager(store: store)
        await manager.load()
        let original = try #require(manager.defaultProfile(for: .claudeCode))

        let copy = try #require(try await manager.duplicateProfile(original.id))

        #expect(copy.name == original.name + " Copy")
        #expect(copy.baseURL == original.baseURL)
        #expect(copy.modelID == original.modelID)
        #expect(copy.authenticationMode == original.authenticationMode)
        #expect(copy.secretReference == nil)
        #expect(!copy.isDefault)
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

    @MainActor
    @Test func managerDefensivelyRedactsResolvedSavedCredential() async throws {
        let local = AgentAPIMemorySecretStore()
        let profile = AgentAPIProfile(
            name: "Saved profile",
            backend: .claudeCode,
            baseURL: "https://gateway.example/v1",
            modelID: "model",
            secretReference: .init(id: "saved-api-key", storage: .sunShell)
        )
        local.write(Data("saved-provider-secret".utf8), id: "saved-api-key")
        let manager = AgentAPIProfileManager(
            store: AgentAPIMemoryProfileStore(
                archive: .init(profiles: [profile])
            ),
            storeResolver: { _ in local },
            tester: EchoingAgentAPIConnectivityTester()
        )
        await manager.load()

        await manager.test(profileID: profile.id)

        let status = manager.statusByProfileID[profile.id] ?? ""
        #expect(status.contains(AgentSecretRedactor.placeholder))
        #expect(!status.contains("saved-provider-secret"))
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

        var directClaude = configuredClaude
        directClaude.authenticationMode = .apiKey
        let directConfiguration = AgentLaunchConfiguration(
            backend: .claudeCode,
            workingDirectory: ".",
            model: directClaude.modelID,
            apiProfile: directClaude.snapshot
        )
        let directEnvironment = try AgentAPICommandConfiguration.environment(
            for: directConfiguration
        )
        #expect(directEnvironment["ANTHROPIC_API_KEY"] == .secretReference(reference))
        #expect(directEnvironment["ANTHROPIC_AUTH_TOKEN"] == nil)
    }
}

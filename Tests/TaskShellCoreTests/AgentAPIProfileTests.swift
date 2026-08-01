import Foundation
import Testing
@testable import TaskShellCore

@Test func agentAPIPresetsContainNoCredential() {
    let claude = AgentAPIProfile.deepSeekClaude
    #expect(claude.backend == .claudeCode)
    #expect(claude.baseURL == "https://api.deepseek.com/anthropic")
    #expect(claude.modelID == "deepseek-v4-pro[1m]")
    #expect(claude.authenticationMode == .bearerToken)
    #expect(claude.secretReference == nil)
    #expect(claude.isDefault)

    let codex = AgentAPIProfile.codexResponses
    #expect(codex.backend == .codexCLI)
    #expect(codex.baseURL == "https://api.openai.com/v1")
    #expect(codex.modelID.isEmpty)
    #expect(codex.authenticationMode == .apiKey)
    #expect(codex.secretReference == nil)
    #expect(codex.isDefault)
}

@Test func agentAPIProfileAndSnapshotPersistOnlyAnOpaqueSecretReference() throws {
    let plaintext = "credential-that-must-not-be-serialized"
    let reference = AgentSecretReference(id: "agent.api.opaque", storage: .keychain)
    let profile = AgentAPIProfile(
        name: "Gateway",
        backend: .claudeCode,
        baseURL: "https://gateway.example/anthropic",
        modelID: "model-a",
        secretReference: reference,
        isDefault: true
    )

    let profileData = try JSONEncoder().encode(profile)
    let snapshotData = try JSONEncoder().encode(profile.snapshot)
    let serialized = String(decoding: profileData + snapshotData, as: UTF8.self)

    #expect(try JSONDecoder().decode(AgentAPIProfile.self, from: profileData) == profile)
    #expect(try JSONDecoder().decode(AgentAPIProfileSnapshot.self, from: snapshotData) == profile.snapshot)
    #expect(serialized.contains(reference.id))
    #expect(!serialized.contains(plaintext))
}

@Test func legacyAgentAPIProfileFieldsDecodeWithSafeDefaults() throws {
    let id = UUID()
    let object: [String: Any] = [
        "id": id.uuidString,
        "name": "Legacy Claude",
        "backend": AgentBackendKind.claudeCode.rawValue,
        "baseURL": "https://legacy.example/anthropic",
        "model": "legacy-model",
        "secretID": "legacy.opaque.secret",
        "secretStorage": SecretStorage.sunShell.rawValue
    ]
    let profile = try JSONDecoder().decode(
        AgentAPIProfile.self,
        from: JSONSerialization.data(withJSONObject: object)
    )

    #expect(profile.id == id)
    #expect(profile.modelID == "legacy-model")
    #expect(profile.authenticationMode == .bearerToken)
    #expect(profile.secretReference == .init(id: "legacy.opaque.secret", storage: .sunShell))
    #expect(!profile.isDefault)
    #expect(profile.updatedAt == profile.createdAt)

    let archiveData = try JSONSerialization.data(
        withJSONObject: ["profiles": [object]]
    )
    let archive = try JSONDecoder().decode(AgentAPIProfileArchive.self, from: archiveData)
    #expect(archive.schemaVersion == 1)
    #expect(archive.profiles.map(\.id) == [id])
}

@Test func legacyCodexProfileAndSessionSnapshotDefaultToAPIKeyAuthentication() throws {
    let profileID = UUID()
    let profileObject: [String: Any] = [
        "id": profileID.uuidString,
        "name": "Legacy Codex",
        "backend": AgentBackendKind.codexCLI.rawValue,
        "baseURL": "https://legacy.example/v1",
        "modelID": "responses-model"
    ]
    let profile = try JSONDecoder().decode(
        AgentAPIProfile.self,
        from: JSONSerialization.data(withJSONObject: profileObject)
    )
    #expect(profile.authenticationMode == .apiKey)

    let snapshotObject: [String: Any] = [
        "profileID": profileID.uuidString,
        "name": "Legacy Claude Snapshot",
        "backend": AgentBackendKind.claudeCode.rawValue,
        "baseURL": "https://legacy.example/anthropic",
        "modelID": "claude-model"
    ]
    let snapshot = try JSONDecoder().decode(
        AgentAPIProfileSnapshot.self,
        from: JSONSerialization.data(withJSONObject: snapshotObject)
    )
    #expect(snapshot.authenticationMode == .bearerToken)
}

@Test func agentAPIAuthenticationModesRoundTripInProfilesAndSnapshots() throws {
    for mode in AgentAPIAuthenticationMode.allCases {
        let profile = AgentAPIProfile(
            name: "Anthropic direct",
            backend: .claudeCode,
            baseURL: "https://api.anthropic.com",
            modelID: "claude-model",
            authenticationMode: mode
        )
        let decodedProfile = try JSONDecoder().decode(
            AgentAPIProfile.self,
            from: JSONEncoder().encode(profile)
        )
        let decodedSnapshot = try JSONDecoder().decode(
            AgentAPIProfileSnapshot.self,
            from: JSONEncoder().encode(profile.snapshot)
        )
        #expect(decodedProfile.authenticationMode == mode)
        #expect(decodedSnapshot.authenticationMode == mode)
    }
}

@Test func agentAPIProfileStoreSuppliesStableCredentialFreeDefaults() async throws {
    let directory = FileManager.default.temporaryDirectory
        .appending(path: "sunshell-agent-api-defaults-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = AgentAPIProfileStore(baseDirectory: directory)

    let first = try await store.load()
    let second = try await store.load()

    #expect(first == second)
    #expect(first.profiles == AgentAPIProfile.defaultProfiles)
    #expect(first.profiles.allSatisfy { $0.secretReference == nil })
    #expect(!FileManager.default.fileExists(atPath: await store.fileURL.path))
}

@Test func agentAPIProfileStorePersistsUpdatesDeletesAndPermissions() async throws {
    let directory = FileManager.default.temporaryDirectory
        .appending(path: "sunshell-agent-api-store-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = AgentAPIProfileStore(baseDirectory: directory)
    var profile = AgentAPIProfile.codexResponses
    profile.name = "Private Responses Gateway"
    profile.baseURL = "https://gateway.example/v1"
    profile.secretReference = .init(id: "agent.api.codex", storage: .keychain)
    profile.updatedAt = .now

    let upserted = try await store.upsert(profile)
    #expect(upserted.profiles.first(where: { $0.id == profile.id }) == profile)
    #expect(try await store.load().profiles.first(where: { $0.id == profile.id }) == profile)

    let fileURL = await store.fileURL
    let fileAttributes = try FileManager.default.attributesOfItem(atPath: fileURL.path)
    let directoryAttributes = try FileManager.default.attributesOfItem(
        atPath: fileURL.deletingLastPathComponent().path
    )
    #expect((fileAttributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
    #expect((directoryAttributes[.posixPermissions] as? NSNumber)?.intValue == 0o700)
    let serialized = try String(contentsOf: fileURL, encoding: .utf8)
    #expect(serialized.contains("agent.api.codex"))

    let deleted = try await store.delete(profile.id)
    #expect(!deleted.profiles.contains(where: { $0.id == profile.id }))
    let reloaded = try await store.load()
    #expect(!reloaded.profiles.contains(where: { $0.id == profile.id }))
}

@Test func agentAPIProfileStoreFallsBackToLastValidSnapshot() async throws {
    let directory = FileManager.default.temporaryDirectory
        .appending(path: "sunshell-agent-api-recovery-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = AgentAPIProfileStore(baseDirectory: directory)
    let first = AgentAPIProfileArchive(profiles: [.deepSeekClaude])
    let second = AgentAPIProfileArchive(profiles: [.codexResponses])
    try await store.save(first)
    try await store.save(second)
    try Data("not-json".utf8).write(to: await store.fileURL)

    #expect(try await store.load() == first)
    let snapshotAttributes = try FileManager.default.attributesOfItem(
        atPath: await store.snapshotURL.path
    )
    #expect((snapshotAttributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
}

@Test func agentAPIProfileStoreRejectsFutureSchemasCustomBackendsAndDuplicateIDs() async throws {
    let directory = FileManager.default.temporaryDirectory
        .appending(path: "sunshell-agent-api-invalid-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = AgentAPIProfileStore(baseDirectory: directory)

    await #expect(throws: AgentAPIProfileStoreError.unsupportedSchema(
        AgentAPIProfileArchive.currentSchemaVersion + 1
    )) {
        try await store.save(.init(
            schemaVersion: AgentAPIProfileArchive.currentSchemaVersion + 1,
            profiles: []
        ))
    }

    let custom = AgentAPIProfile(
        name: "Unsupported",
        backend: .custom,
        baseURL: "https://example.invalid",
        modelID: "model"
    )
    await #expect(throws: AgentAPIProfileStoreError.unsupportedBackend(.custom)) {
        try await store.save(.init(profiles: [custom]))
    }

    let profile = AgentAPIProfile.deepSeekClaude
    await #expect(throws: AgentAPIProfileStoreError.duplicateProfileID(profile.id)) {
        try await store.save(.init(profiles: [profile, profile]))
    }
}

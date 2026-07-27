import Foundation
import Testing
@testable import TaskShellCore

@Test func aiContextRemovesANSIButPreservesUnicode() throws {
    let value = "\u{001B}[31m错误 😀\u{001B}[0m\r\nnext"
    let attachment = try AIContextSanitizer.attachment(source: .terminalSelection,
                                                       title: "terminal", text: value)
    #expect(attachment.content == "错误 😀\nnext")
    #expect(!attachment.content.contains("\u{001B}"))
}

@Test func aiContextRejectsOversizedAndBinaryContent() throws {
    let oversized = String(repeating: "a", count: AIContextSanitizer.attachmentLimit + 1)
    #expect(throws: AIError.attachmentTooLarge) {
        _ = try AIContextSanitizer.attachment(source: .localFile, title: "large", text: oversized)
    }
    #expect(throws: AIError.binaryFile) {
        _ = try AIContextSanitizer.decodeText(Data([0x61, 0x00, 0x62]))
    }
    let first = AIContextAttachment(source: .localFile, title: "a",
                                    content: String(repeating: "a", count: 32 * 1024))
    let second = AIContextAttachment(source: .remoteFile, title: "b",
                                     content: String(repeating: "b", count: 32 * 1024 + 1))
    #expect(throws: AIError.contextTooLarge) { try AIContextSanitizer.validateTotal([first, second]) }
}

@Test func aiConversationStorePersistsPerWorkspaceAndDeletesOnlyTarget() async throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: "sunshell-ai-tests-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = AIConversationStore(baseDirectory: directory)
    let firstWorkspace = UUID(), secondWorkspace = UUID()
    let agentSessionID = UUID()
    let first = AIConversation(
        workspaceID: firstWorkspace,
        agentSessionID: agentSessionID,
        messages: [AIMessage(role: .user, content: "hello")]
    )
    let second = AIConversation(workspaceID: secondWorkspace, messages: [AIMessage(role: .assistant, content: "world")])
    try await store.save([first, second])
    let loaded = try await store.load()
    #expect(Set(loaded.map(\.id)) == Set([first.id, second.id]))
    #expect(loaded.first { $0.id == first.id }?.agentSessionID == agentSessionID)
    let remaining = try await store.delete(workspaceID: firstWorkspace, from: loaded)
    #expect(remaining.map(\.id) == [second.id])
    #expect(try await store.load().map(\.id) == [second.id])
    let attributes = try FileManager.default.attributesOfItem(atPath: await store.fileURL.path)
    #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
}

@Test func legacyAIConversationDefaultsAgentSessionBindingToNil() throws {
    let conversation = AIConversation(workspaceID: UUID(), agentSessionID: UUID())
    let data = try JSONEncoder().encode(conversation)
    var object = try #require(
        JSONSerialization.jsonObject(with: data) as? [String: Any]
    )
    object["agentSessionID"] = nil
    let legacy = try JSONSerialization.data(withJSONObject: object)

    let restored = try JSONDecoder().decode(AIConversation.self, from: legacy)

    #expect(restored.agentSessionID == nil)
}

@Test func aiProviderProfilesRoundTripWithoutSecretValues() throws {
    let profile = AIProviderProfile(name: "Gateway", baseURL: URL(string: "https://gateway.example/v1")!,
                                    dialect: .chatCompletions, modelID: "model-a",
                                    secretID: "opaque-id", secretStorage: .sunShell, isDefault: true)
    let data = try JSONEncoder().encode(profile)
    let text = String(decoding: data, as: UTF8.self)
    #expect(text.contains("opaque-id"))
    #expect(!text.contains("sk-"))
    #expect(try JSONDecoder().decode(AIProviderProfile.self, from: data) == profile)
}

@Test func terminalSnapshotContextRoundTripsWithConversationHistory() throws {
    let attachment = AIContextAttachment(source: .terminalSnapshot, title: "shell", content: "$ false")
    let message = AIMessage(role: .user, content: "diagnose", attachments: [attachment])

    let data = try JSONEncoder().encode(message)
    let restored = try JSONDecoder().decode(AIMessage.self, from: data)

    #expect(restored.attachments.first?.source == .terminalSnapshot)
    #expect(restored.attachments.first?.content == "$ false")
}

@Test func deepSeekProfileUsesRequestedDefaultModelWithoutBundledSecret() {
    let profile = AIProviderProfile.deepSeek
    #expect(profile.baseURL.absoluteString == "https://api.deepseek.com/v1")
    #expect(profile.dialect == .chatCompletions)
    #expect(profile.modelID == "deepseek-v4-pro")
    #expect(profile.isDefault)
    #expect(profile.secretID == nil)
}

@Test func assistantInspectorCaseRoundTripsInWorkspace() throws {
    let workspace = Workspace(name: "AI", activeInspector: .assistant)
    let data = try JSONEncoder().encode(workspace)
    #expect(try JSONDecoder().decode(Workspace.self, from: data).activeInspector == .assistant)
}

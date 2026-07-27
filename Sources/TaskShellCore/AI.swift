import Foundation

public enum AIAPIDialect: String, Codable, CaseIterable, Sendable {
    case responses
    case chatCompletions
}

public struct AIProviderProfile: Identifiable, Codable, Hashable, Sendable {
    public static let defaultContextWindowTokens = 128_000

    public var id: UUID
    public var name: String
    public var baseURL: URL
    public var dialect: AIAPIDialect
    public var modelID: String
    public var secretID: String?
    public var secretStorage: SecretStorage
    public var timeoutSeconds: Int
    /// Maximum context advertised by the selected model. This value is a
    /// user-editable planning limit, not a credential or a provider claim.
    public var contextWindowTokens: Int
    public var isDefault: Bool

    public init(id: UUID = UUID(), name: String, baseURL: URL,
                dialect: AIAPIDialect = .chatCompletions, modelID: String = "",
                secretID: String? = nil, secretStorage: SecretStorage = .sunShell,
                timeoutSeconds: Int = 60,
                contextWindowTokens: Int = AIProviderProfile.defaultContextWindowTokens,
                isDefault: Bool = false) {
        self.id = id; self.name = name; self.baseURL = baseURL; self.dialect = dialect
        self.modelID = modelID; self.secretID = secretID; self.secretStorage = secretStorage
        self.timeoutSeconds = timeoutSeconds
        self.contextWindowTokens = max(1, contextWindowTokens)
        self.isDefault = isDefault
    }

    /// Freezes non-secret launch metadata for a Native Agent session. The
    /// opaque secret identifier can be resolved only by the local app.
    public var agentSnapshot: AIProviderProfileSnapshot {
        .init(
            profileID: id,
            name: name,
            baseURL: baseURL,
            dialect: dialect,
            modelID: modelID,
            secretID: secretID,
            secretStorage: secretStorage,
            timeoutSeconds: timeoutSeconds,
            contextWindowTokens: contextWindowTokens
        )
    }

    public static var openAI: AIProviderProfile {
        .init(name: "OpenAI", baseURL: URL(string: "https://api.openai.com/v1")!,
              dialect: .responses, isDefault: true)
    }

    public static var deepSeek: AIProviderProfile {
        .init(name: "DeepSeek", baseURL: URL(string: "https://api.deepseek.com/v1")!,
              dialect: .chatCompletions, modelID: "deepseek-v4-pro", isDefault: true)
    }

    public static var ollama: AIProviderProfile {
        .init(name: "Ollama", baseURL: URL(string: "http://127.0.0.1:11434/v1")!,
              dialect: .chatCompletions)
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, baseURL, dialect, modelID, secretID, secretStorage
        case timeoutSeconds, contextWindowTokens, isDefault
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        name = try container.decodeIfPresent(String.self, forKey: .name) ?? "AI Provider"
        baseURL = try container.decode(URL.self, forKey: .baseURL)
        dialect = try container.decodeIfPresent(AIAPIDialect.self, forKey: .dialect)
            ?? .chatCompletions
        modelID = try container.decodeIfPresent(String.self, forKey: .modelID) ?? ""
        secretID = try container.decodeIfPresent(String.self, forKey: .secretID)
        secretStorage = try container.decodeIfPresent(SecretStorage.self, forKey: .secretStorage)
            ?? .sunShell
        timeoutSeconds = max(
            1,
            try container.decodeIfPresent(Int.self, forKey: .timeoutSeconds) ?? 60
        )
        contextWindowTokens = max(
            1,
            try container.decodeIfPresent(Int.self, forKey: .contextWindowTokens)
                ?? Self.defaultContextWindowTokens
        )
        isDefault = try container.decodeIfPresent(Bool.self, forKey: .isDefault) ?? false
    }
}

/// Immutable, credential-free provider settings captured by a Native Agent.
///
/// `secretID` remains an opaque reference into local secure storage. The
/// referenced bytes are never encoded into a session, model request, command,
/// or remote environment.
public struct AIProviderProfileSnapshot: Codable, Hashable, Sendable {
    public var profileID: UUID
    public var name: String
    public var baseURL: URL
    public var dialect: AIAPIDialect
    public var modelID: String
    public var secretID: String?
    public var secretStorage: SecretStorage
    public var timeoutSeconds: Int
    public var contextWindowTokens: Int

    public init(
        profileID: UUID,
        name: String,
        baseURL: URL,
        dialect: AIAPIDialect,
        modelID: String,
        secretID: String? = nil,
        secretStorage: SecretStorage = .sunShell,
        timeoutSeconds: Int = 60,
        contextWindowTokens: Int = AIProviderProfile.defaultContextWindowTokens
    ) {
        self.profileID = profileID
        self.name = name
        self.baseURL = baseURL
        self.dialect = dialect
        self.modelID = modelID
        self.secretID = secretID
        self.secretStorage = secretStorage
        self.timeoutSeconds = max(1, timeoutSeconds)
        self.contextWindowTokens = max(1, contextWindowTokens)
    }

    private enum CodingKeys: String, CodingKey {
        case profileID, name, baseURL, dialect, modelID, secretID, secretStorage
        case timeoutSeconds, contextWindowTokens
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        profileID = try container.decodeIfPresent(UUID.self, forKey: .profileID) ?? UUID()
        name = try container.decodeIfPresent(String.self, forKey: .name) ?? "AI Provider"
        baseURL = try container.decode(URL.self, forKey: .baseURL)
        dialect = try container.decodeIfPresent(AIAPIDialect.self, forKey: .dialect)
            ?? .chatCompletions
        modelID = try container.decodeIfPresent(String.self, forKey: .modelID) ?? ""
        secretID = try container.decodeIfPresent(String.self, forKey: .secretID)
        secretStorage = try container.decodeIfPresent(SecretStorage.self, forKey: .secretStorage)
            ?? .sunShell
        timeoutSeconds = max(
            1,
            try container.decodeIfPresent(Int.self, forKey: .timeoutSeconds) ?? 60
        )
        contextWindowTokens = max(
            1,
            try container.decodeIfPresent(Int.self, forKey: .contextWindowTokens)
                ?? AIProviderProfile.defaultContextWindowTokens
        )
    }
}

public struct AIModel: Identifiable, Codable, Hashable, Sendable {
    public var id: String
    public var name: String
    public init(id: String, name: String? = nil) { self.id = id; self.name = name ?? id }
}

public enum AIMessageRole: String, Codable, Sendable { case user, assistant }
public enum AIContextSource: String, Codable, Sendable {
    case terminalSelection
    case terminalSnapshot
    case workspaceNotes
    case localFile
    case remoteFile
}

public struct AIContextAttachment: Identifiable, Codable, Hashable, Sendable {
    public var id: UUID
    public var source: AIContextSource
    public var title: String
    public var content: String
    public var createdAt: Date

    public init(id: UUID = UUID(), source: AIContextSource, title: String,
                content: String, createdAt: Date = .now) {
        self.id = id; self.source = source; self.title = title; self.content = content; self.createdAt = createdAt
    }

    public var byteCount: Int { content.utf8.count }
}

public struct AIMessage: Identifiable, Codable, Hashable, Sendable {
    public var id: UUID
    public var role: AIMessageRole
    public var content: String
    public var attachments: [AIContextAttachment]
    public var createdAt: Date

    public init(id: UUID = UUID(), role: AIMessageRole, content: String,
                attachments: [AIContextAttachment] = [], createdAt: Date = .now) {
        self.id = id; self.role = role; self.content = content
        self.attachments = attachments; self.createdAt = createdAt
    }
}

public struct AIConversation: Identifiable, Codable, Hashable, Sendable {
    public var id: UUID
    public var workspaceID: UUID
    public var title: String
    public var providerProfileID: UUID?
    /// The built-in Agent context attached to this Sidebar AI conversation.
    /// External Codex/Claude sessions are never stored here.
    public var agentSessionID: UUID?
    public var messages: [AIMessage]
    public var createdAt: Date
    public var updatedAt: Date

    public init(id: UUID = UUID(), workspaceID: UUID, title: String = "New conversation",
                providerProfileID: UUID? = nil, agentSessionID: UUID? = nil,
                messages: [AIMessage] = [],
                createdAt: Date = .now, updatedAt: Date = .now) {
        self.id = id; self.workspaceID = workspaceID; self.title = title
        self.providerProfileID = providerProfileID
        self.agentSessionID = agentSessionID
        self.messages = messages
        self.createdAt = createdAt; self.updatedAt = updatedAt
    }
}

public struct AIChatRequest: Sendable {
    public var model: String
    public var messages: [AIMessage]
    public var systemPrompt: String
    public init(model: String, messages: [AIMessage], systemPrompt: String) {
        self.model = model; self.messages = messages; self.systemPrompt = systemPrompt
    }
}

public enum AIStreamEvent: Sendable, Equatable {
    case textDelta(String)
    case reasoningDelta(String)
    case completed
}

public protocol AIProvider: Sendable {
    func fetchModels() async throws -> [AIModel]
    func stream(request: AIChatRequest) -> AsyncThrowingStream<AIStreamEvent, Error>
}

public enum AIError: LocalizedError, Equatable, Sendable {
    case invalidEndpoint
    case insecureEndpoint
    case missingAPIKey
    case missingModel
    case attachmentTooLarge
    case contextTooLarge
    case binaryFile
    case invalidResponse
    case requestFailed(Int, String)

    public var errorDescription: String? {
        switch self {
        case .invalidEndpoint: "The AI provider URL is invalid."
        case .insecureEndpoint: "Remote AI providers must use HTTPS. HTTP is allowed only for this Mac."
        case .missingAPIKey: "This AI provider needs an API key."
        case .missingModel: "Choose or enter a model before sending."
        case .attachmentTooLarge: "Each AI context attachment must be 32 KB or smaller."
        case .contextTooLarge: "AI context attachments must be 64 KB or smaller in total."
        case .binaryFile: "Only UTF-8 text files can be attached to AI."
        case .invalidResponse: "The AI provider returned an invalid response."
        case .requestFailed(let status, let message): "AI request failed (HTTP \(status)): \(message)"
        }
    }
}

public enum AIContextSanitizer {
    public static let attachmentLimit = 32 * 1024
    public static let totalLimit = 64 * 1024

    public static func sanitize(_ value: String) -> String {
        var result = value
        let patterns = [
            #"\u001B\[[0-?]*[ -/]*[@-~]"#,
            #"\u001B\][^\u0007]*(?:\u0007|\u001B\\)"#
        ]
        for pattern in patterns {
            guard let expression = try? NSRegularExpression(pattern: pattern) else { continue }
            let range = NSRange(result.startIndex..<result.endIndex, in: result)
            result = expression.stringByReplacingMatches(in: result, range: range, withTemplate: "")
        }
        return result.replacingOccurrences(of: "\r\n", with: "\n")
    }

    public static func attachment(source: AIContextSource, title: String, text: String) throws -> AIContextAttachment {
        let clean = sanitize(text)
        guard clean.utf8.count <= attachmentLimit else { throw AIError.attachmentTooLarge }
        return .init(source: source, title: title, content: clean)
    }

    public static func validateTotal(_ attachments: [AIContextAttachment]) throws {
        guard attachments.reduce(0, { $0 + $1.byteCount }) <= totalLimit else { throw AIError.contextTooLarge }
    }

    public static func decodeText(_ data: Data) throws -> String {
        guard !data.prefix(8_192).contains(0), let value = String(data: data, encoding: .utf8) else {
            throw AIError.binaryFile
        }
        return value
    }
}

public actor AIConversationStore {
    private struct Catalog: Codable { var conversations: [AIConversation] }
    public let fileURL: URL

    public init(baseDirectory: URL? = nil) {
        let root = baseDirectory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appending(path: "TaskShell/AI", directoryHint: .isDirectory)
        fileURL = root.appending(path: "conversations-v1.json")
    }

    public func load() throws -> [AIConversation] {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return [] }
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(Catalog.self, from: Data(contentsOf: fileURL)).conversations
    }

    public func save(_ conversations: [AIConversation]) throws {
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(),
                                                withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601; encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(Catalog(conversations: conversations)).write(to: fileURL,
                                                                        options: [.atomic, .completeFileProtection])
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
    }

    public func delete(workspaceID: UUID, from conversations: [AIConversation]) throws -> [AIConversation] {
        let result = conversations.filter { $0.workspaceID != workspaceID }
        try save(result); return result
    }
}

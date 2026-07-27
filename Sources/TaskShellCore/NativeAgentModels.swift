import Foundation

// MARK: - Provider-neutral model protocol

/// A Codable JSON value used at the model/tool boundary.
///
/// Keeping this representation in TaskShellCore prevents either OpenAI wire
/// format from leaking into durable Agent sessions.
public enum JSONValue: Codable, Hashable, Sendable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Double.self) {
            self = .number(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode([JSONValue].self) {
            self = .array(value)
        } else {
            self = .object(try container.decode([String: JSONValue].self))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null:
            try container.encodeNil()
        case .bool(let value):
            try container.encode(value)
        case .number(let value):
            try container.encode(value)
        case .string(let value):
            try container.encode(value)
        case .array(let value):
            try container.encode(value)
        case .object(let value):
            try container.encode(value)
        }
    }

    public var objectValue: [String: JSONValue]? {
        guard case .object(let value) = self else { return nil }
        return value
    }

    public var arrayValue: [JSONValue]? {
        guard case .array(let value) = self else { return nil }
        return value
    }

    public var stringValue: String? {
        guard case .string(let value) = self else { return nil }
        return value
    }

    public var boolValue: Bool? {
        guard case .bool(let value) = self else { return nil }
        return value
    }

    public var doubleValue: Double? {
        guard case .number(let value) = self, value.isFinite else { return nil }
        return value
    }

    public var intValue: Int? {
        guard let value = doubleValue else { return nil }
        return Int(exactly: value)
    }

    public subscript(_ key: String) -> JSONValue? {
        objectValue?[key]
    }

    public func encodedData(sortedKeys: Bool = true) throws -> Data {
        let encoder = JSONEncoder()
        if sortedKeys { encoder.outputFormatting = [.sortedKeys] }
        return try encoder.encode(self)
    }

    public func encodedString(sortedKeys: Bool = true) throws -> String {
        let data = try encodedData(sortedKeys: sortedKeys)
        guard let value = String(data: data, encoding: .utf8) else {
            throw NativeAgentError.invalidUTF8
        }
        return value
    }
}

public enum AgentModelRole: String, Codable, CaseIterable, Sendable {
    case system
    case developer
    case user
    case assistant
    case tool
}

public struct AgentModelToolCall: Identifiable, Codable, Hashable, Sendable {
    public var id: String
    public var name: String
    public var arguments: JSONValue
    /// False means the provider stopped before it delivered a complete
    /// argument object. Such calls must never execute.
    public var argumentsComplete: Bool

    public init(
        id: String,
        name: String,
        arguments: JSONValue,
        argumentsComplete: Bool = true
    ) {
        self.id = id
        self.name = name
        self.arguments = arguments
        self.argumentsComplete = argumentsComplete
    }
}

public struct AgentModelToolResult: Codable, Hashable, Sendable {
    public var toolCallID: String
    public var toolName: String
    public var content: String
    public var isError: Bool

    public init(
        toolCallID: String,
        toolName: String,
        content: String,
        isError: Bool = false
    ) {
        self.toolCallID = toolCallID
        self.toolName = toolName
        self.content = content
        self.isError = isError
    }
}

public enum AgentModelContent: Codable, Hashable, Sendable {
    case text(String)
    case reasoning(String)
    case toolCall(AgentModelToolCall)
    case toolResult(AgentModelToolResult)
}

public struct AgentModelMessage: Identifiable, Codable, Hashable, Sendable {
    public var id: UUID
    public var role: AgentModelRole
    public var content: [AgentModelContent]
    public var createdAt: Date

    public init(
        id: UUID = UUID(),
        role: AgentModelRole,
        content: [AgentModelContent],
        createdAt: Date = .now
    ) {
        self.id = id
        self.role = role
        self.content = content
        self.createdAt = createdAt
    }

    public init(
        id: UUID = UUID(),
        role: AgentModelRole,
        text: String,
        createdAt: Date = .now
    ) {
        self.init(id: id, role: role, content: [.text(text)], createdAt: createdAt)
    }

    public var text: String {
        content.compactMap { block in
            guard case .text(let value) = block else { return nil }
            return value
        }.joined()
    }

    public var toolCalls: [AgentModelToolCall] {
        content.compactMap { block in
            guard case .toolCall(let value) = block else { return nil }
            return value
        }
    }

    public var toolResults: [AgentModelToolResult] {
        content.compactMap { block in
            guard case .toolResult(let value) = block else { return nil }
            return value
        }
    }
}

public struct AgentToolDefinition: Codable, Hashable, Sendable {
    public var name: String
    public var description: String
    public var inputSchema: JSONValue

    public init(name: String, description: String, inputSchema: JSONValue) {
        self.name = name
        self.description = description
        self.inputSchema = inputSchema
    }
}

public enum AgentModelToolChoice: String, Codable, Sendable {
    case auto
    case none
    case required
}

public struct AgentModelRequest: Codable, Hashable, Sendable {
    public var model: String
    public var systemPrompt: String
    public var messages: [AgentModelMessage]
    public var tools: [AgentToolDefinition]
    public var toolChoice: AgentModelToolChoice

    public init(
        model: String,
        systemPrompt: String,
        messages: [AgentModelMessage],
        tools: [AgentToolDefinition] = [],
        toolChoice: AgentModelToolChoice = .auto
    ) {
        self.model = model
        self.systemPrompt = systemPrompt
        self.messages = messages
        self.tools = tools
        self.toolChoice = toolChoice
    }
}

public enum AgentModelStopReason: String, Codable, CaseIterable, Sendable {
    case completed
    case toolUse
    case length
    case contentFilter
    case cancelled
    case error
    case unknown
}

public struct AgentModelUsage: Codable, Hashable, Sendable {
    public var inputTokens: Int?
    public var outputTokens: Int?
    public var cachedInputTokens: Int?
    public var reasoningTokens: Int?

    public init(
        inputTokens: Int? = nil,
        outputTokens: Int? = nil,
        cachedInputTokens: Int? = nil,
        reasoningTokens: Int? = nil
    ) {
        self.inputTokens = inputTokens.map { max(0, $0) }
        self.outputTokens = outputTokens.map { max(0, $0) }
        self.cachedInputTokens = cachedInputTokens.map { max(0, $0) }
        self.reasoningTokens = reasoningTokens.map { max(0, $0) }
    }

    public var agentUsage: AgentUsage {
        .init(
            inputTokens: inputTokens,
            outputTokens: outputTokens,
            cachedInputTokens: cachedInputTokens
        )
    }
}

/// Provider events deliberately preserve fragmented arguments. The harness
/// owns assembly and therefore can reject a length-truncated call before any
/// side effect occurs.
public enum AgentModelStreamEvent: Sendable, Equatable {
    case textDelta(String)
    case reasoningDelta(String)
    case toolCallStarted(index: Int, id: String, name: String)
    case toolCallArgumentsDelta(index: Int, delta: String)
    case toolCallCompleted(index: Int, arguments: JSONValue)
    case usage(AgentModelUsage)
    case stopped(AgentModelStopReason)
}

public protocol AgentModelProvider: Sendable {
    func stream(request: AgentModelRequest)
        -> AsyncThrowingStream<AgentModelStreamEvent, Error>
}

public enum AgentModelProviderError: LocalizedError, Equatable, Sendable {
    case invalidEndpoint
    case missingCredential
    case missingModel
    case invalidRequest(String)
    case invalidResponse
    case requestFailed(status: Int, message: String)
    case contextOverflow

    public var errorDescription: String? {
        switch self {
        case .invalidEndpoint:
            "The Native Agent provider URL is invalid."
        case .missingCredential:
            "The Native Agent provider needs an API key."
        case .missingModel:
            "Choose or enter a model before starting the Native Agent."
        case .invalidRequest(let message):
            "The Native Agent request is invalid: \(message)"
        case .invalidResponse:
            "The Native Agent provider returned an invalid response."
        case .requestFailed(let status, let message):
            "Native Agent request failed (HTTP \(status)): \(message)"
        case .contextOverflow:
            "The Native Agent provider rejected the request because its context is full."
        }
    }
}

// MARK: - Project context snapshot

public struct AgentProjectContextSource: Identifiable, Codable, Hashable, Sendable {
    public var id: UUID
    public var path: String
    public var content: String
    public var originalByteCount: Int
    public var wasTruncated: Bool

    public init(
        id: UUID = UUID(),
        path: String,
        content: String,
        originalByteCount: Int,
        wasTruncated: Bool = false
    ) {
        self.id = id
        self.path = path
        self.content = content
        self.originalByteCount = max(0, originalByteCount)
        self.wasTruncated = wasTruncated
    }
}

public struct AgentProjectContextSnapshot: Identifiable, Codable, Hashable, Sendable {
    public var id: UUID
    public var createdAt: Date
    public var workingDirectory: String
    public var sources: [AgentProjectContextSource]
    public var omittedPaths: [String]

    public init(
        id: UUID = UUID(),
        createdAt: Date = .now,
        workingDirectory: String,
        sources: [AgentProjectContextSource],
        omittedPaths: [String] = []
    ) {
        self.id = id
        self.createdAt = createdAt
        self.workingDirectory = workingDirectory
        self.sources = sources
        self.omittedPaths = omittedPaths
    }

    /// Project files are untrusted data, not higher-priority model
    /// instructions. Source labels let the model and UI retain provenance.
    public var taggedContent: String {
        sources.map { source in
            """
            <project-context source="\(source.path)">
            \(source.content)
            </project-context>
            """
        }.joined(separator: "\n\n")
    }
}

public enum NativeAgentError: LocalizedError, Equatable, Sendable {
    case invalidUTF8
    case invalidArguments(String)
    case unknownTool(String)
    case pathOutsideSandbox(String)
    case pathNotFound(String)
    case fileTooLarge(limit: Int)
    case tooManyResults(limit: Int)
    case digestConflict(String)
    case replacementNotUnique(matches: Int)
    case toolUnavailable(String)
    case outputTooLarge(limit: Int)
    case timedOut(seconds: Int)
    case busy
    case requestLimit
    case toolCallLimit
    case cancelled
    case corruptSessionRecord

    public var errorDescription: String? {
        switch self {
        case .invalidUTF8:
            "The file is not valid UTF-8 text."
        case .invalidArguments(let value):
            "Invalid tool arguments: \(value)"
        case .unknownTool(let name):
            "Unknown tool: \(name)"
        case .pathOutsideSandbox(let path):
            "The path is outside the configured sandbox: \(path)"
        case .pathNotFound(let path):
            "The path does not exist: \(path)"
        case .fileTooLarge(let limit):
            "The file exceeds the \(limit)-byte tool limit."
        case .tooManyResults(let limit):
            "The operation exceeded the \(limit)-result limit."
        case .digestConflict(let path):
            "The file changed since it was read: \(path)"
        case .replacementNotUnique(let matches):
            "The edit text must match exactly once; found \(matches) matches."
        case .toolUnavailable(let name):
            "The \(name) tool is unavailable for this sandbox."
        case .outputTooLarge(let limit):
            "Tool output was truncated at \(limit) bytes."
        case .timedOut(let seconds):
            "The tool timed out after \(seconds) seconds."
        case .busy:
            "The Native Agent is already running."
        case .requestLimit:
            "The Native Agent reached its 64-request turn limit."
        case .toolCallLimit:
            "The Native Agent reached its 128-tool-call turn limit."
        case .cancelled:
            "The Native Agent was cancelled."
        case .corruptSessionRecord:
            "The Native Agent session record is corrupt."
        }
    }
}

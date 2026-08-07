import Foundation

public enum AgentBackendKind: String, Codable, CaseIterable, Sendable {
    case sunShellNative
    case codexCLI
    case claudeCode
    case custom
}

public enum AgentExperience: String, Codable, CaseIterable, Sendable {
    case native
    case terminal
}

public enum AgentApprovalPolicy: String, Codable, CaseIterable, Sendable {
    case untrusted
    case onRequest
    case never
}

public enum AgentSandboxPolicy: String, Codable, CaseIterable, Sendable {
    case readOnly
    case workspaceWrite
    case dangerFullAccess
}

public struct AgentCapabilities: OptionSet, Codable, Hashable, Sendable {
    public let rawValue: UInt64

    public init(rawValue: UInt64) { self.rawValue = rawValue }

    public static let textStreaming = AgentCapabilities(rawValue: 1 << 0)
    public static let reasoning = AgentCapabilities(rawValue: 1 << 1)
    public static let toolEvents = AgentCapabilities(rawValue: 1 << 2)
    public static let approvals = AgentCapabilities(rawValue: 1 << 3)
    public static let resume = AgentCapabilities(rawValue: 1 << 4)
    public static let fileChanges = AgentCapabilities(rawValue: 1 << 5)
    public static let usage = AgentCapabilities(rawValue: 1 << 6)
    public static let images = AgentCapabilities(rawValue: 1 << 7)
    public static let worktrees = AgentCapabilities(rawValue: 1 << 8)
    public static let mcp = AgentCapabilities(rawValue: 1 << 9)
    public static let tmux = AgentCapabilities(rawValue: 1 << 10)
    public static let git = AgentCapabilities(rawValue: 1 << 11)
    public static let appServer = AgentCapabilities(rawValue: 1 << 12)
    public static let execJSON = AgentCapabilities(rawValue: 1 << 13)
    public static let streamJSON = AgentCapabilities(rawValue: 1 << 14)
    public static let inputQueue = AgentCapabilities(rawValue: 1 << 15)
    public static let contextCompaction = AgentCapabilities(rawValue: 1 << 16)
    public static let projectContextReload = AgentCapabilities(rawValue: 1 << 17)
    public static let localExecution = AgentCapabilities(rawValue: 1 << 18)
    public static let remoteExecution = AgentCapabilities(rawValue: 1 << 19)

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        rawValue = try container.decode(UInt64.self)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

public struct AgentDriverInfo: Codable, Hashable, Sendable {
    public var backend: AgentBackendKind
    /// External CLI backends expose their executable. In-process backends do
    /// not have one and intentionally persist `nil`.
    public var executableURL: URL?
    public var version: String
    public var capabilities: AgentCapabilities

    public init(backend: AgentBackendKind, executableURL: URL? = nil, version: String,
                capabilities: AgentCapabilities = []) {
        self.backend = backend; self.executableURL = executableURL
        self.version = version; self.capabilities = capabilities
    }
}

public struct AgentSecretReference: Codable, Hashable, Sendable {
    public var id: String
    public var storage: SecretStorage

    public init(id: String, storage: SecretStorage) {
        self.id = id; self.storage = storage
    }
}

public enum AgentEnvironmentValue: Codable, Hashable, Sendable {
    case literal(String)
    case secretReference(AgentSecretReference)

    public var redactedDescription: String {
        switch self {
        case .literal(let value): value
        case .secretReference: AgentSecretRedactor.placeholder
        }
    }
}

public enum AgentSecretRedactor {
    public static let placeholder = "<redacted>"

    public static func redact(_ value: String, secrets: some Sequence<String>) -> String {
        let candidates = Set(secrets.filter { !$0.isEmpty }).sorted { $0.count > $1.count }
        return candidates.reduce(value) { partial, secret in
            partial.replacingOccurrences(of: secret, with: placeholder)
        }
    }
}

public struct AgentLaunchConfiguration: Codable, Hashable, Sendable {
    public var backend: AgentBackendKind
    public var workingDirectory: String
    public var model: String?
    public var effort: String?
    public var approvalPolicy: AgentApprovalPolicy
    public var sandboxPolicy: AgentSandboxPolicy
    public var additionalDirectories: [String]
    public var environment: [String: AgentEnvironmentValue]
    /// Immutable provider metadata captured when the session is created.
    /// The optional credential is only an opaque local secret reference.
    public var apiProfile: AgentAPIProfileSnapshot?
    /// Provider settings for the in-process SunShell Native backend. This
    /// snapshot never includes plaintext API credentials.
    public var aiProviderProfile: AIProviderProfileSnapshot?

    public init(backend: AgentBackendKind, workingDirectory: String, model: String? = nil,
                effort: String? = nil, approvalPolicy: AgentApprovalPolicy = .onRequest,
                sandboxPolicy: AgentSandboxPolicy = .readOnly,
                additionalDirectories: [String] = [],
                environment: [String: AgentEnvironmentValue] = [:],
                apiProfile: AgentAPIProfileSnapshot? = nil,
                aiProviderProfile: AIProviderProfileSnapshot? = nil) {
        self.backend = backend; self.workingDirectory = workingDirectory
        self.model = model; self.effort = effort; self.approvalPolicy = approvalPolicy
        self.sandboxPolicy = sandboxPolicy; self.additionalDirectories = additionalDirectories
        self.environment = environment
        self.apiProfile = apiProfile
        self.aiProviderProfile = aiProviderProfile
    }
}

public enum AgentSessionState: String, Codable, CaseIterable, Sendable {
    case idle
    case starting
    case running
    case awaitingApproval
    case awaitingUserInput
    case cancelling
    case completed
    case cancelled
    case failed
    case interrupted
}

public enum AgentTurnState: String, Codable, CaseIterable, Sendable {
    case queued
    case running
    case awaitingApproval
    case awaitingUserInput
    case completed
    case cancelled
    case failed
}

public enum AgentOutputStream: String, Codable, Sendable {
    case stdout
    case stderr
}

public struct AgentToolInvocation: Codable, Hashable, Sendable {
    public var id: String
    public var name: String
    public var inputSummary: String?

    public init(id: String, name: String, inputSummary: String? = nil) {
        self.id = id; self.name = name; self.inputSummary = inputSummary
    }
}

public struct AgentCommandExecution: Codable, Hashable, Sendable {
    public var id: String
    /// This string is safe to display and persist. Drivers must redact secrets
    /// before constructing the value.
    public var redactedCommand: String
    public var workingDirectory: String?

    public init(id: String, redactedCommand: String, workingDirectory: String? = nil) {
        self.id = id; self.redactedCommand = redactedCommand
        self.workingDirectory = workingDirectory
    }
}

public enum AgentFileChangeKind: String, Codable, Sendable {
    case created
    case modified
    case deleted
    case renamed
}

public struct AgentFileChange: Codable, Hashable, Sendable {
    public var path: String
    public var kind: AgentFileChangeKind
    public var patch: String?

    public init(path: String, kind: AgentFileChangeKind, patch: String? = nil) {
        self.path = path; self.kind = kind; self.patch = patch
    }
}

public enum AgentApprovalKind: String, Codable, Sendable {
    case command
    case fileChange
    case fileSystem
    case network
    case other
}

public struct AgentApprovalRequest: Identifiable, Codable, Hashable, Sendable {
    public var id: UUID
    public var kind: AgentApprovalKind
    public var title: String
    public var detail: String
    public var command: AgentCommandExecution?
    public var createdAt: Date

    public init(id: UUID = UUID(), kind: AgentApprovalKind, title: String,
                detail: String, command: AgentCommandExecution? = nil,
                createdAt: Date = .now) {
        self.id = id; self.kind = kind; self.title = title; self.detail = detail
        self.command = command; self.createdAt = createdAt
    }
}

public enum AgentApprovalDecision: String, Codable, Sendable {
    case approveOnce
    case approveForSession
    case deny
}

public struct AgentUserInputRequest: Identifiable, Codable, Hashable, Sendable {
    public var id: UUID
    public var prompt: String
    public var isSensitive: Bool

    public init(id: UUID = UUID(), prompt: String, isSensitive: Bool = false) {
        self.id = id; self.prompt = prompt; self.isSensitive = isSensitive
    }
}

public struct AgentUsage: Codable, Hashable, Sendable {
    public var inputTokens: Int?
    public var outputTokens: Int?
    public var cachedInputTokens: Int?
    public var costUSD: Double?

    public init(inputTokens: Int? = nil, outputTokens: Int? = nil,
                cachedInputTokens: Int? = nil, costUSD: Double? = nil) {
        self.inputTokens = inputTokens; self.outputTokens = outputTokens
        self.cachedInputTokens = cachedInputTokens; self.costUSD = costUSD
    }
}

public enum AgentQueuedInputKind: String, Codable, CaseIterable, Sendable {
    case steer
    case followUp
}

public struct AgentQueuedInput: Identifiable, Codable, Hashable, Sendable {
    public var id: UUID
    public var kind: AgentQueuedInputKind
    public var prompt: String
    public var createdAt: Date

    public init(
        id: UUID = UUID(),
        kind: AgentQueuedInputKind,
        prompt: String,
        createdAt: Date = .now
    ) {
        self.id = id
        self.kind = kind
        self.prompt = prompt
        self.createdAt = createdAt
    }
}

public struct AgentContextUsage: Codable, Hashable, Sendable {
    public var estimatedTokens: Int
    public var contextWindowTokens: Int
    public var reserveTokens: Int

    public init(estimatedTokens: Int, contextWindowTokens: Int, reserveTokens: Int) {
        self.estimatedTokens = max(0, estimatedTokens)
        self.contextWindowTokens = max(1, contextWindowTokens)
        self.reserveTokens = max(0, reserveTokens)
    }

    public var fraction: Double {
        min(1, Double(estimatedTokens) / Double(max(1, contextWindowTokens)))
    }
}

public struct AgentContextCompaction: Identifiable, Codable, Hashable, Sendable {
    public var id: UUID
    public var createdAt: Date
    public var summarizedMessageCount: Int
    public var retainedMessageCount: Int
    public var estimatedTokensBefore: Int
    public var estimatedTokensAfter: Int
    public var summary: String
    public var isManual: Bool

    public init(
        id: UUID = UUID(),
        createdAt: Date = .now,
        summarizedMessageCount: Int,
        retainedMessageCount: Int,
        estimatedTokensBefore: Int,
        estimatedTokensAfter: Int,
        summary: String,
        isManual: Bool
    ) {
        self.id = id
        self.createdAt = createdAt
        self.summarizedMessageCount = summarizedMessageCount
        self.retainedMessageCount = retainedMessageCount
        self.estimatedTokensBefore = estimatedTokensBefore
        self.estimatedTokensAfter = estimatedTokensAfter
        self.summary = summary
        self.isManual = isManual
    }
}

public enum AgentEventKind: Codable, Hashable, Sendable {
    case sessionMetadata(externalSessionID: String)
    case assistantTextDelta(String)
    case reasoningDelta(String)
    case toolStarted(AgentToolInvocation)
    case toolOutput(toolID: String, stream: AgentOutputStream, text: String)
    case toolFinished(toolID: String, succeeded: Bool, message: String?)
    case commandStarted(AgentCommandExecution)
    case commandOutput(commandID: String, stream: AgentOutputStream, text: String)
    case commandFinished(commandID: String, exitCode: Int32?)
    case fileChanged(AgentFileChange)
    case approvalRequested(AgentApprovalRequest)
    case approvalResolved(requestID: UUID, decision: AgentApprovalDecision)
    case userInputRequested(AgentUserInputRequest)
    case usage(AgentUsage)
    case inputQueued(AgentQueuedInput)
    case queuedInputConsumed(UUID)
    case queuedInputCancelled(UUID)
    case contextUsage(AgentContextUsage)
    case contextCompacted(AgentContextCompaction)
    case projectContextReloaded(AgentProjectContextSnapshot)
    case turnCompleted
    case failed(String)
}

public struct AgentEvent: Identifiable, Codable, Hashable, Sendable {
    public var id: UUID
    public var sessionID: UUID
    public var turnID: UUID?
    public var sequence: Int
    public var timestamp: Date
    public var kind: AgentEventKind

    public init(id: UUID = UUID(), sessionID: UUID, turnID: UUID? = nil,
                sequence: Int, timestamp: Date = .now, kind: AgentEventKind) {
        self.id = id; self.sessionID = sessionID; self.turnID = turnID
        self.sequence = sequence; self.timestamp = timestamp; self.kind = kind
    }
}

public struct AgentTurn: Identifiable, Codable, Hashable, Sendable {
    public var id: UUID
    public var prompt: String
    public var state: AgentTurnState
    public var events: [AgentEvent]
    public var startedAt: Date
    public var completedAt: Date?

    public init(id: UUID = UUID(), prompt: String, state: AgentTurnState = .queued,
                events: [AgentEvent] = [], startedAt: Date = .now,
                completedAt: Date? = nil) {
        self.id = id; self.prompt = prompt; self.state = state
        self.events = events; self.startedAt = startedAt; self.completedAt = completedAt
    }
}

public struct AgentSession: Identifiable, Codable, Hashable, Sendable {
    public var id: UUID
    public var workspaceID: UUID
    /// The saved HostProfile identity for a remote agent. Local structured
    /// agents leave this nil; display names are resolved by the app layer.
    public var hostID: UUID?
    public var externalSessionID: String?
    public var experience: AgentExperience
    public var isArchived: Bool
    public var driverInfo: AgentDriverInfo?
    /// Present for terminal-mode sessions so detaching a tab does not lose the
    /// durable tmux identity required to reattach later.
    public var terminalLaunch: RemoteAgentLaunch?
    public var configuration: AgentLaunchConfiguration
    public var state: AgentSessionState
    public var turns: [AgentTurn]
    public var createdAt: Date
    public var updatedAt: Date

    public init(id: UUID = UUID(), workspaceID: UUID, hostID: UUID? = nil,
                externalSessionID: String? = nil,
                experience: AgentExperience = .native,
                isArchived: Bool = false,
                driverInfo: AgentDriverInfo? = nil,
                terminalLaunch: RemoteAgentLaunch? = nil,
                configuration: AgentLaunchConfiguration,
                state: AgentSessionState = .idle, turns: [AgentTurn] = [],
                createdAt: Date = .now, updatedAt: Date = .now) {
        self.id = id; self.workspaceID = workspaceID; self.hostID = hostID
        self.externalSessionID = externalSessionID
        self.experience = experience; self.isArchived = isArchived
        self.driverInfo = driverInfo
        self.terminalLaunch = terminalLaunch
        self.configuration = configuration; self.state = state; self.turns = turns
        self.createdAt = createdAt; self.updatedAt = updatedAt
    }

    public var backend: AgentBackendKind { configuration.backend }

    private enum CodingKeys: String, CodingKey {
        case id, workspaceID, hostID, externalSessionID, experience, isArchived, driverInfo, terminalLaunch
        case configuration, state, turns, createdAt, updatedAt
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        workspaceID = try container.decode(UUID.self, forKey: .workspaceID)
        hostID = try container.decodeIfPresent(UUID.self, forKey: .hostID)
        externalSessionID = try container.decodeIfPresent(String.self, forKey: .externalSessionID)
        experience = try container.decodeIfPresent(AgentExperience.self, forKey: .experience) ?? .native
        isArchived = try container.decodeIfPresent(Bool.self, forKey: .isArchived) ?? false
        driverInfo = try container.decodeIfPresent(AgentDriverInfo.self, forKey: .driverInfo)
        terminalLaunch = try container.decodeIfPresent(RemoteAgentLaunch.self, forKey: .terminalLaunch)
        configuration = try container.decode(AgentLaunchConfiguration.self, forKey: .configuration)
        state = try container.decodeIfPresent(AgentSessionState.self, forKey: .state) ?? .idle
        turns = try container.decodeIfPresent([AgentTurn].self, forKey: .turns) ?? []
        createdAt = try container.decodeIfPresent(Date.self, forKey: .createdAt) ?? .now
        updatedAt = try container.decodeIfPresent(Date.self, forKey: .updatedAt) ?? createdAt
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(workspaceID, forKey: .workspaceID)
        try container.encodeIfPresent(hostID, forKey: .hostID)
        try container.encodeIfPresent(externalSessionID, forKey: .externalSessionID)
        try container.encode(experience, forKey: .experience)
        try container.encode(isArchived, forKey: .isArchived)
        try container.encodeIfPresent(driverInfo, forKey: .driverInfo)
        try container.encodeIfPresent(terminalLaunch, forKey: .terminalLaunch)
        try container.encode(configuration, forKey: .configuration)
        try container.encode(state, forKey: .state)
        try container.encode(turns, forKey: .turns)
        try container.encode(createdAt, forKey: .createdAt)
        try container.encode(updatedAt, forKey: .updatedAt)
    }
}

public struct AgentDriverSession: Codable, Hashable, Sendable {
    public var id: UUID
    public var hostID: UUID?
    public var externalSessionID: String?

    public init(id: UUID, hostID: UUID? = nil, externalSessionID: String? = nil) {
        self.id = id; self.hostID = hostID; self.externalSessionID = externalSessionID
    }
}

public enum AgentInput: Codable, Hashable, Sendable {
    case prompt(String)
    case enqueue(AgentQueuedInput)
    case cancelQueuedInput(UUID)
    case compactContext
    case reloadProjectContext
    case approval(requestID: UUID, decision: AgentApprovalDecision)
    case userResponse(requestID: UUID, text: String)
    case cancel
}

public protocol AgentDriver: Sendable {
    var backend: AgentBackendKind { get }
    func probe() async throws -> AgentDriverInfo
    func start(session: AgentSession) async throws -> AgentDriverSession
    func resume(session: AgentSession) async throws -> AgentDriverSession
    func send(_ input: AgentInput, to session: AgentDriverSession) async throws
    func events(for session: AgentDriverSession) async -> AsyncThrowingStream<AgentEvent, Error>
    func close(_ session: AgentDriverSession, force: Bool) async
}

public struct AgentSessionArchive: Codable, Hashable, Sendable {
    public static let currentSchemaVersion = 1
    public var schemaVersion: Int
    public var sessions: [AgentSession]

    public init(schemaVersion: Int = currentSchemaVersion, sessions: [AgentSession] = []) {
        self.schemaVersion = schemaVersion; self.sessions = sessions
    }

    private enum CodingKeys: String, CodingKey { case schemaVersion, sessions }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try container.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 1
        sessions = try container.decodeIfPresent([AgentSession].self, forKey: .sessions) ?? []
    }
}

public struct AgentEventJournalEntry: Codable, Hashable, Sendable {
    public static let currentSchemaVersion = 1
    public var schemaVersion: Int
    public var event: AgentEvent

    public init(schemaVersion: Int = currentSchemaVersion, event: AgentEvent) {
        self.schemaVersion = schemaVersion; self.event = event
    }
}

public enum AgentSessionStoreError: LocalizedError, Equatable, Sendable {
    case unsupportedSchema(Int)
    case corruptJournal(UUID)

    public var errorDescription: String? {
        switch self {
        case .unsupportedSchema(let version):
            "The agent session schema \(version) is newer than this version of SunShell supports."
        case .corruptJournal(let sessionID):
            "The event journal for agent session \(sessionID.uuidString) is invalid."
        }
    }
}

public actor AgentSessionStore {
    public let fileURL: URL
    public let snapshotURL: URL
    public let eventDirectoryURL: URL
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    public init(baseDirectory: URL? = nil) {
        let root = baseDirectory ?? FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask
        )[0].appending(path: "TaskShell/Agents", directoryHint: .isDirectory)
        fileURL = root.appending(path: "sessions-v1.json")
        snapshotURL = root.appending(path: "sessions-recovery-v1.json")
        eventDirectoryURL = root.appending(path: "Events", directoryHint: .isDirectory)
        encoder = JSONEncoder(); encoder.dateEncodingStrategy = .deferredToDate
        encoder.outputFormatting = [.sortedKeys]
        decoder = JSONDecoder(); decoder.dateDecodingStrategy = .deferredToDate
    }

    public func load() throws -> AgentSessionArchive {
        let primaryExists = FileManager.default.fileExists(atPath: fileURL.path)
        let snapshotExists = FileManager.default.fileExists(atPath: snapshotURL.path)
        guard primaryExists || snapshotExists else { return .init() }
        let archive: AgentSessionArchive
        if primaryExists, let primary = try? decode(fileURL) {
            archive = primary
        } else if snapshotExists {
            archive = try decode(snapshotURL)
        } else {
            archive = try decode(fileURL)
        }
        guard archive.schemaVersion <= AgentSessionArchive.currentSchemaVersion else {
            throw AgentSessionStoreError.unsupportedSchema(archive.schemaVersion)
        }
        var migrated = archive
        migrated.schemaVersion = AgentSessionArchive.currentSchemaVersion
        return migrated
    }

    public func save(_ archive: AgentSessionArchive) throws {
        guard archive.schemaVersion <= AgentSessionArchive.currentSchemaVersion else {
            throw AgentSessionStoreError.unsupportedSchema(archive.schemaVersion)
        }
        if FileManager.default.fileExists(atPath: fileURL.path),
           let prior = try? Data(contentsOf: fileURL),
           (try? decoder.decode(AgentSessionArchive.self, from: prior)) != nil {
            try prepareDirectory()
            try prior.write(to: snapshotURL, options: [.atomic, .completeFileProtection])
            try protect(snapshotURL)
        }
        var current = archive
        current.schemaVersion = AgentSessionArchive.currentSchemaVersion
        try write(current, to: fileURL)
    }

    @discardableResult
    public func upsert(_ session: AgentSession) throws -> AgentSessionArchive {
        var archive = try load()
        if let index = archive.sessions.firstIndex(where: { $0.id == session.id }) {
            archive.sessions[index] = session
        } else {
            archive.sessions.append(session)
        }
        try save(archive)
        return archive
    }

    @discardableResult
    public func delete(_ sessionID: UUID) throws -> AgentSessionArchive {
        var archive = try load()
        archive.sessions.removeAll { $0.id == sessionID }
        try save(archive)
        try? FileManager.default.removeItem(at: eventURL(for: sessionID))
        return archive
    }

    /// Appends one complete, versioned JSON line. The actor serializes writers,
    /// so event streaming never rewrites the complete session catalog.
    public func appendEvent(_ event: AgentEvent) throws {
        try appendEvents([event])
    }

    /// Writes a stream batch with one open/seek/write/synchronize cycle. This
    /// keeps JSONL crash recovery semantics while avoiding an fsync per token.
    public func appendEvents(_ events: [AgentEvent], synchronize: Bool = true) throws {
        guard let sessionID = events.first?.sessionID else { return }
        guard events.allSatisfy({ $0.sessionID == sessionID }) else {
            throw AgentSessionStoreError.corruptJournal(sessionID)
        }
        try prepareEventDirectory()
        let url = eventURL(for: sessionID)
        let created = !FileManager.default.fileExists(atPath: url.path)
        if created {
            guard FileManager.default.createFile(atPath: url.path, contents: nil,
                                                 attributes: [.posixPermissions: 0o600]) else {
                throw CocoaError(.fileWriteUnknown)
            }
        }
        var data = Data()
        for event in events {
            data.append(try encoder.encode(AgentEventJournalEntry(event: event)))
            data.append(0x0A)
        }
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: data)
        if synchronize { try handle.synchronize() }
        if created { try protect(url) }
    }

    public func loadEvents(sessionID: UUID, limit: Int? = nil) throws -> [AgentEvent] {
        let url = eventURL(for: sessionID)
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        let data = try journalData(at: url, lineLimit: limit)
        let lines = data.split(separator: 0x0A, omittingEmptySubsequences: true)
        var events: [AgentEvent] = []
        events.reserveCapacity(lines.count)
        for (index, line) in lines.enumerated() {
            guard let entry = try? decoder.decode(AgentEventJournalEntry.self, from: Data(line)) else {
                // A crash can leave only the final append incomplete. Complete
                // prior lines remain recoverable; corruption in the middle is fatal.
                if index == lines.indices.last, data.last != 0x0A { break }
                throw AgentSessionStoreError.corruptJournal(sessionID)
            }
            guard entry.schemaVersion <= AgentEventJournalEntry.currentSchemaVersion else {
                throw AgentSessionStoreError.unsupportedSchema(entry.schemaVersion)
            }
            events.append(entry.event)
        }
        return events
    }

    private func journalData(at url: URL, lineLimit: Int?) throws -> Data {
        guard let lineLimit, lineLimit > 0 else { return try Data(contentsOf: url) }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let size = try handle.seekToEnd()
        guard size > 0 else { return Data() }
        let chunkSize: UInt64 = 64 * 1_024
        var offset = size
        var data = Data()
        var newlineCount = 0
        while offset > 0, newlineCount <= lineLimit {
            let length = min(chunkSize, offset)
            offset -= length
            try handle.seek(toOffset: offset)
            guard let chunk = try handle.read(upToCount: Int(length)), !chunk.isEmpty else { break }
            data.insert(contentsOf: chunk, at: 0)
            newlineCount += chunk.reduce(into: 0) { count, byte in
                if byte == 0x0A { count += 1 }
            }
        }
        let lines = data.split(separator: 0x0A, omittingEmptySubsequences: true)
        guard lines.count > lineLimit else { return data }
        let hadTrailingNewline = data.last == 0x0A
        let selected = lines.suffix(lineLimit)
        var tail = Data()
        for (index, line) in selected.enumerated() {
            tail.append(contentsOf: line)
            if index < selected.count - 1 || hadTrailingNewline { tail.append(0x0A) }
        }
        return tail
    }

    public func deleteEvents(sessionID: UUID) throws {
        let url = eventURL(for: sessionID)
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        try FileManager.default.removeItem(at: url)
    }

    private func decode(_ url: URL) throws -> AgentSessionArchive {
        try decoder.decode(AgentSessionArchive.self, from: Data(contentsOf: url))
    }

    private func write(_ archive: AgentSessionArchive, to url: URL) throws {
        try prepareDirectory()
        try encoder.encode(archive).write(to: url, options: [.atomic, .completeFileProtection])
        try protect(url)
    }

    private func prepareDirectory() throws {
        let directory = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
    }

    private func prepareEventDirectory() throws {
        try prepareDirectory()
        try FileManager.default.createDirectory(at: eventDirectoryURL, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try FileManager.default.setAttributes([.posixPermissions: 0o700],
                                              ofItemAtPath: eventDirectoryURL.path)
    }

    private func eventURL(for sessionID: UUID) -> URL {
        eventDirectoryURL.appending(path: "\(sessionID.uuidString.lowercased()).jsonl")
    }

    private func protect(_ url: URL) throws {
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}

public struct TmuxSessionIdentity: Identifiable, Codable, Hashable, Sendable {
    public var id: UUID

    public init(id: UUID = UUID()) { self.id = id }

    public var sessionName: String { "sunshell-agent-\(id.uuidString.lowercased())" }
}

public struct RemoteAgentCommand: Codable, Hashable, Sendable {
    public var executable: String
    public var arguments: [String]
    public var environment: [String: AgentEnvironmentValue]

    public init(executable: String, arguments: [String] = [],
                environment: [String: AgentEnvironmentValue] = [:]) {
        self.executable = executable; self.arguments = arguments; self.environment = environment
    }
}

public enum RemoteAgentPersistence: Codable, Hashable, Sendable {
    case direct
    case tmux(TmuxSessionIdentity)

    public func remappingTmuxIdentity() -> RemoteAgentPersistence {
        switch self {
        case .direct: .direct
        case .tmux: .tmux(TmuxSessionIdentity())
        }
    }
}

public enum RemoteAgentRestoreBehavior: String, Codable, CaseIterable, Sendable {
    case ask
    case reattach
    case never
}

public struct RemoteAgentLaunch: Codable, Hashable, Sendable {
    public var agentSessionID: UUID?
    public var backend: AgentBackendKind
    public var command: RemoteAgentCommand
    public var workingDirectory: String?
    public var persistence: RemoteAgentPersistence
    public var restoreBehavior: RemoteAgentRestoreBehavior

    public init(agentSessionID: UUID? = nil, backend: AgentBackendKind, command: RemoteAgentCommand,
                workingDirectory: String? = nil,
                persistence: RemoteAgentPersistence = .tmux(TmuxSessionIdentity()),
                restoreBehavior: RemoteAgentRestoreBehavior = .ask) {
        self.agentSessionID = agentSessionID
        self.backend = backend; self.command = command; self.workingDirectory = workingDirectory
        self.persistence = persistence; self.restoreBehavior = restoreBehavior
    }

    /// A direct SSH process cannot be reattached after its connection or the
    /// app has gone away. Treat an invalid persisted combination as never so
    /// restore cannot silently execute a new Agent turn.
    public var effectiveRestoreBehavior: RemoteAgentRestoreBehavior {
        if case .direct = persistence { return .never }
        return restoreBehavior
    }

    public func remappingTmuxIdentity() -> RemoteAgentLaunch {
        var copy = self
        copy.persistence = persistence.remappingTmuxIdentity()
        copy.agentSessionID = nil
        return copy
    }
}

public enum TerminalLaunchIntent: Codable, Hashable, Sendable {
    case loginShell
    case textEditor(path: String)
    case remoteAgent(RemoteAgentLaunch)

    public func remappingTmuxIdentity() -> TerminalLaunchIntent {
        switch self {
        case .loginShell: .loginShell
        case .textEditor(let path): .textEditor(path: path)
        case .remoteAgent(let launch): .remoteAgent(launch.remappingTmuxIdentity())
        }
    }
}

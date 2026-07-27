import Darwin
import Foundation

public enum NativeAgentTokenEstimator {
    /// Deliberately conservative for both Latin text and multi-byte scripts.
    public static func estimate(_ value: String) -> Int {
        max(value.count, (value.utf8.count + 3) / 4)
    }

    public static func estimate(_ value: JSONValue) -> Int {
        guard let text = try? value.encodedString() else { return 0 }
        return estimate(text)
    }

    public static func estimate(message: AgentModelMessage) -> Int {
        8 + message.content.reduce(0) { total, block in
            total + estimate(block: block)
        }
    }

    public static func estimate(block: AgentModelContent) -> Int {
        switch block {
        case .text(let value), .reasoning(let value):
            return 4 + estimate(value)
        case .toolCall(let call):
            return 12 + estimate(call.name) + estimate(call.arguments)
        case .toolResult(let result):
            return 12 + estimate(result.toolName) + estimate(result.content)
        }
    }

    public static func estimate(tool: AgentToolDefinition) -> Int {
        12 + estimate(tool.name) + estimate(tool.description) + estimate(tool.inputSchema)
    }

    public static func estimate(request: AgentModelRequest) -> Int {
        estimate(request.systemPrompt)
            + request.messages.reduce(0) { $0 + estimate(message: $1) }
            + request.tools.reduce(0) { $0 + estimate(tool: $1) }
    }
}

public enum NativeAgentContextPolicy {
    public static func reserveTokens(contextWindow: Int) -> Int {
        min(16_384, max(4_096, max(1, contextWindow) / 8))
    }

    public static func keepRecentTokens(contextWindow: Int) -> Int {
        let reserve = reserveTokens(contextWindow: contextWindow)
        return min(20_000, max(4_096, (max(1, contextWindow) - reserve) / 4))
    }

    public static func needsCompaction(estimatedTokens: Int, contextWindow: Int) -> Bool {
        estimatedTokens > max(0, contextWindow - reserveTokens(contextWindow: contextWindow))
    }

    /// Chooses a complete recent suffix without splitting a user turn or its
    /// tool-call/result exchanges. A single oversized turn remains intact.
    public static func recentSuffix(
        from messages: [AgentModelMessage],
        tokenBudget: Int
    ) -> ArraySlice<AgentModelMessage> {
        guard !messages.isEmpty else { return messages[...] }
        let groups = turnGroups(messages)
        var selectedGroupCount = 0
        var used = 0
        for group in groups.reversed() {
            let cost = group.reduce(0) { $0 + NativeAgentTokenEstimator.estimate(message: $1) }
            if selectedGroupCount > 0, used + cost > tokenBudget { break }
            selectedGroupCount += 1
            used += cost
        }
        let startGroup = max(0, groups.count - selectedGroupCount)
        let startID = groups[startGroup].first?.id
        guard let startID, let index = messages.firstIndex(where: { $0.id == startID }) else {
            return messages[...]
        }
        return messages[index...]
    }

    /// A user message and every assistant/tool message through the next user
    /// message form one indivisible turn. Leading checkpoint or recovery
    /// messages form their own group.
    private static func turnGroups(
        _ messages: [AgentModelMessage]
    ) -> [[AgentModelMessage]] {
        var groups: [[AgentModelMessage]] = []
        var current: [AgentModelMessage] = []
        for message in messages {
            if message.role == .user, !current.isEmpty {
                groups.append(current)
                current = []
            }
            current.append(message)
        }
        if !current.isEmpty { groups.append(current) }
        return groups
    }
}

/// Discovers repository guidance without invoking a shell or following project
/// content as executable instructions.
public struct AgentProjectContextLoader: @unchecked Sendable {
    public static let maximumFileBytes = 32 * 1_024
    public static let maximumTotalBytes = 128 * 1_024

    public var fileManager: FileManager

    public init(fileManager: FileManager = .default) {
        self.fileManager = fileManager
    }

    public func load(
        workingDirectory: String,
        contextWindowTokens: Int
    ) -> AgentProjectContextSnapshot {
        let expandedWorkingDirectory = (workingDirectory as NSString)
            .expandingTildeInPath
        var workingURL = URL(
            fileURLWithPath: expandedWorkingDirectory,
            isDirectory: true
        )
            .standardizedFileURL
        if fileManager.fileExists(atPath: workingURL.path) {
            workingURL = workingURL.resolvingSymlinksInPath().standardizedFileURL
        }
        let directories = discoveryDirectories(from: workingURL)
        let candidates = directories.flatMap { directory in
            ["AGENTS.md", "CLAUDE.md"].map { directory.appending(path: $0) }
        }.filter { fileManager.fileExists(atPath: $0.path) }

        // Allocate closest-to-cwd sources first. The result is later restored
        // to root-to-cwd order so precedence is visible and deterministic.
        let tokenBudget = max(0, contextWindowTokens / 4)
        let byteBudget = tokenBudget >= Self.maximumTotalBytes / 4
            ? Self.maximumTotalBytes
            : tokenBudget * 4
        var remainingBytes = byteBudget
        var remainingTokens = tokenBudget
        var accepted: [String: AgentProjectContextSource] = [:]
        var omitted: [String] = []

        for url in candidates.reversed() {
            guard remainingBytes > 0, remainingTokens > 0,
                  let value = readInstructionFile(at: url) else {
                omitted.append(url.path)
                continue
            }
            let data = value.data
            let size = value.originalByteCount
            let perFile = min(data.count, Self.maximumFileBytes)
            let allowedBytes = min(perFile, remainingBytes)
            guard allowedBytes > 0 else {
                omitted.append(url.path)
                continue
            }
            var prefix = Data(data.prefix(allowedBytes))
            var content = String(data: prefix, encoding: .utf8)
            for _ in 0..<3 where content == nil && !prefix.isEmpty
                && size > prefix.count {
                prefix.removeLast()
                content = String(data: prefix, encoding: .utf8)
            }
            guard var content else {
                omitted.append(url.path)
                continue
            }
            let estimated = NativeAgentTokenEstimator.estimate(content)
            if estimated > remainingTokens {
                content = prefixForTokenBudget(content, budget: remainingTokens)
            }
            guard !content.isEmpty else {
                omitted.append(url.path)
                continue
            }
            let consumedBytes = content.utf8.count
            let consumedTokens = NativeAgentTokenEstimator.estimate(content)
            accepted[url.path] = .init(
                path: url.path,
                content: content,
                originalByteCount: size,
                wasTruncated: consumedBytes < size
            )
            remainingBytes -= consumedBytes
            remainingTokens -= consumedTokens
        }

        return .init(
            workingDirectory: workingURL.path,
            sources: candidates.compactMap { accepted[$0.path] },
            omittedPaths: candidates.map(\.path).filter { accepted[$0] == nil }
                + omitted.filter { !candidates.map(\.path).contains($0) }
        )
    }

    /// Open without following the final symbolic-link component. A
    /// repository-controlled instruction symlink must not turn automatic
    /// discovery into a read of an unrelated local secret.
    private func readInstructionFile(
        at url: URL
    ) -> (data: Data, originalByteCount: Int)? {
        let descriptor = url.path.withCString {
            Darwin.open($0, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        }
        guard descriptor >= 0 else { return nil }
        defer { Darwin.close(descriptor) }

        var information = stat()
        guard Darwin.fstat(descriptor, &information) == 0,
              information.st_mode & S_IFMT == S_IFREG,
              information.st_size >= 0,
              information.st_size <= off_t(Int.max) else {
            return nil
        }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 8 * 1_024)
        while data.count < Self.maximumFileBytes {
            let requested = min(
                buffer.count,
                Self.maximumFileBytes - data.count
            )
            let count = Darwin.read(descriptor, &buffer, requested)
            if count == 0 { break }
            if count < 0 {
                if errno == EINTR { continue }
                return nil
            }
            data.append(contentsOf: buffer.prefix(count))
        }
        return (data, Int(information.st_size))
    }

    private func discoveryDirectories(from workingURL: URL) -> [URL] {
        let ancestors = ancestorDirectories(from: workingURL)
        if let gitRootIndex = ancestors.firstIndex(where: {
            fileManager.fileExists(atPath: $0.appending(path: ".git").path)
        }) {
            return Array(ancestors[0...gitRootIndex].reversed())
        }
        return ancestors.reversed()
    }

    /// Cwd first, then its ancestors. Stop before a filesystem loop.
    private func ancestorDirectories(from source: URL) -> [URL] {
        var result: [URL] = []
        var current = source.standardizedFileURL
        var seen: Set<String> = []
        while seen.insert(current.path).inserted {
            result.append(current)
            let parent = current.deletingLastPathComponent()
            if parent.path == current.path { break }
            current = parent
        }
        return result
    }

    private func prefixForTokenBudget(_ value: String, budget: Int) -> String {
        guard budget > 0 else { return "" }
        if NativeAgentTokenEstimator.estimate(value) <= budget { return value }
        var lower = 0
        var upper = value.count
        while lower < upper {
            let middle = (lower + upper + 1) / 2
            let end = value.index(value.startIndex, offsetBy: middle)
            if NativeAgentTokenEstimator.estimate(String(value[..<end])) <= budget {
                lower = middle
            } else {
                upper = middle - 1
            }
        }
        let end = value.index(value.startIndex, offsetBy: lower)
        return String(value[..<end])
    }
}

// MARK: - Durable canonical JSONL

public struct NativeAgentToolExecutionRecord: Codable, Hashable, Sendable {
    public var toolCall: AgentModelToolCall
    public var result: AgentModelToolResult?

    public init(toolCall: AgentModelToolCall, result: AgentModelToolResult? = nil) {
        self.toolCall = toolCall
        self.result = result
    }
}

public enum NativeAgentRecordKind: Codable, Hashable, Sendable {
    case message(AgentModelMessage)
    case projectContext(AgentProjectContextSnapshot)
    case toolStarted(NativeAgentToolExecutionRecord)
    case toolFinished(NativeAgentToolExecutionRecord)
    case queued(AgentQueuedInput)
    case queueCancelled(UUID)
    case queueConsumed(UUID)
    case queuedInputApplied(input: AgentQueuedInput, message: AgentModelMessage)
    case compaction(AgentContextCompaction)
}

public struct NativeAgentSessionRecord: Identifiable, Codable, Hashable, Sendable {
    public static let currentVersion = 1

    public var version: Int
    public var id: UUID
    public var parentID: UUID?
    public var timestamp: Date
    public var kind: NativeAgentRecordKind

    public init(
        version: Int = currentVersion,
        id: UUID = UUID(),
        parentID: UUID? = nil,
        timestamp: Date = .now,
        kind: NativeAgentRecordKind
    ) {
        self.version = version
        self.id = id
        self.parentID = parentID
        self.timestamp = timestamp
        self.kind = kind
    }
}

public struct NativeAgentRecovery: Sendable, Equatable {
    public var records: [NativeAgentSessionRecord]
    public var ignoredIncompleteTail: Bool
    /// Tool executions that reached a durable finish record but whose tool
    /// result message was not appended before the process stopped.
    public var completedToolResults: [AgentModelToolResult]
    public var interruptedToolResults: [AgentModelToolResult]
    public var recoveredToolExecutions: [NativeAgentRecoveredToolExecution]

    public init(
        records: [NativeAgentSessionRecord],
        ignoredIncompleteTail: Bool = false,
        completedToolResults: [AgentModelToolResult] = [],
        interruptedToolResults: [AgentModelToolResult] = [],
        recoveredToolExecutions: [NativeAgentRecoveredToolExecution] = []
    ) {
        self.records = records
        self.ignoredIncompleteTail = ignoredIncompleteTail
        self.completedToolResults = completedToolResults
        self.interruptedToolResults = interruptedToolResults
        self.recoveredToolExecutions = recoveredToolExecutions
    }
}

public struct NativeAgentRecoveredToolExecution: Sendable, Equatable {
    public var toolCall: AgentModelToolCall
    public var result: AgentModelToolResult
    public var requiresFinishRecord: Bool

    public init(
        toolCall: AgentModelToolCall,
        result: AgentModelToolResult,
        requiresFinishRecord: Bool
    ) {
        self.toolCall = toolCall
        self.result = result
        self.requiresFinishRecord = requiresFinishRecord
    }
}

/// Minimal persistence boundary used by the harness. Keeping it explicit
/// permits deterministic crash/reentrancy tests without weakening the
/// production store's actor isolation.
public protocol NativeAgentSessionStoring: Sendable {
    func append(
        _ record: NativeAgentSessionRecord,
        sessionID: UUID
    ) async throws
    func load(sessionID: UUID) async throws -> NativeAgentRecovery
}

public actor NativeAgentSessionStore: NativeAgentSessionStoring {
    public let directoryURL: URL
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    public init(baseDirectory: URL? = nil) {
        directoryURL = baseDirectory ?? FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        )[0].appending(path: "TaskShell/Agents/Native", directoryHint: .isDirectory)
        encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
    }

    public func append(_ record: NativeAgentSessionRecord, sessionID: UUID) throws {
        try prepareDirectory()
        let url = fileURL(sessionID: sessionID)
        let created = !FileManager.default.fileExists(atPath: url.path)
        if created {
            guard FileManager.default.createFile(
                atPath: url.path,
                contents: nil,
                attributes: [.posixPermissions: 0o600]
            ) else {
                throw CocoaError(.fileWriteUnknown)
            }
        }
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.seekToEnd()
        var data = try encoder.encode(record)
        data.append(0x0A)
        try handle.write(contentsOf: data)
        try handle.synchronize()
        try protect(url)
    }

    public func load(sessionID: UUID) throws -> NativeAgentRecovery {
        let url = fileURL(sessionID: sessionID)
        guard FileManager.default.fileExists(atPath: url.path) else {
            return .init(records: [])
        }
        try prepareDirectory()
        try protect(url)
        let data = try Data(contentsOf: url)
        var lines = data.isEmpty
            ? []
            : data.split(separator: 0x0A, omittingEmptySubsequences: false)
        if data.last == 0x0A, !lines.isEmpty {
            lines.removeLast()
        }
        var records: [NativeAgentSessionRecord] = []
        var recordIDs: Set<UUID> = []
        var ignoredTail = false
        for (index, line) in lines.enumerated() {
            guard !line.isEmpty else {
                throw NativeAgentError.corruptSessionRecord
            }
            do {
                let record = try decoder.decode(NativeAgentSessionRecord.self, from: Data(line))
                guard record.version >= 1,
                      record.version <= NativeAgentSessionRecord.currentVersion,
                      record.parentID.map(recordIDs.contains) ?? true,
                      recordIDs.insert(record.id).inserted,
                      Self.hasValidSemantics(record) else {
                    throw NativeAgentError.corruptSessionRecord
                }
                records.append(record)
            } catch {
                if index == lines.indices.last, data.last != 0x0A {
                    ignoredTail = true
                    break
                }
                throw NativeAgentError.corruptSessionRecord
            }
        }
        if !data.isEmpty, data.last != 0x0A {
            if ignoredTail {
                let safeLength = data.lastIndex(of: 0x0A).map {
                    data.distance(from: data.startIndex, to: data.index(after: $0))
                } ?? 0
                try repairTail(at: url, truncateTo: safeLength)
            } else {
                // A complete JSON object without its final delimiter is still
                // a valid record. Add only the delimiter so the next append
                // cannot concatenate two JSON objects into one corrupt line.
                try repairTail(at: url, truncateTo: nil)
            }
        }

        let recordedResultIDs = Set(
            records.flatMap { record -> [String] in
                guard case .message(let message) = record.kind else { return [] }
                return message.toolResults.map(\.toolCallID)
            }
        )
        var orderedCalls: [AgentModelToolCall] = []
        var callsByID: [String: AgentModelToolCall] = [:]
        var startedIDs: Set<String> = []
        var finishedResults: [String: AgentModelToolResult] = [:]

        func remember(_ call: AgentModelToolCall) {
            guard callsByID[call.id] == nil else { return }
            callsByID[call.id] = call
            orderedCalls.append(call)
        }

        for record in records {
            switch record.kind {
            case .message(let message):
                for call in message.toolCalls {
                    remember(call)
                }
            case .toolStarted(let execution):
                remember(execution.toolCall)
                startedIDs.insert(execution.toolCall.id)
            case .toolFinished(let execution):
                remember(execution.toolCall)
                if let result = execution.result {
                    finishedResults[execution.toolCall.id] = result
                }
            default:
                break
            }
        }
        let recoveredExecutions = orderedCalls.compactMap {
            call -> NativeAgentRecoveredToolExecution? in
            guard !recordedResultIDs.contains(call.id) else { return nil }
            if let result = finishedResults[call.id] {
                return .init(
                    toolCall: call,
                    result: result,
                    requiresFinishRecord: false
                )
            }
            let started = startedIDs.contains(call.id)
            return .init(
                toolCall: call,
                result: .init(
                    toolCallID: call.id,
                    toolName: call.name,
                    content: started
                        ? "Result unknown: SunShell was interrupted before this tool completed."
                        : "Not executed: SunShell was interrupted before this tool started.",
                    isError: true
                ),
                requiresFinishRecord: true
            )
        }
        let completed = recoveredExecutions.compactMap {
            $0.requiresFinishRecord ? nil : $0.result
        }
        let interrupted = recoveredExecutions.compactMap {
            $0.requiresFinishRecord ? $0.result : nil
        }
        return .init(
            records: records,
            ignoredIncompleteTail: ignoredTail,
            completedToolResults: completed,
            interruptedToolResults: interrupted,
            recoveredToolExecutions: recoveredExecutions
        )
    }

    public func delete(sessionID: UUID) throws {
        let url = fileURL(sessionID: sessionID)
        if FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
    }

    public func url(sessionID: UUID) -> URL {
        fileURL(sessionID: sessionID)
    }

    private func prepareDirectory() throws {
        try FileManager.default.createDirectory(
            at: directoryURL,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o700],
            ofItemAtPath: directoryURL.path
        )
    }

    private func fileURL(sessionID: UUID) -> URL {
        directoryURL.appending(path: "\(sessionID.uuidString.lowercased()).jsonl")
    }

    private func protect(_ url: URL) throws {
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o600],
            ofItemAtPath: url.path
        )
    }

    private func repairTail(
        at url: URL,
        truncateTo byteCount: Int?
    ) throws {
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        if let byteCount {
            try handle.truncate(atOffset: UInt64(max(0, byteCount)))
        } else {
            try handle.seekToEnd()
            try handle.write(contentsOf: Data([0x0A]))
        }
        try handle.synchronize()
        try protect(url)
    }

    private static func hasValidSemantics(
        _ record: NativeAgentSessionRecord
    ) -> Bool {
        switch record.kind {
        case .compaction(let value):
            value.summarizedMessageCount >= 0
                && value.retainedMessageCount >= 0
                && value.estimatedTokensBefore >= 0
                && value.estimatedTokensAfter >= 0
        default:
            true
        }
    }
}

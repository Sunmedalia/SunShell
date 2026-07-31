import Foundation
import TaskShellCore

/// Provider-neutral Native Agent adapter for OpenAI Responses and Chat
/// Completions endpoints.
struct OpenAICompatibleAgentModelProvider: AgentModelProvider, @unchecked Sendable {
    let profile: AIProviderProfileSnapshot
    let apiKey: String?
    private let session: URLSession
    private let responseLimits: ProviderResponseLimits

    init(
        profile: AIProviderProfileSnapshot,
        apiKey: String?,
        session: URLSession? = nil,
        responseLimits: ProviderResponseLimits = .standard
    ) throws {
        do {
            _ = try SunShellEndpointValidator.validatedBaseURL(profile.baseURL.absoluteString)
        } catch {
            throw AgentModelProviderError.invalidEndpoint
        }
        self.profile = profile
        self.apiKey = apiKey
        self.responseLimits = responseLimits
        if let session {
            self.session = session
        } else {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.timeoutIntervalForRequest = TimeInterval(profile.timeoutSeconds)
            configuration.timeoutIntervalForResource = max(
                120,
                TimeInterval(profile.timeoutSeconds)
            )
            configuration.urlCache = nil
            configuration.httpCookieStorage = nil
            self.session = URLSession(configuration: configuration)
        }
    }

    func stream(
        request: AgentModelRequest
    ) -> AsyncThrowingStream<AgentModelStreamEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    var emitted = false
                    for attempt in 0..<3 {
                        do {
                            try await perform(
                                request,
                                continuation: continuation
                            ) {
                                emitted = true
                            }
                            continuation.finish()
                            return
                        } catch {
                            guard !emitted, attempt < 2, Self.isRetryable(error) else {
                                throw error
                            }
                            try await Task.sleep(
                                for: .seconds(pow(2, Double(attempt)))
                            )
                        }
                    }
                } catch is CancellationError {
                    continuation.finish()
                } catch {
                    continuation.finish(
                        throwing: Self.redactedError(
                            error,
                            secrets: redactionSecrets
                        )
                    )
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private func perform(
        _ modelRequest: AgentModelRequest,
        continuation: AsyncThrowingStream<AgentModelStreamEvent, Error>.Continuation,
        onEmission: () -> Void
    ) async throws {
        guard !modelRequest.model.trimmingCharacters(
            in: .whitespacesAndNewlines
        ).isEmpty else {
            throw AgentModelProviderError.missingModel
        }
        var request = URLRequest(
            url: profile.baseURL.appending(
                path: profile.dialect == .responses ? "responses" : "chat/completions"
            )
        )
        request.httpMethod = "POST"
        request.timeoutInterval = TimeInterval(profile.timeoutSeconds)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let apiKey, !apiKey.isEmpty {
            request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        }
        request.httpBody = try requestBody(modelRequest)
        var eventRedactor = NativeAgentProviderEventRedactor(
            secrets: redactionSecrets
        )

        func yield(_ event: AgentModelStreamEvent) {
            for safeEvent in eventRedactor.consume(event) {
                onEmission()
                continuation.yield(safeEvent)
            }
        }

        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw AgentModelProviderError.invalidResponse
        }
        guard (200..<300).contains(http.statusCode) else {
            let data = try await ProviderResponseReader.errorData(
                from: bytes,
                maximumBytes: responseLimits.errorResponseBytes
            )
            throw Self.responseError(status: http.statusCode, data: data)
        }

        let contentType = http.value(forHTTPHeaderField: "Content-Type") ?? ""
        if !contentType.localizedCaseInsensitiveContains("text/event-stream") {
            let data = try await ProviderResponseReader.data(
                from: bytes,
                maximumBytes: responseLimits.fullResponseBytes,
                kind: .fullResponse
            )
            for event in try Self.fullEvents(data, dialect: profile.dialect) {
                yield(event)
            }
            return
        }

        var eventName = ""
        var dataLines: [String] = []
        var eventBytes = 0
        var state = StreamParserState()
        var emittedStop = false

        func flush() throws {
            let data = dataLines.joined(separator: "\n")
            let events = try Self.events(
                event: eventName,
                data: data,
                dialect: profile.dialect,
                state: &state
            )
            for value in events {
                if emittedStop {
                    guard case .usage = value else {
                        throw AgentModelProviderError.invalidResponse
                    }
                }
                for safeValue in eventRedactor.consume(value) {
                    if case .stopped = safeValue { emittedStop = true }
                    onEmission()
                    continuation.yield(safeValue)
                }
            }
            eventName = ""
            dataLines.removeAll(keepingCapacity: true)
            eventBytes = 0
        }

        try await ProviderResponseReader.forEachSSELine(
            in: bytes,
            limits: responseLimits
        ) { line in
            try Task.checkCancellation()
            if line.isEmpty {
                if !dataLines.isEmpty { try flush() }
            } else if line.hasPrefix("event:") {
                if !dataLines.isEmpty { try flush() }
                eventName = String(line.dropFirst(6))
                    .trimmingCharacters(in: .whitespaces)
            } else if line.hasPrefix("data:") {
                let incoming = String(line.dropFirst(5))
                    .trimmingCharacters(in: .whitespaces)
                if !dataLines.isEmpty,
                   Self.isCompleteEventData(dataLines.joined(separator: "\n")) {
                    try flush()
                }
                eventBytes = try ProviderResponseReader.checkedEventByteCount(
                    appending: incoming,
                    currentBytes: eventBytes,
                    limits: responseLimits
                )
                dataLines.append(incoming)
            }
        }
        if !dataLines.isEmpty { try flush() }
        guard emittedStop else {
            // EOF is not a stop reason. A proxy or network failure can leave
            // a syntactically complete argument prefix, and synthesizing
            // `.toolUse` here could execute a truncated side effect.
            throw AgentModelProviderError.invalidResponse
        }
    }

    private func requestBody(_ request: AgentModelRequest) throws -> Data {
        let object: [String: Any]
        switch profile.dialect {
        case .responses:
            object = [
                "model": request.model,
                "instructions": request.systemPrompt,
                "input": try Self.responsesInput(request.messages),
                "tools": try request.tools.map(Self.responsesTool),
                "tool_choice": request.toolChoice.rawValue,
                "stream": true,
                "store": false
            ]
        case .chatCompletions:
            object = [
                "model": request.model,
                "messages": try Self.chatMessages(
                    request.messages,
                    systemPrompt: request.systemPrompt
                ),
                "tools": try request.tools.map(Self.chatTool),
                "tool_choice": request.toolChoice.rawValue,
                "stream": true,
                "stream_options": ["include_usage": true]
            ]
        }
        return try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    }

    private static func responsesInput(
        _ messages: [AgentModelMessage]
    ) throws -> [[String: Any]] {
        var output: [[String: Any]] = []
        for message in messages {
            let text = message.content.compactMap { block -> String? in
                guard case .text(let value) = block else { return nil }
                return value
            }.joined()
            if !text.isEmpty {
                let type = message.role == .assistant ? "output_text" : "input_text"
                output.append([
                    "type": "message",
                    "role": responseRole(message.role),
                    "content": [["type": type, "text": text]]
                ])
            }
            for call in message.toolCalls {
                output.append([
                    "type": "function_call",
                    "call_id": call.id,
                    "name": call.name,
                    "arguments": try call.arguments.encodedString()
                ])
            }
            for result in message.toolResults {
                output.append([
                    "type": "function_call_output",
                    "call_id": result.toolCallID,
                    "output": result.content
                ])
            }
        }
        return output
    }

    private static func chatMessages(
        _ messages: [AgentModelMessage],
        systemPrompt: String
    ) throws -> [[String: Any]] {
        var output: [[String: Any]] = [[
            "role": "system",
            "content": systemPrompt
        ]]
        for message in messages {
            if !message.toolResults.isEmpty {
                for result in message.toolResults {
                    output.append([
                        "role": "tool",
                        "tool_call_id": result.toolCallID,
                        "content": result.content
                    ])
                }
                continue
            }
            let content = message.content.compactMap { block -> String? in
                guard case .text(let value) = block else { return nil }
                return value
            }.joined()
            var value: [String: Any] = [
                "role": chatRole(message.role),
                "content": content
            ]
            if !message.toolCalls.isEmpty {
                value["tool_calls"] = try message.toolCalls.map { call in
                    [
                        "id": call.id,
                        "type": "function",
                        "function": [
                            "name": call.name,
                            "arguments": try call.arguments.encodedString()
                        ]
                    ] as [String: Any]
                }
            }
            output.append(value)
        }
        return output
    }

    private static func responsesTool(_ tool: AgentToolDefinition) throws -> [String: Any] {
        [
            "type": "function",
            "name": tool.name,
            "description": tool.description,
            "parameters": try foundationObject(tool.inputSchema)
        ]
    }

    private static func chatTool(_ tool: AgentToolDefinition) throws -> [String: Any] {
        [
            "type": "function",
            "function": [
                "name": tool.name,
                "description": tool.description,
                "parameters": try foundationObject(tool.inputSchema)
            ] as [String: Any]
        ]
    }

    private static func foundationObject(_ value: JSONValue) throws -> Any {
        try JSONSerialization.jsonObject(with: value.encodedData())
    }

    private static func responseRole(_ role: AgentModelRole) -> String {
        switch role {
        case .system: "system"
        case .developer: "developer"
        case .user, .tool: "user"
        case .assistant: "assistant"
        }
    }

    private static func chatRole(_ role: AgentModelRole) -> String {
        switch role {
        case .system: "system"
        case .developer: "developer"
        case .user: "user"
        case .assistant: "assistant"
        case .tool: "tool"
        }
    }

    private var redactionSecrets: [String] {
        guard let apiKey, !apiKey.isEmpty else { return [] }
        var values = [apiKey]
        if let encoded = try? JSONEncoder().encode(apiKey),
           var escaped = String(data: encoded, encoding: .utf8),
           escaped.count >= 2 {
            escaped.removeFirst()
            escaped.removeLast()
            if escaped != apiKey { values.append(escaped) }
        }
        return values
    }
}

private struct StreamParserState {
    var startedToolIndices: Set<Int> = []
    var toolIdentifiers: [Int: String] = [:]
    var toolNames: [Int: String] = [:]
    var sawToolCall = false

    mutating func toolIdentifier(index: Int, incoming: String?) -> String {
        if let incoming, !incoming.isEmpty {
            toolIdentifiers[index] = incoming
            return incoming
        }
        if let existing = toolIdentifiers[index] {
            return existing
        }
        let generated = "tool-\(UUID().uuidString.lowercased())"
        toolIdentifiers[index] = generated
        return generated
    }
}

private struct NativeAgentProviderStreamRedactor {
    let secrets: [String]
    private let retainedCharacterCount: Int
    private var pending = ""

    init(secrets: [String]) {
        self.secrets = secrets.filter { !$0.isEmpty }
        retainedCharacterCount = max(
            0,
            self.secrets.map(\.count).max() ?? 0
        )
    }

    mutating func consume(_ value: String) -> String {
        guard !secrets.isEmpty else { return value }
        pending += value
        pending = AgentSecretRedactor.redact(pending, secrets: secrets)
        let retained = max(0, retainedCharacterCount - 1)
        guard pending.count > retained else { return "" }
        let boundary = pending.index(pending.endIndex, offsetBy: -retained)
        let output = String(pending[..<boundary])
        pending = String(pending[boundary...])
        return output
    }

    mutating func finish() -> String {
        guard !pending.isEmpty else { return "" }
        let output = AgentSecretRedactor.redact(pending, secrets: secrets)
        pending.removeAll(keepingCapacity: false)
        return output
    }

    mutating func discard() {
        pending.removeAll(keepingCapacity: false)
    }
}

private struct NativeAgentProviderEventRedactor {
    let secrets: [String]
    private var text: NativeAgentProviderStreamRedactor
    private var reasoning: NativeAgentProviderStreamRedactor
    private var toolArguments: [Int: NativeAgentProviderStreamRedactor] = [:]
    private var rawToolArguments: [Int: String] = [:]

    init(secrets: [String]) {
        self.secrets = secrets
        text = .init(secrets: secrets)
        reasoning = .init(secrets: secrets)
    }

    mutating func consume(
        _ event: AgentModelStreamEvent
    ) -> [AgentModelStreamEvent] {
        guard !secrets.isEmpty else { return [event] }
        switch event {
        case .textDelta(let value):
            let safe = text.consume(value)
            return safe.isEmpty ? [] : [.textDelta(safe)]
        case .reasoningDelta(let value):
            let safe = reasoning.consume(value)
            return safe.isEmpty ? [] : [.reasoningDelta(safe)]
        case .toolCallStarted(let index, let id, let name):
            return [
                .toolCallStarted(
                    index: index,
                    id: redact(id),
                    name: redact(name)
                )
            ]
        case .toolCallArgumentsDelta(let index, let delta):
            rawToolArguments[index, default: ""].append(delta)
            var redactor = toolArguments[index]
                ?? .init(secrets: secrets)
            let safe = redactor.consume(delta)
            toolArguments[index] = redactor
            return safe.isEmpty
                ? []
                : [.toolCallArgumentsDelta(index: index, delta: safe)]
        case .toolCallCompleted(let index, let arguments):
            rawToolArguments[index] = nil
            if var redactor = toolArguments.removeValue(forKey: index) {
                redactor.discard()
            }
            return [
                .toolCallCompleted(
                    index: index,
                    arguments: redact(arguments)
                )
            ]
        case .usage:
            return [event]
        case .stopped:
            var output: [AgentModelStreamEvent] = []
            let textTail = text.finish()
            if !textTail.isEmpty { output.append(.textDelta(textTail)) }
            let reasoningTail = reasoning.finish()
            if !reasoningTail.isEmpty {
                output.append(.reasoningDelta(reasoningTail))
            }
            let argumentIndices = Set(toolArguments.keys)
                .union(rawToolArguments.keys)
                .sorted()
            for index in argumentIndices {
                if var redactor = toolArguments.removeValue(forKey: index) {
                    let tail = redactor.finish()
                    if !tail.isEmpty {
                        output.append(
                            .toolCallArgumentsDelta(index: index, delta: tail)
                        )
                    }
                }
                if let raw = rawToolArguments.removeValue(forKey: index),
                   let data = raw.data(using: .utf8),
                   let arguments = try? JSONDecoder().decode(
                       JSONValue.self,
                       from: data
                   ) {
                    // Chat Completions has no separate arguments-done event.
                    // Re-decoding at the terminal boundary catches equivalent
                    // JSON escape spellings of a credential before the
                    // normalized assistant message can be journaled.
                    output.append(
                        .toolCallCompleted(
                            index: index,
                            arguments: redact(arguments)
                        )
                    )
                }
            }
            output.append(event)
            return output
        }
    }

    private func redact(_ value: String) -> String {
        AgentSecretRedactor.redact(value, secrets: secrets)
    }

    private func redact(_ value: JSONValue) -> JSONValue {
        switch value {
        case .null, .bool, .number:
            value
        case .string(let string):
            .string(redact(string))
        case .array(let values):
            .array(values.map(redact))
        case .object(let values):
            .object(
                values.reduce(into: [:]) { result, item in
                    result[redact(item.key)] = redact(item.value)
                }
            )
        }
    }
}

private extension OpenAICompatibleAgentModelProvider {
    static func events(
        event: String,
        data: String,
        dialect: AIAPIDialect,
        state: inout StreamParserState
    ) throws -> [AgentModelStreamEvent] {
        if data.isEmpty || data == "[DONE]" { return [] }
        guard let raw = data.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: raw) as? [String: Any] else {
            throw AgentModelProviderError.invalidResponse
        }
        switch dialect {
        case .responses:
            return try responseEvents(event: event, json: json, state: &state)
        case .chatCompletions:
            return try chatEvents(json: json, state: &state)
        }
    }

    static func responseEvents(
        event: String,
        json: [String: Any],
        state: inout StreamParserState
    ) throws -> [AgentModelStreamEvent] {
        let type = (json["type"] as? String) ?? event
        switch type {
        case "response.output_text.delta":
            guard let delta = json["delta"] as? String, !delta.isEmpty else { return [] }
            return [.textDelta(delta)]
        case "response.reasoning_summary_text.delta", "response.reasoning_text.delta":
            guard let delta = json["delta"] as? String, !delta.isEmpty else { return [] }
            return [.reasoningDelta(delta)]
        case "response.output_item.added":
            guard let item = json["item"] as? [String: Any],
                  item["type"] as? String == "function_call" else {
                return []
            }
            let index = (json["output_index"] as? NSNumber)?.intValue ?? 0
            let id = state.toolIdentifier(
                index: index,
                incoming: (item["call_id"] as? String)
                    ?? (item["id"] as? String)
            )
            let name = item["name"] as? String ?? ""
            state.startedToolIndices.insert(index)
            state.toolNames[index] = name
            state.sawToolCall = true
            return [.toolCallStarted(index: index, id: id, name: name)]
        case "response.function_call_arguments.delta":
            let index = (json["output_index"] as? NSNumber)?.intValue ?? 0
            state.sawToolCall = true
            var result: [AgentModelStreamEvent] = []
            if !state.startedToolIndices.contains(index) {
                state.startedToolIndices.insert(index)
                let identifier = state.toolIdentifier(
                    index: index,
                    incoming: json["call_id"] as? String
                )
                let name = json["name"] as? String ?? ""
                state.toolNames[index] = name
                result.append(
                    .toolCallStarted(
                        index: index,
                        id: identifier,
                        name: name
                    )
                )
            }
            if let delta = json["delta"] as? String, !delta.isEmpty {
                result.append(.toolCallArgumentsDelta(index: index, delta: delta))
            }
            return result
        case "response.function_call_arguments.done":
            let index = (json["output_index"] as? NSNumber)?.intValue ?? 0
            guard let arguments = try decodeArguments(json["arguments"]) else { return [] }
            state.sawToolCall = true
            var output: [AgentModelStreamEvent] = []
            if !state.startedToolIndices.contains(index) {
                let identifier = state.toolIdentifier(
                    index: index,
                    incoming: json["call_id"] as? String
                )
                let name = json["name"] as? String ?? ""
                state.startedToolIndices.insert(index)
                state.toolNames[index] = name
                output.append(
                    .toolCallStarted(index: index, id: identifier, name: name)
                )
            }
            output.append(.toolCallCompleted(index: index, arguments: arguments))
            return output
        case "response.completed", "response.incomplete":
            let response = json["response"] as? [String: Any] ?? json
            var output: [AgentModelStreamEvent] = []
            if let usage = usage(response["usage"] as? [String: Any]) {
                output.append(.usage(usage))
            }
            let incomplete = response["incomplete_details"] as? [String: Any]
            let reason = incomplete?["reason"] as? String
            let stopReason: AgentModelStopReason
            if type != "response.incomplete" {
                stopReason = state.sawToolCall ? .toolUse : .completed
            } else {
                stopReason = switch reason {
                case "max_output_tokens": .length
                case "content_filter": .contentFilter
                default: .unknown
                }
            }
            output.append(
                .stopped(stopReason)
            )
            return output
        case "response.failed", "error":
            let response = json["response"] as? [String: Any]
            let error = (response?["error"] as? [String: Any])
                ?? (json["error"] as? [String: Any])
            throw streamError(
                String((error?["message"] as? String ?? "stream error").prefix(512))
            )
        case "response.cancelled":
            return [.stopped(.cancelled)]
        default:
            return []
        }
    }

    static func chatEvents(
        json: [String: Any],
        state: inout StreamParserState
    ) throws -> [AgentModelStreamEvent] {
        var output: [AgentModelStreamEvent] = []
        if let error = json["error"] as? [String: Any] {
            throw streamError(
                String((error["message"] as? String ?? "stream error").prefix(512))
            )
        }
        if let usageValue = usage(json["usage"] as? [String: Any]) {
            output.append(.usage(usageValue))
        }
        guard let choice = (json["choices"] as? [[String: Any]])?.first else {
            return output
        }
        let delta = choice["delta"] as? [String: Any] ?? [:]
        if let reasoning = delta["reasoning_content"] as? String, !reasoning.isEmpty {
            output.append(.reasoningDelta(reasoning))
        }
        if let content = delta["content"] as? String, !content.isEmpty {
            output.append(.textDelta(content))
        }
        for item in delta["tool_calls"] as? [[String: Any]] ?? [] {
            let index = (item["index"] as? NSNumber)?.intValue ?? 0
            let function = item["function"] as? [String: Any] ?? [:]
            let incomingID = item["id"] as? String
            let incomingName = function["name"] as? String
            let shouldRefresh = incomingID.map {
                $0 != state.toolIdentifiers[index]
            } == true || incomingName.map {
                $0 != state.toolNames[index]
            } == true
            if !state.startedToolIndices.contains(index) || shouldRefresh {
                state.startedToolIndices.insert(index)
                state.sawToolCall = true
                let identifier = state.toolIdentifier(
                    index: index,
                    incoming: incomingID
                )
                let name = incomingName ?? state.toolNames[index] ?? ""
                state.toolNames[index] = name
                output.append(
                    .toolCallStarted(
                        index: index,
                        id: identifier,
                        name: name
                    )
                )
            }
            if let arguments = function["arguments"] as? String, !arguments.isEmpty {
                output.append(.toolCallArgumentsDelta(index: index, delta: arguments))
            }
        }
        if let finish = choice["finish_reason"] as? String {
            let reason: AgentModelStopReason = switch finish {
            case "tool_calls", "function_call": .toolUse
            case "length": .length
            case "content_filter": .contentFilter
            case "stop": .completed
            default: .unknown
            }
            output.append(.stopped(reason))
        }
        return output
    }

    static func fullEvents(
        _ data: Data,
        dialect: AIAPIDialect
    ) throws -> [AgentModelStreamEvent] {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw AgentModelProviderError.invalidResponse
        }
        switch dialect {
        case .responses:
            let status = json["status"] as? String
            if status == "failed" {
                let error = json["error"] as? [String: Any]
                throw streamError(
                    String((error?["message"] as? String ?? "response failed").prefix(512))
                )
            }
            var output: [AgentModelStreamEvent] = []
            var callIndex = 0
            for item in json["output"] as? [[String: Any]] ?? [] {
                switch item["type"] as? String {
                case "message":
                    for content in item["content"] as? [[String: Any]] ?? [] {
                        if let text = content["text"] as? String, !text.isEmpty {
                            let type = content["type"] as? String ?? ""
                            output.append(
                                type.contains("reasoning")
                                    ? .reasoningDelta(text)
                                    : .textDelta(text)
                            )
                        }
                    }
                case "reasoning":
                    let values = (item["summary"] as? [[String: Any]] ?? [])
                        + (item["content"] as? [[String: Any]] ?? [])
                    for content in values {
                        if let text = content["text"] as? String, !text.isEmpty {
                            output.append(.reasoningDelta(text))
                        }
                    }
                case "function_call":
                    let id = item["call_id"] as? String
                        ?? item["id"] as? String
                        ?? "tool-\(UUID().uuidString.lowercased())"
                    output.append(
                        .toolCallStarted(
                            index: callIndex,
                            id: id,
                            name: item["name"] as? String ?? ""
                        )
                    )
                    if let arguments = try decodeArguments(item["arguments"]) {
                        output.append(
                            .toolCallCompleted(index: callIndex, arguments: arguments)
                        )
                    }
                    callIndex += 1
                default:
                    continue
                }
            }
            if let usageValue = usage(json["usage"] as? [String: Any]) {
                output.append(.usage(usageValue))
            }
            let incomplete = json["incomplete_details"] as? [String: Any]
            let reason: AgentModelStopReason
            if status == "cancelled" {
                reason = .cancelled
            } else if incomplete?["reason"] as? String == "max_output_tokens" {
                reason = .length
            } else if incomplete?["reason"] as? String == "content_filter" {
                reason = .contentFilter
            } else if incomplete != nil || status == "incomplete" {
                reason = .unknown
            } else if callIndex > 0, status == nil {
                // A full HTTP body can still be an incomplete provider DTO.
                // Require an explicit completion status before executing its
                // function calls.
                reason = .unknown
            } else {
                reason = callIndex > 0 ? .toolUse : .completed
            }
            output.append(.stopped(reason))
            return output
        case .chatCompletions:
            guard let choice = (json["choices"] as? [[String: Any]])?.first,
                  let message = choice["message"] as? [String: Any] else {
                throw AgentModelProviderError.invalidResponse
            }
            var output: [AgentModelStreamEvent] = []
            if let reasoning = message["reasoning_content"] as? String, !reasoning.isEmpty {
                output.append(.reasoningDelta(reasoning))
            }
            if let content = message["content"] as? String, !content.isEmpty {
                output.append(.textDelta(content))
            }
            for (index, item) in (message["tool_calls"] as? [[String: Any]] ?? []).enumerated() {
                let function = item["function"] as? [String: Any] ?? [:]
                output.append(
                    .toolCallStarted(
                        index: index,
                        id: (item["id"] as? String).flatMap {
                            $0.isEmpty ? nil : $0
                        } ?? "tool-\(UUID().uuidString.lowercased())",
                        name: function["name"] as? String ?? ""
                    )
                )
                if let arguments = try decodeArguments(function["arguments"]) {
                    output.append(.toolCallCompleted(index: index, arguments: arguments))
                }
            }
            if let usageValue = usage(json["usage"] as? [String: Any]) {
                output.append(.usage(usageValue))
            }
            let finish = choice["finish_reason"] as? String
            let stopReason: AgentModelStopReason = switch finish {
            case "length": .length
            case "content_filter": .contentFilter
            case "tool_calls", "function_call": .toolUse
            case "stop":
                (message["tool_calls"] as? [Any])?.isEmpty == false
                    ? .toolUse : .completed
            default:
                .unknown
            }
            output.append(
                .stopped(stopReason)
            )
            return output
        }
    }

    static func usage(_ value: [String: Any]?) -> AgentModelUsage? {
        guard let value else { return nil }
        let inputDetails = value["input_tokens_details"] as? [String: Any]
        let outputDetails = value["output_tokens_details"] as? [String: Any]
        return .init(
            inputTokens: number(value["input_tokens"] ?? value["prompt_tokens"]),
            outputTokens: number(value["output_tokens"] ?? value["completion_tokens"]),
            cachedInputTokens: number(
                inputDetails?["cached_tokens"]
                    ?? (value["prompt_tokens_details"] as? [String: Any])?["cached_tokens"]
            ),
            reasoningTokens: number(
                outputDetails?["reasoning_tokens"]
                    ?? (value["completion_tokens_details"] as? [String: Any])?["reasoning_tokens"]
            )
        )
    }

    static func number(_ value: Any?) -> Int? {
        guard let number = value as? NSNumber else { return nil }
        let double = number.doubleValue
        guard double.isFinite,
              double >= 0,
              double.rounded(.towardZero) == double,
              double < Double(Int.max) else {
            return nil
        }
        return Int(double)
    }

    static func decodeArguments(_ value: Any?) throws -> JSONValue? {
        do {
            guard let value else { return nil }
            if let object = value as? [String: Any] {
                let data = try JSONSerialization.data(withJSONObject: object)
                return try JSONDecoder().decode(JSONValue.self, from: data)
            }
            guard let string = value as? String,
                  let data = string.data(using: .utf8),
                  !data.isEmpty else {
                throw AgentModelProviderError.invalidResponse
            }
            return try JSONDecoder().decode(JSONValue.self, from: data)
        } catch {
            throw AgentModelProviderError.invalidResponse
        }
    }

    static func isCompleteEventData(_ data: String) -> Bool {
        if data == "[DONE]" { return true }
        guard let raw = data.data(using: .utf8) else { return false }
        return (try? JSONSerialization.jsonObject(with: raw)) != nil
    }

    static func responseError(status: Int, data: Data) -> Error {
        let message: String
        if let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let error = object["error"] as? [String: Any],
           let value = error["message"] as? String {
            message = String(value.prefix(512))
        } else {
            message = "The provider rejected the request."
        }
        if status == 413 || isContextOverflowMessage(message) {
            return AgentModelProviderError.contextOverflow
        }
        return AgentModelProviderError.requestFailed(status: status, message: message)
    }

    static func streamError(_ message: String) -> Error {
        if isContextOverflowMessage(message) {
            return AgentModelProviderError.contextOverflow
        }
        return AgentModelProviderError.invalidRequest(message)
    }

    static func isContextOverflowMessage(_ message: String) -> Bool {
        let normalized = message.lowercased()
        return normalized.contains("context_length")
            || normalized.contains("context length")
            || normalized.contains("maximum context")
            || normalized.contains("too many tokens")
    }

    static func isRetryable(_ error: Error) -> Bool {
        if let value = error as? AgentModelProviderError,
           case .requestFailed(let status, _) = value {
            return status == 429 || (500...599).contains(status)
        }
        return error is URLError
    }

    static func redactedError(
        _ error: Error,
        secrets: [String]
    ) -> Error {
        guard !secrets.isEmpty else { return error }
        if let value = error as? AgentModelProviderError {
            switch value {
            case .invalidRequest(let message):
                return AgentModelProviderError.invalidRequest(
                    AgentSecretRedactor.redact(message, secrets: secrets)
                )
            case .requestFailed(let status, let message):
                return AgentModelProviderError.requestFailed(
                    status: status,
                    message: AgentSecretRedactor.redact(
                        message,
                        secrets: secrets
                    )
                )
            default:
                return value
            }
        }
        let message = error.localizedDescription
        let safeMessage = AgentSecretRedactor.redact(
            message,
            secrets: secrets
        )
        return safeMessage == message
            ? error
            : AgentModelProviderError.invalidRequest(safeMessage)
    }
}

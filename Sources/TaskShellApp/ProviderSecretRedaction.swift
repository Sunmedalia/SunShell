import Foundation
import TaskShellCore

enum ProviderSecretValues {
    static func make(apiKey: String?) -> [String] {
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

/// Holds back at most `longestSecret - 1` characters so a credential split
/// across arbitrary transport chunks is never emitted before it can be
/// recognized and replaced.
struct ProviderStreamSecretRedactor {
    let secrets: [String]
    private let retainedCharacterCount: Int
    private var pending = ""

    init(secrets: [String]) {
        self.secrets = secrets.filter { !$0.isEmpty }
        retainedCharacterCount = max(0, self.secrets.map(\.count).max() ?? 0)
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

struct AIProviderEventRedactor {
    private var text: ProviderStreamSecretRedactor
    private var reasoning: ProviderStreamSecretRedactor

    init(secrets: [String]) {
        text = .init(secrets: secrets)
        reasoning = .init(secrets: secrets)
    }

    mutating func consume(_ event: AIStreamEvent) -> [AIStreamEvent] {
        switch event {
        case .textDelta(let value):
            let safe = text.consume(value)
            return safe.isEmpty ? [] : [.textDelta(safe)]
        case .reasoningDelta(let value):
            let safe = reasoning.consume(value)
            return safe.isEmpty ? [] : [.reasoningDelta(safe)]
        case .completed:
            return finish() + [.completed]
        }
    }

    mutating func finish() -> [AIStreamEvent] {
        var output: [AIStreamEvent] = []
        let textTail = text.finish()
        if !textTail.isEmpty { output.append(.textDelta(textTail)) }
        let reasoningTail = reasoning.finish()
        if !reasoningTail.isEmpty { output.append(.reasoningDelta(reasoningTail)) }
        return output
    }
}

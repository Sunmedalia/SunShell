import Foundation

struct ProviderResponseLimits: Sendable {
    static let standard = ProviderResponseLimits(
        modelListResponseBytes: 8 * 1_024 * 1_024,
        fullResponseBytes: 32 * 1_024 * 1_024,
        sseLineBytes: 1 * 1_024 * 1_024,
        sseEventBytes: 4 * 1_024 * 1_024,
        cumulativeOutputBytes: 64 * 1_024 * 1_024,
        errorResponseBytes: 4 * 1_024
    )

    let modelListResponseBytes: Int
    let fullResponseBytes: Int
    let sseLineBytes: Int
    let sseEventBytes: Int
    let cumulativeOutputBytes: Int
    let errorResponseBytes: Int
}

enum ProviderResponseLimitKind: Equatable, Sendable {
    case modelListResponse
    case fullResponse
    case sseLine
    case sseEvent
    case cumulativeOutput

    fileprivate var description: String {
        switch self {
        case .modelListResponse:
            "model list response"
        case .fullResponse:
            "complete response"
        case .sseLine:
            "SSE line"
        case .sseEvent:
            "SSE event"
        case .cumulativeOutput:
            "streamed response"
        }
    }
}

struct ProviderResponseLimitError: LocalizedError, Equatable, Sendable {
    let kind: ProviderResponseLimitKind
    let maximumBytes: Int

    var errorDescription: String? {
        "The AI provider \(kind.description) exceeded the \(maximumBytes)-byte safety limit."
    }
}

enum ProviderResponseReader {
    static func data(
        from bytes: URLSession.AsyncBytes,
        maximumBytes: Int,
        kind: ProviderResponseLimitKind
    ) async throws -> Data {
        var result = Data()
        result.reserveCapacity(min(maximumBytes, 64 * 1_024))
        for try await byte in bytes {
            guard result.count < maximumBytes else {
                try throwLimit(kind, maximumBytes: maximumBytes)
            }
            result.append(byte)
        }
        return result
    }

    static func errorData(
        from bytes: URLSession.AsyncBytes,
        maximumBytes: Int
    ) async throws -> Data {
        var result = Data()
        result.reserveCapacity(maximumBytes)
        for try await byte in bytes {
            guard result.count < maximumBytes else {
                break
            }
            result.append(byte)
        }
        return result
    }

    static func forEachSSELine(
        in bytes: URLSession.AsyncBytes,
        limits: ProviderResponseLimits,
        _ body: (String) throws -> Void
    ) async throws {
        var line = Data()
        line.reserveCapacity(min(limits.sseLineBytes, 4 * 1_024))
        var cumulativeBytes = 0

        for try await byte in bytes {
            guard cumulativeBytes < limits.cumulativeOutputBytes else {
                try throwLimit(
                    .cumulativeOutput,
                    maximumBytes: limits.cumulativeOutputBytes
                )
            }
            cumulativeBytes += 1

            if byte == 0x0A {
                if line.last == 0x0D { line.removeLast() }
                try body(String(decoding: line, as: UTF8.self))
                line.removeAll(keepingCapacity: true)
                continue
            }

            guard line.count < limits.sseLineBytes else {
                try throwLimit(.sseLine, maximumBytes: limits.sseLineBytes)
            }
            line.append(byte)
        }

        if !line.isEmpty {
            if line.last == 0x0D { line.removeLast() }
            try body(String(decoding: line, as: UTF8.self))
        }
    }

    static func checkedEventByteCount(
        appending data: String,
        currentBytes: Int,
        limits: ProviderResponseLimits
    ) throws -> Int {
        let separatorBytes = currentBytes == 0 ? 0 : 1
        let (withSeparator, separatorOverflow) = currentBytes.addingReportingOverflow(
            separatorBytes
        )
        let (result, dataOverflow) = withSeparator.addingReportingOverflow(
            data.utf8.count
        )
        guard !separatorOverflow,
              !dataOverflow,
              result <= limits.sseEventBytes else {
            try throwLimit(.sseEvent, maximumBytes: limits.sseEventBytes)
        }
        return result
    }

    private static func throwLimit(
        _ kind: ProviderResponseLimitKind,
        maximumBytes: Int
    ) throws -> Never {
        cancelCurrentRequest()
        throw ProviderResponseLimitError(kind: kind, maximumBytes: maximumBytes)
    }

    private static func cancelCurrentRequest() {
        withUnsafeCurrentTask { task in
            task?.cancel()
        }
    }
}

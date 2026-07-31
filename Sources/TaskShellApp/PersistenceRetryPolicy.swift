import Foundation
import OSLog

struct PersistenceRetryPolicy: Sendable {
    static let standard = PersistenceRetryPolicy(
        workspaceSaveDebounce: .milliseconds(350),
        retryDelays: [
            .milliseconds(500),
            .seconds(1),
            .seconds(2)
        ],
        failureNoticeCooldown: 30
    )

    let workspaceSaveDebounce: Duration
    let retryDelays: [Duration]
    let failureNoticeCooldown: TimeInterval
}

enum PersistenceDiagnostics {
    private static let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "com.sunshell.app",
        category: "Persistence"
    )

    static func recordFailure(_ area: String, error: Error) {
        logger.error(
            "Save failed for \(area, privacy: .public): \(error.localizedDescription, privacy: .private)"
        )
    }
}

@MainActor
func saveWithRetry(
    policy: PersistenceRetryPolicy,
    operation: () async throws -> Void
) async throws {
    for attempt in 0...policy.retryDelays.count {
        do {
            try Task.checkCancellation()
            try await operation()
            return
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            guard attempt < policy.retryDelays.count else { throw error }
            try await Task.sleep(for: policy.retryDelays[attempt])
        }
    }
}

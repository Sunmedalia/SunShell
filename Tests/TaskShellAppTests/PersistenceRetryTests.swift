import Foundation
import Testing
@testable import TaskShellApp
import TaskShellCore

private struct PersistenceTestError: LocalizedError {
    var errorDescription: String? { "Injected persistence failure." }
}

private actor RetryingWorkspaceStore: WorkspaceStoring {
    private let failuresBeforeSuccess: Int?
    private var attempts = 0
    private var savedArchive: WorkspaceArchive?

    init(failuresBeforeSuccess: Int?) {
        self.failuresBeforeSuccess = failuresBeforeSuccess
    }

    func load() -> WorkspaceArchive { .init(workspaces: []) }

    func save(_ archive: WorkspaceArchive) throws {
        attempts += 1
        if failuresBeforeSuccess.map({ attempts <= $0 }) ?? true {
            throw PersistenceTestError()
        }
        savedArchive = archive
    }

    func snapshot(_: WorkspaceArchive) {}

    func attemptCount() -> Int { attempts }
    func savedWorkspaceCount() -> Int { savedArchive?.workspaces.count ?? 0 }
}

private actor RetryingConversationStore: AIConversationStoring {
    private let failuresBeforeSuccess: Int?
    private var attempts = 0
    private var savedConversations: [AIConversation] = []

    init(failuresBeforeSuccess: Int?) {
        self.failuresBeforeSuccess = failuresBeforeSuccess
    }

    func load() -> [AIConversation] { [] }

    func save(_ conversations: [AIConversation]) throws {
        attempts += 1
        if failuresBeforeSuccess.map({ attempts <= $0 }) ?? true {
            throw PersistenceTestError()
        }
        savedConversations = conversations
    }

    func attemptCount() -> Int { attempts }
    func savedConversationCount() -> Int { savedConversations.count }
}

@Suite(.serialized) @MainActor
struct PersistenceRetryTests {
    @Test func workspaceSaveRetriesThreeTimesBeforeSucceeding() async {
        let store = RetryingWorkspaceStore(failuresBeforeSuccess: 3)
        let model = AppModel(
            store: store,
            persistenceRetryPolicy: testPersistenceRetryPolicy()
        )

        model.createWorkspace(named: "Retry")

        #expect(await eventually { await store.attemptCount() == 4 })
        #expect(await store.savedWorkspaceCount() == 1)
        #expect(!model.hasUnsavedWorkspaceChanges)
        #expect(model.workspacePersistenceError == nil)
        #expect(model.notice == nil)
    }

    @Test func workspaceSaveKeepsDirtyStateAndDeduplicatesFailureNotice() async throws {
        let store = RetryingWorkspaceStore(failuresBeforeSuccess: nil)
        let model = AppModel(
            store: store,
            persistenceRetryPolicy: testPersistenceRetryPolicy()
        )

        model.createWorkspace(named: "First")
        #expect(await eventually { await store.attemptCount() == 4 })
        #expect(model.hasUnsavedWorkspaceChanges)
        #expect(model.workspacePersistenceError == "Injected persistence failure.")
        let firstNoticeID = try #require(model.notice?.id)

        model.createWorkspace(named: "Second")
        #expect(await eventually { await store.attemptCount() == 8 })
        #expect(model.hasUnsavedWorkspaceChanges)
        #expect(model.notice?.id == firstNoticeID)
    }

    @Test func conversationSaveRetriesAndClearsDirtyStateOnlyAfterSuccess() async {
        let store = RetryingConversationStore(failuresBeforeSuccess: 3)
        let manager = AIManager(
            conversationStore: store,
            persistenceRetryPolicy: testPersistenceRetryPolicy()
        )

        manager.newConversation(workspaceID: UUID())

        #expect(await eventually { await store.attemptCount() == 4 })
        #expect(await store.savedConversationCount() == 1)
        #expect(!manager.hasUnsavedConversationChanges)
        #expect(manager.conversationPersistenceError == nil)
    }

    @Test func conversationSaveKeepsDirtyStateAndReportsFinalFailure() async {
        let store = RetryingConversationStore(failuresBeforeSuccess: nil)
        let manager = AIManager(
            conversationStore: store,
            persistenceRetryPolicy: testPersistenceRetryPolicy()
        )

        manager.newConversation(workspaceID: UUID())

        #expect(await eventually { await store.attemptCount() == 4 })
        #expect(manager.hasUnsavedConversationChanges)
        #expect(manager.conversationPersistenceError == "Injected persistence failure.")
        #expect(manager.error?.contains("AI conversations could not be saved.") == true)
    }
}

@MainActor
private func eventually(
    _ condition: () async -> Bool
) async -> Bool {
    for _ in 0..<100 {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(5))
    }
    return await condition()
}

private func testPersistenceRetryPolicy() -> PersistenceRetryPolicy {
    PersistenceRetryPolicy(
        workspaceSaveDebounce: .milliseconds(1),
        retryDelays: [.milliseconds(1), .milliseconds(1), .milliseconds(1)],
        failureNoticeCooldown: 60
    )
}

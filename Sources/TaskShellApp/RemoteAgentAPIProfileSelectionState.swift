import Foundation
import TaskShellCore

struct RemoteAgentAPIProfileSelectionState: Equatable, Sendable {
    private(set) var backend: AgentBackendKind
    private(set) var selectedProfileID: UUID?
    private(set) var hasUserSelection = false
    private(set) var didApplyInitialDefault = false
    private(set) var preservesRemoteCLILogin = false

    init(backend: AgentBackendKind, selectedProfileID: UUID? = nil) {
        self.backend = backend
        self.selectedProfileID = selectedProfileID
        hasUserSelection = selectedProfileID != nil
    }

    mutating func applyInitialDefault(_ profileID: UUID?) {
        guard !didApplyInitialDefault else { return }
        didApplyInitialDefault = true
        guard !hasUserSelection else { return }
        selectedProfileID = profileID
    }

    mutating func backendChanged(
        to backend: AgentBackendKind,
        defaultProfileID: UUID?
    ) {
        self.backend = backend
        selectedProfileID = preservesRemoteCLILogin ? nil : defaultProfileID
        hasUserSelection = preservesRemoteCLILogin
        didApplyInitialDefault = true
    }

    mutating func userSelected(_ profileID: UUID?) {
        selectedProfileID = profileID
        hasUserSelection = true
        preservesRemoteCLILogin = profileID == nil
        didApplyInitialDefault = true
    }

    mutating func profileCreated(_ profileID: UUID) {
        selectedProfileID = profileID
        hasUserSelection = true
        preservesRemoteCLILogin = false
        didApplyInitialDefault = true
    }
}

struct RemoteAgentAPITestKey: Equatable, Sendable {
    var profileID: UUID
    var hostID: UUID
}

struct RemoteAgentAPITestGenerationState: Equatable, Sendable {
    private(set) var key: RemoteAgentAPITestKey?
    private(set) var generation: UUID?

    mutating func start(profileID: UUID, hostID: UUID) -> UUID {
        let value = UUID()
        key = .init(profileID: profileID, hostID: hostID)
        generation = value
        return value
    }

    mutating func cancel() {
        key = nil
        generation = nil
    }

    func accepts(generation: UUID, profileID: UUID, hostID: UUID) -> Bool {
        self.generation == generation
            && key == .init(profileID: profileID, hostID: hostID)
    }
}

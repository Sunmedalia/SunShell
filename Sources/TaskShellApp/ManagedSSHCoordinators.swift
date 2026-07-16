import Foundation
import Observation
import TaskShellCore

@MainActor @Observable
final class CredentialPromptCoordinator: @preconcurrency SSHCredentialProviding {
    var pendingRequest: SSHCredentialRequest?
    var secret = ""
    var saveInKeychain = false

    private struct Group {
        var request: SSHCredentialRequest
        var continuations: [CheckedContinuation<Data, Error>]
    }
    private var queue: [Group] = []
    var onSecretStored: ((UUID, String, SecretStorage) -> Void)?
    var onRequest: ((UUID, SSHCredentialPurpose) -> Void)?
    var onResolved: ((UUID) -> Void)?

    func credential(for request: SSHCredentialRequest) async throws -> Data {
        if let id = request.profile.authentication.secretID,
           let stored = try credentialStore(for: request.profile.authentication.secretStorage).read(id: id) { return stored }
        return try await withCheckedThrowingContinuation { continuation in
            if let index = queue.firstIndex(where: {
                $0.request.profile.id == request.profile.id && $0.request.purpose == request.purpose
            }) {
                queue[index].continuations.append(continuation)
            } else {
                queue.append(Group(request: request, continuations: [continuation]))
            }
            showNextIfNeeded()
        }
    }

    func submit() {
        guard let group = queue.first else { return }
        let data = Data(secret.utf8)
        if group.request.allowsPersistentStorage {
            let id = group.request.profile.authentication.secretID ?? "host.\(group.request.profile.id.uuidString)"
            let storage: SecretStorage = saveInKeychain ? .keychain : .sunShell
            do {
                try credentialStore(for: storage).write(data, id: id)
                try? alternateCredentialStore(for: storage).delete(id: id)
                onSecretStored?(group.request.profile.id, id, storage)
            } catch {
                finishCurrent(.failure(error))
                return
            }
        }
        finishCurrent(.success(data))
    }

    func cancel() { finishCurrent(.failure(CancellationError())) }

    private func showNextIfNeeded() {
        guard pendingRequest == nil, let group = queue.first else { return }
        pendingRequest = group.request
        secret = ""
        saveInKeychain = group.request.profile.authentication.secretStorage == .keychain
        onRequest?(group.request.profile.id, group.request.purpose)
    }

    private func finishCurrent(_ result: Result<Data, Error>) {
        guard !queue.isEmpty else { return }
        let group = queue.removeFirst()
        pendingRequest = nil
        secret = ""
        onResolved?(group.request.profile.id)
        for continuation in group.continuations { continuation.resume(with: result) }
        showNextIfNeeded()
    }
}

@MainActor @Observable
final class HostKeyApprovalCoordinator: @preconcurrency HostKeyApprovalHandling {
    var pendingRequest: HostKeyApprovalRequest?
    private struct Group {
        var request: HostKeyApprovalRequest
        var continuations: [CheckedContinuation<HostKeyApproval, Never>]
    }
    private var queue: [Group] = []
    private let hostKeyStore: any HostKeyStoring
    var onError: ((String) -> Void)?
    var onRequest: ((HostKeyApprovalRequest) -> Void)?
    var onResolved: ((HostKeyApprovalRequest) -> Void)?

    init(hostKeyStore: any HostKeyStoring) { self.hostKeyStore = hostKeyStore }

    func approve(_ request: HostKeyApprovalRequest) async -> HostKeyApproval {
        await withCheckedContinuation { continuation in
            if let index = queue.firstIndex(where: { $0.request.id == request.id }) {
                queue[index].continuations.append(continuation)
            } else {
                queue.append(Group(request: request, continuations: [continuation]))
            }
            showNextIfNeeded()
        }
    }

    func trust() { resolve(.trust) }

    /// Replacing a changed fingerprint never continues the current handshake.
    /// The user must explicitly retry so the new connection validates afresh.
    func replaceChangedKey() {
        guard let request = pendingRequest, request.previousFingerprint != nil else { return }
        Task {
            do {
                try await hostKeyStore.trust(host: request.host, port: request.port,
                                             fingerprint: request.fingerprint)
                resolve(.reject)
            } catch {
                onError?(error.localizedDescription)
                resolve(.reject)
            }
        }
    }

    func reject() { resolve(.reject) }

    private func showNextIfNeeded() {
        guard pendingRequest == nil, let group = queue.first else { return }
        pendingRequest = group.request
        onRequest?(group.request)
    }

    private func resolve(_ approval: HostKeyApproval) {
        guard !queue.isEmpty else { return }
        let group = queue.removeFirst()
        pendingRequest = nil
        for continuation in group.continuations { continuation.resume(returning: approval) }
        onResolved?(group.request)
        showNextIfNeeded()
    }
}

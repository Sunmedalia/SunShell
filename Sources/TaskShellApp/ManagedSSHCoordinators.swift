import Foundation
import Observation
import TaskShellCore

@MainActor @Observable
final class CredentialPromptCoordinator: @preconcurrency SSHCredentialProviding {
    var pendingRequest: SSHCredentialRequest?
    var secret = ""
    var rememberCredential = true
    var saveInKeychain = false

    private struct Group {
        var request: SSHCredentialRequest
        var continuations: [UUID: CheckedContinuation<Data, Error>]
    }
    private var queue: [Group] = []
    var onSecretStored: ((CredentialOwner, String, SecretStorage) -> Void)?
    var onRequest: ((UUID, SSHCredentialPurpose) -> Void)?
    var onResolved: ((UUID) -> Void)?
    private let storeResolver: CredentialStoreResolver

    init(storeResolver: @escaping CredentialStoreResolver = { credentialStore(for: $0) }) {
        self.storeResolver = storeResolver
    }

    func credential(for request: SSHCredentialRequest) async throws -> Data {
        if request.usesStoredCredential,
           let id = request.profile.authentication.secretID,
           let stored = try storeResolver(request.profile.authentication.secretStorage).read(id: id) {
            return stored
        }
        let waiterID = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard !Task.isCancelled else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                if let index = queue.firstIndex(where: {
                    $0.request.profile.credentialOwner == request.profile.credentialOwner
                        && $0.request.purpose == request.purpose
                }) {
                    queue[index].continuations[waiterID] = continuation
                } else {
                    queue.append(Group(request: request, continuations: [waiterID: continuation]))
                }
                showNextIfNeeded()
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.cancelWaiter(waiterID) }
        }
    }

    func submit() {
        guard let group = queue.first else { return }
        let data = Data(secret.utf8)
        if group.request.allowsPersistentStorage, rememberCredential {
            guard let owner = group.request.profile.credentialOwner else {
                finishCurrent(.success(data))
                return
            }
            let id = group.request.profile.authentication.secretID ?? secretID(for: owner)
            let storage: SecretStorage = saveInKeychain ? .keychain : .sunShell
            do {
                try storeResolver(storage).write(data, id: id)
                let alternate: SecretStorage = storage == .sunShell ? .keychain : .sunShell
                try? storeResolver(alternate).delete(id: id)
                onSecretStored?(owner, id, storage)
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
        rememberCredential = group.request.allowsPersistentStorage
        saveInKeychain = group.request.profile.authentication.secretStorage == .keychain
        onRequest?(group.request.profile.id, group.request.purpose)
    }

    private func finishCurrent(_ result: Result<Data, Error>) {
        guard !queue.isEmpty else { return }
        let group = queue.removeFirst()
        pendingRequest = nil
        secret = ""
        rememberCredential = true
        onResolved?(group.request.profile.id)
        for continuation in group.continuations.values { continuation.resume(with: result) }
        showNextIfNeeded()
    }

    private func cancelWaiter(_ waiterID: UUID) {
        guard let groupIndex = queue.firstIndex(where: { $0.continuations[waiterID] != nil }),
              let continuation = queue[groupIndex].continuations.removeValue(forKey: waiterID) else { return }
        if queue[groupIndex].continuations.isEmpty {
            let request = queue.remove(at: groupIndex).request
            if groupIndex == 0 {
                pendingRequest = nil
                secret = ""
                onResolved?(request.profile.id)
                showNextIfNeeded()
            }
        }
        continuation.resume(throwing: CancellationError())
    }

    private func secretID(for owner: CredentialOwner) -> String {
        switch owner {
        case .host(let id):
            return "host.\(id.uuidString)"
        case .privateKey(let id):
            return "ssh-key.\(id.uuidString)"
        }
    }
}

@MainActor @Observable
final class HostKeyApprovalCoordinator: @preconcurrency HostKeyApprovalHandling {
    var pendingRequest: HostKeyApprovalRequest?
    private struct Group {
        var request: HostKeyApprovalRequest
        var continuations: [UUID: CheckedContinuation<HostKeyApproval, Never>]
    }
    private var queue: [Group] = []
    private let hostKeyStore: any HostKeyStoring
    var onError: ((String) -> Void)?
    var onRequest: ((HostKeyApprovalRequest) -> Void)?
    var onResolved: ((HostKeyApprovalRequest) -> Void)?

    init(hostKeyStore: any HostKeyStoring) { self.hostKeyStore = hostKeyStore }

    func approve(_ request: HostKeyApprovalRequest) async -> HostKeyApproval {
        let waiterID = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled else {
                    continuation.resume(returning: .reject)
                    return
                }
                if let index = queue.firstIndex(where: { $0.request.id == request.id }) {
                    queue[index].continuations[waiterID] = continuation
                } else {
                    queue.append(Group(request: request, continuations: [waiterID: continuation]))
                }
                showNextIfNeeded()
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.cancelWaiter(waiterID) }
        }
    }

    func trust() {
        guard let requestID = pendingRequest?.id else { return }
        resolve(.trust, expectedRequestID: requestID)
    }

    /// Replacing a changed fingerprint never continues the current handshake.
    /// The user must explicitly retry so the new connection validates afresh.
    func replaceChangedKey() {
        guard let request = pendingRequest, request.previousFingerprint != nil else { return }
        Task {
            do {
                try await hostKeyStore.trust(host: request.host, port: request.port,
                                             fingerprint: request.fingerprint)
                resolve(.reject, expectedRequestID: request.id)
            } catch {
                onError?(error.localizedDescription)
                resolve(.reject, expectedRequestID: request.id)
            }
        }
    }

    func reject() {
        guard let requestID = pendingRequest?.id else { return }
        resolve(.reject, expectedRequestID: requestID)
    }

    private func showNextIfNeeded() {
        guard pendingRequest == nil, let group = queue.first else { return }
        pendingRequest = group.request
        onRequest?(group.request)
    }

    private func resolve(_ approval: HostKeyApproval, expectedRequestID: String) {
        guard queue.first?.request.id == expectedRequestID else { return }
        let group = queue.removeFirst()
        pendingRequest = nil
        for continuation in group.continuations.values { continuation.resume(returning: approval) }
        onResolved?(group.request)
        showNextIfNeeded()
    }

    private func cancelWaiter(_ waiterID: UUID) {
        guard let groupIndex = queue.firstIndex(where: { $0.continuations[waiterID] != nil }),
              let continuation = queue[groupIndex].continuations.removeValue(forKey: waiterID) else { return }
        if queue[groupIndex].continuations.isEmpty {
            let request = queue.remove(at: groupIndex).request
            if groupIndex == 0 {
                pendingRequest = nil
                onResolved?(request)
                showNextIfNeeded()
            }
        }
        continuation.resume(returning: .reject)
    }
}

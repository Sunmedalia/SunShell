import Foundation
import TaskShellCore

typealias CredentialStoreResolver = @Sendable (SecretStorage) -> any SecretStoring

func credentialStore(for storage: SecretStorage) -> any SecretStoring {
    switch storage {
    case .sunShell:
        // This is an explicit local-vault read. Do not migrate a Keychain item
        // behind the user's back when they selected one storage location.
        return ApplicationSecretStore(legacy: nil)
    case .keychain:
        return KeychainSecretStore()
    }
}

func alternateCredentialStore(for storage: SecretStorage) -> any SecretStoring {
    credentialStore(for: storage == .sunShell ? .keychain : .sunShell)
}

/// Applies a connection editor's credential intent without ever placing the
/// plaintext secret in the workspace archive. A blank editor field keeps the
/// existing opaque reference; opting out removes the value from both stores.
enum HostCredentialPersistence {
    static func applying(
        to source: HostProfile,
        existing: HostProfile?,
        secret: String?,
        rememberCredential: Bool,
        targetStorage: SecretStorage,
        storeResolver: CredentialStoreResolver = { credentialStore(for: $0) }
    ) throws -> HostProfile {
        var saved = source
        let sourceReference = reference(from: source)
        let existingReference = existing.flatMap(reference(from:))
        let knownIDs = Set([sourceReference?.id, existingReference?.id].compactMap { $0 })

        guard saved.authentication.kind != .agent, rememberCredential else {
            for id in knownIDs {
                try? storeResolver(.sunShell).delete(id: id)
                try? storeResolver(.keychain).delete(id: id)
            }
            saved.authentication.secretID = nil
            saved.authentication.secretStorage = .sunShell
            return saved
        }

        let prior = sourceReference ?? existingReference
        let secretID = prior?.id ?? "host.\(saved.id.uuidString)"
        if let secret, !secret.isEmpty {
            try storeResolver(targetStorage).write(Data(secret.utf8), id: secretID)
            try? storeResolver(opposite(of: targetStorage)).delete(id: secretID)
            for staleID in knownIDs where staleID != secretID {
                try? storeResolver(.sunShell).delete(id: staleID)
                try? storeResolver(.keychain).delete(id: staleID)
            }
            saved.authentication.secretID = secretID
            saved.authentication.secretStorage = targetStorage
            return saved
        }

        guard let prior else {
            saved.authentication.secretID = nil
            saved.authentication.secretStorage = targetStorage
            return saved
        }
        if prior.storage != targetStorage {
            guard let data = try storeResolver(prior.storage).read(id: prior.id) else {
                throw TaskShellError.missingSecret
            }
            try storeResolver(targetStorage).write(data, id: prior.id)
            try? storeResolver(prior.storage).delete(id: prior.id)
        }
        saved.authentication.secretID = prior.id
        saved.authentication.secretStorage = targetStorage
        return saved
    }

    private static func reference(
        from host: HostProfile
    ) -> (id: String, storage: SecretStorage)? {
        guard let id = host.authentication.secretID, !id.isEmpty else { return nil }
        return (id, host.authentication.secretStorage)
    }

    private static func opposite(of storage: SecretStorage) -> SecretStorage {
        storage == .sunShell ? .keychain : .sunShell
    }
}

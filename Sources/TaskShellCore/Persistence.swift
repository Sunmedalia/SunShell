import Foundation
#if canImport(CryptoKit)
import CryptoKit
#endif
#if canImport(Security)
import Security
#endif

public struct WorkspaceArchive: Codable, Sendable {
    public static let currentSchemaVersion = 8
    public var schemaVersion: Int
    public var workspaces: [Workspace]
    public var hosts: [HostProfile]
    public var connectionGroups: [ConnectionGroup]
    public var sshPrivateKeys: [SSHPrivateKeyReference]
    public var snippets: [Snippet]
    public var transferJobs: [TransferJob]
    public var portForwards: [PortForward]
    public init(schemaVersion: Int = currentSchemaVersion, workspaces: [Workspace], hosts: [HostProfile] = [],
                connectionGroups: [ConnectionGroup] = [],
                sshPrivateKeys: [SSHPrivateKeyReference] = [],
                snippets: [Snippet] = [], transferJobs: [TransferJob] = [], portForwards: [PortForward] = []) {
        self.schemaVersion = schemaVersion; self.workspaces = workspaces; self.hosts = hosts
        self.connectionGroups = connectionGroups; self.sshPrivateKeys = sshPrivateKeys
        self.snippets = snippets; self.transferJobs = transferJobs; self.portForwards = portForwards
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion, workspaces, hosts, connectionGroups, sshPrivateKeys
        case snippets, transferJobs, portForwards
    }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try c.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 1
        workspaces = try c.decodeIfPresent([Workspace].self, forKey: .workspaces) ?? []
        hosts = try c.decodeIfPresent([HostProfile].self, forKey: .hosts) ?? []
        connectionGroups = try c.decodeIfPresent(
            [ConnectionGroup].self, forKey: .connectionGroups
        ) ?? []
        sshPrivateKeys = try c.decodeIfPresent(
            [SSHPrivateKeyReference].self, forKey: .sshPrivateKeys
        ) ?? []
        snippets = try c.decodeIfPresent([Snippet].self, forKey: .snippets) ?? []
        transferJobs = try c.decodeIfPresent([TransferJob].self, forKey: .transferJobs) ?? []
        portForwards = try c.decodeIfPresent([PortForward].self, forKey: .portForwards) ?? []
    }

    @discardableResult
    public mutating func migrateManagementMetadata() -> Bool {
        var changed = false
        connectionGroups = normalizedGroups(connectionGroups, changed: &changed)
        sshPrivateKeys = normalizedPrivateKeys(sshPrivateKeys, changed: &changed)

        for index in hosts.indices {
            let legacyGroup = hosts[index].group?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if hosts[index].groupID == nil, let legacyGroup, !legacyGroup.isEmpty {
                if let existing = connectionGroups.first(where: {
                    $0.name.caseInsensitiveCompare(legacyGroup) == .orderedSame
                }) {
                    hosts[index].groupID = existing.id
                } else {
                    let group = ConnectionGroup(name: legacyGroup)
                    connectionGroups.append(group)
                    hosts[index].groupID = group.id
                }
                changed = true
            }

            guard hosts[index].authentication.kind == .privateKey,
                  hosts[index].authentication.privateKeyID == nil,
                  case .manual = hosts[index].openSSHSource,
                  let rawPath = hosts[index].authentication.privateKeyPath?
                    .trimmingCharacters(in: .whitespacesAndNewlines),
                  !rawPath.isEmpty else {
                continue
            }
            let path = NSString(string: rawPath).expandingTildeInPath
            let secretID = hosts[index].authentication.secretID
            let storage = hosts[index].authentication.secretStorage
            let reference: SSHPrivateKeyReference
            if let existing = sshPrivateKeys.first(where: {
                $0.filePath == path && $0.secretID == secretID && $0.secretStorage == storage
            }) {
                reference = existing
            } else {
                let proposed = URL(fileURLWithPath: path).lastPathComponent
                let fallback = proposed.isEmpty ? "SSH Key" : proposed
                reference = SSHPrivateKeyReference(
                    name: availablePrivateKeyName(fallback),
                    filePath: path,
                    secretID: secretID,
                    secretStorage: storage
                )
                sshPrivateKeys.append(reference)
            }
            hosts[index].authentication.privateKeyID = reference.id
            changed = true
        }

        connectionGroups.sort {
            $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
        sshPrivateKeys.sort {
            $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
        return changed
    }

    private func normalizedGroups(
        _ source: [ConnectionGroup],
        changed: inout Bool
    ) -> [ConnectionGroup] {
        var result: [ConnectionGroup] = []
        for value in source {
            let normalized = value.normalized()
            guard !normalized.name.isEmpty,
                  !result.contains(where: {
                      $0.name.caseInsensitiveCompare(normalized.name) == .orderedSame
                  }) else {
                changed = true
                continue
            }
            if normalized != value { changed = true }
            result.append(normalized)
        }
        return result
    }

    private func normalizedPrivateKeys(
        _ source: [SSHPrivateKeyReference],
        changed: inout Bool
    ) -> [SSHPrivateKeyReference] {
        var result: [SSHPrivateKeyReference] = []
        for value in source {
            let normalized = value.normalized()
            guard !normalized.name.isEmpty, !normalized.filePath.isEmpty else {
                changed = true
                continue
            }
            if normalized != value { changed = true }
            result.append(normalized)
        }
        return result
    }

    private func availablePrivateKeyName(_ requested: String) -> String {
        let names = Set(sshPrivateKeys.map { $0.name.lowercased() })
        guard names.contains(requested.lowercased()) else { return requested }
        var suffix = 2
        while names.contains("\(requested) \(suffix)".lowercased()) { suffix += 1 }
        return "\(requested) \(suffix)"
    }
}
public protocol WorkspaceStoring: Sendable {
    func load() async throws -> WorkspaceArchive
    func save(_ archive: WorkspaceArchive) async throws
    func snapshot(_ archive: WorkspaceArchive) async throws
}
public actor WorkspaceStore: WorkspaceStoring {
    public let dataURL: URL; public let snapshotURL: URL
    private let encoder: JSONEncoder; private let decoder = JSONDecoder()
    public init(baseDirectory: URL? = nil) {
        // Keep the legacy directory so the product rename does not orphan existing workspaces.
        let root = baseDirectory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appending(path: "TaskShell")
        dataURL = root.appending(path: "workspace-v1.json"); snapshotURL = root.appending(path: "recovery-v1.json")
        encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
        decoder.dateDecodingStrategy = .iso8601
    }
    public func load() throws -> WorkspaceArchive {
        let primaryExists = FileManager.default.fileExists(atPath: dataURL.path)
        let snapshotExists = FileManager.default.fileExists(atPath: snapshotURL.path)
        guard primaryExists || snapshotExists else { return .init(workspaces: []) }
        let decodedArchive: WorkspaceArchive
        if primaryExists, let primary = try? decode(dataURL) {
            decodedArchive = primary
        } else if snapshotExists {
            decodedArchive = try decode(snapshotURL)
        } else {
            decodedArchive = try decode(dataURL)
        }
        var archive = decodedArchive
        guard archive.schemaVersion <= WorkspaceArchive.currentSchemaVersion else { throw TaskShellError.unsupported("workspace schema \(archive.schemaVersion)") }
        let metadataChanged = archive.migrateManagementMetadata()
        let schemaChanged = archive.schemaVersion < WorkspaceArchive.currentSchemaVersion
        if schemaChanged {
            archive.schemaVersion = WorkspaceArchive.currentSchemaVersion
        }
        archive.transferJobs = archive.transferJobs.map { job in
            guard job.state == .running || job.state == .queued else { return job }
            var interrupted = job; interrupted.state = .failed
            interrupted.error = "Transfer interrupted when SunShell closed. Retry to continue."
            return interrupted
        }
        let completed = archive.transferJobs.filter { $0.state == .completed }.sorted { $0.createdAt > $1.createdAt }
        let retainedCompleted = Set(completed.prefix(50).map(\.id))
        archive.transferJobs.removeAll { $0.state == .completed && !retainedCompleted.contains($0.id) }
        if metadataChanged || schemaChanged {
            try save(archive)
        }
        return archive
    }
    public func save(_ archive: WorkspaceArchive) throws {
        // Rotate only a valid previous primary into recovery. This keeps the
        // snapshot last-known-good and avoids encoding the new archive twice.
        if FileManager.default.fileExists(atPath: dataURL.path),
           let data = try? Data(contentsOf: dataURL),
           (try? decoder.decode(WorkspaceArchive.self, from: data)) != nil {
            try prepareDirectory()
            try data.write(to: snapshotURL, options: [.atomic, .completeFileProtection])
            try protect(snapshotURL)
        }
        try write(archive, to: dataURL)
    }
    public func snapshot(_ archive: WorkspaceArchive) throws { try write(archive, to: snapshotURL) }
    private func write(_ archive: WorkspaceArchive, to url: URL) throws {
        try prepareDirectory()
        try encoder.encode(archive).write(to: url, options: [.atomic, .completeFileProtection])
        try protect(url)
    }
    private func decode(_ url: URL) throws -> WorkspaceArchive {
        try decoder.decode(WorkspaceArchive.self, from: Data(contentsOf: url))
    }
    private func prepareDirectory() throws {
        let directory = dataURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
    }
    private func protect(_ url: URL) throws {
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}

public protocol SecretStoring: Sendable {
    func write(_ data: Data, id: String) throws
    func read(id: String) throws -> Data?
    func delete(id: String) throws
}
#if canImport(CryptoKit)
/// Local encrypted credential storage. Both the AES-256 key and ciphertext vault
/// are private to the current macOS user (mode 0600); plaintext is never persisted.
public final class EncryptedFileSecretStore: SecretStoring, @unchecked Sendable {
    private static let fileLock = NSLock()
    public let baseDirectory: URL
    public let keyURL: URL
    public let vaultURL: URL

    public init(baseDirectory: URL? = nil) {
        self.baseDirectory = baseDirectory
            ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appending(path: "TaskShell/Secrets", directoryHint: .isDirectory)
        keyURL = self.baseDirectory.appending(path: "vault-key-v1.bin")
        vaultURL = self.baseDirectory.appending(path: "vault-v1.json")
    }

    public func write(_ data: Data, id: String) throws {
        try withFileLock {
            var vault = try loadVault()
            let sealed = try AES.GCM.seal(data, using: try loadOrCreateKey())
            guard let combined = sealed.combined else {
                throw TaskShellError.processFailed("Could not encode the encrypted credential.")
            }
            vault[id] = combined
            try persist(vault)
        }
    }

    public func read(id: String) throws -> Data? {
        try withFileLock {
            guard let combined = try loadVault()[id] else { return nil }
            let box = try AES.GCM.SealedBox(combined: combined)
            return try AES.GCM.open(box, using: try loadOrCreateKey())
        }
    }

    public func delete(id: String) throws {
        try withFileLock {
            var vault = try loadVault()
            guard vault.removeValue(forKey: id) != nil else { return }
            try persist(vault)
        }
    }

    private func loadOrCreateKey() throws -> SymmetricKey {
        try prepareDirectory()
        if FileManager.default.fileExists(atPath: keyURL.path) {
            let data = try Data(contentsOf: keyURL)
            guard data.count == 32 else { throw TaskShellError.processFailed("The local credential key is invalid.") }
            return SymmetricKey(data: data)
        }
        let key = SymmetricKey(size: .bits256)
        let data = key.withUnsafeBytes { Data($0) }
        try data.write(to: keyURL, options: [.atomic, .completeFileProtection])
        try protect(keyURL)
        return key
    }

    private func loadVault() throws -> [String: Data] {
        guard FileManager.default.fileExists(atPath: vaultURL.path) else { return [:] }
        return try JSONDecoder().decode([String: Data].self, from: Data(contentsOf: vaultURL))
    }

    private func persist(_ vault: [String: Data]) throws {
        try prepareDirectory()
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(vault).write(to: vaultURL, options: [.atomic, .completeFileProtection])
        try protect(vaultURL)
    }

    private func prepareDirectory() throws {
        try FileManager.default.createDirectory(at: baseDirectory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: baseDirectory.path)
    }

    private func protect(_ url: URL) throws {
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    private func withFileLock<T>(_ body: () throws -> T) rethrows -> T {
        Self.fileLock.lock(); defer { Self.fileLock.unlock() }; return try body()
    }
}
#endif
#if canImport(Security)
public struct KeychainSecretStore: SecretStoring {
    public let service: String
    public init(service: String = "dev.taskshell.secrets") { self.service = service }
    public func write(_ data: Data, id: String) throws {
        try delete(id: id)
        let status = SecItemAdd([kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: id,
                                 kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly, kSecValueData: data] as CFDictionary, nil)
        guard status == errSecSuccess else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
    }
    public func read(id: String) throws -> Data? {
        var result: CFTypeRef?
        let status = SecItemCopyMatching([kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: id,
                                          kSecReturnData: true, kSecMatchLimit: kSecMatchLimitOne] as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
        return result as? Data
    }
    public func delete(id: String) throws {
        let status = SecItemDelete([kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: id] as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
    }
}

/// Writes new credentials to SunShell's encrypted local vault. Existing Keychain
/// values are read only as a one-time compatibility fallback and copied locally.
public final class ApplicationSecretStore: SecretStoring, @unchecked Sendable {
    private static let migrationLock = NSLock()
    private let primary: any SecretStoring
    private let legacy: (any SecretStoring)?

    public init(baseDirectory: URL? = nil, legacy: (any SecretStoring)? = KeychainSecretStore()) {
        primary = EncryptedFileSecretStore(baseDirectory: baseDirectory)
        self.legacy = legacy
    }

    public func write(_ data: Data, id: String) throws { try primary.write(data, id: id) }

    public func read(id: String) throws -> Data? {
        Self.migrationLock.lock(); defer { Self.migrationLock.unlock() }
        if let value = try primary.read(id: id) { return value }
        guard let value = try legacy?.read(id: id) else { return nil }
        try primary.write(value, id: id)
        try legacy?.delete(id: id)
        return value
    }

    public func delete(id: String) throws {
        try primary.delete(id: id)
        try legacy?.delete(id: id)
    }
}
#endif

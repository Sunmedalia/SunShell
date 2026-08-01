import Foundation

public enum AgentAPIAuthenticationMode: String, Codable, CaseIterable, Sendable {
    case apiKey
    case bearerToken

    public static func defaultMode(for backend: AgentBackendKind) -> Self {
        backend == .claudeCode ? .bearerToken : .apiKey
    }
}

/// Metadata for a reusable API configuration used by a remote CLI Agent.
///
/// The credential itself never appears in this value. `secretReference` is an
/// opaque pointer into SunShell's encrypted vault or macOS Keychain.
public struct AgentAPIProfile: Identifiable, Codable, Hashable, Sendable {
    public var id: UUID
    public var name: String
    public var backend: AgentBackendKind
    public var baseURL: String
    public var modelID: String
    public var authenticationMode: AgentAPIAuthenticationMode
    public var secretReference: AgentSecretReference?
    public var isDefault: Bool
    public var createdAt: Date
    public var updatedAt: Date

    public init(
        id: UUID = UUID(),
        name: String,
        backend: AgentBackendKind,
        baseURL: String,
        modelID: String = "",
        authenticationMode: AgentAPIAuthenticationMode? = nil,
        secretReference: AgentSecretReference? = nil,
        isDefault: Bool = false,
        createdAt: Date = .now,
        updatedAt: Date = .now
    ) {
        self.id = id
        self.name = name
        self.backend = backend
        self.baseURL = baseURL
        self.modelID = modelID
        self.authenticationMode = backend == .codexCLI
            ? .apiKey
            : (authenticationMode ?? .defaultMode(for: backend))
        self.secretReference = secretReference
        self.isDefault = isDefault
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    public var snapshot: AgentAPIProfileSnapshot {
        .init(
            profileID: id,
            name: name,
            backend: backend,
            baseURL: baseURL,
            modelID: modelID,
            authenticationMode: authenticationMode,
            secretReference: secretReference
        )
    }

    /// A Claude Code preset for an Anthropic-compatible DeepSeek endpoint.
    /// Users must provide their own credential; no token is bundled.
    public static var deepSeekClaude: AgentAPIProfile {
        .init(
            id: deepSeekClaudeID,
            name: "Claude · DeepSeek",
            backend: .claudeCode,
            baseURL: "https://api.deepseek.com/anthropic",
            modelID: "deepseek-v4-pro[1m]",
            isDefault: true,
            createdAt: presetDate,
            updatedAt: presetDate
        )
    }

    /// A generic Codex custom-provider preset. Codex currently expects a
    /// Responses-compatible endpoint; the user chooses the provider's model.
    public static var codexResponses: AgentAPIProfile {
        .init(
            id: codexResponsesID,
            name: "Codex · Responses API",
            backend: .codexCLI,
            baseURL: "https://api.openai.com/v1",
            modelID: "",
            isDefault: true,
            createdAt: presetDate,
            updatedAt: presetDate
        )
    }

    public static var defaultProfiles: [AgentAPIProfile] {
        [.deepSeekClaude, .codexResponses]
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case name
        case backend
        case baseURL
        case modelID
        case model
        case authenticationMode
        case secretReference
        case secretID
        case secretStorage
        case isDefault
        case createdAt
        case updatedAt
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        name = try container.decodeIfPresent(String.self, forKey: .name) ?? "Agent API"
        backend = try container.decodeIfPresent(AgentBackendKind.self, forKey: .backend) ?? .claudeCode
        baseURL = try container.decodeIfPresent(String.self, forKey: .baseURL) ?? ""
        modelID = try container.decodeIfPresent(String.self, forKey: .modelID)
            ?? container.decodeIfPresent(String.self, forKey: .model)
            ?? ""
        authenticationMode = backend == .codexCLI
            ? .apiKey
            : try container.decodeIfPresent(
                AgentAPIAuthenticationMode.self,
                forKey: .authenticationMode
            ) ?? .defaultMode(for: backend)
        if let reference = try container.decodeIfPresent(
            AgentSecretReference.self,
            forKey: .secretReference
        ) {
            secretReference = reference
        } else if let secretID = try container.decodeIfPresent(String.self, forKey: .secretID),
                  !secretID.isEmpty {
            let storage = try container.decodeIfPresent(
                SecretStorage.self,
                forKey: .secretStorage
            ) ?? .sunShell
            secretReference = .init(id: secretID, storage: storage)
        } else {
            secretReference = nil
        }
        isDefault = try container.decodeIfPresent(Bool.self, forKey: .isDefault) ?? false
        createdAt = try container.decodeIfPresent(Date.self, forKey: .createdAt) ?? .now
        updatedAt = try container.decodeIfPresent(Date.self, forKey: .updatedAt) ?? createdAt
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(name, forKey: .name)
        try container.encode(backend, forKey: .backend)
        try container.encode(baseURL, forKey: .baseURL)
        try container.encode(modelID, forKey: .modelID)
        try container.encode(authenticationMode, forKey: .authenticationMode)
        try container.encodeIfPresent(secretReference, forKey: .secretReference)
        try container.encode(isDefault, forKey: .isDefault)
        try container.encode(createdAt, forKey: .createdAt)
        try container.encode(updatedAt, forKey: .updatedAt)
    }

    private static let deepSeekClaudeID = UUID(uuid: (
        0x2D, 0x4E, 0x9D, 0xCA, 0x5A, 0xDA, 0x4B, 0xBC,
        0xB8, 0x0C, 0x8E, 0x37, 0xA7, 0xA8, 0x90, 0x01
    ))
    private static let codexResponsesID = UUID(uuid: (
        0x2D, 0x4E, 0x9D, 0xCA, 0x5A, 0xDA, 0x4B, 0xBC,
        0xB8, 0x0C, 0x8E, 0x37, 0xA7, 0xA8, 0x90, 0x02
    ))
    private static let presetDate = Date(timeIntervalSince1970: 0)
}

/// Immutable launch metadata captured from an API profile.
///
/// Sessions keep the opaque secret reference so rotating a credential updates
/// future launches without ever copying plaintext into a workspace or journal.
public struct AgentAPIProfileSnapshot: Codable, Hashable, Sendable {
    public var profileID: UUID
    public var name: String
    public var backend: AgentBackendKind
    public var baseURL: String
    public var modelID: String
    public var authenticationMode: AgentAPIAuthenticationMode
    public var secretReference: AgentSecretReference?

    public init(
        profileID: UUID,
        name: String,
        backend: AgentBackendKind,
        baseURL: String,
        modelID: String,
        authenticationMode: AgentAPIAuthenticationMode? = nil,
        secretReference: AgentSecretReference? = nil
    ) {
        self.profileID = profileID
        self.name = name
        self.backend = backend
        self.baseURL = baseURL
        self.modelID = modelID
        self.authenticationMode = backend == .codexCLI
            ? .apiKey
            : (authenticationMode ?? .defaultMode(for: backend))
        self.secretReference = secretReference
    }

    private enum CodingKeys: String, CodingKey {
        case profileID
        case name
        case backend
        case baseURL
        case modelID
        case authenticationMode
        case secretReference
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        profileID = try container.decode(UUID.self, forKey: .profileID)
        name = try container.decode(String.self, forKey: .name)
        backend = try container.decode(AgentBackendKind.self, forKey: .backend)
        baseURL = try container.decode(String.self, forKey: .baseURL)
        modelID = try container.decodeIfPresent(String.self, forKey: .modelID) ?? ""
        authenticationMode = backend == .codexCLI
            ? .apiKey
            : try container.decodeIfPresent(
                AgentAPIAuthenticationMode.self,
                forKey: .authenticationMode
            ) ?? .defaultMode(for: backend)
        secretReference = try container.decodeIfPresent(
            AgentSecretReference.self,
            forKey: .secretReference
        )
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(profileID, forKey: .profileID)
        try container.encode(name, forKey: .name)
        try container.encode(backend, forKey: .backend)
        try container.encode(baseURL, forKey: .baseURL)
        try container.encode(modelID, forKey: .modelID)
        try container.encode(authenticationMode, forKey: .authenticationMode)
        try container.encodeIfPresent(secretReference, forKey: .secretReference)
    }
}

public struct AgentAPIProfileArchive: Codable, Hashable, Sendable {
    public static let currentSchemaVersion = 2

    public var schemaVersion: Int
    public var profiles: [AgentAPIProfile]

    public init(
        schemaVersion: Int = currentSchemaVersion,
        profiles: [AgentAPIProfile] = AgentAPIProfile.defaultProfiles
    ) {
        self.schemaVersion = schemaVersion
        self.profiles = profiles
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion
        case profiles
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try container.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 1
        profiles = try container.decodeIfPresent(
            [AgentAPIProfile].self,
            forKey: .profiles
        ) ?? AgentAPIProfile.defaultProfiles
    }
}

public enum AgentAPIProfileStoreError: LocalizedError, Equatable, Sendable {
    case unsupportedSchema(Int)
    case unsupportedBackend(AgentBackendKind)
    case duplicateProfileID(UUID)

    public var errorDescription: String? {
        switch self {
        case .unsupportedSchema(let version):
            "The Agent API profile schema \(version) is newer than this version of SunShell supports."
        case .unsupportedBackend(let backend):
            "The Agent API profile backend \(backend.rawValue) is not supported."
        case .duplicateProfileID(let id):
            "The Agent API profile catalog contains duplicate id \(id.uuidString)."
        }
    }
}

public actor AgentAPIProfileStore {
    public let fileURL: URL
    public let snapshotURL: URL

    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    public init(baseDirectory: URL? = nil) {
        let root = baseDirectory ?? FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        )[0].appending(path: "TaskShell/Agents", directoryHint: .isDirectory)
        fileURL = root.appending(path: "api-profiles-v1.json")
        snapshotURL = root.appending(path: "api-profiles-recovery-v1.json")
        encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .deferredToDate
        encoder.outputFormatting = [.sortedKeys]
        decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .deferredToDate
    }

    public func load() throws -> AgentAPIProfileArchive {
        let primaryExists = FileManager.default.fileExists(atPath: fileURL.path)
        let snapshotExists = FileManager.default.fileExists(atPath: snapshotURL.path)
        guard primaryExists || snapshotExists else { return .init() }

        let archive: AgentAPIProfileArchive
        if primaryExists, let primary = try? decode(fileURL) {
            archive = primary
        } else if snapshotExists {
            archive = try decode(snapshotURL)
        } else {
            archive = try decode(fileURL)
        }
        try validate(archive)
        return archive
    }

    public func save(_ archive: AgentAPIProfileArchive) throws {
        try validate(archive)
        if FileManager.default.fileExists(atPath: fileURL.path),
           let prior = try? Data(contentsOf: fileURL),
           let priorArchive = try? decoder.decode(AgentAPIProfileArchive.self, from: prior),
           (try? validate(priorArchive)) != nil {
            try prepareDirectory()
            try prior.write(to: snapshotURL, options: [.atomic, .completeFileProtection])
            try protect(snapshotURL)
        }
        var current = archive
        current.schemaVersion = AgentAPIProfileArchive.currentSchemaVersion
        try write(current, to: fileURL)
    }

    @discardableResult
    public func upsert(_ profile: AgentAPIProfile) throws -> AgentAPIProfileArchive {
        try validate(profile)
        var archive = try load()
        if let index = archive.profiles.firstIndex(where: { $0.id == profile.id }) {
            archive.profiles[index] = profile
        } else {
            archive.profiles.append(profile)
        }
        try save(archive)
        return archive
    }

    @discardableResult
    public func delete(_ profileID: UUID) throws -> AgentAPIProfileArchive {
        var archive = try load()
        archive.profiles.removeAll { $0.id == profileID }
        try save(archive)
        return archive
    }

    private func decode(_ url: URL) throws -> AgentAPIProfileArchive {
        try decoder.decode(AgentAPIProfileArchive.self, from: Data(contentsOf: url))
    }

    private func write(_ archive: AgentAPIProfileArchive, to url: URL) throws {
        try prepareDirectory()
        try encoder.encode(archive).write(
            to: url,
            options: [.atomic, .completeFileProtection]
        )
        try protect(url)
    }

    private func validate(_ archive: AgentAPIProfileArchive) throws {
        guard archive.schemaVersion <= AgentAPIProfileArchive.currentSchemaVersion else {
            throw AgentAPIProfileStoreError.unsupportedSchema(archive.schemaVersion)
        }
        var identifiers: Set<UUID> = []
        for profile in archive.profiles {
            try validate(profile)
            guard identifiers.insert(profile.id).inserted else {
                throw AgentAPIProfileStoreError.duplicateProfileID(profile.id)
            }
        }
    }

    private func validate(_ profile: AgentAPIProfile) throws {
        switch profile.backend {
        case .claudeCode, .codexCLI:
            break
        case .sunShellNative, .custom:
            throw AgentAPIProfileStoreError.unsupportedBackend(profile.backend)
        }
    }

    private func prepareDirectory() throws {
        let directory = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o700],
            ofItemAtPath: directory.path
        )
    }

    private func protect(_ url: URL) throws {
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o600],
            ofItemAtPath: url.path
        )
    }
}

import Foundation
#if canImport(Security)
import Security
#endif

public struct WorkspaceArchive: Codable, Sendable {
    public static let currentSchemaVersion = 5
    public var schemaVersion: Int
    public var workspaces: [Workspace]
    public var hosts: [HostProfile]
    public var snippets: [Snippet]
    public var transferJobs: [TransferJob]
    public var portForwards: [PortForward]
    public init(schemaVersion: Int = currentSchemaVersion, workspaces: [Workspace], hosts: [HostProfile] = [],
                snippets: [Snippet] = [], transferJobs: [TransferJob] = [], portForwards: [PortForward] = []) {
        self.schemaVersion = schemaVersion; self.workspaces = workspaces; self.hosts = hosts
        self.snippets = snippets; self.transferJobs = transferJobs; self.portForwards = portForwards
    }

    private enum CodingKeys: String, CodingKey { case schemaVersion, workspaces, hosts, snippets, transferJobs, portForwards }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try c.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 1
        workspaces = try c.decodeIfPresent([Workspace].self, forKey: .workspaces) ?? []
        hosts = try c.decodeIfPresent([HostProfile].self, forKey: .hosts) ?? []
        snippets = try c.decodeIfPresent([Snippet].self, forKey: .snippets) ?? []
        transferJobs = try c.decodeIfPresent([TransferJob].self, forKey: .transferJobs) ?? []
        portForwards = try c.decodeIfPresent([PortForward].self, forKey: .portForwards) ?? []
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
        encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]; encoder.dateEncodingStrategy = .iso8601
        decoder.dateDecodingStrategy = .iso8601
    }
    public func load() throws -> WorkspaceArchive {
        let url = FileManager.default.fileExists(atPath: dataURL.path) ? dataURL : snapshotURL
        guard FileManager.default.fileExists(atPath: url.path) else { return .init(workspaces: []) }
        var archive = try decoder.decode(WorkspaceArchive.self, from: Data(contentsOf: url))
        guard archive.schemaVersion <= WorkspaceArchive.currentSchemaVersion else { throw TaskShellError.unsupported("workspace schema \(archive.schemaVersion)") }
        if archive.schemaVersion < WorkspaceArchive.currentSchemaVersion {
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
        return archive
    }
    public func save(_ archive: WorkspaceArchive) throws { try write(archive, to: dataURL) }
    public func snapshot(_ archive: WorkspaceArchive) throws { try write(archive, to: snapshotURL) }
    private func write(_ archive: WorkspaceArchive, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try encoder.encode(archive).write(to: url, options: [.atomic, .completeFileProtection])
    }
}

public protocol SecretStoring: Sendable {
    func write(_ data: Data, id: String) throws
    func read(id: String) throws -> Data?
    func delete(id: String) throws
}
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
#endif

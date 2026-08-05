import Foundation

public enum HostKeyDecision: Equatable, Sendable {
    case firstUse
    case trusted
    case changed(previousFingerprint: String)
}

public protocol HostKeyStoring: Sendable {
    func check(host: String, port: Int, fingerprint: String) async throws -> HostKeyDecision
    func trust(host: String, port: Int, fingerprint: String) async throws
    func remove(host: String, port: Int) async throws
    func trustedRecords() async throws -> [TrustedHostKeyRecord]
}

public struct TrustedHostKeyRecord: Codable, Equatable, Sendable, Identifiable {
    public var id: String { "\(host.lowercased()):\(port)" }
    public var host: String
    public var port: Int
    public var fingerprint: String
    public var firstSeenAt: Date
    public var lastSeenAt: Date
    public init(host: String, port: Int, fingerprint: String, firstSeenAt: Date, lastSeenAt: Date) {
        self.host = host; self.port = port; self.fingerprint = fingerprint
        self.firstSeenAt = firstSeenAt; self.lastSeenAt = lastSeenAt
    }
}

/// A small known-host database for TOFU decisions. It stores public fingerprints
/// only; authentication secrets remain in the encrypted credential vault.
public actor HostKeyStore: HostKeyStoring {
    private struct Record: Codable, Sendable {
        var fingerprint: String
        var firstSeenAt: Date
        var lastSeenAt: Date
    }
    private var records: [String: Record] = [:]
    private var didLoad = false
    private let url: URL
    private let enforcesExistingDirectoryPermissions: Bool
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    public init(url: URL? = nil) {
        // Keep the legacy directory so trusted fingerprints survive the product rename.
        if let url {
            self.url = url
            enforcesExistingDirectoryPermissions = false
        } else {
            self.url = FileManager.default.urls(
                for: .applicationSupportDirectory,
                in: .userDomainMask
            )[0].appending(path: "TaskShell/known-hosts-v1.json")
            enforcesExistingDirectoryPermissions = true
        }
    }

    public func check(host: String, port: Int, fingerprint: String) throws -> HostKeyDecision {
        try loadIfNeeded()
        guard let existing = records[key(host, port)] else { return .firstUse }
        return existing.fingerprint == fingerprint ? .trusted : .changed(previousFingerprint: existing.fingerprint)
    }

    public func trust(host: String, port: Int, fingerprint: String) throws {
        try loadIfNeeded()
        let id = key(host, port), now = Date.now
        records[id] = Record(fingerprint: fingerprint, firstSeenAt: records[id]?.firstSeenAt ?? now, lastSeenAt: now)
        try persist()
    }

    public func remove(host: String, port: Int) throws {
        try loadIfNeeded(); records.removeValue(forKey: key(host, port)); try persist()
    }

    public func trustedRecords() throws -> [TrustedHostKeyRecord] {
        try loadIfNeeded()
        return records.map { key, record in
            let split = key.lastIndex(of: ":")
            let host = split.map { String(key[..<$0]) } ?? key
            let port = split.flatMap { Int(key[key.index(after: $0)...]) } ?? 22
            return TrustedHostKeyRecord(host: host, port: port,
                                        fingerprint: record.fingerprint,
                                        firstSeenAt: record.firstSeenAt, lastSeenAt: record.lastSeenAt)
        }.sorted { $0.host.localizedStandardCompare($1.host) == .orderedAscending }
    }

    private func key(_ host: String, _ port: Int) -> String { "\(host.lowercased()):\(port)" }
    private func loadIfNeeded() throws {
        guard !didLoad else { return }
        if FileManager.default.fileExists(atPath: url.path) {
            records = try decoder.decode(
                [String: Record].self,
                from: Data(contentsOf: url)
            )
        }
        didLoad = true
    }
    private func persist() throws {
        let directory = url.deletingLastPathComponent()
        let directoryExisted = FileManager.default.fileExists(
            atPath: directory.path
        )
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        if !directoryExisted || enforcesExistingDirectoryPermissions {
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o700],
                ofItemAtPath: directory.path
            )
        }
        try encoder.encode(records).write(
            to: url,
            options: [.atomic, .completeFileProtection]
        )
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o600],
            ofItemAtPath: url.path
        )
    }
}

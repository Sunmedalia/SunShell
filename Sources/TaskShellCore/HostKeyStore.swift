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
}

/// A small known-host database for TOFU decisions. It stores public fingerprints
/// only; authentication secrets remain in Keychain.
public actor HostKeyStore: HostKeyStoring {
    private struct Record: Codable, Sendable {
        var fingerprint: String
        var firstSeenAt: Date
        var lastSeenAt: Date
    }
    private var records: [String: Record] = [:]
    private let url: URL
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    public init(url: URL? = nil) {
        self.url = url ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appending(path: "TaskShell/known-hosts-v1.json")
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

    private func key(_ host: String, _ port: Int) -> String { "\(host.lowercased()):\(port)" }
    private func loadIfNeeded() throws {
        guard records.isEmpty, FileManager.default.fileExists(atPath: url.path) else { return }
        records = try decoder.decode([String: Record].self, from: Data(contentsOf: url))
    }
    private func persist() throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try encoder.encode(records).write(to: url, options: [.atomic, .completeFileProtection])
    }
}

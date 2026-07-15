import Foundation

public struct TerminalSize: Codable, Hashable, Sendable {
    public var columns: Int; public var rows: Int; public var pixelWidth: Int; public var pixelHeight: Int
    public init(columns: Int, rows: Int, pixelWidth: Int = 0, pixelHeight: Int = 0) {
        self.columns = columns; self.rows = rows; self.pixelWidth = pixelWidth; self.pixelHeight = pixelHeight
    }
}
public struct SSHConnectionConfiguration: Sendable {
    public var profile: HostProfile; public var jumpHosts: [HostProfile]
    public init(profile: HostProfile, jumpHosts: [HostProfile] = []) { self.profile = profile; self.jumpHosts = jumpHosts }
}
public protocol PTYChannel: Sendable {
    var output: AsyncThrowingStream<Data, Error> { get }
    func resize(_ size: TerminalSize) async throws
    func send(_ data: Data) async throws
    func close() async
}
public protocol SFTPChannel: Sendable { func close() async }
public protocol ForwardChannel: Sendable { func close() async }
public protocol SSHTransport: Sendable {
    func connect(configuration: SSHConnectionConfiguration) async throws
    func openPTY(size: TerminalSize, environment: [String: String]) async throws -> any PTYChannel
    func openSFTP() async throws -> any SFTPChannel
    func openForward(_ forward: PortForward) async throws -> any ForwardChannel
    func disconnect() async
}

public enum TaskShellError: LocalizedError, Equatable {
    case invalidPort(Int), unsupported(String), missingSecret, processFailed(String), hostKeyChanged(host: String)
    public var errorDescription: String? { switch self {
    case .invalidPort(let p): "Invalid port: \(p)"; case .unsupported(let value): "Unsupported: \(value)"
    case .missingSecret: "The required secret is missing from Keychain."
    case .processFailed(let reason): reason; case .hostKeyChanged(let host): "The host key for \(host) changed. Connection blocked."
    } }
}

public enum ShellQuoting {
    public static func singleQuote(_ value: String) -> String { "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'" }
    public static func directoryRestoreCommand(_ path: String) -> String { "cd -- \(singleQuote(path))" }
}

public struct OpenSSHInvocation: Equatable, Sendable {
    public var executable = "/usr/bin/ssh"; public var arguments: [String]; public var environment: [String: String]
    public static func make(profile: HostProfile, jumpHosts: [HostProfile] = []) throws -> Self {
        if case .configAlias(let alias) = profile.openSSHSource {
            guard !alias.isEmpty, !alias.hasPrefix("-") else { throw TaskShellError.processFailed("Invalid SSH config alias.") }
            return .init(arguments: ["-tt", alias], environment: [:])
        }
        guard (1...65535).contains(profile.port) else { throw TaskShellError.invalidPort(profile.port) }
        var args = ["-tt", "-o", "ConnectTimeout=\(profile.connectionTimeoutSeconds)", "-o", "ServerAliveInterval=\(profile.keepaliveSeconds)"]
        if !jumpHosts.isEmpty {
            args += ["-J", jumpHosts.map(Self.jumpEndpoint).joined(separator: ",")]
        }
        if profile.port != 22 { args += ["-p", String(profile.port)] }
        if profile.authentication.kind == .privateKey, let path = profile.authentication.privateKeyPath { args += ["-i", path] }
        args.append("\(profile.username)@\(profile.host)")
        return .init(arguments: args, environment: [:])
    }

    private static func jumpEndpoint(_ host: HostProfile) -> String {
        if case .configAlias(let alias) = host.openSSHSource { return alias }
        return "\(host.username)@\(host.host):\(host.port)"
    }
}

public enum JumpHostResolutionError: LocalizedError, Equatable, Sendable {
    case missing(UUID)
    case cycle(UUID)
    public var errorDescription: String? {
        switch self {
        case .missing(let id): "A jump host is missing: \(id.uuidString)"
        case .cycle: "The jump-host chain contains a cycle."
        }
    }
}

public enum JumpHostResolver {
    public static func resolve(for profile: HostProfile, hosts: [HostProfile]) throws -> [HostProfile] {
        let lookup = Dictionary(uniqueKeysWithValues: hosts.map { ($0.id, $0) })
        var visiting: Set<UUID> = [profile.id]
        var emitted: Set<UUID> = []
        var result: [HostProfile] = []

        func visit(_ id: UUID) throws {
            guard let host = lookup[id] else { throw JumpHostResolutionError.missing(id) }
            guard !visiting.contains(id) else { throw JumpHostResolutionError.cycle(id) }
            if emitted.contains(id) { return }
            visiting.insert(id)
            for dependency in host.jumpHostIDs { try visit(dependency) }
            visiting.remove(id)
            emitted.insert(id); result.append(host)
        }
        for id in profile.jumpHostIDs { try visit(id) }
        return result
    }
}

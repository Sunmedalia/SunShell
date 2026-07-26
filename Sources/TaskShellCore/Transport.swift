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

public enum SSHCredentialPurpose: String, Sendable { case password, privateKeyPassphrase }

public struct SSHCredentialRequest: Sendable, Equatable {
    public var profile: HostProfile
    public var purpose: SSHCredentialPurpose
    public var allowsPersistentStorage: Bool
    public var isRetry: Bool
    public var usesStoredCredential: Bool
    public init(profile: HostProfile, purpose: SSHCredentialPurpose,
                allowsPersistentStorage: Bool = true, isRetry: Bool = false,
                usesStoredCredential: Bool = true) {
        self.profile = profile
        self.purpose = purpose
        self.allowsPersistentStorage = allowsPersistentStorage
        self.isRetry = isRetry
        self.usesStoredCredential = usesStoredCredential
    }
}

public protocol SSHCredentialProviding: Sendable {
    func credential(for request: SSHCredentialRequest) async throws -> Data
}

public struct HostKeyApprovalRequest: Sendable, Equatable, Identifiable {
    public var id: String { "\(host.lowercased()):\(port):\(fingerprint)" }
    public var host: String
    public var port: Int
    public var keyType: String
    public var fingerprint: String
    public var previousFingerprint: String?
    public var isJumpHost: Bool
    public init(host: String, port: Int, keyType: String, fingerprint: String,
                previousFingerprint: String? = nil, isJumpHost: Bool = false) {
        self.host = host; self.port = port; self.keyType = keyType; self.fingerprint = fingerprint
        self.previousFingerprint = previousFingerprint; self.isJumpHost = isJumpHost
    }
}

public enum HostKeyApproval: Sendable, Equatable { case trust, reject }

public protocol HostKeyApprovalHandling: Sendable {
    func approve(_ request: HostKeyApprovalRequest) async -> HostKeyApproval
}

public enum TransportSelectionReason: Sendable, Equatable {
    case requested
    case macOS14Compatibility
    case configAlias
    case agentAuthentication
    case proxyCompatibility
}

public struct TransportSelection: Sendable, Equatable {
    public var engine: TransportEngine
    public var reason: TransportSelectionReason
    public var isCompatibilityFallback: Bool { engine == .openSSH && reason == .macOS14Compatibility }
    public init(engine: TransportEngine, reason: TransportSelectionReason) { self.engine = engine; self.reason = reason }
}

public enum TransportSelectionPolicy {
    public static func select(profile: HostProfile, isCitadelAvailable: Bool) -> TransportSelection {
        if case .configAlias = profile.openSSHSource { return .init(engine: .openSSH, reason: .configAlias) }
        if profile.proxy.isEnabled { return .init(engine: .openSSH, reason: .proxyCompatibility) }
        if profile.authentication.kind == .agent { return .init(engine: .openSSH, reason: .agentAuthentication) }
        guard profile.engine == .citadel else { return .init(engine: .openSSH, reason: .requested) }
        guard isCitadelAvailable else { return .init(engine: .openSSH, reason: .macOS14Compatibility) }
        return .init(engine: .citadel, reason: .requested)
    }
}

public enum OpenSSHProxy {
    public static func validateCompatibility(profile: HostProfile, jumpHosts: [HostProfile]) throws {
        guard !profile.proxy.isEnabled || jumpHosts.isEmpty else {
            throw TaskShellError.unsupported("A direct proxy and a ProxyJump chain cannot be enabled on the same connection.")
        }
    }

    public static func arguments(for profile: HostProfile) throws -> [String] {
        guard profile.proxy.isEnabled else { return [] }
        let host = profile.proxy.host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !host.isEmpty, (1...65535).contains(profile.proxy.port),
              host.unicodeScalars.allSatisfy({ CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.-_:").contains($0) }) else {
            throw TaskShellError.processFailed("Invalid proxy host or port.")
        }
        let protocolName = profile.proxy.kind == .http ? "connect" : "5"
        let command = "/usr/bin/nc -X \(protocolName) -x \(host):\(profile.proxy.port) %h %p"
        return ["-o", "ProxyCommand=\(command)"]
    }
}

public struct ReconnectPolicy: Sendable, Equatable {
    public var delays: [TimeInterval]
    public init(delays: [TimeInterval] = [1, 2, 4, 8, 15]) {
        self.delays = delays
    }

    public func decision(for kind: ConnectionFailureKind, attempt: Int,
                         wasRequested: Bool = false, cleanExit: Bool = false) -> ReconnectDecision {
        guard !wasRequested, !cleanExit else { return .stop(kind) }
        guard [.dns, .timeout, .refused, .transport].contains(kind), attempt < delays.count else {
            return .stop(kind)
        }
        return .retry(after: delays[attempt])
    }
}

public enum ConnectionFailureKind: String, Codable, CaseIterable, Sendable, Equatable {
    case dns, timeout, refused, authentication, hostKey, proxy, configuration, cancelled, transport, unknown
}

public enum ReconnectDecision: Sendable, Equatable {
    case retry(after: TimeInterval)
    case stop(ConnectionFailureKind)
}

public struct ConnectionDiagnosticReport: Sendable, Equatable, Identifiable {
    public let id: UUID
    public let profileID: UUID
    public let startedAt: Date
    public let duration: TimeInterval
    public let engine: TransportEngine
    public let route: String
    public let succeeded: Bool
    public let failureKind: ConnectionFailureKind?
    public let summary: String
    public let detail: String
    public let exitStatus: Int32?

    public init(id: UUID = UUID(), profileID: UUID, startedAt: Date, duration: TimeInterval,
                engine: TransportEngine, route: String, succeeded: Bool,
                failureKind: ConnectionFailureKind? = nil, summary: String,
                detail: String = "", exitStatus: Int32? = nil) {
        self.id = id; self.profileID = profileID; self.startedAt = startedAt; self.duration = duration
        self.engine = engine; self.route = route; self.succeeded = succeeded
        self.failureKind = failureKind; self.summary = summary; self.detail = detail; self.exitStatus = exitStatus
    }
}

public enum OpenSSHHostKeyPrompt {
    public static func requiresFirstUseConfirmation(_ output: String) -> Bool {
        let message = output.lowercased()
        return (message.contains("the authenticity of host")
            && message.contains("can't be established"))
            || message.contains("are you sure you want to continue connecting")
    }
}

public enum SSHFailureClassifier {
    public static func classify(output: String, exitStatus: Int32? = nil,
                                wasCancelled: Bool = false) -> ConnectionFailureKind {
        if wasCancelled { return .cancelled }
        let message = output.lowercased()
        if contains(message, ["permission denied", "authentication failed", "too many authentication failures"]) {
            return .authentication
        }
        if contains(message, ["host key verification failed", "remote host identification has changed",
                              "offending key", "host key was not trusted"])
            || OpenSSHHostKeyPrompt.requiresFirstUseConfirmation(output) {
            return .hostKey
        }
        if contains(message, ["could not resolve hostname", "nodename nor servname", "name or service not known"]) {
            return .dns
        }
        if contains(message, ["connection timed out", "operation timed out", "connect timeout"]) { return .timeout }
        if message.contains("connection refused") { return .refused }
        if contains(message, ["proxycommand", "proxy error", "proxy connect", "proxyjump",
                              "proxyconnect", "stdio forwarding failed", "unknown port 65535"]) {
            return .proxy
        }
        if contains(message, ["bad configuration option", "invalid ssh configuration", "no such identity",
                              "identity file", "hostname contains invalid characters"]) { return .configuration }
        if contains(message, ["connection reset", "broken pipe", "connection closed", "connection lost",
                              "kex_exchange_identification", "client_loop: send disconnect"]) { return .transport }
        if let exitStatus, exitStatus != 0 { return .unknown }
        return .transport
    }

    private static func contains(_ message: String, _ needles: [String]) -> Bool {
        needles.contains(where: message.contains)
    }
}
public struct PTYOutputStream: AsyncSequence, Sendable {
    public typealias Element = Data

    public struct AsyncIterator: AsyncIteratorProtocol, Sendable {
        fileprivate let buffer: PTYOutputBuffer

        public mutating func next() async throws -> Data? {
            let identifier = UUID()
            let outputBuffer = buffer
            return try await withTaskCancellationHandler {
                try await outputBuffer.next(identifier: identifier)
            } onCancel: {
                Task { await outputBuffer.cancelConsumer(identifier) }
            }
        }
    }

    private let buffer: PTYOutputBuffer

    public init(highWaterMark: Int = 2 * 1_024 * 1_024,
                lowWaterMark: Int = 512 * 1_024) {
        buffer = PTYOutputBuffer(highWaterMark: highWaterMark, lowWaterMark: lowWaterMark)
    }

    public func makeAsyncIterator() -> AsyncIterator { AsyncIterator(buffer: buffer) }

    public func yield(_ data: Data) async throws {
        let identifier = UUID()
        try await withTaskCancellationHandler {
            try await buffer.yield(data, identifier: identifier)
        } onCancel: {
            Task { await buffer.cancelProducer(identifier) }
        }
    }

    public func finish() async { await buffer.finish(failure: nil) }

    public func finish(throwing error: any Error) async {
        await buffer.finish(failure: error.localizedDescription)
    }
}

private actor PTYOutputBuffer {
    private enum Completion { case open, finished, failed(String) }

    private let highWaterMark: Int
    private let lowWaterMark: Int
    private var chunks: [Data] = []
    private var nextChunkIndex = 0
    private var bufferedBytes = 0
    private var completion = Completion.open
    private var consumerWaiters: [UUID: CheckedContinuation<Data?, Error>] = [:]
    private var producerWaiters: [UUID: CheckedContinuation<Void, Error>] = [:]

    init(highWaterMark: Int, lowWaterMark: Int) {
        self.highWaterMark = max(highWaterMark, 1)
        self.lowWaterMark = min(max(lowWaterMark, 0), max(highWaterMark, 1))
    }

    func yield(_ data: Data, identifier: UUID) async throws {
        guard !data.isEmpty else { return }
        try ensureOpen()
        if bufferedBytes >= highWaterMark {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if Task.isCancelled { continuation.resume(throwing: CancellationError()) }
                else { producerWaiters[identifier] = continuation }
            }
            try ensureOpen()
        }
        if let waiter = consumerWaiters.first {
            consumerWaiters.removeValue(forKey: waiter.key)
            waiter.value.resume(returning: data)
            return
        }
        chunks.append(data)
        bufferedBytes += data.count
    }

    func next(identifier: UUID) async throws -> Data? {
        if nextChunkIndex < chunks.count {
            let value = chunks[nextChunkIndex]
            nextChunkIndex += 1
            bufferedBytes -= value.count
            compactChunksIfNeeded()
            resumeProducersIfNeeded()
            return value
        }
        switch completion {
        case .finished:
            return nil
        case .failed(let message):
            throw TaskShellError.processFailed(message)
        case .open:
            break
        }
        if Task.isCancelled { throw CancellationError() }
        return try await withCheckedThrowingContinuation { continuation in
            consumerWaiters[identifier] = continuation
        }
    }

    func cancelConsumer(_ identifier: UUID) {
        consumerWaiters.removeValue(forKey: identifier)?.resume(throwing: CancellationError())
    }

    func cancelProducer(_ identifier: UUID) {
        producerWaiters.removeValue(forKey: identifier)?.resume(throwing: CancellationError())
    }

    func finish(failure: String?) {
        guard case .open = completion else { return }
        completion = failure.map(Completion.failed) ?? .finished
        if nextChunkIndex >= chunks.count {
            let consumers = consumerWaiters.values
            consumerWaiters.removeAll()
            for consumer in consumers {
                if let failure { consumer.resume(throwing: TaskShellError.processFailed(failure)) }
                else { consumer.resume(returning: nil) }
            }
        }
        let producers = producerWaiters.values
        producerWaiters.removeAll()
        for producer in producers {
            producer.resume(throwing: failure.map(TaskShellError.processFailed) ?? CancellationError())
        }
    }

    private func ensureOpen() throws {
        switch completion {
        case .open:
            return
        case .finished:
            throw CancellationError()
        case .failed(let message):
            throw TaskShellError.processFailed(message)
        }
    }

    private func resumeProducersIfNeeded() {
        guard bufferedBytes <= lowWaterMark else { return }
        let producers = producerWaiters.values
        producerWaiters.removeAll()
        for producer in producers { producer.resume() }
    }

    private func compactChunksIfNeeded() {
        guard nextChunkIndex >= 64, nextChunkIndex * 2 >= chunks.count else { return }
        chunks.removeFirst(nextChunkIndex)
        nextChunkIndex = 0
    }
}

public protocol PTYChannel: Sendable {
    var output: PTYOutputStream { get }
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
    case invalidPort(Int), unsupported(String), missingSecret, authenticationFailed, processFailed(String), hostKeyChanged(host: String)
    public var errorDescription: String? { switch self {
    case .invalidPort(let p): "Invalid port: \(p)"; case .unsupported(let value): "Unsupported: \(value)"
    case .missingSecret: "The required secret is missing from SunShell's encrypted credential store."
    case .authenticationFailed: "Authentication failed. Check the username and credential."
    case .processFailed(let reason): reason; case .hostKeyChanged(let host): "The host key for \(host) changed. Connection blocked."
    } }
}

public enum ShellQuoting {
    public static func singleQuote(_ value: String) -> String { "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'" }
    public static func directoryRestoreCommand(_ path: String) -> String { "cd -- \(singleQuote(path))" }
    public static func remoteDirectoryShellCommand(_ path: String) -> String {
        "if ! cd -- \(singleQuote(path)); then printf '%s\\n' "
            + singleQuote("SunShell could not restore the saved directory.")
            + " >&2; fi; exec \"${SHELL:-/bin/sh}\" -l"
    }
}

public struct OpenSSHInvocation: Equatable, Sendable {
    public var executable = "/usr/bin/ssh"; public var arguments: [String]; public var environment: [String: String]
    public static func make(profile: HostProfile, jumpHosts: [HostProfile] = [],
                            directoryIntent: String? = nil) throws -> Self {
        let profile = profile.normalizedForConnection()
        let jumpHosts = jumpHosts.map { $0.normalizedForConnection() }
        try OpenSSHProxy.validateCompatibility(profile: profile, jumpHosts: jumpHosts)
        try validateEndpoint(profile)
        try jumpHosts.forEach(validateEndpoint)
        if case .configAlias(let alias) = profile.openSSHSource {
            var arguments = ["-tt"] + hostKeyArguments(profile: profile, jumpHosts: jumpHosts)
            arguments.append(alias)
            if let directoryIntent { arguments.append(ShellQuoting.remoteDirectoryShellCommand(directoryIntent)) }
            return .init(arguments: arguments, environment: terminalEnvironment)
        }
        guard (1...65535).contains(profile.port) else { throw TaskShellError.invalidPort(profile.port) }
        var args = ["-tt", "-o", "ConnectTimeout=\(profile.connectionTimeoutSeconds)", "-o", "ServerAliveInterval=\(profile.keepaliveSeconds)"]
        args += hostKeyArguments(profile: profile, jumpHosts: jumpHosts)
        args += try OpenSSHProxy.arguments(for: profile)
        args += try jumpRouteArguments(profile: profile, jumpHosts: jumpHosts)
        if profile.port != 22 { args += ["-p", String(profile.port)] }
        if profile.authentication.kind == .privateKey, let path = profile.authentication.privateKeyPath { args += ["-i", path] }
        args.append("\(profile.username)@\(profile.host)")
        if let directoryIntent { args.append(ShellQuoting.remoteDirectoryShellCommand(directoryIntent)) }
        return .init(arguments: args, environment: terminalEnvironment)
    }

    /// Builds an invocation that executes one already-quoted remote command.
    /// Keeping it as a single argv element prevents local-shell interpolation;
    /// OpenSSH sends it directly to the remote login shell.
    public static func makeRemoteCommand(profile: HostProfile, jumpHosts: [HostProfile] = [],
                                         command: String, allocateTTY: Bool) throws -> Self {
        guard !command.isEmpty, !command.unicodeScalars.contains(where: { $0.value == 0 }) else {
            throw TaskShellError.processFailed("Invalid remote command.")
        }
        let profile = profile.normalizedForConnection()
        let jumpHosts = jumpHosts.map { $0.normalizedForConnection() }
        try OpenSSHProxy.validateCompatibility(profile: profile, jumpHosts: jumpHosts)
        try validateEndpoint(profile)
        try jumpHosts.forEach(validateEndpoint)
        let ttyArgument = allocateTTY ? "-tt" : "-T"
        if case .configAlias(let alias) = profile.openSSHSource {
            let arguments = [ttyArgument]
                + hostKeyArguments(profile: profile, jumpHosts: jumpHosts)
                + [alias, command]
            return .init(arguments: arguments, environment: terminalEnvironment)
        }
        guard (1...65535).contains(profile.port) else { throw TaskShellError.invalidPort(profile.port) }
        var args = [ttyArgument, "-o", "ConnectTimeout=\(profile.connectionTimeoutSeconds)",
                    "-o", "ServerAliveInterval=\(profile.keepaliveSeconds)"]
        args += hostKeyArguments(profile: profile, jumpHosts: jumpHosts)
        args += try OpenSSHProxy.arguments(for: profile)
        args += try jumpRouteArguments(profile: profile, jumpHosts: jumpHosts)
        if profile.port != 22 { args += ["-p", String(profile.port)] }
        if profile.authentication.kind == .privateKey,
           let path = profile.authentication.privateKeyPath { args += ["-i", path] }
        args += ["\(profile.username)@\(profile.host)", command]
        return .init(arguments: args, environment: terminalEnvironment)
    }

    private static let terminalEnvironment = [
        "TERM": "xterm-256color", "COLORTERM": "truecolor",
        "TERM_PROGRAM": "SunShell", "TERM_PROGRAM_VERSION": "1.0.2"
    ]

    private static func hostKeyArguments(
        profile: HostProfile,
        jumpHosts: [HostProfile]
    ) -> [String] {
        guard profile.automaticallyTrustNewHostKeys
                || jumpHosts.contains(where: \.automaticallyTrustNewHostKeys) else {
            return []
        }
        return ["-o", "StrictHostKeyChecking=accept-new"]
    }

    private static func jumpEndpoint(_ host: HostProfile) throws -> String {
        try validateEndpoint(host)
        if case .configAlias(let alias) = host.openSSHSource { return alias }
        return "\(host.username)@\(host.host):\(host.port)"
    }

    /// `ssh -J` only carries each jump host's user, address and port. It does
    /// not carry a managed private-key path or the explicit authentication
    /// policy stored in a manual SunShell profile. Build an equivalent nested
    /// ProxyCommand for fully manual routes so every hop receives its own
    /// connection and authentication options. Config aliases keep using `-J`
    /// because their live HostName and ProxyJump values belong to ssh_config.
    private static func jumpRouteArguments(
        profile: HostProfile,
        jumpHosts: [HostProfile]
    ) throws -> [String] {
        guard !jumpHosts.isEmpty else { return [] }
        guard case .manual = profile.openSSHSource,
              jumpHosts.allSatisfy({ if case .manual = $0.openSSHSource { true } else { false } }) else {
            return ["-J", try jumpHosts.map(jumpEndpoint).joined(separator: ",")]
        }

        var command: String?
        for (index, jumpHost) in jumpHosts.enumerated() {
            let destination = index + 1 < jumpHosts.count
                ? jumpHosts[index + 1]
                : profile
            var arguments = try jumpConnectionArguments(
                jumpHost,
                forwardingTo: destination
            )
            if let command {
                arguments += ["-o", "ProxyCommand=\(command)"]
            }
            arguments.append("\(jumpHost.username)@\(jumpHost.host)")
            command = (["/usr/bin/ssh"] + arguments)
                .map(ShellQuoting.singleQuote)
                .joined(separator: " ")
        }
        guard let command else { return [] }
        return ["-o", "ProxyCommand=\(command)"]
    }

    private static func jumpConnectionArguments(
        _ profile: HostProfile,
        forwardingTo destination: HostProfile
    ) throws -> [String] {
        try validateEndpoint(profile)
        try validateEndpoint(destination)
        guard (1...65535).contains(profile.port) else {
            throw TaskShellError.invalidPort(profile.port)
        }
        guard (1...65535).contains(destination.port) else {
            throw TaskShellError.invalidPort(destination.port)
        }
        var arguments = [
            "-T",
            "-o", "ConnectTimeout=\(profile.connectionTimeoutSeconds)",
            "-o", "ServerAliveInterval=\(profile.keepaliveSeconds)",
            "-o", "BatchMode=no",
            "-o", "NumberOfPasswordPrompts=2"
        ]
        if profile.automaticallyTrustNewHostKeys {
            arguments += ["-o", "StrictHostKeyChecking=accept-new"]
        }
        arguments += try OpenSSHProxy.arguments(for: profile)
        switch profile.authentication.kind {
        case .password:
            arguments += [
                "-o", "PreferredAuthentications=keyboard-interactive,password",
                "-o", "PubkeyAuthentication=no"
            ]
        case .privateKey:
            arguments += [
                "-o", "PreferredAuthentications=publickey",
                "-o", "IdentitiesOnly=yes"
            ]
            if let path = profile.authentication.privateKeyPath {
                arguments += ["-i", path]
            }
        case .agent:
            break
        }
        if profile.port != 22 {
            arguments += ["-p", String(profile.port)]
        }
        arguments += ["-W", forwardEndpoint(destination)]
        return arguments
    }

    private static func forwardEndpoint(_ profile: HostProfile) -> String {
        let host = profile.host.contains(":") && !profile.host.hasPrefix("[")
            ? "[\(profile.host)]"
            : profile.host
        return "\(host):\(profile.port)"
    }

    private static func validateEndpoint(_ profile: HostProfile) throws {
        if case .configAlias(let alias) = profile.openSSHSource {
            let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._-"))
            guard !alias.isEmpty, !alias.hasPrefix("-"),
                  alias.unicodeScalars.allSatisfy(allowed.contains) else {
                throw TaskShellError.processFailed("Invalid SSH config alias.")
            }
            return
        }
        let usernameCharacters = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._-"))
        let hostCharacters = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: ".-_:%[]"))
        guard !profile.username.isEmpty, !profile.username.hasPrefix("-"),
              profile.username.unicodeScalars.allSatisfy(usernameCharacters.contains),
              !profile.host.isEmpty, !profile.host.hasPrefix("-"),
              profile.host.unicodeScalars.allSatisfy(hostCharacters.contains) else {
            throw TaskShellError.processFailed("Invalid SSH username or host.")
        }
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

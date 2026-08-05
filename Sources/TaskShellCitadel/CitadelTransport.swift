@preconcurrency import Citadel
import Crypto
import Foundation
import NIOCore
@preconcurrency import NIOSSH
import TaskShellCore

public actor CitadelTransport: SSHTransport {
    private let credentialProvider: any SSHCredentialProviding
    private let hostKeyStore: any HostKeyStoring
    private let approvalHandler: any HostKeyApprovalHandling
    private var clients: [UncheckedSSHClient] = []
    private var pty: (any PTYChannel)?
    private var generation: UInt = 0
    private var validators: [UInt: [CitadelHostKeyValidator]] = [:]

    public init(credentialProvider: any SSHCredentialProviding,
                hostKeyStore: any HostKeyStoring = HostKeyStore(),
                approvalHandler: any HostKeyApprovalHandling) {
        self.credentialProvider = credentialProvider
        self.hostKeyStore = hostKeyStore
        self.approvalHandler = approvalHandler
    }

    public func connect(configuration: SSHConnectionConfiguration) async throws {
        generation &+= 1
        let operationGeneration = generation
        let stalePTY = pty
        let staleClients = clients
        pty = nil
        clients = []
        cancelAllValidators()
        await close(pty: stalePTY, clients: staleClients)
        try ensureCurrent(operationGeneration)
        let chain = (configuration.jumpHosts + [configuration.profile]).map { $0.normalizedForConnection() }
        guard chain.allSatisfy({ $0.engine == .citadel }) else {
            throw TaskShellError.unsupported("Every host in a Citadel jump chain must use the Citadel engine.")
        }
        var connected: [UncheckedSSHClient] = []
        var previous: UncheckedSSHClient?
        do {
            for (index, profile) in chain.enumerated() {
                let prepared = try await makeSettings(profile: profile, isJumpHost: index < chain.count - 1)
                try ensureCurrent(operationGeneration)
                validators[operationGeneration, default: []].append(prepared.validator)
                let client: SSHClient
                if let previous { client = try await previous.value.jump(to: prepared.settings) }
                else { client = try await SSHClient.connect(to: prepared.settings) }
                let wrapped = UncheckedSSHClient(client)
                guard generation == operationGeneration else {
                    try? await client.close()
                    throw CancellationError()
                }
                connected.append(wrapped)
                previous = wrapped
            }
            clients = connected
        } catch {
            cancelValidators(for: operationGeneration)
            for client in connected.reversed() { try? await client.value.close() }
            guard generation == operationGeneration else { throw CancellationError() }
            if Self.isAuthenticationFailure(error) { throw TaskShellError.authenticationFailed }
            throw error
        }
    }

    public func openPTY(size: TerminalSize, environment: [String: String]) async throws -> any PTYChannel {
        guard #available(macOS 15.0, *) else {
            throw TaskShellError.unsupported("Citadel interactive terminals require macOS 15 or newer.")
        }
        guard let client = clients.last else { throw TaskShellError.processFailed("Connect before opening a PTY.") }
        generation &+= 1
        let operationGeneration = generation
        if let previous = pty {
            pty = nil
            await previous.close()
            try ensureCurrent(operationGeneration)
        }
        let channel = try await CitadelPTYChannel.open(client: client, size: size, environment: environment)
        guard generation == operationGeneration else {
            await channel.close()
            throw CancellationError()
        }
        pty = channel
        return channel
    }

    /// Intentionally unreachable: `SFTPManager` always spawns `/usr/bin/sftp`,
    /// including for Citadel-engine hosts, so the file browser never asks a
    /// live transport for a channel. Routing it through Citadel would require
    /// sharing the transport that `TerminalRuntimeRegistry` owns with the
    /// otherwise stateless `SFTPManager`.
    public func openSFTP() async throws -> any SFTPChannel {
        throw TaskShellError.unsupported("SFTP uses the OpenSSH compatibility backend in this version.")
    }

    public func openForward(_ forward: PortForward) async throws -> any ForwardChannel {
        throw TaskShellError.unsupported("Port forwarding uses the OpenSSH compatibility backend in this version.")
    }

    public func disconnect() async {
        generation &+= 1
        let activePTY = pty
        let activeClients = clients
        pty = nil
        clients = []
        cancelAllValidators()
        await close(pty: activePTY, clients: activeClients)
    }

    private func ensureCurrent(_ operationGeneration: UInt) throws {
        guard generation == operationGeneration else { throw CancellationError() }
    }

    private func close(pty: (any PTYChannel)?, clients: [UncheckedSSHClient]) async {
        if let pty { await pty.close() }
        for client in clients.reversed() { try? await client.value.close() }
    }

    private func cancelValidators(for operationGeneration: UInt) {
        let pending = validators.removeValue(forKey: operationGeneration) ?? []
        pending.forEach { $0.cancel() }
    }

    private func cancelAllValidators() {
        let pending = validators.values.flatMap { $0 }
        validators.removeAll()
        pending.forEach { $0.cancel() }
    }

    private func makeSettings(profile: HostProfile, isJumpHost: Bool) async throws
        -> (settings: SSHClientSettings, validator: CitadelHostKeyValidator) {
        guard case .manual = profile.openSSHSource else {
            throw TaskShellError.unsupported("SSH config aliases require the OpenSSH engine.")
        }
        guard !profile.host.isEmpty, !profile.username.isEmpty else {
            throw TaskShellError.processFailed("Host and username are required.")
        }
        let authentication = try await makeAuthentication(profile)
        let validator = CitadelHostKeyValidator(host: profile.host, port: profile.port, isJumpHost: isJumpHost,
                                                store: hostKeyStore, approvalHandler: approvalHandler)
        var settings = SSHClientSettings(host: profile.host, port: profile.port,
                                         authenticationMethod: { authentication },
                                         hostKeyValidator: .custom(validator))
        settings.connectTimeout = .seconds(Int64(profile.connectionTimeoutSeconds))
        return (settings, validator)
    }

    private static func isAuthenticationFailure(_ error: Error) -> Bool {
        if error is AuthenticationFailed { return true }
        if let error = error as? SSHClientError,
           case .allAuthenticationOptionsFailed = error { return true }
        if let error = error as? CitadelError,
           case .unauthorized = error { return true }
        return false
    }

    private func makeAuthentication(_ profile: HostProfile) async throws -> SSHAuthenticationMethod {
        switch profile.authentication.kind {
        case .agent:
            throw TaskShellError.unsupported("SSH Agent authentication requires the OpenSSH engine.")
        case .password:
            let data = try await credentialProvider.credential(for: .init(profile: profile, purpose: .password))
            guard let password = String(data: data, encoding: .utf8) else {
                throw TaskShellError.processFailed("The saved password is not valid UTF-8.")
            }
            return .passwordBased(username: profile.username, password: password)
        case .privateKey:
            guard let path = profile.authentication.privateKeyPath, !path.isEmpty else {
                throw TaskShellError.processFailed("A private key path is required.")
            }
            let keyData = try SSHPrivateKeyLimits.readKey(
                at: URL(
                    fileURLWithPath: NSString(string: path).expandingTildeInPath
                )
            )
            let type = try SSHKeyDetection.detectPrivateKeyType(from: String(decoding: keyData, as: UTF8.self))
            let passphrase: Data?
            if let secretID = profile.authentication.secretID, !secretID.isEmpty {
                passphrase = try await credentialProvider.credential(for: .init(profile: profile, purpose: .privateKeyPassphrase))
            } else { passphrase = nil }
            do { return try parseKey(type: type, data: keyData, passphrase: passphrase, username: profile.username) }
            catch where passphrase == nil {
                let value = try await credentialProvider.credential(for: .init(profile: profile, purpose: .privateKeyPassphrase))
                return try parseKey(type: type, data: keyData, passphrase: value, username: profile.username)
            }
        }
    }

    private func parseKey(type: SSHKeyType, data: Data, passphrase: Data?, username: String) throws -> SSHAuthenticationMethod {
        switch type {
        case .ed25519:
            return .ed25519(username: username, privateKey: try Curve25519.Signing.PrivateKey(sshEd25519: data, decryptionKey: passphrase))
        case .rsa:
            return .rsa(username: username, privateKey: try Insecure.RSA.PrivateKey(sshRsa: data, decryptionKey: passphrase))
        default:
            throw TaskShellError.unsupported("Citadel currently supports OpenSSH-format Ed25519 and RSA private keys.")
        }
    }
}

private final class CitadelHostKeyValidator: NIOSSHClientServerAuthenticationDelegate, @unchecked Sendable {
    let host: String
    let port: Int
    let isJumpHost: Bool
    let store: any HostKeyStoring
    let approvalHandler: any HostKeyApprovalHandling
    private let taskLock = NSLock()
    private var validationTask: Task<Void, Never>?
    private var cancelled = false

    init(host: String, port: Int, isJumpHost: Bool, store: any HostKeyStoring,
         approvalHandler: any HostKeyApprovalHandling) {
        self.host = host; self.port = port; self.isJumpHost = isJumpHost
        self.store = store; self.approvalHandler = approvalHandler
    }

    func validateHostKey(hostKey: NIOSSHPublicKey, validationCompletePromise: EventLoopPromise<Void>) {
        let details = Self.details(hostKey)
        let host = host
        let port = port
        let isJumpHost = isJumpHost
        let store = store
        let approvalHandler = approvalHandler
        taskLock.lock()
        guard !cancelled else {
            taskLock.unlock()
            validationCompletePromise.fail(CancellationError())
            return
        }
        validationTask?.cancel()
        validationTask = Task {
            do {
                try Task.checkCancellation()
                switch try await store.check(host: host, port: port, fingerprint: details.fingerprint) {
                case .trusted:
                    try Task.checkCancellation()
                    validationCompletePromise.succeed(())
                case .firstUse:
                    let request = HostKeyApprovalRequest(host: host, port: port, keyType: details.keyType,
                                                         fingerprint: details.fingerprint, isJumpHost: isJumpHost)
                    guard await approvalHandler.approve(request) == .trust else {
                        try Task.checkCancellation()
                        validationCompletePromise.fail(TaskShellError.processFailed("Host key was not trusted.")); return
                    }
                    try Task.checkCancellation()
                    try await store.trust(host: host, port: port, fingerprint: details.fingerprint)
                    try Task.checkCancellation()
                    validationCompletePromise.succeed(())
                case .changed(let previous):
                    let request = HostKeyApprovalRequest(host: host, port: port, keyType: details.keyType,
                                                         fingerprint: details.fingerprint,
                                                         previousFingerprint: previous, isJumpHost: isJumpHost)
                    _ = await approvalHandler.approve(request)
                    try Task.checkCancellation()
                    validationCompletePromise.fail(TaskShellError.hostKeyChanged(host: host))
                }
            } catch { validationCompletePromise.fail(error) }
        }
        taskLock.unlock()
    }

    func cancel() {
        taskLock.lock()
        cancelled = true
        let task = validationTask
        validationTask = nil
        taskLock.unlock()
        task?.cancel()
    }

    deinit { cancel() }

    private static func details(_ key: NIOSSHPublicKey) -> (keyType: String, fingerprint: String) {
        var buffer = ByteBufferAllocator().buffer(capacity: 256)
        key.write(to: &buffer)
        let bytes = Data(buffer.readableBytesView)
        let digest = SHA256.hash(data: bytes)
        let fingerprint = "SHA256:" + Data(digest).base64EncodedString().replacingOccurrences(of: "=", with: "")
        let keyType: String
        if bytes.count >= 4 {
            let length = bytes.prefix(4).reduce(0) { ($0 << 8) | Int($1) }
            keyType = bytes.count >= 4 + length ? String(decoding: bytes[4..<(4 + length)], as: UTF8.self) : "SSH"
        } else { keyType = "SSH" }
        return (keyType, fingerprint)
    }
}

private struct UncheckedSSHClient: @unchecked Sendable {
    let value: SSHClient
    init(_ value: SSHClient) { self.value = value }
}

@available(macOS 15.0, *)
private actor CitadelPTYChannel: PTYChannel {
    private enum ReadyState { case pending, ready, failed }
    private static let maximumOutputBatchBytes = 64 * 1_024
    private static let outputBatchDelay = Duration.milliseconds(8)
    nonisolated let output: PTYOutputStream
    private var writer: TTYStdinWriter?
    private var readyState = ReadyState.pending
    private var readyFailure: Error?
    private var readyWaiters: [UUID: CheckedContinuation<Void, Error>] = [:]
    private var task: Task<Void, Never>?
    private var outputFlushTask: Task<Void, Never>?
    private var pendingOutput = Data()

    private init() {
        output = PTYOutputStream()
    }

    static func open(client: UncheckedSSHClient, size: TerminalSize,
                     environment: [String: String]) async throws -> CitadelPTYChannel {
        let channel = CitadelPTYChannel()
        await channel.start(client: client, size: size, environment: environment)
        do {
            try await channel.waitUntilReady()
            return channel
        } catch {
            await channel.close()
            throw error
        }
    }

    private func start(client: UncheckedSSHClient, size: TerminalSize, environment: [String: String]) {
        let request = SSHChannelRequestEvent.PseudoTerminalRequest(
            wantReply: true, term: environment["TERM"] ?? "xterm-256color",
            terminalCharacterWidth: size.columns, terminalRowHeight: size.rows,
            terminalPixelWidth: size.pixelWidth, terminalPixelHeight: size.pixelHeight,
            terminalModes: .init([.ECHO: 1])
        )
        let requests = environment.map { SSHChannelRequestEvent.EnvironmentRequest(wantReply: false, name: $0.key, value: $0.value) }
        task = Task { [weak self] in
            guard let self else { return }
            do {
                try await client.value.withPTY(request, environment: requests) { inbound, outbound in
                    await self.didOpen(outbound)
                    for try await event in inbound {
                        switch event {
                        case .stdout(let buffer), .stderr(let buffer):
                            await self.emit(Data(buffer.readableBytesView))
                        }
                    }
                }
                await self.finish(nil)
            } catch { await self.finish(error) }
        }
    }

    private func waitUntilReady() async throws {
        switch readyState {
        case .ready:
            return
        case .failed:
            throw readyFailure ?? TaskShellError.processFailed("PTY closed before it became ready.")
        case .pending:
            break
        }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if Task.isCancelled { continuation.resume(throwing: CancellationError()) }
                else { readyWaiters[id] = continuation }
            }
        } onCancel: {
            Task { await self.cancelReadyWaiter(id) }
        }
    }

    private func didOpen(_ writer: TTYStdinWriter) {
        guard case .pending = readyState else { return }
        self.writer = writer
        readyState = .ready
        let waiters = readyWaiters.values; readyWaiters = [:]
        for waiter in waiters { waiter.resume() }
    }

    private func cancelReadyWaiter(_ id: UUID) {
        readyWaiters.removeValue(forKey: id)?.resume(throwing: CancellationError())
    }

    private func emit(_ data: Data) async {
        guard !data.isEmpty else { return }
        pendingOutput.append(data)
        if pendingOutput.count >= Self.maximumOutputBatchBytes {
            await flushOutput()
        } else if outputFlushTask == nil {
            outputFlushTask = Task { [weak self] in
                try? await Task.sleep(for: Self.outputBatchDelay)
                guard !Task.isCancelled else { return }
                await self?.flushOutput()
            }
        }
    }

    private func flushOutput() async {
        outputFlushTask?.cancel()
        outputFlushTask = nil
        guard !pendingOutput.isEmpty else { return }
        let data = pendingOutput
        pendingOutput.removeAll(keepingCapacity: true)
        do { try await output.yield(data) }
        catch { await output.finish(throwing: error) }
    }

    private func finish(_ error: Error?) async {
        await flushOutput()
        if let error { await output.finish(throwing: error) } else { await output.finish() }
        if case .pending = readyState {
            readyState = .failed
            readyFailure = error ?? TaskShellError.processFailed("PTY closed before it became ready.")
        }
        let waiters = readyWaiters.values; readyWaiters = [:]
        for waiter in waiters { waiter.resume(throwing: readyFailure ?? CancellationError()) }
        writer = nil; task = nil
    }

    func resize(_ size: TerminalSize) async throws {
        guard let writer else { throw TaskShellError.processFailed("PTY is not connected.") }
        try await writer.changeSize(cols: size.columns, rows: size.rows,
                                    pixelWidth: size.pixelWidth, pixelHeight: size.pixelHeight)
    }

    func send(_ data: Data) async throws {
        guard let writer else { throw TaskShellError.processFailed("PTY is not connected.") }
        try await writer.write(ByteBuffer(data: data))
    }

    func close() async {
        task?.cancel(); task = nil; writer = nil
        await flushOutput()
        await output.finish()
        if case .pending = readyState {
            readyState = .failed
            readyFailure = CancellationError()
        }
        let waiters = readyWaiters.values; readyWaiters = [:]
        for waiter in waiters { waiter.resume(throwing: CancellationError()) }
    }
}

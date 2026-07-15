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

    public init(credentialProvider: any SSHCredentialProviding,
                hostKeyStore: any HostKeyStoring = HostKeyStore(),
                approvalHandler: any HostKeyApprovalHandling) {
        self.credentialProvider = credentialProvider
        self.hostKeyStore = hostKeyStore
        self.approvalHandler = approvalHandler
    }

    public func connect(configuration: SSHConnectionConfiguration) async throws {
        await disconnect()
        let chain = (configuration.jumpHosts + [configuration.profile]).map { $0.normalizedForConnection() }
        guard chain.allSatisfy({ $0.engine == .citadel }) else {
            throw TaskShellError.unsupported("Every host in a Citadel jump chain must use the Citadel engine.")
        }
        var previous: UncheckedSSHClient?
        do {
            for (index, profile) in chain.enumerated() {
                let settings = try await makeSettings(profile: profile, isJumpHost: index < chain.count - 1)
                let client: SSHClient
                if let previous { client = try await previous.value.jump(to: settings) }
                else { client = try await SSHClient.connect(to: settings) }
                let wrapped = UncheckedSSHClient(client); clients.append(wrapped); previous = wrapped
            }
        } catch {
            await disconnect()
            if Self.isAuthenticationFailure(error) { throw TaskShellError.authenticationFailed }
            throw error
        }
    }

    public func openPTY(size: TerminalSize, environment: [String: String]) async throws -> any PTYChannel {
        guard #available(macOS 15.0, *) else {
            throw TaskShellError.unsupported("Citadel interactive terminals require macOS 15 or newer.")
        }
        guard let client = clients.last else { throw TaskShellError.processFailed("Connect before opening a PTY.") }
        let channel = try await CitadelPTYChannel.open(client: client, size: size, environment: environment)
        pty = channel
        return channel
    }

    public func openSFTP() async throws -> any SFTPChannel {
        throw TaskShellError.unsupported("SFTP uses the OpenSSH compatibility backend in this version.")
    }

    public func openForward(_ forward: PortForward) async throws -> any ForwardChannel {
        throw TaskShellError.unsupported("Port forwarding uses the OpenSSH compatibility backend in this version.")
    }

    public func disconnect() async {
        if let pty { await pty.close() }
        pty = nil
        for client in clients.reversed() { try? await client.value.close() }
        clients = []
    }

    private func makeSettings(profile: HostProfile, isJumpHost: Bool) async throws -> SSHClientSettings {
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
        return settings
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
            let keyData = try Data(contentsOf: URL(fileURLWithPath: NSString(string: path).expandingTildeInPath))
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

    init(host: String, port: Int, isJumpHost: Bool, store: any HostKeyStoring,
         approvalHandler: any HostKeyApprovalHandling) {
        self.host = host; self.port = port; self.isJumpHost = isJumpHost
        self.store = store; self.approvalHandler = approvalHandler
    }

    func validateHostKey(hostKey: NIOSSHPublicKey, validationCompletePromise: EventLoopPromise<Void>) {
        let details = Self.details(hostKey)
        Task {
            do {
                switch try await store.check(host: host, port: port, fingerprint: details.fingerprint) {
                case .trusted:
                    validationCompletePromise.succeed(())
                case .firstUse:
                    let request = HostKeyApprovalRequest(host: host, port: port, keyType: details.keyType,
                                                         fingerprint: details.fingerprint, isJumpHost: isJumpHost)
                    guard await approvalHandler.approve(request) == .trust else {
                        validationCompletePromise.fail(TaskShellError.processFailed("Host key was not trusted.")); return
                    }
                    try await store.trust(host: host, port: port, fingerprint: details.fingerprint)
                    validationCompletePromise.succeed(())
                case .changed(let previous):
                    let request = HostKeyApprovalRequest(host: host, port: port, keyType: details.keyType,
                                                         fingerprint: details.fingerprint,
                                                         previousFingerprint: previous, isJumpHost: isJumpHost)
                    _ = await approvalHandler.approve(request)
                    validationCompletePromise.fail(TaskShellError.hostKeyChanged(host: host))
                }
            } catch { validationCompletePromise.fail(error) }
        }
    }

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
    nonisolated let output: AsyncThrowingStream<Data, Error>
    private let continuation: AsyncThrowingStream<Data, Error>.Continuation
    private var writer: TTYStdinWriter?
    private var readyWaiters: [CheckedContinuation<Void, Error>] = []
    private var task: Task<Void, Never>?

    private init() {
        var continuation: AsyncThrowingStream<Data, Error>.Continuation!
        output = AsyncThrowingStream { continuation = $0 }
        self.continuation = continuation
    }

    static func open(client: UncheckedSSHClient, size: TerminalSize,
                     environment: [String: String]) async throws -> CitadelPTYChannel {
        let channel = CitadelPTYChannel()
        await channel.start(client: client, size: size, environment: environment)
        try await channel.waitUntilReady()
        return channel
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
                        case .stdout(var buffer), .stderr(var buffer):
                            if let bytes = buffer.readBytes(length: buffer.readableBytes) { await self.emit(Data(bytes)) }
                        }
                    }
                }
                await self.finish(nil)
            } catch { await self.finish(error) }
        }
    }

    private func waitUntilReady() async throws {
        if writer != nil { return }
        try await withCheckedThrowingContinuation { readyWaiters.append($0) }
    }

    private func didOpen(_ writer: TTYStdinWriter) {
        self.writer = writer
        let waiters = readyWaiters; readyWaiters = []
        for waiter in waiters { waiter.resume() }
    }

    private func emit(_ data: Data) { continuation.yield(data) }

    private func finish(_ error: Error?) {
        if let error { continuation.finish(throwing: error) } else { continuation.finish() }
        let waiters = readyWaiters; readyWaiters = []
        for waiter in waiters { waiter.resume(throwing: error ?? TaskShellError.processFailed("PTY closed before it became ready.")) }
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
        task?.cancel(); task = nil; writer = nil; continuation.finish()
    }
}

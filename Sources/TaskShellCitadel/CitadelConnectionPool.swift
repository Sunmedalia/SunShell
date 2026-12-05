@preconcurrency import Citadel
import Crypto
import Foundation
import NIOCore
@preconcurrency import NIOSSH
import TaskShellCore

internal struct UncheckedSSHClient: @unchecked Sendable {
    let value: SSHClient
    init(_ value: SSHClient) { self.value = value }
}

/// Multiplexes disconnect notifications from a pooled jump chain so every
/// active channel (for example local/remote/SOCKS forwards) learns immediately
/// when any hop closes without overwriting `SSHClient.onDisconnect`.
internal final class CitadelDisconnectBroadcaster: @unchecked Sendable {
    private let lock = NSLock()
    private var disconnected = false
    private var observers: [UUID: @Sendable () -> Void] = [:]

    func addObserver(_ observer: @escaping @Sendable () -> Void) -> UUID {
        let id = UUID()
        lock.lock()
        let alreadyDisconnected = disconnected
        if !alreadyDisconnected {
            observers[id] = observer
        }
        lock.unlock()
        if alreadyDisconnected {
            observer()
        }
        return id
    }

    func removeObserver(_ id: UUID) {
        lock.lock()
        observers.removeValue(forKey: id)
        lock.unlock()
    }

    func notifyDisconnected() {
        lock.lock()
        guard !disconnected else {
            lock.unlock()
            return
        }
        disconnected = true
        let pending = Array(observers.values)
        observers.removeAll()
        lock.unlock()
        for observer in pending {
            observer()
        }
    }
}

internal final class CitadelHostKeyValidator: NIOSSHClientServerAuthenticationDelegate, @unchecked Sendable {
    let host: String
    let port: Int
    let isJumpHost: Bool
    let automaticallyTrustNewHostKeys: Bool
    let store: any HostKeyStoring
    let approvalHandler: any HostKeyApprovalHandling
    private let taskLock = NSLock()
    private var validationTask: Task<Void, Never>?
    private var cancelled = false

    init(
        host: String,
        port: Int,
        isJumpHost: Bool,
        automaticallyTrustNewHostKeys: Bool,
        store: any HostKeyStoring,
        approvalHandler: any HostKeyApprovalHandling
    ) {
        self.host = host
        self.port = port
        self.isJumpHost = isJumpHost
        self.automaticallyTrustNewHostKeys = automaticallyTrustNewHostKeys
        self.store = store
        self.approvalHandler = approvalHandler
    }

    func validateHostKey(hostKey: NIOSSHPublicKey, validationCompletePromise: EventLoopPromise<Void>) {
        let details = Self.details(hostKey)
        let host = host
        let port = port
        let isJumpHost = isJumpHost
        let automaticallyTrustNewHostKeys = automaticallyTrustNewHostKeys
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
                    if !automaticallyTrustNewHostKeys {
                        let request = HostKeyApprovalRequest(
                            host: host,
                            port: port,
                            keyType: details.keyType,
                            fingerprint: details.fingerprint,
                            isJumpHost: isJumpHost
                        )
                        guard await approvalHandler.approve(request) == .trust else {
                            try Task.checkCancellation()
                            validationCompletePromise.fail(
                                TaskShellError.processFailed("Host key was not trusted.")
                            )
                            return
                        }
                    }
                    try Task.checkCancellation()
                    try await store.trust(host: host, port: port, fingerprint: details.fingerprint)
                    try Task.checkCancellation()
                    validationCompletePromise.succeed(())
                case .changed(let previous):
                    let request = HostKeyApprovalRequest(
                        host: host,
                        port: port,
                        keyType: details.keyType,
                        fingerprint: details.fingerprint,
                        previousFingerprint: previous,
                        isJumpHost: isJumpHost
                    )
                    _ = await approvalHandler.approve(request)
                    try Task.checkCancellation()
                    validationCompletePromise.fail(TaskShellError.hostKeyChanged(host: host))
                }
            } catch {
                validationCompletePromise.fail(error)
            }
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
            keyType = bytes.count >= 4 + length
                ? String(decoding: bytes[4..<(4 + length)], as: UTF8.self)
                : "SSH"
        } else {
            keyType = "SSH"
        }
        return (keyType, fingerprint)
    }
}

internal final class CitadelValidatorTracker: @unchecked Sendable {
    private let lock = NSLock()
    private var validators: [CitadelHostKeyValidator] = []
    private var cancelled = false

    func track(_ validator: CitadelHostKeyValidator) {
        lock.lock()
        let shouldCancel = cancelled
        if !shouldCancel {
            validators.append(validator)
        }
        lock.unlock()
        if shouldCancel {
            validator.cancel()
        }
    }

    func cancelAll() {
        lock.lock()
        cancelled = true
        let pending = validators
        validators.removeAll()
        lock.unlock()
        for validator in pending {
            validator.cancel()
        }
    }
}

internal enum CitadelSessionConnector {
    static func connect(
        configuration: SSHConnectionConfiguration,
        credentialProvider: any SSHCredentialProviding,
        hostKeyStore: any HostKeyStoring,
        approvalHandler: any HostKeyApprovalHandling,
        tracker: CitadelValidatorTracker
    ) async throws -> [UncheckedSSHClient] {
        let chain = (configuration.jumpHosts + [configuration.profile]).map { $0.normalizedForConnection() }
        guard chain.allSatisfy({ $0.engine == .citadel }) else {
            throw TaskShellError.unsupported("Every host in a Citadel jump chain must use the Citadel engine.")
        }
        var connected: [UncheckedSSHClient] = []
        var previous: UncheckedSSHClient?
        do {
            for (index, profile) in chain.enumerated() {
                try Task.checkCancellation()
                let prepared = try await makeSettings(
                    profile: profile,
                    isJumpHost: index < chain.count - 1,
                    credentialProvider: credentialProvider,
                    hostKeyStore: hostKeyStore,
                    approvalHandler: approvalHandler
                )
                try Task.checkCancellation()
                tracker.track(prepared.validator)
                let client: SSHClient
                if let previous {
                    client = try await previous.value.jump(to: prepared.settings)
                } else {
                    client = try await SSHClient.connect(to: prepared.settings)
                }
                let wrapped = UncheckedSSHClient(client)
                if Task.isCancelled {
                    try? await client.close()
                    throw CancellationError()
                }
                connected.append(wrapped)
                previous = wrapped
            }
            return connected
        } catch {
            tracker.cancelAll()
            for client in connected.reversed() {
                try? await client.value.close()
            }
            if Task.isCancelled {
                throw CancellationError()
            }
            if isAuthenticationFailure(error) {
                throw TaskShellError.authenticationFailed
            }
            throw error
        }
    }

    static func isAuthenticationFailure(_ error: Error) -> Bool {
        if error is AuthenticationFailed { return true }
        if let error = error as? SSHClientError,
           case .allAuthenticationOptionsFailed = error { return true }
        if let error = error as? CitadelError,
           case .unauthorized = error { return true }
        return false
    }

    private static func makeSettings(
        profile: HostProfile,
        isJumpHost: Bool,
        credentialProvider: any SSHCredentialProviding,
        hostKeyStore: any HostKeyStoring,
        approvalHandler: any HostKeyApprovalHandling
    ) async throws -> (settings: SSHClientSettings, validator: CitadelHostKeyValidator) {
        guard case .manual = profile.openSSHSource else {
            throw TaskShellError.unsupported("SSH config aliases require the OpenSSH engine.")
        }
        guard !profile.proxy.isEnabled else {
            throw TaskShellError.unsupported("Proxy connections require the OpenSSH engine.")
        }
        guard !profile.host.isEmpty, !profile.username.isEmpty else {
            throw TaskShellError.processFailed("Host and username are required.")
        }
        let authentication = try await makeAuthentication(
            profile,
            credentialProvider: credentialProvider
        )
        let validator = CitadelHostKeyValidator(
            host: profile.host,
            port: profile.port,
            isJumpHost: isJumpHost,
            automaticallyTrustNewHostKeys: profile.automaticallyTrustNewHostKeys,
            store: hostKeyStore,
            approvalHandler: approvalHandler
        )
        var settings = SSHClientSettings(
            host: profile.host,
            port: profile.port,
            authenticationMethod: { authentication },
            hostKeyValidator: .custom(validator)
        )
        settings.connectTimeout = .seconds(Int64(profile.connectionTimeoutSeconds))
        return (settings, validator)
    }

    private static func makeAuthentication(
        _ profile: HostProfile,
        credentialProvider: any SSHCredentialProviding
    ) async throws -> SSHAuthenticationMethod {
        switch profile.authentication.kind {
        case .agent:
            throw TaskShellError.unsupported("SSH Agent authentication requires the OpenSSH engine.")
        case .password:
            let data = try await credentialProvider.credential(
                for: .init(profile: profile, purpose: .password)
            )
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
            let type = try SSHKeyDetection.detectPrivateKeyType(
                from: String(decoding: keyData, as: UTF8.self)
            )
            let passphrase: Data?
            if let secretID = profile.authentication.secretID, !secretID.isEmpty {
                passphrase = try await credentialProvider.credential(
                    for: .init(profile: profile, purpose: .privateKeyPassphrase)
                )
            } else {
                passphrase = nil
            }
            do {
                return try parseKey(
                    type: type,
                    data: keyData,
                    passphrase: passphrase,
                    username: profile.username
                )
            } catch where passphrase == nil {
                let value = try await credentialProvider.credential(
                    for: .init(profile: profile, purpose: .privateKeyPassphrase)
                )
                return try parseKey(
                    type: type,
                    data: keyData,
                    passphrase: value,
                    username: profile.username
                )
            }
        }
    }

    private static func parseKey(
        type: SSHKeyType,
        data: Data,
        passphrase: Data?,
        username: String
    ) throws -> SSHAuthenticationMethod {
        switch type {
        case .ed25519:
            return .ed25519(
                username: username,
                privateKey: try Curve25519.Signing.PrivateKey(
                    sshEd25519: data,
                    decryptionKey: passphrase
                )
            )
        case .rsa:
            return .rsa(
                username: username,
                privateKey: try Insecure.RSA.PrivateKey(
                    sshRsa: data,
                    decryptionKey: passphrase
                )
            )
        default:
            throw TaskShellError.unsupported(
                "Citadel currently supports OpenSSH-format Ed25519 and RSA private keys."
            )
        }
    }
}

/// Shares multiplexed Citadel SSH connections (including jump chains) across
/// interactive PTYs, SFTP sessions, and port forwards, deduplicating concurrent
/// handshakes for the same route and evicting idle connections after `idleTimeout`.
public actor CitadelConnectionPool: SSHConnectionPooling {
    private struct PoolEntry {
        let generation: UInt
        let key: SSHConnectionKey
        let clients: [UncheckedSSHClient]
        let broadcaster: CitadelDisconnectBroadcaster
        var leaseIDs: Set<UUID>
        var idleTask: Task<Void, Never>?
        var keepaliveTask: Task<Void, Never>?

        var targetClient: UncheckedSSHClient? { clients.last }
        var isAlive: Bool {
            !clients.isEmpty && clients.allSatisfy { $0.value.isConnected }
        }
    }

    private struct InFlightEntry {
        let id: UUID
        let tracker: CitadelValidatorTracker
        let task: Task<Void, Never>
        var waiters: [UUID: CheckedContinuation<CitadelConnectionLease, Error>]
    }

    private let credentialProvider: any SSHCredentialProviding
    private let hostKeyStore: any HostKeyStoring
    private let approvalHandler: any HostKeyApprovalHandling
    private let idleTimeout: Duration
    private var entries: [SSHConnectionKey: PoolEntry] = [:]
    private var inFlight: [SSHConnectionKey: InFlightEntry] = [:]
    private var nextGeneration: UInt = 0
    private var createdConnectionCount = 0

    public init(
        credentialProvider: any SSHCredentialProviding,
        hostKeyStore: any HostKeyStoring = HostKeyStore(),
        approvalHandler: any HostKeyApprovalHandling,
        idleTimeout: Duration = .seconds(60)
    ) {
        self.credentialProvider = credentialProvider
        self.hostKeyStore = hostKeyStore
        self.approvalHandler = approvalHandler
        self.idleTimeout = idleTimeout
    }

    public func acquire(
        configuration: SSHConnectionConfiguration
    ) async throws -> any SSHConnectionLease {
        try Task.checkCancellation()
        let key = SSHConnectionKey(configuration: configuration)

        if var existing = entries[key] {
            if existing.isAlive {
                existing.idleTask?.cancel()
                existing.idleTask = nil
                let leaseID = UUID()
                existing.leaseIDs.insert(leaseID)
                entries[key] = existing
                return makeLease(entry: existing, leaseID: leaseID)
            }
            entries.removeValue(forKey: key)
            await tearDown(existing)
        }

        let waiterID = UUID()
        let inFlightID: UUID
        if let current = inFlight[key] {
            inFlightID = current.id
        } else {
            inFlightID = startInFlight(key: key, configuration: configuration)
        }

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<CitadelConnectionLease, Error>) in
                guard !Task.isCancelled else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                if var active = inFlight[key], active.id == inFlightID {
                    active.waiters[waiterID] = continuation
                    inFlight[key] = active
                } else if var ready = entries[key], ready.isAlive {
                    ready.idleTask?.cancel()
                    ready.idleTask = nil
                    let leaseID = UUID()
                    ready.leaseIDs.insert(leaseID)
                    entries[key] = ready
                    continuation.resume(returning: makeLease(entry: ready, leaseID: leaseID))
                } else {
                    continuation.resume(throwing: CancellationError())
                }
            }
        } onCancel: {
            Task { [weak self] in
                await self?.cancelInFlightWaiter(
                    key: key,
                    inFlightID: inFlightID,
                    waiterID: waiterID
                )
            }
        }
    }

    public func invalidate(hostID: UUID) async {
        let matchingKeys = entries.keys.filter { $0.hostIDs.contains(hostID) }
        for key in matchingKeys {
            await invalidate(key: key)
        }
        let matchingInFlight = inFlight.keys.filter { $0.hostIDs.contains(hostID) }
        for key in matchingInFlight {
            cancelInFlight(key: key, error: CancellationError())
        }
    }

    public func invalidate(key: SSHConnectionKey) async {
        cancelInFlight(key: key, error: CancellationError())
        if let entry = entries.removeValue(forKey: key) {
            await tearDown(entry)
        }
    }

    public func disconnectAll() async {
        let pendingKeys = Array(inFlight.keys)
        for key in pendingKeys {
            cancelInFlight(key: key, error: CancellationError())
        }
        let activeEntries = Array(entries.values)
        entries.removeAll()
        for entry in activeEntries {
            await tearDown(entry)
        }
    }

    public func activeConnectionCount() -> Int {
        entries.count
    }

    public func leaseCount(for key: SSHConnectionKey) -> Int {
        entries[key]?.leaseIDs.count ?? 0
    }

    public func totalConnectionsCreated() -> Int {
        createdConnectionCount
    }

    // MARK: - Internal lease callbacks

    internal func releaseLease(
        key: SSHConnectionKey,
        generation: UInt,
        leaseID: UUID
    ) async {
        guard var entry = entries[key], entry.generation == generation else { return }
        entry.leaseIDs.remove(leaseID)
        if !entry.isAlive {
            entries.removeValue(forKey: key)
            await tearDown(entry)
            return
        }
        if entry.leaseIDs.isEmpty {
            if idleTimeout <= .zero {
                entries.removeValue(forKey: key)
                await tearDown(entry)
                return
            }
            entry.idleTask?.cancel()
            let timeout = idleTimeout
            entry.idleTask = Task { [weak self] in
                try? await Task.sleep(for: timeout)
                guard !Task.isCancelled else { return }
                await self?.evictIfIdle(key: key, generation: generation)
            }
        }
        entries[key] = entry
    }

    internal func invalidateLease(
        key: SSHConnectionKey,
        generation: UInt,
        leaseID: UUID
    ) async {
        guard var entry = entries[key], entry.generation == generation else { return }
        entry.leaseIDs.remove(leaseID)
        entries.removeValue(forKey: key)
        await tearDown(entry)
    }

    // MARK: - In-flight handshake lifecycle

    private func startInFlight(
        key: SSHConnectionKey,
        configuration: SSHConnectionConfiguration
    ) -> UUID {
        let inFlightID = UUID()
        let tracker = CitadelValidatorTracker()
        let credentialProvider = credentialProvider
        let hostKeyStore = hostKeyStore
        let approvalHandler = approvalHandler
        let keepaliveSeconds = configuration.profile.keepaliveSeconds
        let task = Task { [weak self] in
            do {
                let clients = try await CitadelSessionConnector.connect(
                    configuration: configuration,
                    credentialProvider: credentialProvider,
                    hostKeyStore: hostKeyStore,
                    approvalHandler: approvalHandler,
                    tracker: tracker
                )
                await self?.finishInFlightSuccess(
                    key: key,
                    inFlightID: inFlightID,
                    clients: clients,
                    keepaliveSeconds: keepaliveSeconds
                )
            } catch {
                await self?.finishInFlightFailure(
                    key: key,
                    inFlightID: inFlightID,
                    error: error
                )
            }
        }
        inFlight[key] = InFlightEntry(
            id: inFlightID,
            tracker: tracker,
            task: task,
            waiters: [:]
        )
        return inFlightID
    }

    private func finishInFlightSuccess(
        key: SSHConnectionKey,
        inFlightID: UUID,
        clients: [UncheckedSSHClient],
        keepaliveSeconds: Int
    ) async {
        guard let pending = inFlight[key], pending.id == inFlightID else {
            for client in clients.reversed() { try? await client.value.close() }
            return
        }
        inFlight.removeValue(forKey: key)
        guard !pending.waiters.isEmpty else {
            for client in clients.reversed() { try? await client.value.close() }
            return
        }

        nextGeneration &+= 1
        let generation = nextGeneration
        createdConnectionCount += 1
        let broadcaster = CitadelDisconnectBroadcaster()
        for client in clients {
            client.value.onDisconnect { [weak self] in
                broadcaster.notifyDisconnected()
                Task { [weak self] in
                    await self?.handleDisconnect(key: key, generation: generation)
                }
            }
        }

        let keepaliveTask: Task<Void, Never>?
        if keepaliveSeconds > 0 {
            let interval = Duration.seconds(max(5, keepaliveSeconds))
            keepaliveTask = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: interval)
                    guard !Task.isCancelled else { return }
                    let alive = clients.allSatisfy { $0.value.isConnected }
                    if !alive {
                        broadcaster.notifyDisconnected()
                        await self?.handleDisconnect(key: key, generation: generation)
                        return
                    }
                }
            }
        } else {
            keepaliveTask = nil
        }

        var leaseIDs: Set<UUID> = []
        var waiterLeases: [(CheckedContinuation<CitadelConnectionLease, Error>, UUID)] = []
        waiterLeases.reserveCapacity(pending.waiters.count)
        for continuation in pending.waiters.values {
            let leaseID = UUID()
            leaseIDs.insert(leaseID)
            waiterLeases.append((continuation, leaseID))
        }

        let entry = PoolEntry(
            generation: generation,
            key: key,
            clients: clients,
            broadcaster: broadcaster,
            leaseIDs: leaseIDs,
            idleTask: nil,
            keepaliveTask: keepaliveTask
        )
        entries[key] = entry

        for (continuation, leaseID) in waiterLeases {
            continuation.resume(returning: makeLease(entry: entry, leaseID: leaseID))
        }
    }

    private func finishInFlightFailure(
        key: SSHConnectionKey,
        inFlightID: UUID,
        error: Error
    ) {
        guard let pending = inFlight[key], pending.id == inFlightID else { return }
        inFlight.removeValue(forKey: key)
        for continuation in pending.waiters.values {
            continuation.resume(throwing: error)
        }
    }

    private func cancelInFlightWaiter(
        key: SSHConnectionKey,
        inFlightID: UUID,
        waiterID: UUID
    ) {
        guard var pending = inFlight[key], pending.id == inFlightID,
              let continuation = pending.waiters.removeValue(forKey: waiterID) else {
            return
        }
        if pending.waiters.isEmpty {
            inFlight.removeValue(forKey: key)
            pending.tracker.cancelAll()
            pending.task.cancel()
        } else {
            inFlight[key] = pending
        }
        continuation.resume(throwing: CancellationError())
    }

    private func cancelInFlight(key: SSHConnectionKey, error: Error) {
        guard let pending = inFlight.removeValue(forKey: key) else { return }
        pending.tracker.cancelAll()
        pending.task.cancel()
        for continuation in pending.waiters.values {
            continuation.resume(throwing: error)
        }
    }

    private func handleDisconnect(key: SSHConnectionKey, generation: UInt) async {
        guard let entry = entries[key], entry.generation == generation else { return }
        entries.removeValue(forKey: key)
        await tearDown(entry)
    }

    private func evictIfIdle(key: SSHConnectionKey, generation: UInt) async {
        guard let entry = entries[key],
              entry.generation == generation,
              entry.leaseIDs.isEmpty else { return }
        entries.removeValue(forKey: key)
        await tearDown(entry)
    }

    private func tearDown(_ entry: PoolEntry) async {
        entry.idleTask?.cancel()
        entry.keepaliveTask?.cancel()
        entry.broadcaster.notifyDisconnected()
        for client in entry.clients.reversed() {
            try? await client.value.close()
        }
    }

    private func makeLease(entry: PoolEntry, leaseID: UUID) -> CitadelConnectionLease {
        CitadelConnectionLease(
            pool: self,
            key: entry.key,
            generation: entry.generation,
            leaseID: leaseID,
            clients: entry.clients,
            broadcaster: entry.broadcaster
        )
    }
}

public actor CitadelConnectionLease: SSHConnectionLease {
    public nonisolated let key: SSHConnectionKey

    private weak var pool: CitadelConnectionPool?
    private let generation: UInt
    private let leaseID: UUID
    private let clients: [UncheckedSSHClient]
    private let broadcaster: CitadelDisconnectBroadcaster
    private var released = false

    internal init(
        pool: CitadelConnectionPool,
        key: SSHConnectionKey,
        generation: UInt,
        leaseID: UUID,
        clients: [UncheckedSSHClient],
        broadcaster: CitadelDisconnectBroadcaster
    ) {
        self.pool = pool
        self.key = key
        self.generation = generation
        self.leaseID = leaseID
        self.clients = clients
        self.broadcaster = broadcaster
    }

    deinit {
        let pool = pool
        let key = key
        let generation = generation
        let leaseID = leaseID
        Task {
            await pool?.releaseLease(key: key, generation: generation, leaseID: leaseID)
        }
    }

    public var isAlive: Bool {
        !released && !clients.isEmpty && clients.allSatisfy { $0.value.isConnected }
    }

    public func openPTY(
        size: TerminalSize,
        environment: [String: String]
    ) async throws -> any PTYChannel {
        guard #available(macOS 15.0, *) else {
            throw TaskShellError.unsupported("Citadel interactive terminals require macOS 15 or newer.")
        }
        let client = try activeTargetClient()
        return try await CitadelPTYChannel.open(client: client, size: size, environment: environment)
    }

    public func openSFTP() async throws -> any SFTPChannel {
        guard #available(macOS 15.0, *) else {
            throw TaskShellError.unsupported("Citadel SFTP requires macOS 15 or newer.")
        }
        let client = try activeTargetClient()
        return try await CitadelSFTPChannel.open(client: client)
    }

    public func openForward(_ forward: PortForward) async throws -> any ForwardChannel {
        guard #available(macOS 15.0, *) else {
            throw TaskShellError.unsupported("Citadel port forwarding requires macOS 15 or newer.")
        }
        let client = try activeTargetClient()
        return try await CitadelForwardChannel.open(
            forward: forward,
            client: client,
            disconnectBroadcaster: broadcaster
        )
    }

    public func invalidateAndRelease() async {
        guard !released else { return }
        released = true
        await pool?.invalidateLease(key: key, generation: generation, leaseID: leaseID)
    }

    public func release() async {
        guard !released else { return }
        released = true
        await pool?.releaseLease(key: key, generation: generation, leaseID: leaseID)
    }

    private func activeTargetClient() throws -> UncheckedSSHClient {
        guard !released else {
            throw TaskShellError.processFailed("The SSH connection lease has been released.")
        }
        guard let target = clients.last, clients.allSatisfy({ $0.value.isConnected }) else {
            throw TaskShellError.processFailed("The SSH connection is no longer active.")
        }
        return target
    }
}

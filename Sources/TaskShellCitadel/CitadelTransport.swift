@preconcurrency import Citadel
import Foundation
import NIOCore
@preconcurrency import NIOSSH
import TaskShellCore

public actor CitadelTransport: SSHTransport {
    private let pool: CitadelConnectionPool
    private let ownsPool: Bool
    private var lease: (any SSHConnectionLease)?
    private var pty: (any PTYChannel)?
    private var generation: UInt = 0

    /// Creates a transport backed by a shared `CitadelConnectionPool`.
    public init(pool: CitadelConnectionPool) {
        self.pool = pool
        self.ownsPool = false
    }

    /// Creates a standalone transport with an unshared connection lifecycle
    /// (suitable for connection tests and isolated integration tests).
    public init(
        credentialProvider: any SSHCredentialProviding,
        hostKeyStore: any HostKeyStoring = HostKeyStore(),
        approvalHandler: any HostKeyApprovalHandling
    ) {
        self.pool = CitadelConnectionPool(
            credentialProvider: credentialProvider,
            hostKeyStore: hostKeyStore,
            approvalHandler: approvalHandler,
            idleTimeout: .zero
        )
        self.ownsPool = true
    }

    public func connect(configuration: SSHConnectionConfiguration) async throws {
        generation &+= 1
        let operationGeneration = generation
        let stalePTY = pty
        let staleLease = lease
        pty = nil
        lease = nil
        await close(pty: stalePTY, lease: staleLease, invalidate: ownsPool)
        try ensureCurrent(operationGeneration)

        let acquired = try await pool.acquire(configuration: configuration)
        guard generation == operationGeneration else {
            if ownsPool {
                await acquired.invalidateAndRelease()
            } else {
                await acquired.release()
            }
            throw CancellationError()
        }
        lease = acquired
    }

    public func openPTY(
        size: TerminalSize,
        environment: [String: String]
    ) async throws -> any PTYChannel {
        guard let activeLease = lease else {
            throw TaskShellError.processFailed("Connect before opening a PTY.")
        }
        generation &+= 1
        let operationGeneration = generation
        if let previous = pty {
            pty = nil
            await previous.close()
            try ensureCurrent(operationGeneration)
        }
        let channel = try await activeLease.openPTY(size: size, environment: environment)
        guard generation == operationGeneration else {
            await channel.close()
            throw CancellationError()
        }
        pty = channel
        return channel
    }

    public func openSFTP() async throws -> any SFTPChannel {
        guard let activeLease = lease else {
            throw TaskShellError.processFailed("Connect before opening SFTP.")
        }
        return try await activeLease.openSFTP()
    }

    public func openForward(_ forward: PortForward) async throws -> any ForwardChannel {
        guard let activeLease = lease else {
            throw TaskShellError.processFailed("Connect before opening a port forward.")
        }
        return try await activeLease.openForward(forward)
    }

    public func disconnect() async {
        await disconnect(invalidateSharedConnection: ownsPool)
    }

    /// Closes this transport and forces the underlying pooled connection to be
    /// evicted so the next reconnect performs a fresh handshake.
    public func disconnectAndInvalidate() async {
        await disconnect(invalidateSharedConnection: true)
    }

    private func disconnect(invalidateSharedConnection: Bool) async {
        generation &+= 1
        let activePTY = pty
        let activeLease = lease
        pty = nil
        lease = nil
        await close(pty: activePTY, lease: activeLease, invalidate: invalidateSharedConnection)
        if ownsPool {
            await pool.disconnectAll()
        }
    }

    private func ensureCurrent(_ operationGeneration: UInt) throws {
        guard generation == operationGeneration else { throw CancellationError() }
    }

    private func close(
        pty: (any PTYChannel)?,
        lease: (any SSHConnectionLease)?,
        invalidate: Bool
    ) async {
        if let pty { await pty.close() }
        if let lease {
            if invalidate {
                await lease.invalidateAndRelease()
            } else {
                await lease.release()
            }
        }
    }
}

@available(macOS 15.0, *)
internal actor CitadelPTYChannel: PTYChannel {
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

    static func open(
        client: UncheckedSSHClient,
        size: TerminalSize,
        environment: [String: String]
    ) async throws -> CitadelPTYChannel {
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

    private func start(
        client: UncheckedSSHClient,
        size: TerminalSize,
        environment: [String: String]
    ) {
        let request = SSHChannelRequestEvent.PseudoTerminalRequest(
            wantReply: true,
            term: environment["TERM"] ?? "xterm-256color",
            terminalCharacterWidth: size.columns,
            terminalRowHeight: size.rows,
            terminalPixelWidth: size.pixelWidth,
            terminalPixelHeight: size.pixelHeight,
            terminalModes: .init([.ECHO: 1])
        )
        let requests = environment.map {
            SSHChannelRequestEvent.EnvironmentRequest(
                wantReply: false,
                name: $0.key,
                value: $0.value
            )
        }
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
            } catch {
                await self.finish(error)
            }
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
        let waiters = readyWaiters.values
        readyWaiters = [:]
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
        do {
            try await output.yield(data)
        } catch {
            await output.finish(throwing: error)
        }
    }

    private func finish(_ error: Error?) async {
        await flushOutput()
        if let error { await output.finish(throwing: error) } else { await output.finish() }
        if case .pending = readyState {
            readyState = .failed
            readyFailure = error ?? TaskShellError.processFailed("PTY closed before it became ready.")
        }
        let waiters = readyWaiters.values
        readyWaiters = [:]
        for waiter in waiters {
            waiter.resume(throwing: readyFailure ?? CancellationError())
        }
        writer = nil
        task = nil
    }

    func resize(_ size: TerminalSize) async throws {
        guard let writer else { throw TaskShellError.processFailed("PTY is not connected.") }
        try await writer.changeSize(
            cols: size.columns,
            rows: size.rows,
            pixelWidth: size.pixelWidth,
            pixelHeight: size.pixelHeight
        )
    }

    func send(_ data: Data) async throws {
        guard let writer else { throw TaskShellError.processFailed("PTY is not connected.") }
        try await writer.write(ByteBuffer(data: data))
    }

    func close() async {
        task?.cancel()
        task = nil
        writer = nil
        await flushOutput()
        await output.finish()
        if case .pending = readyState {
            readyState = .failed
            readyFailure = CancellationError()
        }
        let waiters = readyWaiters.values
        readyWaiters = [:]
        for waiter in waiters { waiter.resume(throwing: CancellationError()) }
    }
}

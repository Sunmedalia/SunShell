import Foundation
import Observation
import TaskShellCore

enum ForwardRuntimeState: Equatable {
    case stopped
    case starting
    case running(Date)
    case failed(String)
}

@MainActor @Observable
final class ForwardManager {
    private(set) var states: [UUID: ForwardRuntimeState] = [:] {
        didSet { activityGeneration &+= 1 }
    }
    private(set) var activityGeneration: UInt64 = 0
    var onRestoreIntentChanged: ((UUID, Bool) -> Void)?

    private var operations: [UUID: ForwardOperation] = [:]
    private var startingTokens: [UUID: UUID] = [:]
    private var pendingCleanups: [UUID: (token: UUID, task: Task<Void, Never>)] = [:]
    private var credentialProvider: (any SSHCredentialProviding)?
    private var hostKeyApprovalHandler: (any HostKeyApprovalHandling)?
    private var citadelPool: (any SSHConnectionPooling)?
    private var citadelAvailabilityProvider: () -> Bool = {
        TransportSelectionPolicy.isCitadelSupportedOnCurrentOS
    }
    /// Test hook allowing unit tests to verify OpenSSH fallback routing without
    /// spawning `/usr/bin/ssh`.
    var openSSHStartOverride: ((PortForward, HostProfile, [HostProfile]) async throws -> Void)?

    /// Routes each hop's OpenSSH prompt into the native credential and host-key
    /// UI, so a bastion that needs a password can be answered when starting a
    /// forward rather than failing silently under batch mode.
    func configureOpenSSHAskPass(credentialProvider: any SSHCredentialProviding,
                                 hostKeyApprovalHandler: any HostKeyApprovalHandling) {
        self.credentialProvider = credentialProvider
        self.hostKeyApprovalHandler = hostKeyApprovalHandler
    }

    /// Enables native Citadel local, remote, and SOCKS5 forwarding over the
    /// shared connection pool with transparent OpenSSH fallback.
    func configureCitadelPool(
        _ pool: any SSHConnectionPooling,
        isCitadelAvailable: (() -> Bool)? = nil
    ) {
        self.citadelPool = pool
        if let isCitadelAvailable {
            self.citadelAvailabilityProvider = isCitadelAvailable
        }
    }

    func state(for id: UUID) -> ForwardRuntimeState { states[id] ?? .stopped }

    func markFailed(_ id: UUID, message: String) {
        stopProcess(id, nextState: .failed(message), clearRestoreIntent: false)
    }

    func start(_ forward: PortForward, host: HostProfile, jumpHosts: [HostProfile]) async {
        stopProcess(forward.id, nextState: .starting, clearRestoreIntent: false)
        states[forward.id] = .starting
        let startToken = UUID()
        startingTokens[forward.id] = startToken
        do {
            try OpenSSHForwardInvocation.validate(forward)
            // Wait for any previous teardown of this forward (especially remote
            // `-R` `cancel-tcpip-forward` & handler unregistration) before
            // attempting to bind again, while keeping the shared SSH pool warm.
            if let cleanup = pendingCleanups[forward.id] {
                await cleanup.task.value
                guard startingTokens[forward.id] == startToken, !Task.isCancelled else { return }
            }
            if shouldUseCitadel(host: host, jumpHosts: jumpHosts), let pool = citadelPool {
                do {
                    try await startCitadel(
                        forward,
                        host: host,
                        jumpHosts: jumpHosts,
                        pool: pool,
                        startToken: startToken
                    )
                    return
                } catch let error as TaskShellError where Self.shouldFallbackToOpenSSH(error) {
                    // Unsupported Citadel auth/key configuration: fall back to OpenSSH.
                }
            }
            guard startingTokens[forward.id] == startToken, !Task.isCancelled else { return }
            if let override = openSSHStartOverride {
                try await override(forward, host, jumpHosts)
                guard startingTokens[forward.id] == startToken, !Task.isCancelled else { return }
                startingTokens.removeValue(forKey: forward.id)
                states[forward.id] = .running(.now)
                onRestoreIntentChanged?(forward.id, true)
                return
            }
            try await startOpenSSH(
                forward,
                host: host,
                jumpHosts: jumpHosts,
                startToken: startToken
            )
        } catch is CancellationError {
            guard startingTokens[forward.id] == startToken else { return }
            stopProcess(forward.id, nextState: .stopped, clearRestoreIntent: false)
        } catch {
            guard startingTokens[forward.id] == startToken else { return }
            stopProcess(forward.id, nextState: .failed(error.localizedDescription), clearRestoreIntent: false)
        }
    }

    func stop(_ id: UUID, clearRestoreIntent: Bool = true) {
        stopProcess(id, nextState: .stopped, clearRestoreIntent: clearRestoreIntent)
    }

    func stopAll(sessionID: UUID, forwards: [PortForward], clearRestoreIntent: Bool) {
        for forward in forwards where forward.sessionID == sessionID {
            stopProcess(forward.id, nextState: .stopped, clearRestoreIntent: clearRestoreIntent)
        }
    }

    func remove(_ id: UUID) {
        stopProcess(id, nextState: .stopped, clearRestoreIntent: false)
        states.removeValue(forKey: id)
    }

    func stopEverything() {
        let activeIDs = Set(operations.keys).union(startingTokens.keys)
        for id in activeIDs {
            stopProcess(id, nextState: .stopped, clearRestoreIntent: false)
        }
    }

    // MARK: - Citadel backend

    private func startCitadel(
        _ forward: PortForward,
        host: HostProfile,
        jumpHosts: [HostProfile],
        pool: any SSHConnectionPooling,
        startToken: UUID
    ) async throws {
        let configuration = SSHConnectionConfiguration(profile: host, jumpHosts: jumpHosts)
        let lease = try await pool.acquire(configuration: configuration)
        guard startingTokens[forward.id] == startToken, !Task.isCancelled else {
            await lease.release()
            return
        }
        let channel: any ForwardChannel
        do {
            channel = try await lease.openForward(forward)
        } catch {
            await lease.release()
            throw error
        }
        guard startingTokens[forward.id] == startToken, !Task.isCancelled else {
            await channel.close()
            await lease.release()
            return
        }
        startingTokens.removeValue(forKey: forward.id)
        let operationID = UUID()
        let monitorTask = Task { [weak self] in
            do {
                try await channel.waitForTermination()
                await MainActor.run {
                    self?.finishCitadelIfCurrent(
                        forward.id,
                        operationID: operationID,
                        errorMessage: nil
                    )
                }
            } catch is CancellationError {
                return
            } catch {
                await MainActor.run {
                    self?.finishCitadelIfCurrent(
                        forward.id,
                        operationID: operationID,
                        errorMessage: error.localizedDescription
                    )
                }
            }
        }
        let operation = ForwardOperation(
            id: operationID,
            backend: .citadel(lease: lease, channel: channel, monitorTask: monitorTask)
        )
        operations[forward.id] = operation
        states[forward.id] = .running(.now)
        onRestoreIntentChanged?(forward.id, true)
    }

    private func finishCitadelIfCurrent(
        _ id: UUID,
        operationID: UUID,
        errorMessage: String?
    ) {
        guard let operation = operations[id], operation.id == operationID else { return }
        operations.removeValue(forKey: id)
        cleanup(operation, for: id)
        let fallback = String(localized: "The SSH forwarding connection closed.")
        states[id] = .failed(errorMessage.flatMap { $0.isEmpty ? nil : $0 } ?? fallback)
    }

    private func shouldUseCitadel(host: HostProfile, jumpHosts: [HostProfile]) -> Bool {
        guard citadelPool != nil else { return false }
        return TransportSelectionPolicy.select(
            profile: host,
            jumpHosts: jumpHosts,
            capability: .forwarding,
            isCitadelAvailable: citadelAvailabilityProvider()
        ).engine == .citadel
    }

    private static func shouldFallbackToOpenSSH(_ error: TaskShellError) -> Bool {
        if case .unsupported = error { return true }
        return false
    }

    // MARK: - OpenSSH backend

    private func startOpenSSH(
        _ forward: PortForward,
        host: HostProfile,
        jumpHosts: [HostProfile],
        startToken: UUID
    ) async throws {
        var invocation = try OpenSSHForwardInvocation.make(forward: forward, profile: host, jumpHosts: jumpHosts)
        var broker: AskPassBroker?
        if let value = makeBroker(host: host, jumpHosts: jumpHosts) {
            let timeout = TimeInterval((jumpHosts.count + 1) * (host.connectionTimeoutSeconds + 15))
            let channel = try value.start(timeout: max(90, timeout))
            channel.prepareOpenSSH(arguments: &invocation.arguments)
            invocation.environment.merge(channel.variables(helperPath: askPassHelperPath())) { _, new in new }
            broker = value
        }

        let stderr = BoundedProcessOutputCapture(capacity: 64 * 1_024)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: invocation.executable)
        process.arguments = invocation.arguments
        var environment = ProcessInfo.processInfo.environment
        environment.merge(invocation.environment) { _, new in new }
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = stderr.pipe
        let operation = ForwardOperation(
            backend: .openSSH(process: process, broker: broker, stderr: stderr)
        )
        operations[forward.id] = operation
        let operationID = operation.id
        process.terminationHandler = { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.finishOpenSSHIfCurrent(
                    forward.id,
                    operationID: operationID,
                    fallback: String(localized: "The SSH forwarding process exited.")
                )
            }
        }
        try process.run()
        stderr.closeParentWriter()

        try await Task.sleep(for: .milliseconds(900))
        guard startingTokens[forward.id] == startToken, operations[forward.id] === operation else { return }
        startingTokens.removeValue(forKey: forward.id)
        guard process.isRunning else {
            finishOpenSSH(
                forward.id,
                operation: operation,
                fallback: String(localized: "The port forward could not start.")
            )
            return
        }
        states[forward.id] = .running(.now)
        onRestoreIntentChanged?(forward.id, true)
    }

    private func finishOpenSSHIfCurrent(_ id: UUID, operationID: UUID, fallback: String) {
        guard let operation = operations[id], operation.id == operationID else { return }
        finishOpenSSH(id, operation: operation, fallback: fallback)
    }

    private func finishOpenSSH(_ id: UUID, operation: ForwardOperation, fallback: String) {
        guard operations[id] === operation,
              case .openSSH(_, _, let stderr) = operation.backend else { return }
        startingTokens.removeValue(forKey: id)
        let message = readError(stderr.finish())
        cleanup(operation, for: id)
        operations.removeValue(forKey: id)
        states[id] = .failed(message.isEmpty ? fallback : message)
    }

    private func stopProcess(_ id: UUID, nextState: ForwardRuntimeState, clearRestoreIntent: Bool) {
        startingTokens.removeValue(forKey: id)
        if let operation = operations.removeValue(forKey: id) {
            cleanup(operation, for: id)
        }
        states[id] = nextState
        if clearRestoreIntent { onRestoreIntentChanged?(id, false) }
    }

    private func cleanup(_ operation: ForwardOperation, for id: UUID) {
        switch operation.backend {
        case .openSSH(let process, let broker, let stderr):
            process.terminationHandler = nil
            if process.isRunning { process.terminate() }
            broker?.cancel()
            stderr.cancel()
        case .citadel(let lease, let channel, let monitorTask):
            monitorTask.cancel()
            let previous = pendingCleanups[id]?.task
            let cleanupToken = UUID()
            let task = Task { @MainActor [weak self] in
                await previous?.value
                await channel.close()
                await lease.release()
                if self?.pendingCleanups[id]?.token == cleanupToken {
                    self?.pendingCleanups.removeValue(forKey: id)
                }
            }
            pendingCleanups[id] = (token: cleanupToken, task: task)
        }
    }

    private func readError(_ data: Data) -> String {
        let raw = String(decoding: data, as: UTF8.self)
        let filtered = raw.split(separator: "\n")
            .filter { !$0.contains("TASKSHELL_ASKPASS") }
            .suffix(8).joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return String(filtered.suffix(4_000))
    }

    private func makeBroker(host: HostProfile, jumpHosts: [HostProfile]) -> AskPassBroker? {
        if let credentialProvider, let hostKeyApprovalHandler,
           OpenSSHArguments.requiresInteractiveCredential(profile: host, jumpHosts: jumpHosts) {
            return AskPassBroker(secretID: nil, promptResponder: OpenSSHAskPassResponder(
                target: host,
                jumpHosts: jumpHosts,
                credentialProvider: credentialProvider,
                hostKeyApprovalHandler: hostKeyApprovalHandler
            ))
        }
        guard let secretID = host.authentication.secretID else { return nil }
        return AskPassBroker(
            secretID: secretID,
            secretStore: credentialStore(for: host.authentication.secretStorage)
        )
    }

    private func askPassHelperPath() -> String {
        let bundled = Bundle.main.bundleURL.appending(path: "Contents/Helpers/SunShellAskPass").path
        if FileManager.default.isExecutableFile(atPath: bundled) { return bundled }
        return Bundle.main.executableURL?.deletingLastPathComponent()
            .appending(path: "SunShellAskPass").path ?? bundled
    }
}

@MainActor
private final class ForwardOperation {
    enum Backend {
        case openSSH(process: Process, broker: AskPassBroker?, stderr: BoundedProcessOutputCapture)
        case citadel(lease: any SSHConnectionLease, channel: any ForwardChannel, monitorTask: Task<Void, Never>)
    }

    let id: UUID
    let backend: Backend

    init(id: UUID = UUID(), backend: Backend) {
        self.id = id
        self.backend = backend
    }
}

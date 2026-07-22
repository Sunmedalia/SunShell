import Darwin
import Foundation
import Observation
import TaskShellCore

// MARK: - Bounded process I/O

enum RemoteAgentRuntimeError: LocalizedError, Equatable {
    case processAlreadyStarted
    case processNotRunning
    case turnAlreadyRunning
    case outputLineTooLarge(limit: Int)
    case outputTooLarge(limit: Int)
    case eventBufferOverflow(limit: Int)
    case invalidJSONLine
    case unsupportedBackend(AgentBackendKind)
    case capabilityUnavailable(String)
    case invalidRemoteCommand(String)
    case secretEnvironmentUnsupported(String)
    case remoteCommandFailed(status: Int32, message: String)

    var errorDescription: String? {
        switch self {
        case .processAlreadyStarted:
            "The remote agent process has already started."
        case .processNotRunning:
            "The remote agent process is not running."
        case .turnAlreadyRunning:
            "A remote agent turn is already running."
        case .outputLineTooLarge(let limit):
            "Remote agent output exceeded the maximum JSONL line size of \(limit) bytes."
        case .outputTooLarge(let limit):
            "Remote command output exceeded the maximum size of \(limit) bytes."
        case .eventBufferOverflow(let limit):
            "Remote agent output exceeded the bounded event buffer of \(limit) records."
        case .invalidJSONLine:
            "The remote agent emitted an invalid JSONL record."
        case .unsupportedBackend(let backend):
            "The remote agent backend \(backend.rawValue) is not supported."
        case .capabilityUnavailable(let value):
            "The remote host does not provide \(value)."
        case .invalidRemoteCommand(let value):
            "The remote command is invalid: \(value)"
        case .secretEnvironmentUnsupported(let name):
            "Remote secret injection is not enabled for environment variable \(name)."
        case .remoteCommandFailed(let status, let message):
            if OpenSSHHostKeyPrompt.requiresFirstUseConfirmation(message) {
                """
                SSH host-key confirmation is required. Open this connection's settings and enable \
                “Automatically trust new host keys”, then retry. Changed fingerprints will still be blocked.

                \(message)
                """
            } else {
                message.isEmpty
                    ? "The remote command failed with status \(status)."
                    : "The remote command failed with status \(status): \(message)"
            }
        }
    }
}

enum RemoteJSONValue: Codable, Hashable, Sendable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([RemoteJSONValue])
    case object([String: RemoteJSONValue])

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() { self = .null }
        else if let value = try? container.decode(Bool.self) { self = .bool(value) }
        else if let value = try? container.decode(Double.self) { self = .number(value) }
        else if let value = try? container.decode(String.self) { self = .string(value) }
        else if let value = try? container.decode([RemoteJSONValue].self) { self = .array(value) }
        else { self = .object(try container.decode([String: RemoteJSONValue].self)) }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case .bool(let value): try container.encode(value)
        case .number(let value): try container.encode(value)
        case .string(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .object(let value): try container.encode(value)
        }
    }

    var objectValue: [String: RemoteJSONValue]? {
        guard case .object(let value) = self else { return nil }
        return value
    }

    var stringValue: String? {
        guard case .string(let value) = self else { return nil }
        return value
    }

    var arrayValue: [RemoteJSONValue]? {
        guard case .array(let value) = self else { return nil }
        return value
    }

    var intValue: Int? {
        guard case .number(let value) = self, value.isFinite else { return nil }
        return Int(exactly: value)
    }

    var doubleValue: Double? {
        guard case .number(let value) = self, value.isFinite else { return nil }
        return value
    }

    subscript(_ key: String) -> RemoteJSONValue? { objectValue?[key] }

    func redacting(_ secrets: [String]) -> RemoteJSONValue {
        guard !secrets.isEmpty else { return self }
        switch self {
        case .null, .bool, .number:
            return self
        case .string(let value):
            return .string(AgentSecretRedactor.redact(value, secrets: secrets))
        case .array(let values):
            return .array(values.map { $0.redacting(secrets) })
        case .object(let values):
            var redacted: [String: RemoteJSONValue] = [:]
            redacted.reserveCapacity(values.count)
            for (key, value) in values {
                let safeKey = AgentSecretRedactor.redact(key, secrets: secrets)
                redacted[safeKey] = value.redacting(secrets)
            }
            return .object(redacted)
        }
    }
}

struct BoundedLineDecoder: Sendable {
    let maximumLineBytes: Int
    private(set) var buffer = Data()

    init(maximumLineBytes: Int = 1_048_576) {
        self.maximumLineBytes = max(1, maximumLineBytes)
    }

    mutating func append(_ data: Data) throws -> [Data] {
        guard !data.isEmpty else { return [] }
        buffer.append(data)
        var lines: [Data] = []
        while let newline = buffer.firstIndex(of: 0x0A) {
            let count = buffer.distance(from: buffer.startIndex, to: newline)
            guard count <= maximumLineBytes else {
                throw RemoteAgentRuntimeError.outputLineTooLarge(limit: maximumLineBytes)
            }
            var line = Data(buffer[..<newline])
            buffer.removeSubrange(...newline)
            if line.last == 0x0D { line.removeLast() }
            lines.append(line)
        }
        guard buffer.count <= maximumLineBytes else {
            throw RemoteAgentRuntimeError.outputLineTooLarge(limit: maximumLineBytes)
        }
        return lines
    }

    mutating func finish() throws -> [Data] {
        guard !buffer.isEmpty else { return [] }
        guard buffer.count <= maximumLineBytes else {
            throw RemoteAgentRuntimeError.outputLineTooLarge(limit: maximumLineBytes)
        }
        var line = buffer
        buffer.removeAll(keepingCapacity: false)
        if line.last == 0x0D { line.removeLast() }
        return [line]
    }
}

enum RemoteProcessOutputFormat: Sendable {
    case lines
    case jsonLines
}

struct RemoteProcessSpecification: Sendable {
    var executableURL: URL
    var arguments: [String]
    var environment: [String: String]?
    var currentDirectoryURL: URL?
    var askPassBroker: AskPassBroker?
    /// Ephemeral bytes written to SSH stdin before any Agent protocol input.
    /// Secret values must never be copied into `arguments` or `environment`.
    var bootstrapInput: Data
    /// Plaintext values are held only for the lifetime of the subprocess so
    /// every stdout/stderr/JSON string can be redacted before it is yielded.
    var redactionSecrets: [String]

    init(executableURL: URL, arguments: [String] = [],
         environment: [String: String]? = nil, currentDirectoryURL: URL? = nil,
         bootstrapInput: Data = Data(), redactionSecrets: [String] = []) {
        self.executableURL = executableURL
        self.arguments = arguments
        self.environment = environment
        self.currentDirectoryURL = currentDirectoryURL
        self.bootstrapInput = bootstrapInput
        self.redactionSecrets = redactionSecrets
        askPassBroker = nil
    }

    init(executableURL: URL, arguments: [String],
         environment: [String: String]?, currentDirectoryURL: URL? = nil,
         askPassBroker: AskPassBroker?, bootstrapInput: Data = Data(),
         redactionSecrets: [String] = []) {
        self.executableURL = executableURL
        self.arguments = arguments
        self.environment = environment
        self.currentDirectoryURL = currentDirectoryURL
        self.askPassBroker = askPassBroker
        self.bootstrapInput = bootstrapInput
        self.redactionSecrets = redactionSecrets
    }
}

enum RemoteAgentProcessEvent: Sendable, Equatable {
    case stdoutLine(String)
    case stderrLine(String)
    case json(RemoteJSONValue)
    case terminated(status: Int32, reason: Process.TerminationReason)
}

/// Owns one non-interactive subprocess and drains stdout/stderr independently.
/// A supervisor is deliberately single-use; reconnects create a fresh instance,
/// preventing stale readers and termination handlers from mutating a new run.
actor RemoteAgentProcessSupervisor {
    private static let eventBufferLimit = 2_048
    nonisolated let events: AsyncThrowingStream<RemoteAgentProcessEvent, Error>

    private let continuation: AsyncThrowingStream<RemoteAgentProcessEvent, Error>.Continuation
    private let outputFormat: RemoteProcessOutputFormat
    private let maximumLineBytes: Int
    private var process: Process?
    private var stdinHandle: FileHandle?
    private var stdoutTask: Task<Void, Never>?
    private var stderrTask: Task<Void, Never>?
    private var askPassBroker: AskPassBroker?
    private var stdoutDecoder: BoundedLineDecoder
    private var stderrDecoder: BoundedLineDecoder
    private var stdoutFinished = false
    private var stderrFinished = false
    private var termination: (Int32, Process.TerminationReason)?
    private var terminalError: Error?
    private var started = false
    private var finalized = false
    private var processGroupID: pid_t?
    private var redactionSecrets: [String] = []

    init(outputFormat: RemoteProcessOutputFormat = .jsonLines,
         maximumLineBytes: Int = 1_048_576) {
        self.outputFormat = outputFormat
        self.maximumLineBytes = max(1, maximumLineBytes)
        stdoutDecoder = BoundedLineDecoder(maximumLineBytes: maximumLineBytes)
        stderrDecoder = BoundedLineDecoder(maximumLineBytes: maximumLineBytes)
        var captured: AsyncThrowingStream<RemoteAgentProcessEvent, Error>.Continuation?
        let stream = AsyncThrowingStream<RemoteAgentProcessEvent, Error>(
            bufferingPolicy: .bufferingOldest(Self.eventBufferLimit)
        ) { captured = $0 }
        events = stream
        guard let captured else {
            preconditionFailure("AsyncThrowingStream did not install its continuation synchronously")
        }
        continuation = captured
    }

    deinit {
        stdoutTask?.cancel()
        stderrTask?.cancel()
        try? stdinHandle?.close()
        askPassBroker?.cancel()
        if let process, process.isRunning { process.terminate() }
        continuation.finish()
    }

    func start(_ specification: RemoteProcessSpecification) throws {
        guard !started else { throw RemoteAgentRuntimeError.processAlreadyStarted }
        started = true
        let process = Process()
        let input = Pipe(); let output = Pipe(); let errorPipe = Pipe()
        process.executableURL = specification.executableURL
        process.arguments = specification.arguments
        process.environment = specification.environment
        process.currentDirectoryURL = specification.currentDirectoryURL
        process.standardInput = input
        process.standardOutput = output
        process.standardError = errorPipe
        askPassBroker = specification.askPassBroker
        process.terminationHandler = { [weak self] value in
            Task { await self?.didTerminate(status: value.terminationStatus, reason: value.terminationReason) }
        }
        do {
            try process.run()
        } catch {
            started = false
            process.terminationHandler = nil
            try? input.fileHandleForWriting.close()
            try? output.fileHandleForReading.close()
            try? errorPipe.fileHandleForReading.close()
            askPassBroker?.cancel()
            askPassBroker = nil
            throw error
        }
        self.process = process
        let identifier = process.processIdentifier
        if Darwin.setpgid(identifier, identifier) == 0 { processGroupID = identifier }
        stdinHandle = input.fileHandleForWriting
        redactionSecrets = specification.redactionSecrets
        if !specification.bootstrapInput.isEmpty {
            do {
                try input.fileHandleForWriting.write(contentsOf: specification.bootstrapInput)
            } catch {
                process.terminationHandler = nil
                if process.isRunning { process.terminate() }
                try? input.fileHandleForWriting.close()
                try? output.fileHandleForReading.close()
                try? errorPipe.fileHandleForReading.close()
                askPassBroker?.cancel()
                askPassBroker = nil
                redactionSecrets.removeAll(keepingCapacity: false)
                self.process = nil
                stdinHandle = nil
                throw error
            }
        }
        stdoutTask = makeReader(handle: output.fileHandleForReading, stream: .stdout)
        stderrTask = makeReader(handle: errorPipe.fileHandleForReading, stream: .stderr)
    }

    func write(_ data: Data) throws {
        guard let process, process.isRunning, let stdinHandle else {
            throw RemoteAgentRuntimeError.processNotRunning
        }
        try stdinHandle.write(contentsOf: data)
    }

    func writeLine(_ data: Data) throws {
        var value = data
        if value.last != 0x0A { value.append(0x0A) }
        try write(value)
    }

    func interrupt() {
        guard let process, process.isRunning else { return }
        if let processGroupID { Darwin.kill(-processGroupID, SIGINT) }
        else { process.interrupt() }
    }

    func closeInput() {
        try? stdinHandle?.close()
        stdinHandle = nil
    }

    func stop(gracePeriod: Duration = .seconds(2)) async {
        guard let process else { return }
        try? stdinHandle?.close(); stdinHandle = nil
        askPassBroker?.cancel(); askPassBroker = nil
        guard process.isRunning else { return }
        if let processGroupID { Darwin.kill(-processGroupID, SIGTERM) }
        else { process.terminate() }
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: gracePeriod)
        while process.isRunning, clock.now < deadline {
            try? await Task.sleep(for: .milliseconds(25))
        }
        if process.isRunning {
            if let processGroupID { Darwin.kill(-processGroupID, SIGKILL) }
            else { Darwin.kill(process.processIdentifier, SIGKILL) }
        }
    }

    private enum StreamKind { case stdout, stderr }

    private nonisolated func makeReader(handle: FileHandle, stream: StreamKind) -> Task<Void, Never> {
        Task.detached(priority: .userInitiated) { [weak self] in
            do {
                while !Task.isCancelled {
                    // `FileHandle.read(upToCount:)` can wait for EOF on a
                    // long-lived macOS pipe even after the child has flushed a
                    // short JSONL record. POSIX read returns as soon as any
                    // bytes are available, which is required for app-server
                    // handshakes and token streaming.
                    let data = try Self.readPipeChunk(
                        handle: handle,
                        maximumByteCount: 64 * 1_024
                    )
                    if data.isEmpty { break }
                    await self?.consume(data, stream: stream)
                }
                try? handle.close()
                await self?.readerFinished(stream)
            } catch {
                try? handle.close()
                await self?.readerFailed(error, stream: stream)
            }
        }
    }

    private nonisolated static func readPipeChunk(
        handle: FileHandle,
        maximumByteCount: Int
    ) throws -> Data {
        var buffer = [UInt8](
            repeating: 0,
            count: max(1, maximumByteCount)
        )
        while true {
            let count = buffer.withUnsafeMutableBytes { bytes in
                Darwin.read(handle.fileDescriptor, bytes.baseAddress, bytes.count)
            }
            if count > 0 {
                return Data(buffer.prefix(count))
            }
            if count == 0 {
                return Data()
            }
            let code = errno
            if code == EINTR {
                if Task.isCancelled { return Data() }
                continue
            }
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(code))
        }
    }

    private func consume(_ data: Data, stream: StreamKind) {
        guard terminalError == nil, !finalized else { return }
        do {
            let lines: [Data]
            switch stream {
            case .stdout: lines = try stdoutDecoder.append(data)
            case .stderr: lines = try stderrDecoder.append(data)
            }
            try emit(lines, stream: stream)
        } catch {
            fail(error)
        }
    }

    private func readerFinished(_ stream: StreamKind) {
        guard !finalized else { return }
        do {
            let lines: [Data]
            switch stream {
            case .stdout:
                lines = try stdoutDecoder.finish(); stdoutFinished = true
            case .stderr:
                lines = try stderrDecoder.finish(); stderrFinished = true
            }
            try emit(lines, stream: stream)
            finalizeIfPossible()
        } catch {
            fail(error)
        }
    }

    private func readerFailed(_ error: Error, stream: StreamKind) {
        switch stream {
        case .stdout: stdoutFinished = true
        case .stderr: stderrFinished = true
        }
        fail(error)
    }

    private func emit(_ lines: [Data], stream: StreamKind) throws {
        for line in lines where !line.isEmpty {
            switch stream {
            case .stderr:
                let value = AgentSecretRedactor.redact(
                    String(decoding: line, as: UTF8.self),
                    secrets: redactionSecrets
                )
                try yield(.stderrLine(value))
            case .stdout where outputFormat == .lines:
                let value = AgentSecretRedactor.redact(
                    String(decoding: line, as: UTF8.self),
                    secrets: redactionSecrets
                )
                try yield(.stdoutLine(value))
            case .stdout:
                guard let value = try? JSONDecoder().decode(RemoteJSONValue.self, from: line) else {
                    throw RemoteAgentRuntimeError.invalidJSONLine
                }
                try yield(.json(value.redacting(redactionSecrets)))
            }
        }
    }

    private func yield(_ event: RemoteAgentProcessEvent) throws {
        switch continuation.yield(event) {
        case .enqueued:
            break
        case .dropped:
            throw RemoteAgentRuntimeError.eventBufferOverflow(limit: Self.eventBufferLimit)
        case .terminated:
            throw RemoteAgentRuntimeError.processNotRunning
        @unknown default:
            throw RemoteAgentRuntimeError.processNotRunning
        }
    }

    private func didTerminate(status: Int32, reason: Process.TerminationReason) {
        termination = (status, reason)
        finalizeIfPossible()
    }

    private func fail(_ error: Error) {
        guard terminalError == nil, !finalized else { return }
        terminalError = error
        if let process, process.isRunning { process.terminate() }
        finalizeIfPossible(force: true)
    }

    private func finalizeIfPossible(force: Bool = false) {
        guard !finalized else { return }
        guard force || (stdoutFinished && stderrFinished && termination != nil) else { return }
        finalized = true
        stdoutTask?.cancel(); stdoutTask = nil
        stderrTask?.cancel(); stderrTask = nil
        try? stdinHandle?.close(); stdinHandle = nil
        askPassBroker?.cancel(); askPassBroker = nil
        redactionSecrets.removeAll(keepingCapacity: false)
        if let terminalError { continuation.finish(throwing: terminalError) }
        else if let termination {
            do {
                try yield(.terminated(status: termination.0, reason: termination.1))
                continuation.finish()
            } catch {
                continuation.finish(throwing: error)
            }
        } else { continuation.finish() }
    }
}

// MARK: - Core AgentDriver coordination

protocol RemoteAgentDriverFactory: Sendable {
    func makeDriver(backend: AgentBackendKind, host: HostProfile,
                    jumpHosts: [HostProfile]) throws -> any AgentDriver
}

struct DefaultRemoteAgentDriverFactory: RemoteAgentDriverFactory {
    var credentialProvider: (any SSHCredentialProviding)?
    var hostKeyApprovalHandler: (any HostKeyApprovalHandling)?
    var agentSecretStoreResolver: CredentialStoreResolver

    init(credentialProvider: (any SSHCredentialProviding)? = nil,
         hostKeyApprovalHandler: (any HostKeyApprovalHandling)? = nil,
         agentSecretStoreResolver: @escaping CredentialStoreResolver = {
             credentialStore(for: $0)
         }) {
        self.credentialProvider = credentialProvider
        self.hostKeyApprovalHandler = hostKeyApprovalHandler
        self.agentSecretStoreResolver = agentSecretStoreResolver
    }

    func makeDriver(backend: AgentBackendKind, host: HostProfile,
                    jumpHosts: [HostProfile]) throws -> any AgentDriver {
        let builder = OpenSSHRemoteProcessSpecificationBuilder(
            host: host,
            jumpHosts: jumpHosts,
            credentialProvider: credentialProvider,
            hostKeyApprovalHandler: hostKeyApprovalHandler,
            agentSecretStoreResolver: agentSecretStoreResolver
        )
        let runner = OpenSSHRemoteCommandRunner(
            host: host,
            jumpHosts: jumpHosts,
            credentialProvider: credentialProvider,
            hostKeyApprovalHandler: hostKeyApprovalHandler
        )
        switch backend {
        case .codexCLI:
            return CodexRemoteAgentDriver(
                host: host,
                jumpHosts: jumpHosts,
                runner: runner,
                processSpecificationBuilder: builder
            )
        case .claudeCode:
            return ClaudeRemoteAgentDriver(
                host: host,
                jumpHosts: jumpHosts,
                runner: runner,
                processSpecificationBuilder: builder
            )
        case .custom:
            throw RemoteAgentRuntimeError.unsupportedBackend(.custom)
        }
    }
}

struct AgentGitStatus: Equatable, Sendable {
    var output: String
    var updatedAt: Date

    var isClean: Bool {
        output.split(whereSeparator: \.isNewline).dropFirst().isEmpty
    }
}

/// Keeps process events from accidentally reopening a state that already
/// represents a completed turn or a failed session. stdout and stderr are
/// delivered on independent pipes, so diagnostics and usage can legitimately
/// arrive after a terminal protocol event.
enum AgentEventStateReducer {
    static func sessionState(
        after event: AgentEventKind,
        current: AgentSessionState,
        hasResumableSession: Bool
    ) -> AgentSessionState {
        switch event {
        case .failed:
            switch current {
            case .cancelled, .interrupted:
                current
            default:
                .failed
            }
        case .turnCompleted:
            switch current {
            case .idle, .completed, .cancelled, .failed, .interrupted:
                current
            default:
                hasResumableSession ? .idle : .completed
            }
        case .approvalRequested:
            switch current {
            case .completed, .cancelled, .failed, .interrupted:
                current
            default:
                .awaitingApproval
            }
        case .approvalResolved:
            current == .awaitingApproval ? .running : current
        case .userInputRequested:
            switch current {
            case .completed, .cancelled, .failed, .interrupted:
                current
            default:
                .awaitingUserInput
            }
        case .sessionMetadata:
            switch current {
            case .starting, .running:
                .running
            default:
                current
            }
        default:
            current == .starting ? .running : current
        }
    }

    static func turnState(
        after event: AgentEventKind,
        current: AgentTurnState
    ) -> AgentTurnState {
        switch event {
        case .failed:
            switch current {
            case .completed, .cancelled:
                current
            default:
                .failed
            }
        case .turnCompleted:
            switch current {
            case .completed, .cancelled, .failed:
                current
            default:
                .completed
            }
        case .approvalRequested:
            switch current {
            case .completed, .cancelled, .failed:
                current
            default:
                .awaitingApproval
            }
        case .approvalResolved:
            current == .awaitingApproval ? .running : current
        case .userInputRequested:
            switch current {
            case .completed, .cancelled, .failed:
                current
            default:
                .awaitingUserInput
            }
        default:
            current == .queued ? .running : current
        }
    }
}

@MainActor @Observable
final class AgentManager {
    private static let maximumInMemoryEventsPerSession = 10_000
    private static let initialEventLoadLimit = 1_500

    private struct ProbeCacheKey: Hashable {
        var backend: AgentBackendKind
        var host: HostProfile
        var jumpHosts: [HostProfile]
    }

    private struct ProbeCacheEntry {
        var info: AgentDriverInfo
        var expiresAt: ContinuousClock.Instant
    }

    private enum PendingDeltaKind: Equatable {
        case assistant
        case reasoning
    }

    private struct PendingDelta {
        var event: AgentEvent
        var kind: PendingDeltaKind
        var text: String
    }

    private(set) var sessions: [AgentSession] = []
    var selectedSessionID: UUID?
    private(set) var capabilities: [UUID: [AgentDriverInfo]] = [:]
    private(set) var gitStatuses: [UUID: AgentGitStatus] = [:]
    private(set) var lastError: String?
    @ObservationIgnored var onEvent: ((AgentEvent) -> Void)?
    @ObservationIgnored var onSessionStateChanged: ((UUID, AgentSessionState) -> Void)?

    @ObservationIgnored private let store: AgentSessionStore
    @ObservationIgnored private var driverFactory: any RemoteAgentDriverFactory
    @ObservationIgnored private var drivers: [UUID: any AgentDriver] = [:]
    @ObservationIgnored private var driverSessions: [UUID: AgentDriverSession] = [:]
    @ObservationIgnored private var eventTasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var eventLogs: [UUID: [AgentEvent]] = [:]
    @ObservationIgnored private var pendingDeltas: [UUID: PendingDelta] = [:]
    @ObservationIgnored private var deltaFlushTasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var pendingPersistenceEvents: [UUID: [AgentEvent]] = [:]
    @ObservationIgnored private var eventPersistenceTasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var pendingPromptSendTokens: [UUID: UUID] = [:]
    @ObservationIgnored private var startingSessionTokens: [UUID: UUID] = [:]
    @ObservationIgnored private var indexPersistenceTasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var probeCache: [ProbeCacheKey: ProbeCacheEntry] = [:]
    @ObservationIgnored private var didLoad = false

    init(store: AgentSessionStore = AgentSessionStore(),
         driverFactory: any RemoteAgentDriverFactory = DefaultRemoteAgentDriverFactory()) {
        self.store = store
        self.driverFactory = driverFactory
    }

    func configureOpenSSHAskPass(
        credentialProvider: any SSHCredentialProviding,
        hostKeyApprovalHandler: any HostKeyApprovalHandling
    ) {
        driverFactory = DefaultRemoteAgentDriverFactory(
            credentialProvider: credentialProvider,
            hostKeyApprovalHandler: hostKeyApprovalHandler
        )
        probeCache.removeAll()
    }

    func load() async {
        guard !didLoad else { return }
        didLoad = true
        do {
            let archive = try await store.load()
            var loaded: [AgentSession] = []
            var recoveredActiveSessions: [UUID] = []
            loaded.reserveCapacity(archive.sessions.count)
            for var session in archive.sessions {
                if Self.isActive(session.state)
                    || (session.experience == .native && session.state == .idle) {
                    if session.experience == .terminal,
                       let launch = session.terminalLaunch,
                       case .tmux = launch.persistence {
                        // The local PTY is gone after relaunch, but the durable
                        // tmux process may still be alive and can be reattached.
                        session.state = .idle
                    } else {
                        session.state = .interrupted
                    }
                    session.updatedAt = .now
                    recoveredActiveSessions.append(session.id)
                }
                // sessions-v1.json is a small index. Timeline payloads live in
                // the append-only journal and are hydrated separately.
                let legacyEvents = session.turns.flatMap(\.events).sorted { $0.sequence < $1.sequence }
                for index in session.turns.indices { session.turns[index].events.removeAll() }
                var events = try await store.loadEvents(
                    sessionID: session.id,
                    limit: Self.initialEventLoadLimit
                )
                if events.isEmpty, !legacyEvents.isEmpty {
                    events = legacyEvents
                    for event in legacyEvents { try await store.appendEvent(event) }
                }
                eventLogs[session.id] = Array(
                    events.sorted { $0.sequence < $1.sequence }
                        .suffix(Self.maximumInMemoryEventsPerSession)
                )
                if let hostID = session.hostID, let info = session.driverInfo {
                    var values = capabilities[hostID] ?? []
                    values.removeAll { $0.backend == info.backend }
                    values.append(info)
                    capabilities[hostID] = values
                }
                loaded.append(session)
            }
            sessions = loaded
            for id in recoveredActiveSessions { try await persistIndexSession(id) }
            if selectedSessionID == nil { selectedSessionID = sessions.last?.id }
        } catch {
            lastError = error.localizedDescription
        }
    }

    func events(for sessionID: UUID) -> [AgentEvent] {
        eventLogs[sessionID] ?? []
    }

    /// Records a tmux-backed terminal Agent without starting a second native
    /// driver. This keeps the durable handle discoverable after its tab closes.
    func registerTerminalSession(_ source: AgentSession) async throws {
        await load()
        guard var launch = source.terminalLaunch else {
            throw RemoteAgentRuntimeError.invalidRemoteCommand(
                "a terminal Agent session requires a persisted launch"
            )
        }
        guard launch.command.executable.hasPrefix("/") else {
            throw RemoteAgentRuntimeError.invalidRemoteCommand(
                "a terminal Agent session requires an absolute executable path"
            )
        }
        var session = source
        if session.configuration.sandboxPolicy != .readOnly,
           sessions.contains(where: {
               $0.id != session.id
                   && $0.hostID == session.hostID
                   && $0.configuration.workingDirectory == session.configuration.workingDirectory
                   && $0.configuration.sandboxPolicy != .readOnly
                   && holdsWritableLease($0)
           }) {
            throw RemoteAgentRuntimeError.capabilityUnavailable(
                "more than one writable agent for the same host and working directory"
            )
        }
        launch.agentSessionID = session.id
        session.experience = .terminal
        session.terminalLaunch = launch
        upsertInMemory(session)
        if eventLogs[session.id] == nil { eventLogs[session.id] = [] }
        selectedSessionID = session.id
        try await persistIndex(session)
    }

    func markTerminalSession(_ sessionID: UUID, state: AgentSessionState) async {
        await load()
        guard let session = sessions.first(where: {
            $0.id == sessionID && $0.experience == .terminal
        }) else { return }
        if session.state == .cancelled, state != .running { return }
        updateSession(sessionID) { $0.state = state }
        try? await persistIndexSession(sessionID)
    }

    @discardableResult
    func refreshGitStatus(sessionID: UUID, host: HostProfile,
                          jumpHosts: [HostProfile] = []) async throws -> AgentGitStatus {
        await load()
        let session = try requireSession(sessionID, host: host)
        let result = try await runGit(
            arguments: ["status", "--short", "--branch", "--untracked-files=normal"],
            session: session, host: host, jumpHosts: jumpHosts
        )
        let status = AgentGitStatus(output: result.stdout, updatedAt: .now)
        gitStatuses[sessionID] = status
        return status
    }

    func gitDiff(sessionID: UUID, host: HostProfile,
                 jumpHosts: [HostProfile] = []) async throws -> String {
        await load()
        let session = try requireSession(sessionID, host: host)
        let script = """
        set -e
        printf '%s\\n' '--- Unstaged changes ---'
        git --no-pager diff --no-ext-diff --
        printf '%s\\n' '--- Staged changes ---'
        git --no-pager diff --cached --no-ext-diff --
        """
        let runner = OpenSSHRemoteCommandRunner(host: host, jumpHosts: jumpHosts)
        let result = try await runner.run(
            .init(executable: "/bin/sh", arguments: ["-lc", script]),
            workingDirectory: session.configuration.workingDirectory
        )
        guard result.status == 0 else {
            throw RemoteAgentRuntimeError.remoteCommandFailed(
                status: result.status,
                message: String(result.stderr.prefix(2_048))
            )
        }
        _ = try? await refreshGitStatus(sessionID: sessionID, host: host, jumpHosts: jumpHosts)
        return result.stdout
    }

    @discardableResult
    func probe(backend: AgentBackendKind, host: HostProfile,
               jumpHosts: [HostProfile] = [], force: Bool = false) async throws -> AgentDriverInfo {
        await load()
        let key = ProbeCacheKey(backend: backend, host: host, jumpHosts: jumpHosts)
        let clock = ContinuousClock()
        if !force, let cached = probeCache[key], cached.expiresAt > clock.now {
            return cached.info
        }
        let driver = try driverFactory.makeDriver(backend: backend, host: host, jumpHosts: jumpHosts)
        let info = try await driver.probe()
        probeCache = probeCache.filter { $0.key.host.id != host.id || $0.key.backend != backend }
        probeCache[key] = ProbeCacheEntry(
            info: info,
            expiresAt: clock.now.advanced(by: .seconds(300))
        )
        var hostCapabilities = capabilities[host.id] ?? []
        hostCapabilities.removeAll { $0.backend == info.backend }
        hostCapabilities.append(info)
        capabilities[host.id] = hostCapabilities
        let matchingSessionIDs = sessions.filter {
            $0.hostID == host.id && $0.backend == backend
        }.map(\.id)
        for id in matchingSessionIDs {
            updateSession(id) { $0.driverInfo = info }
            try? await persistIndexSession(id)
        }
        return info
    }

    @discardableResult
    func start(configuration: AgentLaunchConfiguration, workspaceID: UUID,
               host: HostProfile, jumpHosts: [HostProfile] = [],
               prompt: String) async throws -> UUID {
        await load()
        if configuration.sandboxPolicy != .readOnly,
           sessions.contains(where: {
               $0.hostID == host.id
                   && $0.configuration.workingDirectory == configuration.workingDirectory
                   && $0.configuration.sandboxPolicy != .readOnly
                   && holdsWritableLease($0)
           }) {
            throw RemoteAgentRuntimeError.capabilityUnavailable(
                "more than one writable agent for the same host and working directory"
            )
        }
        if configuration.backend == .claudeCode, configuration.sandboxPolicy != .readOnly {
            throw RemoteAgentRuntimeError.capabilityUnavailable(
                "structured Claude Code write access; open a visible terminal instead"
            )
        }
        let driver = try driverFactory.makeDriver(backend: configuration.backend,
                                                  host: host, jumpHosts: jumpHosts)
        let info = try await driver.probe()
        guard info.executableURL.path.hasPrefix("/") else {
            throw RemoteAgentRuntimeError.capabilityUnavailable("an absolute remote executable path")
        }
        var hostCapabilities = capabilities[host.id] ?? []
        hostCapabilities.removeAll { $0.backend == info.backend }
        hostCapabilities.append(info); capabilities[host.id] = hostCapabilities
        var session = AgentSession(workspaceID: workspaceID, hostID: host.id,
                                   driverInfo: info,
                                   configuration: configuration, state: .starting)
        let turn = AgentTurn(prompt: prompt, state: .running)
        session.turns = [turn]
        upsertInMemory(session)
        selectedSessionID = session.id
        let startToken = UUID()
        startingSessionTokens[session.id] = startToken
        drivers[session.id] = driver
        driverSessions[session.id] = .init(id: session.id, hostID: session.hostID)
        defer {
            if startingSessionTokens[session.id] == startToken {
                startingSessionTokens[session.id] = nil
            }
        }
        var launchedDriverSession: AgentDriverSession?
        do {
            try await persistIndex(session)
            guard startingSessionTokens[session.id] == startToken,
                  sessions.first(where: { $0.id == session.id })?.state == .starting else {
                throw RemoteAgentRuntimeError.processNotRunning
            }
            let driverSession = try await driver.start(session: session)
            launchedDriverSession = driverSession
            guard startingSessionTokens[session.id] == startToken,
                  sessions.first(where: { $0.id == session.id })?.state == .starting else {
                await driver.close(driverSession, force: true)
                launchedDriverSession = nil
                throw RemoteAgentRuntimeError.processNotRunning
            }
            drivers[session.id] = driver
            driverSessions[session.id] = driverSession
            updateSession(session.id) {
                $0.externalSessionID = driverSession.externalSessionID
                $0.state = .running
            }
            try await persistIndexSession(session.id)
            guard startingSessionTokens[session.id] == startToken,
                  sessions.first(where: { $0.id == session.id })?.state == .running else {
                await driver.close(driverSession, force: true)
                launchedDriverSession = nil
                throw RemoteAgentRuntimeError.processNotRunning
            }
            consumeEvents(driver: driver, driverSession: driverSession, sessionID: session.id)
            return session.id
        } catch {
            if let launchedDriverSession {
                await driver.close(launchedDriverSession, force: true)
            }
            let ownsStart = startingSessionTokens[session.id] == startToken
            if ownsStart {
                drivers[session.id] = nil
                driverSessions[session.id] = nil
                let state = sessions.first(where: { $0.id == session.id })?.state
                if state != .cancelled, state != .interrupted {
                    updateSession(session.id) { $0.state = .failed }
                    try? await appendSynthetic(
                        .failed(error.localizedDescription),
                        sessionID: session.id,
                        turnID: turn.id
                    )
                }
            }
            throw error
        }
    }

    func send(_ input: AgentInput, to sessionID: UUID) async throws {
        guard let driver = drivers[sessionID], let driverSession = driverSessions[sessionID] else {
            throw RemoteAgentRuntimeError.processNotRunning
        }
        let previousState = sessions.first(where: { $0.id == sessionID })?.state
        var appendedTurnID: UUID?
        if case .prompt(let prompt) = input {
            guard previousState == .idle else {
                if let previousState, Self.isActive(previousState) {
                    throw RemoteAgentRuntimeError.turnAlreadyRunning
                }
                throw RemoteAgentRuntimeError.processNotRunning
            }
            guard pendingPromptSendTokens[sessionID] == nil else {
                throw RemoteAgentRuntimeError.turnAlreadyRunning
            }
            let sendToken = UUID()
            pendingPromptSendTokens[sessionID] = sendToken
            defer {
                if pendingPromptSendTokens[sessionID] == sendToken {
                    pendingPromptSendTokens[sessionID] = nil
                }
            }
            await flushPendingDelta(sessionID)
            guard pendingPromptSendTokens[sessionID] == sendToken,
                  sessions.first(where: { $0.id == sessionID })?.state == .idle else {
                throw RemoteAgentRuntimeError.processNotRunning
            }
            let turn = AgentTurn(prompt: prompt, state: .running)
            appendedTurnID = turn.id
            updateSession(sessionID) {
                $0.turns.append(turn)
                $0.state = .running
            }
            do {
                try await persistIndexSession(sessionID)
            } catch {
                let stillOwnsSend = pendingPromptSendTokens[sessionID] == sendToken
                updateSession(sessionID) { session in
                    if stillOwnsSend, session.state == .running {
                        session.turns.removeAll { $0.id == turn.id }
                        if let previousState { session.state = previousState }
                    } else if let index = session.turns.firstIndex(where: { $0.id == turn.id }),
                              session.turns[index].state == .running {
                        session.turns[index].state = .cancelled
                        session.turns[index].completedAt = .now
                    }
                }
                throw error
            }
            guard pendingPromptSendTokens[sessionID] == sendToken,
                  sessions.first(where: { $0.id == sessionID })?.state == .running else {
                updateSession(sessionID) { session in
                    guard let index = session.turns.firstIndex(where: { $0.id == turn.id }),
                          session.turns[index].state == .running else { return }
                    session.turns[index].state = .cancelled
                    session.turns[index].completedAt = .now
                }
                try? await persistIndexSession(sessionID)
                throw RemoteAgentRuntimeError.processNotRunning
            }
        }
        do {
            try await driver.send(input, to: driverSession)
        } catch {
            if let appendedTurnID {
                if error as? RemoteAgentRuntimeError == .turnAlreadyRunning {
                    updateSession(sessionID) {
                        $0.turns.removeAll { $0.id == appendedTurnID }
                        if let previousState { $0.state = previousState }
                    }
                    try? await persistIndexSession(sessionID)
                } else {
                    try? await appendSynthetic(
                        .failed(error.localizedDescription),
                        sessionID: sessionID,
                        turnID: appendedTurnID
                    )
                }
            }
            throw error
        }
    }

    func respondApproval(sessionID: UUID, requestID: UUID,
                         decision: AgentApprovalDecision) async throws {
        try await send(.approval(requestID: requestID, decision: decision), to: sessionID)
        try await appendSynthetic(.approvalResolved(requestID: requestID, decision: decision),
                                  sessionID: sessionID,
                                  turnID: sessions.first(where: { $0.id == sessionID })?.turns.last?.id)
    }

    func interrupt(_ sessionID: UUID) async {
        pendingPromptSendTokens[sessionID] = nil
        let interruptedStart = startingSessionTokens.removeValue(forKey: sessionID) != nil
        let driver = drivers[sessionID]
        let driverSession = driverSessions[sessionID]
        if interruptedStart {
            drivers[sessionID] = nil
            driverSessions[sessionID] = nil
        }
        await flushPendingDelta(sessionID)
        updateSession(sessionID) { $0.state = .cancelling }
        if let driver, let driverSession {
            if let interrupting = driver as? any RemoteAgentInterrupting {
                await interrupting.interrupt(driverSession)
            } else {
                try? await driver.send(.cancel, to: driverSession)
            }
        }
        updateSession(sessionID) { $0.state = .interrupted }
        try? await persistIndexSession(sessionID)
    }

    func stop(_ sessionID: UUID) async {
        pendingPromptSendTokens[sessionID] = nil
        startingSessionTokens[sessionID] = nil
        if let driver = drivers[sessionID] as? any RemoteAgentInterrupting,
           let driverSession = driverSessions[sessionID] {
            await driver.interrupt(driverSession)
        }
        await close(sessionID, force: false)
    }

    func resume(_ sessionID: UUID, host: HostProfile,
                jumpHosts: [HostProfile] = []) async throws {
        await load()
        guard let session = sessions.first(where: { $0.id == sessionID }) else {
            throw RemoteAgentRuntimeError.processNotRunning
        }
        pendingPromptSendTokens[sessionID] = nil
        startingSessionTokens[sessionID] = nil
        await flushPendingDelta(sessionID)
        eventTasks[sessionID]?.cancel(); eventTasks[sessionID] = nil
        if let existingDriver = drivers.removeValue(forKey: sessionID),
           let existingSession = driverSessions.removeValue(forKey: sessionID) {
            await existingDriver.close(existingSession, force: true)
        }
        let driver = try driverFactory.makeDriver(backend: session.backend, host: host,
                                                  jumpHosts: jumpHosts)
        updateSession(sessionID) { $0.state = .starting }
        let resumeToken = UUID()
        startingSessionTokens[sessionID] = resumeToken
        drivers[sessionID] = driver
        driverSessions[sessionID] = .init(id: sessionID, hostID: session.hostID)
        defer {
            if startingSessionTokens[sessionID] == resumeToken {
                startingSessionTokens[sessionID] = nil
            }
        }
        var launchedDriverSession: AgentDriverSession?
        do {
            let info = try await driver.probe()
            guard startingSessionTokens[sessionID] == resumeToken,
                  sessions.first(where: { $0.id == sessionID })?.state == .starting else {
                throw RemoteAgentRuntimeError.processNotRunning
            }
            var hostCapabilities = capabilities[host.id] ?? []
            hostCapabilities.removeAll { $0.backend == info.backend }
            hostCapabilities.append(info)
            capabilities[host.id] = hostCapabilities
            updateSession(sessionID) { $0.driverInfo = info }
            let driverSession = try await driver.resume(session: session)
            launchedDriverSession = driverSession
            guard startingSessionTokens[sessionID] == resumeToken,
                  sessions.first(where: { $0.id == sessionID })?.state == .starting else {
                await driver.close(driverSession, force: true)
                launchedDriverSession = nil
                throw RemoteAgentRuntimeError.processNotRunning
            }
            drivers[sessionID] = driver; driverSessions[sessionID] = driverSession
            updateSession(sessionID) {
                $0.externalSessionID = driverSession.externalSessionID
                // Reconnecting establishes transport/session state only. No
                // prompt is replayed, so the composer should be ready for a
                // deliberate new turn.
                $0.state = .idle
            }
            try await persistIndexSession(sessionID)
            guard startingSessionTokens[sessionID] == resumeToken,
                  sessions.first(where: { $0.id == sessionID })?.state == .idle else {
                await driver.close(driverSession, force: true)
                launchedDriverSession = nil
                throw RemoteAgentRuntimeError.processNotRunning
            }
            consumeEvents(driver: driver, driverSession: driverSession, sessionID: sessionID)
            selectedSessionID = sessionID
        } catch {
            if let launchedDriverSession {
                await driver.close(launchedDriverSession, force: true)
            }
            let ownsResume = startingSessionTokens[sessionID] == resumeToken
            if ownsResume {
                drivers[sessionID] = nil
                driverSessions[sessionID] = nil
                let state = sessions.first(where: { $0.id == sessionID })?.state
                if state != .cancelled, state != .interrupted {
                    updateSession(sessionID) { $0.state = .failed }
                    try? await appendSynthetic(
                        .failed(error.localizedDescription),
                        sessionID: sessionID,
                        turnID: session.turns.last?.id
                    )
                }
            }
            throw error
        }
    }

    func close(_ sessionID: UUID, force: Bool = false) async {
        pendingPromptSendTokens[sessionID] = nil
        startingSessionTokens[sessionID] = nil
        await flushPendingDelta(sessionID)
        eventTasks[sessionID]?.cancel(); eventTasks[sessionID] = nil
        if let driver = drivers.removeValue(forKey: sessionID),
           let driverSession = driverSessions.removeValue(forKey: sessionID) {
            await driver.close(driverSession, force: force)
        }
        updateSession(sessionID) { $0.state = .cancelled }
        try? await persistIndexSession(sessionID)
    }

    func shutdown() async {
        pendingPromptSendTokens.removeAll()
        startingSessionTokens.removeAll()
        let identifiers = Array(drivers.keys)
        for id in identifiers {
            await flushPendingDelta(id)
            eventTasks[id]?.cancel(); eventTasks[id] = nil
            if let driver = drivers.removeValue(forKey: id),
               let driverSession = driverSessions.removeValue(forKey: id) {
                await driver.close(driverSession, force: true)
            }
            updateSession(id) { $0.state = .interrupted }
            try? await persistIndexSession(id)
        }
        for id in Array(pendingDeltas.keys) { await flushPendingDelta(id) }
        for id in Array(pendingPersistenceEvents.keys) { await flushEventPersistence(id) }
        eventPersistenceTasks.values.forEach { $0.cancel() }
        eventPersistenceTasks.removeAll()
        eventTasks.values.forEach { $0.cancel() }
        eventTasks.removeAll()
        let pendingPersistence = Array(indexPersistenceTasks.keys)
        indexPersistenceTasks.values.forEach { $0.cancel() }
        indexPersistenceTasks.removeAll()
        for id in pendingPersistence { try? await persistIndexSession(id) }
    }

    func remove(_ sessionID: UUID) async {
        await close(sessionID, force: true)
        deltaFlushTasks.removeValue(forKey: sessionID)?.cancel()
        eventPersistenceTasks.removeValue(forKey: sessionID)?.cancel()
        pendingPersistenceEvents[sessionID] = nil
        indexPersistenceTasks.removeValue(forKey: sessionID)?.cancel()
        pendingDeltas[sessionID] = nil
        sessions.removeAll { $0.id == sessionID }
        eventLogs[sessionID] = nil
        _ = try? await store.delete(sessionID)
        if selectedSessionID == sessionID { selectedSessionID = sessions.last?.id }
    }

    func setArchived(_ archived: Bool, sessionID: UUID) async {
        await load()
        guard sessions.contains(where: { $0.id == sessionID }) else { return }
        updateSession(sessionID) { $0.isArchived = archived }
        try? await persistIndexSession(sessionID)
    }

    func terminalLaunch(for sessionID: UUID) -> RemoteAgentLaunch? {
        guard let session = sessions.first(where: { $0.id == sessionID }) else { return nil }
        if var persisted = session.terminalLaunch {
            persisted.agentSessionID = session.id
            return persisted
        }
        guard let hostID = session.hostID,
              let executable = capabilities[hostID]?.first(where: { $0.backend == session.backend })?
                .executableURL.path,
              executable.hasPrefix("/") else { return nil }
        let command: RemoteAgentCommand
        switch session.backend {
        case .codexCLI:
            guard let value = try? CodexRemoteAgentDriver.terminalCommand(
                configuration: session.configuration,
                externalSessionID: session.externalSessionID,
                initialPrompt: nil,
                executablePath: executable
            ) else { return nil }
            command = value
        case .claudeCode:
            guard let value = try? ClaudeRemoteAgentDriver.terminalCommand(
                configuration: session.configuration,
                externalSessionID: session.externalSessionID,
                initialPrompt: nil,
                executablePath: executable
            ) else { return nil }
            command = value
        case .custom:
            return nil
        }
        return RemoteAgentLaunch(agentSessionID: session.id,
                                 backend: session.backend, command: command,
                                 workingDirectory: session.configuration.workingDirectory,
                                 persistence: .tmux(TmuxSessionIdentity(id: session.id)),
                                 restoreBehavior: .ask)
    }

    private func requireSession(_ sessionID: UUID, host: HostProfile) throws -> AgentSession {
        guard let session = sessions.first(where: { $0.id == sessionID }),
              session.hostID == host.id else {
            throw RemoteAgentRuntimeError.processNotRunning
        }
        return session
    }

    private func runGit(arguments: [String], session: AgentSession,
                        host: HostProfile,
                        jumpHosts: [HostProfile]) async throws -> RemoteAgentCommandResult {
        // The shell snippet is static. All arguments and cwd continue through
        // the structured command builder, so repository names cannot become
        // executable shell syntax.
        let runner = OpenSSHRemoteCommandRunner(host: host, jumpHosts: jumpHosts)
        let command = RemoteAgentCommand(
            executable: "/bin/sh",
            arguments: ["-lc", "exec git \"$@\"", "sunshell-git"] + arguments
        )
        let result = try await runner.run(
            command, workingDirectory: session.configuration.workingDirectory
        )
        guard result.status == 0 else {
            throw RemoteAgentRuntimeError.remoteCommandFailed(
                status: result.status,
                message: String(result.stderr.prefix(2_048))
            )
        }
        return result
    }

    private func consumeEvents(driver: any AgentDriver, driverSession: AgentDriverSession,
                               sessionID: UUID) {
        eventTasks[sessionID]?.cancel()
        eventTasks[sessionID] = Task { [weak self] in
            do {
                let stream = await driver.events(for: driverSession)
                for try await event in stream {
                    guard !Task.isCancelled else { return }
                    await self?.receive(event)
                }
            } catch {
                guard !Task.isCancelled else { return }
                await self?.driverFailed(error, sessionID: sessionID)
            }
        }
    }

    private func receive(_ event: AgentEvent) async {
        switch event.kind {
        case .assistantTextDelta(let text):
            await enqueueDelta(event, kind: .assistant, text: text)
        case .reasoningDelta(let text):
            await enqueueDelta(event, kind: .reasoning, text: text)
        default:
            await flushPendingDelta(event.sessionID)
            await commit(event, immediateIndex: Self.requiresImmediateIndexFlush(event.kind))
        }
    }

    private func enqueueDelta(_ event: AgentEvent, kind: PendingDeltaKind, text: String) async {
        guard !text.isEmpty else { return }
        if var pending = pendingDeltas[event.sessionID],
           pending.kind == kind, pending.event.turnID == event.turnID {
            pending.text += text
            pendingDeltas[event.sessionID] = pending
        } else {
            await flushPendingDelta(event.sessionID)
            pendingDeltas[event.sessionID] = PendingDelta(event: event, kind: kind, text: text)
        }
        guard deltaFlushTasks[event.sessionID] == nil else { return }
        deltaFlushTasks[event.sessionID] = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(100))
            guard !Task.isCancelled else { return }
            await self?.flushPendingDelta(event.sessionID)
        }
    }

    private func flushPendingDelta(_ sessionID: UUID) async {
        deltaFlushTasks.removeValue(forKey: sessionID)?.cancel()
        guard let pending = pendingDeltas.removeValue(forKey: sessionID) else { return }
        var event = pending.event
        switch pending.kind {
        case .assistant: event.kind = .assistantTextDelta(pending.text)
        case .reasoning: event.kind = .reasoningDelta(pending.text)
        }
        await commit(event, immediateIndex: false)
    }

    private func commit(_ event: AgentEvent, immediateIndex: Bool) async {
        var normalized = event
        normalized.sequence = nextSequence(for: event.sessionID)
        if let session = sessions.first(where: { $0.id == event.sessionID }),
           let lastTurnID = session.turns.last?.id,
           normalized.turnID == nil
               || !session.turns.contains(where: { $0.id == normalized.turnID }) {
            normalized.turnID = lastTurnID
        }
        eventLogs[event.sessionID, default: []].append(normalized)
        if let events = eventLogs[event.sessionID],
           events.count > Self.maximumInMemoryEventsPerSession {
            eventLogs[event.sessionID] = Array(events.suffix(Self.maximumInMemoryEventsPerSession))
        }
        onEvent?(normalized)
        if case .sessionMetadata(let externalSessionID) = normalized.kind,
           var driverSession = driverSessions[event.sessionID] {
            driverSession.externalSessionID = externalSessionID
            driverSessions[event.sessionID] = driverSession
        }
        updateSession(event.sessionID) { session in
            let targetTurnID = normalized.turnID ?? session.turns.last?.id
            if let index = session.turns.firstIndex(where: { $0.id == targetTurnID })
                ?? session.turns.indices.last {
                apply(normalized.kind, to: &session.turns[index])
            }
            apply(normalized.kind, to: &session)
        }
        await enqueueEventPersistence(
            normalized,
            immediate: Self.requiresImmediateEventFlush(normalized.kind)
        )
        await scheduleIndexPersistence(event.sessionID, immediate: immediateIndex)
    }

    private func enqueueEventPersistence(_ event: AgentEvent, immediate: Bool) async {
        pendingPersistenceEvents[event.sessionID, default: []].append(event)
        if immediate || pendingPersistenceEvents[event.sessionID, default: []].count >= 64 {
            await flushEventPersistence(event.sessionID)
            return
        }
        guard eventPersistenceTasks[event.sessionID] == nil else { return }
        eventPersistenceTasks[event.sessionID] = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            await self?.flushEventPersistence(event.sessionID)
        }
    }

    private func flushEventPersistence(_ sessionID: UUID) async {
        eventPersistenceTasks.removeValue(forKey: sessionID)?.cancel()
        guard let events = pendingPersistenceEvents.removeValue(forKey: sessionID),
              !events.isEmpty else { return }
        do {
            try await store.appendEvents(events)
        } catch {
            lastError = error.localizedDescription
        }
    }

    private func driverFailed(_ error: Error, sessionID: UUID) async {
        await flushPendingDelta(sessionID)
        updateSession(sessionID) { $0.state = .failed }
        try? await appendSynthetic(.failed(error.localizedDescription), sessionID: sessionID,
                                   turnID: sessions.first(where: { $0.id == sessionID })?.turns.last?.id)
    }

    private func appendSynthetic(_ kind: AgentEventKind, sessionID: UUID,
                                 turnID: UUID?) async throws {
        let event = AgentEvent(sessionID: sessionID, turnID: turnID,
                               sequence: nextSequence(for: sessionID), kind: kind)
        await receive(event)
    }

    private func nextSequence(for sessionID: UUID) -> Int {
        (eventLogs[sessionID]?.last?.sequence ?? -1) + 1
    }

    private func apply(_ kind: AgentEventKind, to session: inout AgentSession) {
        if case .sessionMetadata(let externalSessionID) = kind {
            session.externalSessionID = externalSessionID
        }
        session.state = AgentEventStateReducer.sessionState(
            after: kind,
            current: session.state,
            hasResumableSession: session.externalSessionID != nil
        )
        session.updatedAt = .now
    }

    private func apply(_ kind: AgentEventKind, to turn: inout AgentTurn) {
        turn.state = AgentEventStateReducer.turnState(after: kind, current: turn.state)
        switch kind {
        case .turnCompleted:
            if turn.state == .completed { turn.completedAt = .now }
        case .failed:
            if turn.state == .failed { turn.completedAt = .now }
        default:
            break
        }
    }

    private func upsertInMemory(_ session: AgentSession) {
        if let index = sessions.firstIndex(where: { $0.id == session.id }) { sessions[index] = session }
        else { sessions.append(session) }
    }

    private func updateSession(_ id: UUID, update: (inout AgentSession) -> Void) {
        guard let index = sessions.firstIndex(where: { $0.id == id }) else { return }
        let priorState = sessions[index].state
        update(&sessions[index]); sessions[index].updatedAt = .now
        if sessions[index].state != priorState { onSessionStateChanged?(id, sessions[index].state) }
    }

    private func scheduleIndexPersistence(_ id: UUID, immediate: Bool) async {
        indexPersistenceTasks.removeValue(forKey: id)?.cancel()
        if immediate {
            try? await persistIndexSession(id)
            return
        }
        indexPersistenceTasks[id] = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            await self?.flushScheduledIndexPersistence(id)
        }
    }

    private func flushScheduledIndexPersistence(_ id: UUID) async {
        indexPersistenceTasks[id] = nil
        try? await persistIndexSession(id)
    }

    private func persistIndex(_ source: AgentSession) async throws {
        var session = source
        for index in session.turns.indices { session.turns[index].events.removeAll() }
        _ = try await store.upsert(session)
    }

    private func persistIndexSession(_ id: UUID) async throws {
        guard let session = sessions.first(where: { $0.id == id }) else { return }
        try await persistIndex(session)
    }

    private static func requiresImmediateIndexFlush(_ kind: AgentEventKind) -> Bool {
        switch kind {
        case .sessionMetadata, .approvalRequested, .approvalResolved, .userInputRequested, .turnCompleted, .failed:
            true
        default:
            false
        }
    }

    private static func requiresImmediateEventFlush(_ kind: AgentEventKind) -> Bool {
        switch kind {
        case .assistantTextDelta, .reasoningDelta, .toolOutput, .commandOutput:
            false
        case .sessionMetadata, .toolStarted, .toolFinished, .commandStarted,
             .commandFinished, .fileChanged, .approvalRequested, .approvalResolved,
             .userInputRequested, .usage, .turnCompleted, .failed:
            true
        }
    }

    private static func isActive(_ state: AgentSessionState) -> Bool {
        switch state {
        case .starting, .running, .awaitingApproval, .awaitingUserInput, .cancelling: true
        case .idle, .completed, .cancelled, .failed, .interrupted: false
        }
    }

    private func holdsWritableLease(_ session: AgentSession) -> Bool {
        if Self.isActive(session.state) || drivers[session.id] != nil { return true }
        guard session.experience == .terminal, session.state == .idle,
              let launch = session.terminalLaunch,
              case .tmux = launch.persistence else { return false }
        return true
    }
}
protocol RemoteAgentInterrupting: Sendable {
    func interrupt(_ session: AgentDriverSession) async
}

// MARK: - OpenSSH remote process execution

enum RemoteAgentShellCommandBuilder {
    struct PreparedCommand: Sendable, Equatable {
        var remoteCommand: String
        var bootstrapInput: Data
        var redactionSecrets: [String]
    }

    private static let literalEnvironmentNames: Set<String> = [
        "TERM", "COLORTERM", "NO_COLOR", "CLICOLOR", "CLICOLOR_FORCE", "LANG",
        "ANTHROPIC_BASE_URL", "ANTHROPIC_MODEL",
        "OPENAI_BASE_URL"
    ]
    private static let secretEnvironmentNames: Set<String> = [
        "ANTHROPIC_AUTH_TOKEN", "SUNSHELL_CODEX_API_KEY"
    ]

    static func make(command: RemoteAgentCommand, workingDirectory: String?) throws -> String {
        try prepare(
            command: command,
            workingDirectory: workingDirectory,
            secretStoreResolver: nil
        ).remoteCommand
    }

    static func prepare(
        command: RemoteAgentCommand,
        workingDirectory: String?,
        secretStoreResolver: CredentialStoreResolver?
    ) throws -> PreparedCommand {
        let executable = command.executable.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !executable.isEmpty, !executable.contains("\0") else {
            throw RemoteAgentRuntimeError.invalidRemoteCommand("empty executable")
        }
        for argument in command.arguments where argument.contains("\0") {
            throw RemoteAgentRuntimeError.invalidRemoteCommand("an argument contains NUL")
        }
        var words: [String] = []
        var bootstrapInput = Data()
        var redactionSecrets: [String] = []
        var secretNames: [String] = []
        let literalValues = command.environment.compactMapValues { value -> String? in
            guard case .literal(let literal) = value else { return nil }
            return literal
        }
        if !literalValues.isEmpty {
            words.append("env")
            for name in command.environment.keys.sorted() {
                guard let value = command.environment[name] else { continue }
                guard isAllowedEnvironmentName(name) else {
                    throw RemoteAgentRuntimeError.invalidRemoteCommand("invalid environment name \(name)")
                }
                switch value {
                case .literal(let literal):
                    guard !secretEnvironmentNames.contains(name) else {
                        throw RemoteAgentRuntimeError.invalidRemoteCommand(
                            "\(name) must use a secret reference"
                        )
                    }
                    guard !literal.contains("\0") else {
                        throw RemoteAgentRuntimeError.invalidRemoteCommand(
                            "environment value \(name) contains NUL"
                        )
                    }
                    words.append("\(name)=\(literal)")
                case .secretReference:
                    continue
                }
            }
        }
        words.append(executable); words.append(contentsOf: command.arguments)
        var invocation = words.map(ShellQuoting.singleQuote).joined(separator: " ")
        for name in command.environment.keys.sorted() {
            guard let value = command.environment[name],
                  case .secretReference(let reference) = value else { continue }
            guard secretEnvironmentNames.contains(name) else {
                throw RemoteAgentRuntimeError.secretEnvironmentUnsupported(name)
            }
            guard let secretStoreResolver else {
                throw RemoteAgentRuntimeError.secretEnvironmentUnsupported(name)
            }
            guard let data = try secretStoreResolver(reference.storage).read(id: reference.id) else {
                throw TaskShellError.missingSecret
            }
            guard !data.isEmpty, data.count <= 16 * 1_024,
                  !data.contains(0), !data.contains(0x0A), !data.contains(0x0D),
                  let secret = String(data: data, encoding: .utf8) else {
                throw RemoteAgentRuntimeError.invalidRemoteCommand(
                    "secret environment value \(name) is invalid"
                )
            }
            bootstrapInput.append(data)
            bootstrapInput.append(0x0A)
            redactionSecrets.append(secret)
            secretNames.append(name)
        }
        if !secretNames.isEmpty {
            var script = ["set +x", "umask 077"]
            for name in secretNames {
                script.append("IFS= read -r \(name) || exit 78")
                if name == "SUNSHELL_CODEX_API_KEY" {
                    script.append("OPENAI_API_KEY=\"$SUNSHELL_CODEX_API_KEY\"")
                    script.append("export OPENAI_API_KEY")
                    script.append("unset SUNSHELL_CODEX_API_KEY")
                } else {
                    script.append("export \(name)")
                }
            }
            script.append("exec \(invocation)")
            invocation = "exec '/bin/sh' '-c' "
                + ShellQuoting.singleQuote(script.joined(separator: "; "))
        } else {
            invocation = "exec \(invocation)"
        }
        if let workingDirectory {
            guard !workingDirectory.contains("\0") else {
                throw RemoteAgentRuntimeError.invalidRemoteCommand("working directory contains NUL")
            }
            invocation = "cd -- \(shellPathExpression(workingDirectory)) && \(invocation)"
        }
        return PreparedCommand(
            remoteCommand: invocation,
            bootstrapInput: bootstrapInput,
            redactionSecrets: redactionSecrets
        )
    }

    private static func isAllowedEnvironmentName(_ value: String) -> Bool {
        guard let first = value.unicodeScalars.first,
              CharacterSet.letters.union(CharacterSet(charactersIn: "_")).contains(first) else { return false }
        let syntacticallyValid = value.unicodeScalars.dropFirst().allSatisfy {
            CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "_")).contains($0)
        }
        guard syntacticallyValid else { return false }
        return literalEnvironmentNames.contains(value)
            || secretEnvironmentNames.contains(value)
            || value.hasPrefix("LC_")
    }

    /// Single quotes intentionally do not expand `~`. Keep the only two home
    /// shorthand forms useful to callers while quoting the untrusted suffix.
    private static func shellPathExpression(_ value: String) -> String {
        if value == "~" { return "\"$HOME\"" }
        if value.hasPrefix("~/") {
            return "\"$HOME\"/" + ShellQuoting.singleQuote(String(value.dropFirst(2)))
        }
        return ShellQuoting.singleQuote(value)
    }
}

enum OpenSSHRemoteProcessInvocation {
    static func make(profile source: HostProfile, jumpHosts sourceJumps: [HostProfile],
                     command: RemoteAgentCommand, workingDirectory: String? = nil,
                     batchMode: Bool = true,
                     credentialStoreOverride: (any SecretStoring)? = nil,
                     agentSecretStoreResolver: @escaping CredentialStoreResolver = {
                         credentialStore(for: $0)
                     },
                     askPassHelperPath: String? = nil,
                     promptResponder: (any AskPassPromptResponding)? = nil) throws -> RemoteProcessSpecification {
        let preparedCommand = try RemoteAgentShellCommandBuilder.prepare(
            command: command,
            workingDirectory: workingDirectory,
            secretStoreResolver: agentSecretStoreResolver
        )
        let invocation = try OpenSSHInvocation.makeRemoteCommand(
            profile: source,
            jumpHosts: sourceJumps,
            command: preparedCommand.remoteCommand,
            allocateTTY: false
        )
        var arguments = invocation.arguments
        var reliability = ["-o", "ServerAliveCountMax=3"]
        let usesSavedCredential = source.authentication.secretID != nil
        reliability += [
            "-o", "NumberOfPasswordPrompts=\(promptResponder != nil && usesSavedCredential ? 2 : 1)"
        ]
        if batchMode {
            reliability += [
                "-o", promptResponder != nil || usesSavedCredential
                    ? "BatchMode=no" : "BatchMode=yes"
            ]
        }
        reliability += authenticationArguments(for: source)
        arguments.insert(contentsOf: reliability, at: 0)
        var environment = safeLocalSSHEnvironment()
        environment.merge(invocation.environment) { _, new in new }
        var broker: AskPassBroker?
        if promptResponder != nil || source.authentication.secretID != nil {
            let value = AskPassBroker(
                secretID: promptResponder == nil ? source.authentication.secretID : nil,
                secretStore: credentialStoreOverride
                    ?? credentialStore(for: source.authentication.secretStorage),
                promptResponder: promptResponder
            )
            let channel = try value.start(
                timeout: TimeInterval(source.connectionTimeoutSeconds + 15)
            )
            channel.prepareOpenSSH(arguments: &arguments)
            environment.merge(channel.variables(
                helperPath: askPassHelperPath ?? defaultAskPassHelperPath()
            )) { _, new in new }
            broker = value
        }
        return RemoteProcessSpecification(
            executableURL: URL(fileURLWithPath: "/usr/bin/ssh"),
            arguments: arguments,
            environment: environment,
            askPassBroker: broker,
            bootstrapInput: preparedCommand.bootstrapInput,
            redactionSecrets: preparedCommand.redactionSecrets
        )
    }

    private static func authenticationArguments(for profile: HostProfile) -> [String] {
        guard case .manual = profile.openSSHSource else { return [] }
        switch profile.authentication.kind {
        case .password:
            return [
                "-o", "PreferredAuthentications=keyboard-interactive,password",
                "-o", "PubkeyAuthentication=no"
            ]
        case .privateKey:
            return [
                "-o", "PreferredAuthentications=publickey",
                "-o", "IdentitiesOnly=yes"
            ]
        case .agent:
            return []
        }
    }

    /// The structured agent path never inherits provider API keys from the app.
    /// SSH config, locale and SSH_AUTH_SOCK keep working through this allowlist.
    static func safeLocalSSHEnvironment(
        inherited: [String: String] = ProcessInfo.processInfo.environment
    ) -> [String: String] {
        let exact = Set(["HOME", "USER", "LOGNAME", "PATH", "TMPDIR", "LANG", "SHELL", "SSH_AUTH_SOCK"])
        var result = inherited.filter { exact.contains($0.key) || $0.key.hasPrefix("LC_") }
        if result["PATH"] == nil { result["PATH"] = "/usr/bin:/bin:/usr/sbin:/sbin" }
        return result
    }

    private static func defaultAskPassHelperPath() -> String {
        let bundled = Bundle.main.bundleURL
            .appending(path: "Contents/Helpers/SunShellAskPass").path
        if FileManager.default.isExecutableFile(atPath: bundled) { return bundled }
        return Bundle.main.executableURL?.deletingLastPathComponent()
            .appending(path: "SunShellAskPass").path ?? bundled
    }
}

protocol RemoteAgentProcessSpecificationBuilding: Sendable {
    func make(command: RemoteAgentCommand,
              workingDirectory: String?) throws -> RemoteProcessSpecification
}

struct OpenSSHRemoteProcessSpecificationBuilder: RemoteAgentProcessSpecificationBuilding {
    let host: HostProfile
    let jumpHosts: [HostProfile]
    var credentialProvider: (any SSHCredentialProviding)? = nil
    var hostKeyApprovalHandler: (any HostKeyApprovalHandling)? = nil
    var agentSecretStoreResolver: CredentialStoreResolver = {
        credentialStore(for: $0)
    }

    func make(command: RemoteAgentCommand,
              workingDirectory: String?) throws -> RemoteProcessSpecification {
        let responder = makeAskPassResponder()
        return try OpenSSHRemoteProcessInvocation.make(
            profile: host, jumpHosts: jumpHosts, command: command,
            workingDirectory: workingDirectory,
            agentSecretStoreResolver: agentSecretStoreResolver,
            promptResponder: responder
        )
    }

    private func makeAskPassResponder() -> (any AskPassPromptResponding)? {
        guard let credentialProvider, let hostKeyApprovalHandler else { return nil }
        return OpenSSHAskPassResponder(
            target: host,
            jumpHosts: jumpHosts,
            credentialProvider: credentialProvider,
            hostKeyApprovalHandler: hostKeyApprovalHandler
        )
    }
}

struct RemoteAgentCommandResult: Sendable, Equatable {
    var status: Int32
    var stdout: String
    var stderr: String
}

protocol RemoteAgentCommandRunning: Sendable {
    func run(_ command: RemoteAgentCommand, workingDirectory: String?) async throws -> RemoteAgentCommandResult
}

struct OpenSSHRemoteCommandRunner: RemoteAgentCommandRunning {
    static let maximumOutputBytes = 4 * 1_024 * 1_024

    let host: HostProfile
    let jumpHosts: [HostProfile]
    var credentialProvider: (any SSHCredentialProviding)? = nil
    var hostKeyApprovalHandler: (any HostKeyApprovalHandling)? = nil

    func run(_ command: RemoteAgentCommand,
             workingDirectory: String? = nil) async throws -> RemoteAgentCommandResult {
        let responder: (any AskPassPromptResponding)?
        if let credentialProvider, let hostKeyApprovalHandler {
            responder = OpenSSHAskPassResponder(
                target: host,
                jumpHosts: jumpHosts,
                credentialProvider: credentialProvider,
                hostKeyApprovalHandler: hostKeyApprovalHandler
            )
        } else {
            responder = nil
        }
        let specification = try OpenSSHRemoteProcessInvocation.make(
            profile: host, jumpHosts: jumpHosts, command: command,
            workingDirectory: workingDirectory,
            promptResponder: responder
        )
        let supervisor = RemoteAgentProcessSupervisor(outputFormat: .lines, maximumLineBytes: 256 * 1_024)
        try await supervisor.start(specification)
        var stdout: [String] = []; var stderr: [String] = []; var status: Int32?
        var outputBytes = 0
        for try await event in supervisor.events {
            switch event {
            case .stdoutLine(let line):
                outputBytes += line.utf8.count + 1
                stdout.append(line)
            case .stderrLine(let line):
                outputBytes += line.utf8.count + 1
                stderr.append(line)
            case .terminated(let value, _): status = value
            case .json: break
            }
            if outputBytes > Self.maximumOutputBytes {
                await supervisor.stop(gracePeriod: .zero)
                throw RemoteAgentRuntimeError.outputTooLarge(limit: Self.maximumOutputBytes)
            }
        }
        return .init(status: status ?? -1, stdout: stdout.joined(separator: "\n"),
                     stderr: stderr.joined(separator: "\n"))
    }
}

private extension RemoteAgentCommand {
    func merging(environment additional: [String: AgentEnvironmentValue]) -> RemoteAgentCommand {
        var copy = self
        copy.environment.merge(additional) { _, new in new }
        return copy
    }
}

// MARK: - Codex structured driver

actor CodexRemoteAgentDriver: AgentDriver, RemoteAgentInterrupting {
    nonisolated let backend = AgentBackendKind.codexCLI
    private static let eventBufferLimit = 2_048

    private enum Mode { case appServer, exec }
    private enum AppServerStage { case initialize, thread, ready }
    private struct Running {
        var supervisor: RemoteAgentProcessSupervisor
        var stream: AsyncThrowingStream<AgentEvent, Error>
        var continuation: AsyncThrowingStream<AgentEvent, Error>.Continuation
        var pump: Task<Void, Never>?
        var mode: Mode
        var stage: AppServerStage?
        var isResume: Bool
        var configuration: AgentLaunchConfiguration
        var initialPrompt: String?
        var currentTurnID: UUID?
        var remoteTurnID: String?
        var externalSessionID: String?
        var startupFailure: String?
        var didTerminate = false
        var sawTurnCompletion = false
        var sawTurnFailure = false
        var appServerTurnActive = false
        var execTurnActive = false
        var processGeneration = 0
        var terminalFailure = false
        var wasInterrupted = false
        var sequence = 0
        var approvalIDs: [UUID: RemoteJSONValue] = [:]
    }

    private let runner: any RemoteAgentCommandRunning
    private let processSpecificationBuilder: any RemoteAgentProcessSpecificationBuilding
    private var driverInfo: AgentDriverInfo?
    private var preferredMode: Mode?
    private var supportsExec = false
    private var runs: [UUID: Running] = [:]
    private var cancelledSessionIDs: Set<UUID> = []

    init(host: HostProfile, jumpHosts: [HostProfile] = [],
         runner: (any RemoteAgentCommandRunning)? = nil,
         processSpecificationBuilder: (any RemoteAgentProcessSpecificationBuilding)? = nil) {
        self.runner = runner ?? OpenSSHRemoteCommandRunner(host: host, jumpHosts: jumpHosts)
        self.processSpecificationBuilder = processSpecificationBuilder
            ?? OpenSSHRemoteProcessSpecificationBuilder(host: host, jumpHosts: jumpHosts)
    }

    func probe() async throws -> AgentDriverInfo {
        if let driverInfo { return driverInfo }
        let result = try await runner.run(
            .init(executable: "/bin/sh", arguments: ["-lc", Self.capabilityProbeScript]),
            workingDirectory: nil
        )
        let fields = Self.probeFields(result.stdout)
        let path = fields["path"] ?? ""
        guard result.status == 0 else {
            if result.status == 127 {
                throw RemoteAgentRuntimeError.capabilityUnavailable("Codex CLI")
            }
            throw RemoteAgentRuntimeError.remoteCommandFailed(
                status: result.status,
                message: String(result.stderr.prefix(1_024))
            )
        }
        guard path.hasPrefix("/") else {
            throw RemoteAgentRuntimeError.capabilityUnavailable("Codex CLI")
        }
        let hasAppServer = fields["appServer"] == "1"
        supportsExec = fields["execJSON"] == "1"
        preferredMode = hasAppServer ? .appServer : (supportsExec ? .exec : nil)
        var capabilities: AgentCapabilities = []
        if hasAppServer {
            capabilities.formUnion([.appServer, .textStreaming, .reasoning, .toolEvents,
                                    .fileChanges, .usage, .approvals, .resume, .mcp])
        }
        if supportsExec {
            capabilities.formUnion([.execJSON, .textStreaming, .reasoning, .toolEvents,
                                    .fileChanges, .usage, .resume])
        }
        if fields["tmux"] == "1" { capabilities.insert(.tmux) }
        if fields["git"] == "1" { capabilities.insert(.git) }
        let version = fields["version"] ?? "unknown"
        let info = AgentDriverInfo(backend: backend, executableURL: URL(fileURLWithPath: path),
                                   version: version.isEmpty ? "unknown" : version,
                                   capabilities: capabilities)
        driverInfo = info
        return info
    }

    private static let capabilityProbeScript = """
    set +e
    agent_path=$(command -v codex 2>/dev/null) || exit 127
    case "$agent_path" in /*) ;; *) exit 127 ;; esac
    printf 'path=%s\n' "$agent_path"
    agent_version=$("$agent_path" --version 2>/dev/null | head -n 1)
    printf 'version=%s\n' "$agent_version"
    if "$agent_path" app-server --help >/dev/null 2>&1; then echo appServer=1; else echo appServer=0; fi
    if "$agent_path" exec --help 2>&1 | grep -q -- '--json'; then echo execJSON=1; else echo execJSON=0; fi
    if command -v tmux >/dev/null 2>&1; then echo tmux=1; else echo tmux=0; fi
    if command -v git >/dev/null 2>&1; then echo git=1; else echo git=0; fi
    """

    fileprivate static func probeFields(_ output: String) -> [String: String] {
        output.split(whereSeparator: \.isNewline).reduce(into: [:]) { result, substring in
            let line = String(substring)
            guard let separator = line.firstIndex(of: "=") else { return }
            result[String(line[..<separator])] = String(line[line.index(after: separator)...])
        }
    }

    func start(session: AgentSession) async throws -> AgentDriverSession {
        let prompt = session.turns.last?.prompt
        return try await launch(session: session, initialPrompt: prompt, isResume: false)
    }

    func resume(session: AgentSession) async throws -> AgentDriverSession {
        // Re-establish the protocol only. Never replay the prior prompt after a
        // disconnect: doing so could repeat commands or file modifications.
        try await launch(session: session, initialPrompt: nil, isResume: true)
    }

    func send(_ input: AgentInput, to session: AgentDriverSession) async throws {
        guard var run = runs[session.id] else { throw RemoteAgentRuntimeError.processNotRunning }
        switch input {
        case .prompt(let prompt):
            switch run.mode {
            case .appServer:
                guard !run.terminalFailure else {
                    throw RemoteAgentRuntimeError.processNotRunning
                }
                guard !run.appServerTurnActive else {
                    throw RemoteAgentRuntimeError.turnAlreadyRunning
                }
                guard let threadID = run.externalSessionID else {
                    throw RemoteAgentRuntimeError.capabilityUnavailable(
                        "a Codex app-server thread identifier"
                    )
                }
                let turnID = UUID()
                run.currentTurnID = turnID
                run.remoteTurnID = nil
                run.sawTurnCompletion = false
                run.sawTurnFailure = false
                run.appServerTurnActive = true
                let message = Self.turnStart(
                    id: 100 + run.sequence, threadID: threadID, prompt: prompt
                )
                runs[session.id] = run
                do {
                    try await run.supervisor.writeLine(Self.encode(message))
                } catch {
                    if var current = runs[session.id],
                       current.currentTurnID == turnID {
                        current.appServerTurnActive = false
                        current.terminalFailure = true
                        runs[session.id] = current
                    }
                    throw error
                }
            case .exec:
                guard !run.terminalFailure else {
                    throw RemoteAgentRuntimeError.processNotRunning
                }
                guard !run.execTurnActive else {
                    throw RemoteAgentRuntimeError.turnAlreadyRunning
                }
                guard let threadID = Self.validExecSessionIdentifier(run.externalSessionID) else {
                    throw RemoteAgentRuntimeError.capabilityUnavailable(
                        "a valid persisted Codex thread identifier"
                    )
                }
                try await startExecResumeTurn(
                    prompt: prompt,
                    threadID: threadID,
                    session: session
                )
            }
        case .approval(let requestID, let decision):
            guard run.mode == .appServer, let wireID = run.approvalIDs.removeValue(forKey: requestID) else {
                throw RemoteAgentRuntimeError.capabilityUnavailable("this Codex approval request")
            }
            runs[session.id] = run
            let value: String = switch decision {
            case .approveOnce: "accept"
            case .approveForSession: "acceptForSession"
            case .deny: "decline"
            }
            let response: RemoteJSONValue = .object([
                "id": wireID,
                "result": .object(["decision": .string(value)])
            ])
            try await run.supervisor.writeLine(Self.encode(response))
        case .userResponse(_, let text):
            try await send(.prompt(text), to: session)
        case .cancel:
            await interrupt(session)
        }
    }

    func events(for session: AgentDriverSession) async -> AsyncThrowingStream<AgentEvent, Error> {
        guard let stream = runs[session.id]?.stream else {
            return AsyncThrowingStream { $0.finish(throwing: RemoteAgentRuntimeError.processNotRunning) }
        }
        return stream
    }

    func close(_ session: AgentDriverSession, force: Bool) async {
        guard let run = runs.removeValue(forKey: session.id) else {
            cancelledSessionIDs.insert(session.id)
            return
        }
        run.pump?.cancel()
        await run.supervisor.stop(gracePeriod: force ? .zero : .seconds(2))
        run.continuation.finish()
    }

    func interrupt(_ session: AgentDriverSession) async {
        guard var run = runs[session.id] else {
            cancelledSessionIDs.insert(session.id)
            return
        }
        // Once the owner interrupts this handle, require an explicit resume
        // before accepting another prompt. This also closes the actor-ordering
        // window where an already-enqueued send might otherwise start after
        // the interrupt.
        run.terminalFailure = true
        run.wasInterrupted = true
        if run.mode == .exec {
            // Invalidate an in-flight launch before crossing to the
            // supervisor actor. If `start()` has not run yet, its generation
            // check will stop the child before any prompt reaches stdin.
            run.processGeneration += 1
            run.execTurnActive = false
            run.pump?.cancel()
            run.pump = nil
            runs[session.id] = run
            await run.supervisor.interrupt()
            return
        }
        runs[session.id] = run
        guard run.mode == .appServer,
              let threadID = run.externalSessionID,
              let turnID = run.remoteTurnID else {
            await run.supervisor.interrupt()
            return
        }
        let request = Self.turnInterrupt(
            id: 10_000 + run.sequence, threadID: threadID, turnID: turnID
        )
        do {
            try await run.supervisor.writeLine(Self.encode(request))
            try await Task.sleep(for: .seconds(1))
            if runs[session.id]?.remoteTurnID == turnID {
                await run.supervisor.interrupt()
            }
        } catch {
            await run.supervisor.interrupt()
        }
    }

    static func terminalCommand(configuration: AgentLaunchConfiguration,
                                externalSessionID: String?, initialPrompt _: String? = nil,
                                executablePath: String) throws -> RemoteAgentCommand {
        var arguments = try AgentAPICommandConfiguration.codexGlobalArguments(for: configuration)
        arguments += policyArguments(configuration)
        if let externalSessionID, !externalSessionID.isEmpty {
            arguments += ["resume", externalSessionID]
        }
        return RemoteAgentCommand(executable: executablePath, arguments: arguments,
                                  environment: try AgentAPICommandConfiguration.environment(
                                    for: configuration
                                  ))
    }

    /// Builds the non-interactive Codex command used by the structured fallback.
    ///
    /// Native sessions may intentionally target a home directory or a freshly
    /// created folder that is not a Git repository. Codex otherwise exits
    /// before reading the prompt from stdin. Skipping that startup check does
    /// not relax the configured sandbox or approval policy.
    static func structuredExecCommand(
        configuration: AgentLaunchConfiguration,
        executablePath: String
    ) throws -> RemoteAgentCommand {
        var arguments = try AgentAPICommandConfiguration.codexGlobalArguments(
            for: configuration
        )
        arguments += policyArguments(configuration)
        arguments += ["exec", "--json", "--skip-git-repo-check", "-"]
        return RemoteAgentCommand(
            executable: executablePath,
            arguments: arguments,
            environment: try AgentAPICommandConfiguration.environment(for: configuration)
        )
    }

    /// Builds a follow-up `codex exec resume` invocation. The prompt is
    /// deliberately represented by `-` and must be written to stdin by the
    /// caller; it must never be copied into process arguments or a shell
    /// command.
    static func structuredExecResumeCommand(
        configuration: AgentLaunchConfiguration,
        executablePath: String,
        externalSessionID: String
    ) throws -> RemoteAgentCommand {
        guard let externalSessionID = validExecSessionIdentifier(externalSessionID) else {
            throw RemoteAgentRuntimeError.invalidRemoteCommand(
                "invalid Codex thread identifier"
            )
        }
        var arguments = try AgentAPICommandConfiguration.codexGlobalArguments(
            for: configuration
        )
        arguments += policyArguments(configuration)
        arguments += [
            "exec", "resume", "--json", "--skip-git-repo-check",
            externalSessionID, "-"
        ]
        return RemoteAgentCommand(
            executable: executablePath,
            arguments: arguments,
            environment: try AgentAPICommandConfiguration.environment(for: configuration)
        )
    }

    private func launch(session: AgentSession, initialPrompt: String?,
                        isResume: Bool, requestedMode: Mode? = nil,
                        allowFallback: Bool = true) async throws -> AgentDriverSession {
        let info = try await probe()
        guard !cancelledSessionIDs.contains(session.id) else {
            throw RemoteAgentRuntimeError.processNotRunning
        }
        guard let mode = requestedMode ?? preferredMode else {
            throw RemoteAgentRuntimeError.capabilityUnavailable("Codex structured protocol")
        }
        if isResume {
            let identifierIsValid = switch mode {
            case .appServer:
                Self.validSessionIdentifier(session.externalSessionID) != nil
            case .exec:
                Self.validExecSessionIdentifier(session.externalSessionID) != nil
            }
            guard identifierIsValid else {
                throw RemoteAgentRuntimeError.capabilityUnavailable(
                    "a persisted Codex thread identifier"
                )
            }
        }
        let supervisor = RemoteAgentProcessSupervisor(outputFormat: .jsonLines)
        let shouldStartProcess = mode == .appServer || initialPrompt != nil
        let specification: RemoteProcessSpecification?
        if shouldStartProcess {
            let command: RemoteAgentCommand
            switch mode {
            case .appServer:
                command = .init(
                    executable: info.executableURL.path,
                    arguments: try AgentAPICommandConfiguration.codexGlobalArguments(
                        for: session.configuration
                    ) + ["app-server", "--listen", "stdio://"],
                    environment: try AgentAPICommandConfiguration.environment(
                        for: session.configuration
                    )
                )
            case .exec:
                guard initialPrompt != nil else {
                    throw RemoteAgentRuntimeError.capabilityUnavailable(
                        "a prompt for Codex exec"
                    )
                }
                command = try Self.structuredExecCommand(
                    configuration: session.configuration,
                    executablePath: info.executableURL.path
                )
            }
            specification = try processSpecificationBuilder.make(
                command: command,
                workingDirectory: session.configuration.workingDirectory
            )
        } else {
            specification = nil
        }
        var captured: AsyncThrowingStream<AgentEvent, Error>.Continuation?
        let stream = AsyncThrowingStream<AgentEvent, Error>(
            bufferingPolicy: .bufferingOldest(Self.eventBufferLimit)
        ) {
            captured = $0
        }
        guard let continuation = captured else {
            await supervisor.stop(gracePeriod: .zero)
            throw RemoteAgentRuntimeError.processNotRunning
        }
        var run = Running(supervisor: supervisor, stream: stream, continuation: continuation,
                          mode: mode, stage: mode == .appServer ? .initialize : nil,
                          isResume: isResume,
                          configuration: session.configuration, initialPrompt: initialPrompt,
                          currentTurnID: session.turns.last?.id,
                          remoteTurnID: nil,
                          externalSessionID: session.externalSessionID)
        run.execTurnActive = mode == .exec && shouldStartProcess
        run.processGeneration = shouldStartProcess ? 1 : 0
        run.didTerminate = !shouldStartProcess
        guard !cancelledSessionIDs.contains(session.id) else {
            continuation.finish()
            throw RemoteAgentRuntimeError.processNotRunning
        }
        runs[session.id] = run
        do {
            if let specification {
                let generation = run.processGeneration
                try await supervisor.start(specification)
                guard var current = runs[session.id],
                      current.processGeneration == generation,
                      !current.wasInterrupted else {
                    throw RemoteAgentRuntimeError.processNotRunning
                }
                current.pump = Task { [weak self] in
                    await self?.pump(
                        sessionID: session.id,
                        supervisor: supervisor,
                        generation: generation
                    )
                }
                runs[session.id] = current
            }
            guard let current = runs[session.id], !current.wasInterrupted else {
                throw RemoteAgentRuntimeError.processNotRunning
            }
            switch mode {
            case .appServer:
                try await supervisor.writeLine(Self.encode(Self.initializeRequest))
                let externalSessionID = try await waitForAppServerReady(sessionID: session.id)
                return .init(id: session.id, hostID: session.hostID,
                             externalSessionID: externalSessionID)
            case .exec:
                if let initialPrompt {
                    try await supervisor.write(Data(initialPrompt.utf8))
                    await supervisor.closeInput()
                }
                return .init(
                    id: session.id,
                    hostID: session.hostID,
                    externalSessionID: isResume ? session.externalSessionID : nil
                )
            }
        } catch {
            let runWasPresent = runs[session.id] != nil
            let wasInterrupted = runs[session.id]?.wasInterrupted == true
            await close(.init(id: session.id, hostID: session.hostID), force: true)
            if mode == .appServer, allowFallback, supportsExec,
               runWasPresent, !wasInterrupted {
                // A resumed exec session starts dormant and waits for a new
                // prompt, so falling back never replays a previous turn.
                return try await launch(session: session, initialPrompt: initialPrompt,
                                        isResume: isResume, requestedMode: .exec,
                                        allowFallback: false)
            }
            throw error
        }
    }

    private func startExecResumeTurn(
        prompt: String,
        threadID: String,
        session: AgentDriverSession
    ) async throws {
        guard var run = runs[session.id], run.mode == .exec else {
            throw RemoteAgentRuntimeError.processNotRunning
        }
        guard !run.execTurnActive else {
            throw RemoteAgentRuntimeError.turnAlreadyRunning
        }
        guard !run.terminalFailure else {
            throw RemoteAgentRuntimeError.processNotRunning
        }
        guard let info = driverInfo else {
            throw RemoteAgentRuntimeError.processNotRunning
        }

        let command = try Self.structuredExecResumeCommand(
            configuration: run.configuration,
            executablePath: info.executableURL.path,
            externalSessionID: threadID
        )
        let specification = try processSpecificationBuilder.make(
            command: command,
            workingDirectory: run.configuration.workingDirectory
        )
        let supervisor = RemoteAgentProcessSupervisor(outputFormat: .jsonLines)

        run.execTurnActive = true
        run.didTerminate = false
        run.sawTurnCompletion = false
        run.sawTurnFailure = false
        run.currentTurnID = UUID()
        run.remoteTurnID = nil
        run.processGeneration += 1
        let generation = run.processGeneration
        // Publish the new supervisor before the actor hop to `start()`.
        // interrupt/close can now target this exact generation instead of the
        // already-finished supervisor from the previous exec turn.
        run.supervisor = supervisor
        runs[session.id] = run

        do {
            try await supervisor.start(specification)
            guard var current = runs[session.id],
                  current.processGeneration == generation,
                  current.execTurnActive else {
                await supervisor.stop(gracePeriod: .zero)
                throw RemoteAgentRuntimeError.processNotRunning
            }
            current.pump = Task { [weak self] in
                await self?.pump(
                    sessionID: session.id,
                    supervisor: supervisor,
                    generation: generation
                )
            }
            runs[session.id] = current
            try await supervisor.write(Data(prompt.utf8))
            await supervisor.closeInput()
        } catch {
            if var current = runs[session.id],
               current.processGeneration == generation {
                current.execTurnActive = false
                current.didTerminate = true
                current.processGeneration += 1
                current.pump?.cancel()
                current.pump = nil
                runs[session.id] = current
            }
            await supervisor.stop(gracePeriod: .zero)
            throw error
        }
    }

    private func waitForAppServerReady(sessionID: UUID) async throws -> String {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(30))
        while clock.now < deadline {
            guard let run = runs[sessionID] else {
                throw RemoteAgentRuntimeError.processNotRunning
            }
            if let startupFailure = run.startupFailure {
                throw RemoteAgentRuntimeError.capabilityUnavailable(startupFailure)
            }
            if run.stage == .ready, let externalSessionID = run.externalSessionID,
               !externalSessionID.isEmpty {
                return externalSessionID
            }
            if run.didTerminate {
                throw RemoteAgentRuntimeError.capabilityUnavailable(
                    "Codex app-server exited during initialization"
                )
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw RemoteAgentRuntimeError.capabilityUnavailable("a responsive Codex app-server handshake")
    }

    private func pump(
        sessionID: UUID,
        supervisor: RemoteAgentProcessSupervisor,
        generation: Int
    ) async {
        do {
            for try await processEvent in supervisor.events {
                guard !Task.isCancelled else { return }
                await consume(
                    processEvent,
                    sessionID: sessionID,
                    supervisor: supervisor,
                    generation: generation
                )
            }
        } catch {
            if var run = runs[sessionID], run.processGeneration == generation {
                run.startupFailure = error.localizedDescription
                run.execTurnActive = false
                run.didTerminate = true
                run.terminalFailure = true
                runs[sessionID] = run
            } else {
                return
            }
            emit(.failed(error.localizedDescription), sessionID: sessionID)
            runs[sessionID]?.continuation.finish(throwing: error)
        }
    }

    private func consume(
        _ processEvent: RemoteAgentProcessEvent,
        sessionID: UUID,
        supervisor: RemoteAgentProcessSupervisor,
        generation: Int
    ) async {
        guard var run = runs[sessionID],
              run.processGeneration == generation else { return }
        var events: [AgentEventKind] = []
        var shouldFinish = false
        switch processEvent {
        case .stderrLine(let text):
            events.append(.commandOutput(commandID: "codex", stream: .stderr, text: text + "\n"))
        case .terminated(let status, _):
            run.didTerminate = true
            run.pump = nil
            switch run.mode {
            case .appServer:
                if run.stage != .ready {
                    run.startupFailure =
                        "Codex app-server exited with status \(status) during initialization"
                } else if !run.sawTurnFailure {
                    let message = if run.appServerTurnActive {
                        "Codex app-server disconnected before the current turn completed."
                    } else {
                        "Codex app-server disconnected with status \(status)."
                    }
                    events.append(.failed(message))
                }
                run.appServerTurnActive = false
                run.terminalFailure = true
                shouldFinish = true
            case .exec:
                // `turn.completed` arrives before stdout closes. Only make the
                // session idle once the one-shot child has actually exited so
                // a follow-up cannot race the previous process.
                run.execTurnActive = false
                if status == 0 {
                    if !run.sawTurnFailure {
                        if Self.validExecSessionIdentifier(run.externalSessionID) == nil {
                            events.append(.failed(
                                "Codex exec completed without a resumable session ID. "
                                    + "Update Codex CLI or open this agent in Terminal mode."
                            ))
                        } else {
                            events.append(.turnCompleted)
                        }
                    }
                } else if !run.sawTurnFailure {
                    events.append(.failed("Codex exited with status \(status)."))
                }
            }
        case .stdoutLine:
            break
        case .json(let value):
            let result = handle(value, run: &run)
            runs[sessionID] = run
            for kind in result.events { emit(kind, sessionID: sessionID) }
            for outbound in result.outbound {
                do {
                    try await supervisor.writeLine(Self.encode(outbound))
                } catch {
                    if var failedRun = runs[sessionID],
                       failedRun.processGeneration == generation {
                        failedRun.startupFailure = error.localizedDescription
                        failedRun.terminalFailure = true
                        runs[sessionID] = failedRun
                    }
                    emit(.failed(error.localizedDescription), sessionID: sessionID)
                    runs[sessionID]?.continuation.finish(throwing: error)
                    await supervisor.stop(gracePeriod: .zero)
                    return
                }
            }
            return
        }
        runs[sessionID] = run
        for kind in events { emit(kind, sessionID: sessionID) }
        if shouldFinish { runs[sessionID]?.continuation.finish() }
    }

    private func handle(_ value: RemoteJSONValue, run: inout Running)
        -> (events: [AgentEventKind], outbound: [RemoteJSONValue]) {
        var events: [AgentEventKind] = []; var outbound: [RemoteJSONValue] = []
        if run.mode == .exec,
           let threadID = Self.execThreadIdentifier(in: value),
           threadID != run.externalSessionID {
            run.externalSessionID = threadID
            events.append(.sessionMetadata(externalSessionID: threadID))
        }
        if run.mode == .appServer {
            if run.stage != .ready,
               let message = Self.nestedString(value, paths: [["error", "message"], ["error"]]) {
                run.startupFailure = "Codex app-server rejected initialization: \(message)"
                return (events, outbound)
            }
            if run.stage == .initialize, Self.matchesResponseID(value, 1) {
                run.stage = .thread
                outbound.append(.object(["method": .string("initialized"), "params": .object([:])]))
                if run.isResume, let threadID = run.externalSessionID {
                    outbound.append(Self.threadResume(threadID: threadID))
                } else {
                    outbound.append(Self.threadStart(configuration: run.configuration))
                }
                return (events, outbound)
            }
            if run.stage == .thread, Self.matchesResponseID(value, 2) {
                run.stage = .ready
                run.externalSessionID = Self.threadID(in: value) ?? run.externalSessionID
                if let threadID = run.externalSessionID {
                    events.append(.sessionMetadata(externalSessionID: threadID))
                }
                if let threadID = run.externalSessionID, let prompt = run.initialPrompt {
                    outbound.append(Self.turnStart(id: 3, threadID: threadID, prompt: prompt))
                    run.appServerTurnActive = true
                    run.sawTurnCompletion = false
                    run.sawTurnFailure = false
                    run.initialPrompt = nil
                }
                return (events, outbound)
            }
            if let remoteTurnID = Self.nestedString(
                value,
                paths: [["result", "turn", "id"], ["params", "turn", "id"],
                        ["params", "turnId"]]
            ) {
                run.remoteTurnID = remoteTurnID
            }
            if let method = value["method"]?.stringValue,
               method.lowercased().contains("requestapproval"), let wireID = value["id"] {
                let requestID = UUID(); run.approvalIDs[requestID] = wireID
                let params = value["params"] ?? .object([:])
                let detail = Self.compactDescription(params)
                let lowerMethod = method.lowercased()
                let kind: AgentApprovalKind
                if lowerMethod.contains("file") { kind = .fileChange }
                else if lowerMethod.contains("network") { kind = .network }
                else { kind = .command }
                let command = Self.approvalCommand(
                    params: params, requestID: requestID,
                    redacting: run.configuration.environment.values.compactMap {
                        guard case .literal(let value) = $0 else { return nil }
                        return value
                    }
                )
                events.append(.approvalRequested(.init(id: requestID, kind: kind,
                                                       title: "Codex requests approval", detail: detail,
                                                       command: command)))
                return (events, outbound)
            }
            if value["method"]?.stringValue?.lowercased() == "turn/completed" {
                run.remoteTurnID = nil
            }
        }
        let normalized = Self.normalizedEvents(
            value,
            redacting: run.configuration.environment.values.compactMap {
                guard case .literal(let literal) = $0 else { return nil }
                return literal
            }
        )
        for event in normalized {
            switch event {
            case .turnCompleted:
                run.sawTurnCompletion = true
                if run.mode == .appServer {
                    run.appServerTurnActive = false
                    events.append(event)
                }
            case .failed:
                run.sawTurnCompletion = true
                run.sawTurnFailure = true
                if run.mode == .appServer {
                    run.appServerTurnActive = false
                }
                events.append(event)
            default:
                events.append(event)
            }
        }
        return (events, outbound)
    }

    private func emit(_ kind: AgentEventKind, sessionID: UUID) {
        guard var run = runs[sessionID] else { return }
        let event = AgentEvent(sessionID: sessionID, turnID: run.currentTurnID,
                               sequence: run.sequence, kind: kind)
        run.sequence += 1
        switch run.continuation.yield(event) {
        case .enqueued:
            runs[sessionID] = run
        case .dropped:
            failEventStream(&run, sessionID: sessionID)
        case .terminated:
            run.pump?.cancel()
            runs[sessionID] = run
        @unknown default:
            failEventStream(&run, sessionID: sessionID)
        }
    }

    private func failEventStream(_ run: inout Running, sessionID: UUID) {
        let error = RemoteAgentRuntimeError.eventBufferOverflow(limit: Self.eventBufferLimit)
        run.startupFailure = error.localizedDescription
        run.pump?.cancel()
        run.continuation.finish(throwing: error)
        let supervisor = run.supervisor
        runs[sessionID] = run
        Task { await supervisor.stop(gracePeriod: .zero) }
    }

    static var initializeRequest: RemoteJSONValue {
        .object([
            "id": .number(1), "method": .string("initialize"),
            "params": .object(["clientInfo": .object([
                "name": .string("SunShell"), "title": .string("SunShell"),
                "version": .string("1.0")
            ])])
        ])
    }

    static func threadStart(configuration: AgentLaunchConfiguration) -> RemoteJSONValue {
        var params: [String: RemoteJSONValue] = [
            "cwd": .string(configuration.workingDirectory),
            "approvalPolicy": .string(approvalValue(configuration.approvalPolicy)),
            "sandbox": .string(sandboxValue(configuration.sandboxPolicy))
        ]
        if let model = configuration.model { params["model"] = .string(model) }
        if let providerID = AgentAPICommandConfiguration.codexProviderID(for: configuration) {
            params["modelProvider"] = .string(providerID)
        }
        if let effort = configuration.effort {
            params["config"] = .object(["model_reasoning_effort": .string(effort)])
        }
        return .object(["id": .number(2), "method": .string("thread/start"),
                        "params": .object(params)])
    }

    static func threadResume(threadID: String) -> RemoteJSONValue {
        .object(["id": .number(2), "method": .string("thread/resume"),
                 "params": .object(["threadId": .string(threadID)])])
    }

    static func turnStart(id: Int, threadID: String, prompt: String) -> RemoteJSONValue {
        .object(["id": .number(Double(id)), "method": .string("turn/start"),
                 "params": .object(["threadId": .string(threadID),
                                      "input": .array([.object([
                                        "type": .string("text"), "text": .string(prompt)
                                      ])])])])
    }

    static func turnInterrupt(id: Int, threadID: String,
                              turnID: String) -> RemoteJSONValue {
        .object(["id": .number(Double(id)), "method": .string("turn/interrupt"),
                 "params": .object(["threadId": .string(threadID),
                                      "turnId": .string(turnID)])])
    }

    static func normalizedEvents(_ value: RemoteJSONValue,
                                 redacting secrets: [String]) -> [AgentEventKind] {
        let object = value.objectValue ?? [:]
        let legacyType = object["type"]?.stringValue
        let method = object["method"]?.stringValue
        let lower = (legacyType ?? method ?? "").lowercased()
        if lower.contains("agentmessage") && lower.contains("delta"),
           let delta = nestedString(value, paths: [["params", "delta"], ["params", "text"], ["delta"]]) {
            return [.assistantTextDelta(delta)]
        }
        if lower.contains("reasoning") && lower.contains("delta"),
           let delta = nestedString(value, paths: [["params", "delta"], ["params", "text"], ["delta"]]) {
            return [.reasoningDelta(delta)]
        }
        if lower.contains("commandexecution/outputdelta"),
           let delta = nestedString(value, paths: [["params", "delta"], ["delta"]]) {
            let id = nestedString(value, paths: [["params", "itemId"], ["item_id"]]) ?? "command"
            return [.commandOutput(commandID: id, stream: .stdout, text: delta)]
        }
        if lower.contains("tokenusage"),
           let usage = usageEvent(value) {
            return [.usage(usage)]
        }

        let item = object["item"]?.objectValue ?? object["params"]?["item"]?.objectValue
        if (lower == "item.started" || lower.hasSuffix("item/started")), let item {
            let itemType = normalizedItemType(item["type"]?.stringValue ?? "")
            let id = item["id"]?.stringValue ?? "item"
            if itemType.contains("commandexecution"), let command = commandString(item["command"]) {
                return [.commandStarted(.init(
                    id: id, redactedCommand: AgentSecretRedactor.redact(command, secrets: secrets),
                    workingDirectory: item["cwd"]?.stringValue
                ))]
            }
            if itemType.contains("filechange") {
                return fileChangeEvents(item)
            }
            if itemType.contains("tool") || itemType.contains("websearch") {
                let name = item["name"]?.stringValue ?? item["tool"]?.stringValue
                    ?? item["server"]?.stringValue ?? item["type"]?.stringValue ?? "Tool"
                let summary = AgentSecretRedactor.redact(
                    compactDescription(.object(item)), secrets: secrets
                )
                return [.toolStarted(.init(id: id, name: name,
                                           inputSummary: summary))]
            }
        }
        if (lower == "item.completed" || lower.hasSuffix("item/completed")), let item {
            let itemType = normalizedItemType(item["type"]?.stringValue ?? "")
            let id = item["id"]?.stringValue ?? "item"
            // Codex exec emits only the completed agent_message record. App
            // server already streamed agentMessage deltas, so do not duplicate
            // its full completed item.
            if legacyType != nil, itemType == "agentmessage", let text = item["text"]?.stringValue {
                return [.assistantTextDelta(text)]
            }
            if itemType.contains("commandexecution") {
                let rawExitCode = item["exitCode"]?.intValue ?? item["exit_code"]?.intValue
                return [.commandFinished(commandID: id,
                                         exitCode: rawExitCode.flatMap(Int32.init(exactly:)))]
            }
            if itemType.contains("filechange") {
                return fileChangeEvents(item)
            }
            if itemType.contains("tool") || itemType.contains("websearch") {
                let status = item["status"]?.stringValue?.lowercased() ?? "completed"
                return [.toolFinished(toolID: id,
                                      succeeded: status != "failed",
                                      message: item["error"]?.stringValue)]
            }
        }
        if lower.contains("turn/completed") || lower == "turn.completed" {
            if let message = nestedString(
                value,
                paths: [["params", "turn", "error", "message"],
                        ["turn", "error", "message"], ["error", "message"]]
            ) {
                return [.failed(message)]
            }
            return [.turnCompleted]
        }
        if lower == "error" || lower.contains("/error"),
           let message = nestedString(value, paths: [["message"], ["error", "message"], ["params", "message"]]) {
            return [.failed(message)]
        }
        return []
    }

    private static func normalizedItemType(_ value: String) -> String {
        value.lowercased().filter(\.isLetter)
    }

    private static func commandString(_ value: RemoteJSONValue?) -> String? {
        if let string = value?.stringValue { return string }
        let words = value?.arrayValue?.compactMap(\.stringValue) ?? []
        return words.isEmpty ? nil : words.joined(separator: " ")
    }

    private static func fileChangeEvents(_ item: [String: RemoteJSONValue]) -> [AgentEventKind] {
        guard let changes = item["changes"]?.arrayValue else { return [] }
        return changes.compactMap { value in
            guard let object = value.objectValue,
                  let path = object["path"]?.stringValue else { return nil }
            let rawKind = (object["kind"]?.stringValue ?? object["type"]?.stringValue ?? "").lowercased()
            let kind: AgentFileChangeKind
            if rawKind.contains("create") || rawKind.contains("add") { kind = .created }
            else if rawKind.contains("delete") { kind = .deleted }
            else if rawKind.contains("rename") { kind = .renamed }
            else { kind = .modified }
            return .fileChanged(.init(path: path, kind: kind,
                                      patch: object["diff"]?.stringValue))
        }
    }

    private static func usageEvent(_ value: RemoteJSONValue) -> AgentUsage? {
        let input = nestedInt(value, paths: [["params", "tokenUsage", "total", "inputTokens"],
                                             ["params", "tokenUsage", "inputTokens"],
                                             ["params", "usage", "inputTokens"],
                                             ["usage", "input_tokens"]])
        let output = nestedInt(value, paths: [["params", "tokenUsage", "total", "outputTokens"],
                                              ["params", "tokenUsage", "outputTokens"],
                                              ["params", "usage", "outputTokens"],
                                              ["usage", "output_tokens"]])
        let cached = nestedInt(value, paths: [["params", "tokenUsage", "total", "cachedInputTokens"],
                                              ["params", "tokenUsage", "cachedInputTokens"],
                                              ["params", "usage", "cachedInputTokens"],
                                              ["usage", "cached_input_tokens"]])
        guard input != nil || output != nil || cached != nil else { return nil }
        return AgentUsage(inputTokens: input, outputTokens: output, cachedInputTokens: cached)
    }

    private static func nestedInt(_ value: RemoteJSONValue, paths: [[String]]) -> Int? {
        for path in paths {
            var cursor: RemoteJSONValue? = value
            for component in path { cursor = cursor?[component] }
            if let result = cursor?.intValue { return result }
        }
        return nil
    }

    private static func policyArguments(_ configuration: AgentLaunchConfiguration) -> [String] {
        var result = ["--sandbox", sandboxValue(configuration.sandboxPolicy),
                      "--ask-for-approval", approvalValue(configuration.approvalPolicy)]
        if let model = configuration.model { result += ["--model", model] }
        if let effort = configuration.effort {
            result += ["--config", "model_reasoning_effort=\(effort)"]
        }
        for directory in configuration.additionalDirectories { result += ["--add-dir", directory] }
        return result
    }

    private static func sandboxValue(_ value: AgentSandboxPolicy) -> String {
        switch value {
        case .readOnly: "read-only"
        case .workspaceWrite: "workspace-write"
        case .dangerFullAccess: "danger-full-access"
        }
    }

    private static func approvalValue(_ value: AgentApprovalPolicy) -> String {
        switch value {
        case .untrusted: "untrusted"
        case .onRequest: "on-request"
        case .never: "never"
        }
    }

    private static func matchesResponseID(_ value: RemoteJSONValue, _ expected: Int) -> Bool {
        value["id"]?.intValue == expected || value["id"]?.stringValue == String(expected)
    }

    private static func threadID(in value: RemoteJSONValue) -> String? {
        validSessionIdentifier(
            nestedString(value, paths: [["result", "thread", "id"], ["result", "threadId"],
                                        ["result", "id"]])
        )
    }

    static func execThreadIdentifier(in value: RemoteJSONValue) -> String? {
        guard value["type"]?.stringValue?.lowercased() == "thread.started" else {
            return nil
        }
        return validExecSessionIdentifier(value["thread_id"]?.stringValue)
    }

    static func validExecSessionIdentifier(_ value: String?) -> String? {
        guard let value = validSessionIdentifier(value),
              let uuid = UUID(uuidString: value),
              uuid.uuidString.caseInsensitiveCompare(value) == .orderedSame else {
            return nil
        }
        return value
    }

    static func validSessionIdentifier(_ value: String?) -> String? {
        guard let value,
              !value.isEmpty,
              value.utf8.count <= 512,
              value.trimmingCharacters(in: .whitespacesAndNewlines) == value,
              !value.unicodeScalars.contains(where: {
                  CharacterSet.controlCharacters.contains($0)
              }) else {
            return nil
        }
        return value
    }

    static func nestedString(_ value: RemoteJSONValue, paths: [[String]]) -> String? {
        for path in paths {
            var cursor: RemoteJSONValue? = value
            for component in path { cursor = cursor?[component] }
            if let result = cursor?.stringValue { return result }
        }
        return nil
    }

    fileprivate static func encode(_ value: RemoteJSONValue) throws -> Data {
        try JSONEncoder().encode(value)
    }

    fileprivate static func compactDescription(_ value: RemoteJSONValue) -> String {
        guard let data = try? JSONEncoder().encode(value) else { return "" }
        return String(decoding: data.prefix(8_192), as: UTF8.self)
    }

    private static func approvalCommand(params: RemoteJSONValue, requestID: UUID,
                                        redacting secrets: [String]) -> AgentCommandExecution? {
        let commandValue = params["command"]
        let command: String?
        if let string = commandValue?.stringValue {
            command = string
        } else if let words = commandValue?.arrayValue {
            let values = words.compactMap(\.stringValue)
            command = values.isEmpty ? nil : values.joined(separator: " ")
        } else {
            command = nil
        }
        guard let command, !command.isEmpty else { return nil }
        return AgentCommandExecution(
            id: params["itemId"]?.stringValue ?? requestID.uuidString,
            redactedCommand: AgentSecretRedactor.redact(command, secrets: secrets),
            workingDirectory: params["cwd"]?.stringValue
        )
    }
}

// MARK: - Claude Code stream-json driver

actor ClaudeRemoteAgentDriver: AgentDriver, RemoteAgentInterrupting {
    nonisolated let backend = AgentBackendKind.claudeCode
    private static let eventBufferLimit = 2_048

    private struct Running {
        var supervisor: RemoteAgentProcessSupervisor
        var stream: AsyncThrowingStream<AgentEvent, Error>
        var continuation: AsyncThrowingStream<AgentEvent, Error>.Continuation
        var pump: Task<Void, Never>?
        var currentTurnID: UUID?
        var externalSessionID: String?
        var startupFailure: String?
        var didTerminate = false
        var sawAssistantDelta = false
        var sawResult = false
        var sequence = 0
        var approvalIDs: [UUID: String] = [:]
    }

    private let runner: any RemoteAgentCommandRunning
    private let processSpecificationBuilder: any RemoteAgentProcessSpecificationBuilding
    private var driverInfo: AgentDriverInfo?
    private var runs: [UUID: Running] = [:]
    private var cancelledSessionIDs: Set<UUID> = []

    init(host: HostProfile, jumpHosts: [HostProfile] = [],
         runner: (any RemoteAgentCommandRunning)? = nil,
         processSpecificationBuilder: (any RemoteAgentProcessSpecificationBuilding)? = nil) {
        self.runner = runner ?? OpenSSHRemoteCommandRunner(host: host, jumpHosts: jumpHosts)
        self.processSpecificationBuilder = processSpecificationBuilder
            ?? OpenSSHRemoteProcessSpecificationBuilder(host: host, jumpHosts: jumpHosts)
    }

    func probe() async throws -> AgentDriverInfo {
        if let driverInfo { return driverInfo }
        let result = try await runner.run(
            .init(executable: "/bin/sh", arguments: ["-lc", Self.capabilityProbeScript]),
            workingDirectory: nil
        )
        let fields = CodexRemoteAgentDriver.probeFields(result.stdout)
        let path = fields["path"] ?? ""
        guard result.status == 0 else {
            if result.status == 127 {
                throw RemoteAgentRuntimeError.capabilityUnavailable("Claude Code")
            }
            throw RemoteAgentRuntimeError.remoteCommandFailed(
                status: result.status,
                message: String(result.stderr.prefix(1_024))
            )
        }
        guard path.hasPrefix("/") else {
            throw RemoteAgentRuntimeError.capabilityUnavailable("Claude Code")
        }
        var capabilities: AgentCapabilities = []
        if fields["streamJSON"] == "1" {
            capabilities.formUnion([.streamJSON, .textStreaming, .reasoning,
                                    .toolEvents, .usage, .resume])
        }
        if fields["tmux"] == "1" { capabilities.insert(.tmux) }
        if fields["git"] == "1" { capabilities.insert(.git) }
        let version = fields["version"] ?? "unknown"
        let info = AgentDriverInfo(
            backend: backend, executableURL: URL(fileURLWithPath: path),
            version: version.isEmpty ? "unknown" : version,
            capabilities: capabilities
        )
        driverInfo = info
        return info
    }

    private static let capabilityProbeScript = """
    set +e
    agent_path=$(command -v claude 2>/dev/null) || exit 127
    case "$agent_path" in /*) ;; *) exit 127 ;; esac
    printf 'path=%s\n' "$agent_path"
    agent_version=$("$agent_path" --version 2>/dev/null | head -n 1)
    printf 'version=%s\n' "$agent_version"
    if "$agent_path" --help 2>&1 | grep -q -- 'stream-json'; then echo streamJSON=1; else echo streamJSON=0; fi
    if command -v tmux >/dev/null 2>&1; then echo tmux=1; else echo tmux=0; fi
    if command -v git >/dev/null 2>&1; then echo git=1; else echo git=0; fi
    """

    func start(session: AgentSession) async throws -> AgentDriverSession {
        guard session.configuration.sandboxPolicy == .readOnly else {
            throw RemoteAgentRuntimeError.capabilityUnavailable(
                "structured Claude Code write access; open a visible terminal instead"
            )
        }
        let info = try await probe()
        guard info.capabilities.contains(.streamJSON) else {
            throw RemoteAgentRuntimeError.capabilityUnavailable("Claude Code stream-json")
        }
        return try await launch(session: session, initialPrompt: session.turns.last?.prompt,
                                isResume: false)
    }

    func resume(session: AgentSession) async throws -> AgentDriverSession {
        guard session.configuration.sandboxPolicy == .readOnly else {
            throw RemoteAgentRuntimeError.capabilityUnavailable(
                "structured Claude Code write access; open a visible terminal instead"
            )
        }
        let info = try await probe()
        guard info.capabilities.contains(.streamJSON) else {
            throw RemoteAgentRuntimeError.capabilityUnavailable("Claude Code stream-json")
        }
        return try await launch(session: session, initialPrompt: nil, isResume: true)
    }

    func send(_ input: AgentInput, to session: AgentDriverSession) async throws {
        guard !cancelledSessionIDs.contains(session.id) else {
            throw RemoteAgentRuntimeError.processNotRunning
        }
        guard var run = runs[session.id] else { throw RemoteAgentRuntimeError.processNotRunning }
        let value: RemoteJSONValue
        switch input {
        case .prompt(let prompt):
            run.currentTurnID = UUID()
            run.sawAssistantDelta = false
            run.sawResult = false
            runs[session.id] = run
            value = Self.userMessage(prompt, sessionID: session.externalSessionID)
        case .approval(let requestID, let decision):
            guard let wireID = run.approvalIDs.removeValue(forKey: requestID) else {
                throw RemoteAgentRuntimeError.capabilityUnavailable("this Claude approval request")
            }
            runs[session.id] = run
            value = .object([
                "type": .string("control_response"),
                "response": .object([
                    "subtype": .string("success"), "request_id": .string(wireID),
                    "response": .object([
                        "behavior": .string(decision == .deny ? "deny" : "allow")
                    ])
                ])
            ])
        case .userResponse(let requestID, let text):
            value = .object([
                "type": .string("control_response"),
                "response": .object([
                    "subtype": .string("success"), "request_id": .string(requestID.uuidString),
                    "response": .object(["text": .string(text)])
                ])
            ])
        case .cancel:
            await interrupt(session); return
        }
        try await run.supervisor.writeLine(CodexRemoteAgentDriver.encode(value))
    }

    func events(for session: AgentDriverSession) async -> AsyncThrowingStream<AgentEvent, Error> {
        guard let stream = runs[session.id]?.stream else {
            return AsyncThrowingStream { $0.finish(throwing: RemoteAgentRuntimeError.processNotRunning) }
        }
        return stream
    }

    func close(_ session: AgentDriverSession, force: Bool) async {
        guard let run = runs.removeValue(forKey: session.id) else {
            cancelledSessionIDs.insert(session.id)
            return
        }
        run.pump?.cancel()
        await run.supervisor.stop(gracePeriod: force ? .zero : .seconds(2))
        run.continuation.finish()
    }

    func interrupt(_ session: AgentDriverSession) async {
        guard let supervisor = runs[session.id]?.supervisor else {
            cancelledSessionIDs.insert(session.id)
            return
        }
        cancelledSessionIDs.insert(session.id)
        await supervisor.interrupt()
    }

    static func terminalCommand(configuration: AgentLaunchConfiguration,
                                externalSessionID: String?, initialPrompt _: String? = nil,
                                executablePath: String) throws -> RemoteAgentCommand {
        var arguments: [String] = []
        if let model = configuration.model { arguments += ["--model", model] }
        if let externalSessionID, !externalSessionID.isEmpty { arguments += ["--resume", externalSessionID] }
        for directory in configuration.additionalDirectories { arguments += ["--add-dir", directory] }
        switch configuration.sandboxPolicy {
        case .readOnly:
            arguments += ["--permission-mode", "plan"]
        case .workspaceWrite:
            arguments += ["--permission-mode", "manual"]
        case .dangerFullAccess:
            arguments += ["--permission-mode", "bypassPermissions"]
        }
        return RemoteAgentCommand(executable: executablePath, arguments: arguments,
                                  environment: try AgentAPICommandConfiguration.environment(
                                    for: configuration
                                  ))
    }

    private func launch(session: AgentSession, initialPrompt: String?,
                        isResume: Bool) async throws -> AgentDriverSession {
        let info = try await probe()
        guard !cancelledSessionIDs.contains(session.id) else {
            throw RemoteAgentRuntimeError.processNotRunning
        }
        if isResume, session.externalSessionID?.isEmpty != false {
            throw RemoteAgentRuntimeError.capabilityUnavailable("a persisted Claude Code session identifier")
        }
        var arguments = ["--print", "--input-format", "stream-json",
                         "--output-format", "stream-json", "--verbose",
                         "--include-partial-messages",
                         "--permission-mode", "plan"]
        if let model = session.configuration.model { arguments += ["--model", model] }
        for directory in session.configuration.additionalDirectories { arguments += ["--add-dir", directory] }
        if isResume, let external = session.externalSessionID { arguments += ["--resume", external] }
        let command = RemoteAgentCommand(executable: info.executableURL.path, arguments: arguments,
                                         environment: try AgentAPICommandConfiguration.environment(
                                            for: session.configuration
                                         ))
        let specification = try processSpecificationBuilder.make(
            command: command, workingDirectory: session.configuration.workingDirectory
        )
        let supervisor = RemoteAgentProcessSupervisor(outputFormat: .jsonLines)
        try await supervisor.start(specification)
        guard !cancelledSessionIDs.contains(session.id) else {
            await supervisor.stop(gracePeriod: .zero)
            throw RemoteAgentRuntimeError.processNotRunning
        }
        var captured: AsyncThrowingStream<AgentEvent, Error>.Continuation?
        let stream = AsyncThrowingStream<AgentEvent, Error>(
            bufferingPolicy: .bufferingOldest(Self.eventBufferLimit)
        ) {
            captured = $0
        }
        guard let continuation = captured else {
            await supervisor.stop(gracePeriod: .zero)
            throw RemoteAgentRuntimeError.processNotRunning
        }
        var run = Running(supervisor: supervisor, stream: stream, continuation: continuation,
                          currentTurnID: session.turns.last?.id,
                          externalSessionID: session.externalSessionID)
        runs[session.id] = run
        run.pump = Task { [weak self] in await self?.pump(sessionID: session.id) }
        runs[session.id]?.pump = run.pump
        do {
            if let initialPrompt {
                try await supervisor.writeLine(CodexRemoteAgentDriver.encode(
                    Self.userMessage(initialPrompt, sessionID: session.externalSessionID)
                ))
                let externalSessionID = try await waitForSessionIdentifier(sessionID: session.id)
                return .init(id: session.id, hostID: session.hostID,
                             externalSessionID: externalSessionID)
            }
            // A resume launches the stream without replaying any prior prompt.
            return .init(id: session.id, hostID: session.hostID,
                         externalSessionID: session.externalSessionID)
        } catch {
            await close(.init(id: session.id, hostID: session.hostID), force: true)
            throw error
        }
    }

    private func waitForSessionIdentifier(sessionID: UUID) async throws -> String {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(12))
        while clock.now < deadline {
            guard let run = runs[sessionID] else {
                throw RemoteAgentRuntimeError.processNotRunning
            }
            if let startupFailure = run.startupFailure {
                throw RemoteAgentRuntimeError.capabilityUnavailable(startupFailure)
            }
            if let externalSessionID = run.externalSessionID, !externalSessionID.isEmpty {
                return externalSessionID
            }
            if run.didTerminate {
                throw RemoteAgentRuntimeError.capabilityUnavailable(
                    "Claude Code exited before reporting its session identifier"
                )
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw RemoteAgentRuntimeError.capabilityUnavailable("a Claude Code session identifier")
    }

    private func pump(sessionID: UUID) async {
        guard let supervisor = runs[sessionID]?.supervisor else { return }
        do {
            for try await processEvent in supervisor.events {
                guard !Task.isCancelled else { return }
                consume(processEvent, sessionID: sessionID)
            }
        } catch {
            if var run = runs[sessionID] {
                run.startupFailure = error.localizedDescription
                runs[sessionID] = run
            }
            emit(.failed(error.localizedDescription), sessionID: sessionID)
            runs[sessionID]?.continuation.finish(throwing: error)
        }
    }

    private func consume(_ processEvent: RemoteAgentProcessEvent, sessionID: UUID) {
        guard var run = runs[sessionID] else { return }
        var events: [AgentEventKind] = []
        var shouldFinish = false
        switch processEvent {
        case .stderrLine(let text):
            events.append(.toolOutput(toolID: "claude", stream: .stderr, text: text + "\n"))
        case .terminated(let status, _):
            run.didTerminate = true
            if run.externalSessionID == nil {
                run.startupFailure = "Claude Code exited with status \(status) before initialization"
            }
            if !run.sawResult {
                if status == 0 { events.append(.turnCompleted) }
                else { events.append(.failed("Claude Code exited with status \(status).")) }
            }
            shouldFinish = true
        case .stdoutLine:
            break
        case .json(let value):
            events = Self.normalizedEvents(value, run: &run)
        }
        runs[sessionID] = run
        for kind in events { emit(kind, sessionID: sessionID) }
        if shouldFinish { runs[sessionID]?.continuation.finish() }
    }

    private func emit(_ kind: AgentEventKind, sessionID: UUID) {
        guard var run = runs[sessionID] else { return }
        let event = AgentEvent(sessionID: sessionID, turnID: run.currentTurnID,
                               sequence: run.sequence, kind: kind)
        run.sequence += 1
        switch run.continuation.yield(event) {
        case .enqueued:
            runs[sessionID] = run
        case .dropped:
            failEventStream(&run, sessionID: sessionID)
        case .terminated:
            run.pump?.cancel()
            runs[sessionID] = run
        @unknown default:
            failEventStream(&run, sessionID: sessionID)
        }
    }

    private func failEventStream(_ run: inout Running, sessionID: UUID) {
        let error = RemoteAgentRuntimeError.eventBufferOverflow(limit: Self.eventBufferLimit)
        run.startupFailure = error.localizedDescription
        run.pump?.cancel()
        run.continuation.finish(throwing: error)
        let supervisor = run.supervisor
        runs[sessionID] = run
        Task { await supervisor.stop(gracePeriod: .zero) }
    }

    private static func userMessage(_ prompt: String, sessionID: String?) -> RemoteJSONValue {
        var object: [String: RemoteJSONValue] = [
            "type": .string("user"),
            "message": .object([
                "role": .string("user"),
                "content": .array([.object(["type": .string("text"), "text": .string(prompt)])])
            ]),
            "parent_tool_use_id": .null
        ]
        if let sessionID { object["session_id"] = .string(sessionID) }
        return .object(object)
    }

    private static func normalizedEvents(_ value: RemoteJSONValue,
                                         run: inout Running) -> [AgentEventKind] {
        var result: [AgentEventKind] = []
        if let sessionID = sessionIdentifier(in: value),
           !sessionID.isEmpty, sessionID != run.externalSessionID {
            run.externalSessionID = sessionID
            result.append(.sessionMetadata(externalSessionID: sessionID))
        }
        let type = value["type"]?.stringValue ?? ""
        if type == "stream_event" {
            let event = value["event"]
            let eventType = event?["type"]?.stringValue ?? ""
            if eventType == "content_block_delta" {
                let deltaType = event?["delta"]?["type"]?.stringValue ?? ""
                let text = event?["delta"]?["text"]?.stringValue ?? ""
                if deltaType == "thinking_delta", !text.isEmpty {
                    result.append(.reasoningDelta(text))
                } else if !text.isEmpty {
                    run.sawAssistantDelta = true
                    result.append(.assistantTextDelta(text))
                }
            }
            return result
        }
        if type == "assistant", let content = value["message"]?["content"],
           case .array(let blocks) = content {
            if !run.sawAssistantDelta {
                let text = blocks.compactMap { block -> String? in
                    guard block["type"]?.stringValue == "text" else { return nil }
                    return block["text"]?.stringValue
                }.joined()
                if !text.isEmpty {
                    run.sawAssistantDelta = true
                    result.append(.assistantTextDelta(text))
                }
            }
            return result
        }
        if type == "control_request", let wireID = value["request_id"]?.stringValue {
            let requestID = UUID(); run.approvalIDs[requestID] = wireID
            let detail = CodexRemoteAgentDriver.compactDescription(value["request"] ?? .object([:]))
            result.append(.approvalRequested(.init(id: requestID, kind: .other,
                                                   title: "Claude Code requests approval", detail: detail)))
            return result
        }
        if type == "result" {
            run.sawResult = true
            if value["is_error"] == .bool(true) {
                result.append(.failed(value["result"]?.stringValue ?? "Claude Code failed."))
                return result
            }
            if !run.sawAssistantDelta, let text = value["result"]?.stringValue, !text.isEmpty {
                run.sawAssistantDelta = true
                result.append(.assistantTextDelta(text))
            }
            if let usage = value["usage"]?.objectValue {
                result.append(.usage(.init(inputTokens: usage["input_tokens"]?.intValue,
                                           outputTokens: usage["output_tokens"]?.intValue,
                                           cachedInputTokens: usage["cache_read_input_tokens"]?.intValue,
                                           costUSD: value["total_cost_usd"]?.doubleValue)))
            }
            result.append(.turnCompleted); return result
        }
        return result
    }

    static func sessionIdentifier(in value: RemoteJSONValue) -> String? {
        CodexRemoteAgentDriver.nestedString(
            value,
            paths: [["session_id"], ["sessionId"], ["message", "session_id"]]
        )
    }
}

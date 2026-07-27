import Darwin
import Foundation
import TaskShellCore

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

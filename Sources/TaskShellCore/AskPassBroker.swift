import Darwin
import Foundation

public enum AskPassPromptKind: Sendable, Equatable {
    case hostKeyConfirmation
    case password
    case privateKeyPassphrase
    case other
}

public struct AskPassPrompt: Sendable, Equatable {
    public var message: String
    public var kind: AskPassPromptKind
    public var attempt: Int

    public init(message: String, attempt: Int = 1) {
        self.message = message
        self.kind = Self.classify(message)
        self.attempt = attempt
    }

    private static func classify(_ value: String) -> AskPassPromptKind {
        let message = value.lowercased()
        if OpenSSHHostKeyPrompt.requiresFirstUseConfirmation(value)
            || message.contains("yes/no/[fingerprint]")
            || message.contains("yes/no)?") {
            return .hostKeyConfirmation
        }
        if message.contains("passphrase") { return .privateKeyPassphrase }
        if message.contains("password") { return .password }
        return .other
    }
}

public protocol AskPassPromptResponding: Sendable {
    func response(to prompt: AskPassPrompt) async throws -> Data
}

/// Private wire envelope shared only by the bundled helper and broker. The
/// random token authenticates the helper; the prompt lets SunShell avoid
/// accidentally supplying a password to a host-key or unrelated challenge.
public struct AskPassRequestEnvelope: Codable, Sendable {
    public var token: String
    public var prompt: String

    public init(token: String, prompt: String) {
        self.token = token
        self.prompt = prompt
    }
}

public struct AskPassEnvironment: Sendable {
    public var socketPath: String
    public var token: String
    public init(socketPath: String, token: String) { self.socketPath = socketPath; self.token = token }

    /// AskPass must remain enabled even when ssh owns a pseudo-terminal.
    /// Host-key policy is intentionally not changed here; it comes exclusively
    /// from the connection's explicit `automaticallyTrustNewHostKeys` setting.
    public func prepareOpenSSH(arguments: inout [String]) {
        arguments.insert(contentsOf: ["-o", "BatchMode=no"], at: 0)
    }

    public func variables(helperPath: String) -> [String: String] {
        [
            "SSH_ASKPASS": helperPath,
            "SSH_ASKPASS_REQUIRE": "force",
            "DISPLAY": "SunShell",
            "TASKSHELL_ASKPASS_SOCKET": socketPath,
            "TASKSHELL_ASKPASS_TOKEN": token
        ]
    }
}

public final class AskPassBroker: @unchecked Sendable {
    private enum LifecycleState {
        case idle
        case starting
        case running
    }

    private let secretID: String?
    private let secretStore: any SecretStoring
    private let promptResponder: (any AskPassPromptResponding)?
    private let queue = DispatchQueue(label: "dev.taskshell.askpass", qos: .userInitiated)
    private let timeoutQueue = DispatchQueue(label: "dev.taskshell.askpass.timeout", qos: .utility)
    private let lock = NSLock()
    private var socketFD: Int32 = -1
    private var directoryURL: URL?
    private var savedSecretDelivered = false
    private var promptAttempts = 0
    private var responseTasks: [UUID: Task<Void, Never>] = [:]
    private var lifecycleState = LifecycleState.idle
    private var activeRunID: UUID?

    public init(secretID: String?,
                secretStore: any SecretStoring = ApplicationSecretStore(),
                promptResponder: (any AskPassPromptResponding)? = nil) {
        self.secretID = secretID
        self.secretStore = secretStore
        self.promptResponder = promptResponder
    }

    deinit { cancel() }

    public func start(timeout: TimeInterval = 90) throws -> AskPassEnvironment {
        let runID = UUID()
        let mayStart = lock.withLock {
            guard lifecycleState == .idle else { return false }
            lifecycleState = .starting
            activeRunID = runID
            return true
        }
        guard mayStart else {
            throw TaskShellError.processFailed(
                String(localized: "AskPass broker is already running.")
            )
        }
        var didStart = false
        defer {
            if !didStart {
                lock.withLock {
                    guard activeRunID == runID else { return }
                    activeRunID = nil
                    lifecycleState = .idle
                }
            }
        }
        // sockaddr_un.sun_path is only 104 bytes on macOS; /var/folders based
        // temporary paths can exceed that before the socket name is appended.
        let directory = URL(fileURLWithPath: "/tmp", isDirectory: true)
            .appending(path: "tsap-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let path = directory.appending(path: "broker.sock").path
        guard path.utf8.count < MemoryLayout.size(ofValue: sockaddr_un().sun_path) else {
            throw TaskShellError.processFailed("AskPass socket path is too long.")
        }
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw posixError("socket") }
        do {
            var address = sockaddr_un(); address.sun_family = sa_family_t(AF_UNIX)
            withUnsafeMutablePointer(to: &address.sun_path) { pointer in
                pointer.withMemoryRebound(to: CChar.self, capacity: path.utf8.count + 1) { destination in
                    _ = path.withCString { strncpy(destination, $0, path.utf8.count + 1) }
                }
            }
            let result = withUnsafePointer(to: &address) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            guard result == 0, Darwin.listen(fd, 1) == 0 else { throw posixError("bind/listen") }
            chmod(path, 0o600)
        } catch {
            Darwin.close(fd); try? FileManager.default.removeItem(at: directory); throw error
        }
        let token = UUID().uuidString + UUID().uuidString
        let activated = lock.withLock {
            guard activeRunID == runID,
                  lifecycleState == .starting else { return false }
            socketFD = fd
            directoryURL = directory
            savedSecretDelivered = false
            promptAttempts = 0
            lifecycleState = .running
            return true
        }
        guard activated else {
            Darwin.close(fd)
            try? FileManager.default.removeItem(at: directory)
            throw CancellationError()
        }
        didStart = true
        queue.async { [weak self] in
            self?.serve(expectedToken: token, runID: runID)
        }
        timeoutQueue.asyncAfter(deadline: .now() + timeout) { [weak self] in
            self?.cancel(runID: runID)
        }
        return AskPassEnvironment(socketPath: path, token: token)
    }

    public func cancel() {
        cancel(runID: nil)
    }

    private func cancel(runID expectedRunID: UUID?) {
        let values: (Int32, URL?, [Task<Void, Never>]) = lock.withLock {
            if let expectedRunID, activeRunID != expectedRunID {
                return (-1, nil, [])
            }
            let value = (socketFD, directoryURL, Array(responseTasks.values))
            socketFD = -1
            directoryURL = nil
            responseTasks.removeAll()
            activeRunID = nil
            lifecycleState = .idle
            return value
        }
        if values.0 >= 0 { Darwin.shutdown(values.0, SHUT_RDWR); Darwin.close(values.0) }
        if let url = values.1 { try? FileManager.default.removeItem(at: url) }
        values.2.forEach { $0.cancel() }
    }

    private func serve(expectedToken: String, runID: UUID) {
        let fd = lock.withLock { socketFD }
        guard fd >= 0 else { return }
        while lock.withLock({ socketFD == fd && activeRunID == runID }) {
            let client = Darwin.accept(fd, nil, nil)
            guard client >= 0 else { break }
            autoreleasepool {
                defer { Darwin.close(client) }
                var timeout = timeval(tv_sec: 5, tv_usec: 0)
                withUnsafePointer(to: &timeout) { pointer in
                    _ = Darwin.setsockopt(
                        client,
                        SOL_SOCKET,
                        SO_RCVTIMEO,
                        pointer,
                        socklen_t(MemoryLayout<timeval>.size)
                    )
                    _ = Darwin.setsockopt(
                        client,
                        SOL_SOCKET,
                        SO_SNDTIMEO,
                        pointer,
                        socklen_t(MemoryLayout<timeval>.size)
                    )
                }
                guard let request = readRequest(from: client),
                      request.token == expectedToken,
                      let response = response(for: request.prompt),
                      !response.isEmpty else { return }
                write(response, to: client)
            }
        }
        cancel(runID: runID)
    }

    private func readRequest(from client: Int32) -> AskPassRequestEnvelope? {
        let maximumBytes = 64 * 1_024
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4_096)
        while data.count <= maximumBytes {
            let count = Darwin.read(client, &buffer, buffer.count)
            if count < 0 {
                if errno == EINTR { continue }
                return nil
            }
            if count == 0 { break }
            data.append(contentsOf: buffer.prefix(Int(count)))
        }
        guard !data.isEmpty, data.count <= maximumBytes else { return nil }
        if let envelope = try? JSONDecoder().decode(AskPassRequestEnvelope.self, from: data) {
            return envelope
        }
        // Compatibility for older helpers and focused socket tests.
        let token = String(decoding: data, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return token.isEmpty ? nil : AskPassRequestEnvelope(token: token, prompt: "Password:")
    }

    private func response(for message: String) -> Data? {
        let attempt = lock.withLock {
            promptAttempts += 1
            return promptAttempts
        }
        let prompt = AskPassPrompt(message: message, attempt: attempt)
        if prompt.kind == .password || prompt.kind == .privateKeyPassphrase,
           let secret = savedSecret() {
            return secret
        }
        guard let promptResponder else { return nil }
        let waiter = AskPassResponseWaiter()
        let taskID = UUID()
        let task = Task {
            do {
                waiter.finish(.success(try await promptResponder.response(to: prompt)))
            } catch {
                waiter.finish(.failure(error))
            }
        }
        lock.withLock { responseTasks[taskID] = task }
        let response = waiter.wait { [weak self] in
            self?.lock.withLock { self?.socketFD ?? -1 >= 0 } ?? false
        }
        let removedTask = lock.withLock { responseTasks.removeValue(forKey: taskID) }
        if response == nil { removedTask?.cancel() }
        return response
    }

    private func savedSecret() -> Data? {
        guard let secretID else { return nil }
        let mayRead = lock.withLock {
            guard !savedSecretDelivered else { return false }
            savedSecretDelivered = true
            return true
        }
        guard mayRead else { return nil }
        return try? secretStore.read(id: secretID)
    }

    private func write(_ data: Data, to client: Int32) {
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var sent = 0
            while sent < raw.count {
                let result = Darwin.write(client, base.advanced(by: sent), raw.count - sent)
                if result < 0, errno == EINTR { continue }
                if result <= 0 { break }
                sent += result
            }
        }
    }

    private func posixError(_ operation: String) -> Error {
        NSError(domain: NSPOSIXErrorDomain, code: Int(errno),
                userInfo: [NSLocalizedDescriptionKey: "AskPass \(operation) failed: \(String(cString: strerror(errno)))"])
    }
}

private final class AskPassResponseWaiter: @unchecked Sendable {
    private let semaphore = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var result: Result<Data, Error>?

    func finish(_ value: Result<Data, Error>) {
        let shouldSignal = lock.withLock {
            guard result == nil else { return false }
            result = value
            return true
        }
        if shouldSignal { semaphore.signal() }
    }

    func wait(while shouldContinue: () -> Bool) -> Data? {
        while semaphore.wait(timeout: .now() + 0.1) == .timedOut {
            if !shouldContinue() { return nil }
        }
        return try? lock.withLock { try result?.get() }
    }
}

private extension NSLock {
    func withLock<T>(_ body: () throws -> T) rethrows -> T { lock(); defer { unlock() }; return try body() }
}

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
    private var credentialProvider: (any SSHCredentialProviding)?
    private var hostKeyApprovalHandler: (any HostKeyApprovalHandling)?

    /// Routes each hop's OpenSSH prompt into the native credential and host-key
    /// UI, so a bastion that needs a password can be answered when starting a
    /// forward rather than failing silently under batch mode.
    func configureOpenSSHAskPass(credentialProvider: any SSHCredentialProviding,
                                 hostKeyApprovalHandler: any HostKeyApprovalHandling) {
        self.credentialProvider = credentialProvider
        self.hostKeyApprovalHandler = hostKeyApprovalHandler
    }

    func state(for id: UUID) -> ForwardRuntimeState { states[id] ?? .stopped }

    func markFailed(_ id: UUID, message: String) {
        stopProcess(id, nextState: .failed(message), clearRestoreIntent: false)
    }

    func start(_ forward: PortForward, host: HostProfile, jumpHosts: [HostProfile]) async {
        stopProcess(forward.id, nextState: .starting, clearRestoreIntent: false)
        states[forward.id] = .starting
        do {
            var invocation = try OpenSSHForwardInvocation.make(forward: forward, profile: host, jumpHosts: jumpHosts)
            var broker: AskPassBroker?
            if let value = makeBroker(host: host, jumpHosts: jumpHosts) {
                let timeout = TimeInterval((jumpHosts.count + 1) * (host.connectionTimeoutSeconds + 15))
                let channel = try value.start(timeout: max(90, timeout))
                channel.prepareOpenSSH(arguments: &invocation.arguments)
                invocation.environment.merge(channel.variables(helperPath: askPassHelperPath())) { _, new in new }
                broker = value
            }

            let stderrURL = FileManager.default.temporaryDirectory
                .appending(path: "taskshell-forward-\(forward.id.uuidString).err")
            FileManager.default.createFile(atPath: stderrURL.path, contents: nil,
                                           attributes: [.posixPermissions: 0o600])
            let stderr = try FileHandle(forWritingTo: stderrURL)
            let process = Process()
            process.executableURL = URL(fileURLWithPath: invocation.executable)
            process.arguments = invocation.arguments
            var environment = ProcessInfo.processInfo.environment
            environment.merge(invocation.environment) { _, new in new }
            process.environment = environment
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = FileHandle.nullDevice
            process.standardError = stderr
            let operation = ForwardOperation(process: process, broker: broker, stderrURL: stderrURL, stderr: stderr)
            operations[forward.id] = operation
            let operationID = operation.id
            process.terminationHandler = { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.finishIfCurrent(
                        forward.id,
                        operationID: operationID,
                        fallback: String(localized: "The SSH forwarding process exited.")
                    )
                }
            }
            try process.run()

            try await Task.sleep(for: .milliseconds(900))
            guard operations[forward.id] === operation else { return }
            guard process.isRunning else {
                finish(forward.id, operation: operation, fallback: String(localized: "The port forward could not start."))
                return
            }
            states[forward.id] = .running(.now)
            onRestoreIntentChanged?(forward.id, true)
        } catch is CancellationError {
            stopProcess(forward.id, nextState: .stopped, clearRestoreIntent: false)
        } catch {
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
        for id in Array(operations.keys) {
            stopProcess(id, nextState: .stopped, clearRestoreIntent: false)
        }
    }

    private func finishIfCurrent(_ id: UUID, operationID: UUID, fallback: String) {
        guard let operation = operations[id], operation.id == operationID else { return }
        finish(id, operation: operation, fallback: fallback)
    }

    private func finish(_ id: UUID, operation: ForwardOperation, fallback: String) {
        guard operations[id] === operation else { return }
        try? operation.stderr.synchronize()
        let message = readError(operation.stderrURL)
        cleanup(operation)
        operations.removeValue(forKey: id)
        states[id] = .failed(message.isEmpty ? fallback : message)
    }

    private func stopProcess(_ id: UUID, nextState: ForwardRuntimeState, clearRestoreIntent: Bool) {
        if let operation = operations.removeValue(forKey: id) {
            operation.process.terminationHandler = nil
            if operation.process.isRunning { operation.process.terminate() }
            cleanup(operation)
        }
        states[id] = nextState
        if clearRestoreIntent { onRestoreIntentChanged?(id, false) }
    }

    private func cleanup(_ operation: ForwardOperation) {
        operation.process.terminationHandler = nil
        operation.broker?.cancel()
        try? operation.stderr.close()
        try? FileManager.default.removeItem(at: operation.stderrURL)
    }

    private func readError(_ url: URL) -> String {
        let raw = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        return raw.split(separator: "\n")
            .filter { !$0.contains("TASKSHELL_ASKPASS") }
            .suffix(8).joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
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
    let id = UUID()
    let process: Process
    let broker: AskPassBroker?
    let stderrURL: URL
    let stderr: FileHandle
    init(process: Process, broker: AskPassBroker?, stderrURL: URL, stderr: FileHandle) {
        self.process = process; self.broker = broker; self.stderrURL = stderrURL; self.stderr = stderr
    }
}

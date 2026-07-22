import Foundation
import TaskShellCore

enum ConnectionTestState: Equatable {
    case testing(Date)
    case completed(ConnectionDiagnosticReport)
}

enum OpenSSHConnectionTester {
    static func test(profile: HostProfile, jumpHosts: [HostProfile]) async -> ConnectionDiagnosticReport {
        let operation = ConnectionTestOperation(profile: profile, jumpHosts: jumpHosts,
                                                helperPath: askPassHelperPath())
        return await withTaskCancellationHandler {
            await Task.detached(priority: .userInitiated) { operation.run() }.value
        } onCancel: {
            operation.cancel()
        }
    }

    private static func askPassHelperPath() -> String {
        let bundled = Bundle.main.bundleURL.appending(path: "Contents/Helpers/SunShellAskPass").path
        if FileManager.default.isExecutableFile(atPath: bundled) { return bundled }
        return Bundle.main.executableURL?.deletingLastPathComponent()
            .appending(path: "SunShellAskPass").path ?? bundled
    }
}

private final class ConnectionTestOperation: @unchecked Sendable {
    private let profile: HostProfile
    private let jumpHosts: [HostProfile]
    private let helperPath: String
    private let lock = NSLock()
    private var process: Process?
    private var broker: AskPassBroker?
    private var cancelled = false

    init(profile: HostProfile, jumpHosts: [HostProfile], helperPath: String) {
        self.profile = profile; self.jumpHosts = jumpHosts; self.helperPath = helperPath
    }

    func cancel() {
        lock.lock(); cancelled = true; let process = process; let broker = broker; lock.unlock()
        broker?.cancel()
        if process?.isRunning == true { process?.terminate() }
    }

    func run() -> ConnectionDiagnosticReport {
        let startedAt = Date()
        let clock = ContinuousClock(); let start = clock.now
        let route = routeDescription()
        var exitStatus: Int32?
        var errorText = ""
        var timedOut = false
        var stderrURL: URL?
        var stderrHandle: FileHandle?
        defer {
            try? stderrHandle?.close()
            if let stderrURL { try? FileManager.default.removeItem(at: stderrURL) }
        }
        do {
            var invocation = try OpenSSHInvocation.make(profile: profile, jumpHosts: jumpHosts)
            invocation.arguments.removeAll { $0 == "-tt" }
            guard let destination = invocation.arguments.popLast() else {
                throw TaskShellError.processFailed("Could not build the SSH test command.")
            }
            invocation.arguments += [
                "-T", "-o", "ConnectionAttempts=1", "-o", "NumberOfPasswordPrompts=1",
                "-o", profile.authentication.secretID == nil ? "BatchMode=yes" : "BatchMode=no",
                destination, "true"
            ]
            if let secretID = profile.authentication.secretID {
                let value = AskPassBroker(secretID: secretID,
                                          secretStore: credentialStore(for: profile.authentication.secretStorage))
                let environment = try value.start(timeout: TimeInterval(profile.connectionTimeoutSeconds + 3))
                environment.prepareOpenSSH(arguments: &invocation.arguments)
                invocation.environment.merge(environment.variables(helperPath: helperPath)) { _, new in new }
                lock.lock(); broker = value; lock.unlock()
            }

            let errorURL = FileManager.default.temporaryDirectory
                .appending(path: "sunshell-connection-test-\(UUID().uuidString).err")
            guard FileManager.default.createFile(
                atPath: errorURL.path, contents: nil,
                attributes: [.posixPermissions: 0o600]
            ) else {
                throw TaskShellError.processFailed("Could not create the connection-test error log.")
            }
            stderrURL = errorURL
            let errorWriter = try FileHandle(forWritingTo: errorURL)
            stderrHandle = errorWriter
            let child = Process()
            child.executableURL = URL(fileURLWithPath: invocation.executable)
            child.arguments = invocation.arguments
            var environment = ProcessInfo.processInfo.environment
            environment.merge(invocation.environment) { _, new in new }
            child.environment = environment
            child.standardInput = FileHandle.nullDevice
            child.standardOutput = FileHandle.nullDevice
            child.standardError = errorWriter
            lock.lock(); process = child; let wasCancelled = cancelled; lock.unlock()
            if wasCancelled { throw CancellationError() }
            try child.run()

            let deadline = Date().addingTimeInterval(TimeInterval(profile.connectionTimeoutSeconds + 3))
            while child.isRunning {
                lock.lock(); let isCancelled = cancelled; lock.unlock()
                if isCancelled { child.terminate(); break }
                if Date() >= deadline { timedOut = true; child.terminate(); break }
                Thread.sleep(forTimeInterval: 0.05)
            }
            if child.isRunning {
                Thread.sleep(forTimeInterval: 0.15)
                if child.isRunning { child.interrupt() }
            }
            child.waitUntilExit()
            exitStatus = child.terminationStatus
            try? errorWriter.synchronize()
            try? errorWriter.close()
            stderrHandle = nil
            errorText = (try? String(contentsOf: errorURL, encoding: .utf8)) ?? ""
            lock.lock(); let isCancelled = cancelled; lock.unlock()
            if isCancelled { throw CancellationError() }
            if timedOut { throw TaskShellError.processFailed("Connection test timed out.") }
            if child.terminationStatus != 0 {
                throw TaskShellError.processFailed(errorText.trimmingCharacters(in: .whitespacesAndNewlines))
            }
            cleanup()
            return .init(profileID: profile.id, startedAt: startedAt,
                         duration: duration(from: start, clock: clock), engine: .openSSH,
                         route: route, succeeded: true, summary: "Connection succeeded.",
                         exitStatus: exitStatus)
        } catch {
            lock.lock(); let isCancelled = cancelled; lock.unlock()
            let kind: ConnectionFailureKind
            if isCancelled || error is CancellationError { kind = .cancelled }
            else if timedOut { kind = .timeout }
            else { kind = failureKind(for: error, output: errorText, exitStatus: exitStatus) }
            cleanup()
            let firstUseHostKey = OpenSSHHostKeyPrompt.requiresFirstUseConfirmation(errorText)
            let reportSummary = firstUseHostKey
                ? String(localized:
                    "Host-key confirmation is required. Enable automatic first-use trust in Connection Settings."
                )
                : summary(for: kind)
            return .init(profileID: profile.id, startedAt: startedAt,
                         duration: duration(from: start, clock: clock), engine: .openSSH,
                         route: route, succeeded: false, failureKind: kind,
                         summary: reportSummary, detail: sanitized(errorText), exitStatus: exitStatus)
        }
    }

    private func cleanup() {
        lock.lock(); let broker = broker; self.broker = nil; process = nil; lock.unlock()
        broker?.cancel()
    }

    private func routeDescription() -> String {
        if case .configAlias(let alias) = profile.openSSHSource { return "SSH config: \(alias)" }
        if profile.proxy.isEnabled {
            return "\(profile.proxy.kind.rawValue.uppercased()) · \(profile.proxy.host):\(profile.proxy.port)"
        }
        if !jumpHosts.isEmpty { return "Jump chain (\(jumpHosts.count))" }
        return "Direct"
    }

    private func duration(from start: ContinuousClock.Instant, clock: ContinuousClock) -> TimeInterval {
        let value = start.duration(to: clock.now)
        return Double(value.components.seconds) + Double(value.components.attoseconds) / 1e18
    }

    private func summary(for kind: ConnectionFailureKind) -> String {
        switch kind {
        case .dns: "Host name resolution failed."
        case .timeout: "Connection test timed out."
        case .refused: "Connection was refused."
        case .authentication: "Authentication failed."
        case .hostKey: "Host key verification failed."
        case .proxy: "Proxy connection failed."
        case .configuration: "SSH configuration is invalid."
        case .cancelled: "Connection test cancelled."
        case .transport: "SSH transport failed."
        case .unknown: "Connection test failed."
        }
    }

    private func failureKind(for error: Error, output: String, exitStatus: Int32?) -> ConnectionFailureKind {
        if let value = error as? TaskShellError {
            switch value {
            case .invalidPort, .unsupported: return .configuration
            case .missingSecret, .authenticationFailed: return .authentication
            case .hostKeyChanged: return .hostKey
            case .processFailed: break
            }
        }
        return SSHFailureClassifier.classify(output: output + "\n" + error.localizedDescription,
                                             exitStatus: exitStatus)
    }

    private func sanitized(_ value: String) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        return String(trimmed.suffix(2_048))
    }
}

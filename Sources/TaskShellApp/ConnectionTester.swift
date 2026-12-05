import Foundation
import TaskShellCitadel
import TaskShellCore

enum ConnectionTestState: Equatable {
    case testing(Date)
    case completed(ConnectionDiagnosticReport)
}

enum OpenSSHConnectionTester {
    static func test(
        profile: HostProfile,
        jumpHosts: [HostProfile],
        promptResponder: (any AskPassPromptResponding)? = nil
    ) async -> ConnectionDiagnosticReport {
        let operation = ConnectionTestOperation(
            profile: profile,
            jumpHosts: jumpHosts,
            helperPath: askPassHelperPath(),
            promptResponder: promptResponder
        )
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

enum SSHConnectionTester {
    static func selection(for profile: HostProfile, jumpHosts: [HostProfile] = []) -> TransportSelection {
        TransportSelectionPolicy.select(
            profile: profile,
            jumpHosts: jumpHosts,
            capability: .pty,
            isCitadelAvailable: citadelAvailable
        )
    }

    static func test(
        profile: HostProfile,
        jumpHosts: [HostProfile],
        credentialProvider: any SSHCredentialProviding,
        hostKeyStore: any HostKeyStoring,
        hostKeyApprovalHandler: any HostKeyApprovalHandling
    ) async -> ConnectionDiagnosticReport {
        switch selection(for: profile, jumpHosts: jumpHosts).engine {
        case .openSSH:
            return await OpenSSHConnectionTester.test(
                profile: profile,
                jumpHosts: jumpHosts,
                promptResponder: OpenSSHAskPassResponder(
                    target: profile,
                    jumpHosts: jumpHosts,
                    credentialProvider: credentialProvider,
                    hostKeyApprovalHandler: hostKeyApprovalHandler
                )
            )
        case .citadel:
            return await testCitadel(
                profile: profile,
                jumpHosts: jumpHosts,
                credentialProvider: credentialProvider,
                hostKeyStore: hostKeyStore,
                hostKeyApprovalHandler: hostKeyApprovalHandler
            )
        }
    }

    private static var citadelAvailable: Bool {
        TransportSelectionPolicy.isCitadelSupportedOnCurrentOS
    }

    private static func testCitadel(
        profile: HostProfile,
        jumpHosts: [HostProfile],
        credentialProvider: any SSHCredentialProviding,
        hostKeyStore: any HostKeyStoring,
        hostKeyApprovalHandler: any HostKeyApprovalHandling
    ) async -> ConnectionDiagnosticReport {
        let startedAt = Date.now
        let clock = ContinuousClock()
        let started = clock.now
        let transport = CitadelTransport(
            credentialProvider: credentialProvider,
            hostKeyStore: hostKeyStore,
            approvalHandler: hostKeyApprovalHandler
        )
        let timeout = Duration.seconds(
            max(
                1,
                (jumpHosts.count + 1) * (profile.connectionTimeoutSeconds + 3)
            )
        )
        do {
            try await withTaskCancellationHandler {
                try await withThrowingTaskGroup(of: Void.self) { group in
                    group.addTask {
                        try await transport.connect(
                            configuration: .init(
                                profile: profile,
                                jumpHosts: jumpHosts
                            )
                        )
                    }
                    group.addTask {
                        try await Task.sleep(for: timeout)
                        await transport.disconnect()
                        throw CitadelConnectionTestTimeout()
                    }
                    guard try await group.next() != nil else {
                        throw CancellationError()
                    }
                    group.cancelAll()
                }
            } onCancel: {
                Task { await transport.disconnect() }
            }
            await transport.disconnect()
            return ConnectionDiagnosticReport(
                profileID: profile.id,
                startedAt: startedAt,
                duration: duration(from: started, clock: clock),
                engine: .citadel,
                route: routeDescription(profile: profile, jumpHosts: jumpHosts),
                succeeded: true,
                summary: "Connection succeeded."
            )
        } catch {
            await transport.disconnect()
            let kind: ConnectionFailureKind
            if error is CancellationError || Task.isCancelled {
                kind = .cancelled
            } else if error is CitadelConnectionTestTimeout {
                kind = .timeout
            } else {
                kind = failureKind(for: error)
            }
            return ConnectionDiagnosticReport(
                profileID: profile.id,
                startedAt: startedAt,
                duration: duration(from: started, clock: clock),
                engine: .citadel,
                route: routeDescription(profile: profile, jumpHosts: jumpHosts),
                succeeded: false,
                failureKind: kind,
                summary: summary(for: kind),
                detail: sanitizedDiagnostic(error.localizedDescription)
            )
        }
    }

    static func routeDescription(
        profile: HostProfile,
        jumpHosts: [HostProfile]
    ) -> String {
        if case .configAlias(let alias) = profile.openSSHSource {
            return "SSH config: \(alias)"
        }
        if profile.proxy.isEnabled {
            return "\(profile.proxy.kind.rawValue.uppercased()) · \(profile.proxy.host):\(profile.proxy.port)"
        }
        if !jumpHosts.isEmpty { return "Jump chain (\(jumpHosts.count))" }
        return "Direct"
    }

    static func summary(for kind: ConnectionFailureKind) -> String {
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

    static func failureKind(for error: Error) -> ConnectionFailureKind {
        if let value = error as? TaskShellError {
            switch value {
            case .invalidPort, .unsupported:
                return .configuration
            case .missingSecret, .authenticationFailed:
                return .authentication
            case .hostKeyChanged:
                return .hostKey
            case .processFailed:
                break
            }
        }
        return SSHFailureClassifier.classify(output: error.localizedDescription)
    }

    static func duration(
        from start: ContinuousClock.Instant,
        clock: ContinuousClock
    ) -> TimeInterval {
        let value = start.duration(to: clock.now)
        return Double(value.components.seconds)
            + Double(value.components.attoseconds) / 1e18
    }

    static func sanitizedDiagnostic(_ value: String) -> String {
        let safe = value.split(separator: "\n", omittingEmptySubsequences: false)
            .filter { !$0.contains("TASKSHELL_ASKPASS") }
            .joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return String(safe.suffix(2_048))
    }
}

private struct CitadelConnectionTestTimeout: Error {}

private final class ConnectionTestOperation: @unchecked Sendable {
    private let profile: HostProfile
    private let jumpHosts: [HostProfile]
    private let helperPath: String
    private let promptResponder: (any AskPassPromptResponding)?
    private let lock = NSLock()
    private var process: Process?
    private var broker: AskPassBroker?
    private var cancelled = false

    init(
        profile: HostProfile,
        jumpHosts: [HostProfile],
        helperPath: String,
        promptResponder: (any AskPassPromptResponding)?
    ) {
        self.profile = profile
        self.jumpHosts = jumpHosts
        self.helperPath = helperPath
        self.promptResponder = promptResponder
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
        let errorCapture = BoundedProcessOutputCapture(capacity: 64 * 1_024)
        defer { errorCapture.cancel() }
        do {
            var invocation = try OpenSSHInvocation.make(profile: profile, jumpHosts: jumpHosts)
            invocation.arguments.removeAll { $0 == "-tt" }
            guard let destination = invocation.arguments.popLast() else {
                throw TaskShellError.processFailed("Could not build the SSH test command.")
            }
            invocation.arguments += ["-T", "-o", "ConnectionAttempts=1"]
            invocation.arguments += OpenSSHArguments.authenticationArguments(
                profile: profile,
                jumpHosts: jumpHosts
            )
            invocation.arguments += [destination, "true"]
            if let promptResponder {
                let value = AskPassBroker(
                    secretID: nil,
                    promptResponder: promptResponder
                )
                let environment = try value.start(timeout: TimeInterval(profile.connectionTimeoutSeconds + 3))
                environment.prepareOpenSSH(arguments: &invocation.arguments)
                invocation.environment.merge(environment.variables(helperPath: helperPath)) { _, new in new }
                lock.lock(); broker = value; lock.unlock()
            } else if let secretID = profile.authentication.secretID {
                let value = AskPassBroker(
                    secretID: secretID,
                    secretStore: credentialStore(
                        for: profile.authentication.secretStorage
                    )
                )
                let environment = try value.start(
                    timeout: TimeInterval(profile.connectionTimeoutSeconds + 3)
                )
                environment.prepareOpenSSH(arguments: &invocation.arguments)
                invocation.environment.merge(
                    environment.variables(helperPath: helperPath)
                ) { _, new in new }
                lock.lock(); broker = value; lock.unlock()
            } else {
                invocation.arguments.insert(
                    contentsOf: ["-o", "BatchMode=yes"],
                    at: 0
                )
            }
            let child = Process()
            child.executableURL = URL(fileURLWithPath: invocation.executable)
            child.arguments = invocation.arguments
            var environment = ProcessInfo.processInfo.environment
            environment.merge(invocation.environment) { _, new in new }
            child.environment = environment
            child.standardInput = FileHandle.nullDevice
            child.standardOutput = FileHandle.nullDevice
            child.standardError = errorCapture.pipe
            lock.lock(); process = child; let wasCancelled = cancelled; lock.unlock()
            if wasCancelled { throw CancellationError() }
            try child.run()
            errorCapture.closeParentWriter()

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
            errorText = String(decoding: errorCapture.finish(), as: UTF8.self)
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
        SSHConnectionTester.routeDescription(profile: profile, jumpHosts: jumpHosts)
    }

    private func duration(from start: ContinuousClock.Instant, clock: ContinuousClock) -> TimeInterval {
        SSHConnectionTester.duration(from: start, clock: clock)
    }

    private func summary(for kind: ConnectionFailureKind) -> String {
        SSHConnectionTester.summary(for: kind)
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
        SSHConnectionTester.sanitizedDiagnostic(value)
    }
}

import Foundation
import Testing
@testable import TaskShellApp
import TaskShellCore

private actor CapturingAgentAPIRunner: RemoteAgentCommandRunning {
    private let result: RemoteAgentCommandResult
    private(set) var command: RemoteAgentCommand?

    init(result: RemoteAgentCommandResult) {
        self.result = result
    }

    func run(
        _ command: RemoteAgentCommand,
        workingDirectory _: String?
    ) -> RemoteAgentCommandResult {
        self.command = command
        return result
    }
}

private actor CancellableAgentAPIRunner: RemoteAgentCommandRunning {
    private var observedCancellation = false

    func run(
        _: RemoteAgentCommand,
        workingDirectory _: String?
    ) async throws -> RemoteAgentCommandResult {
        do {
            try await Task.sleep(for: .seconds(60))
            return .init(status: 0, stdout: "", stderr: "")
        } catch is CancellationError {
            observedCancellation = true
            throw CancellationError()
        }
    }

    func wasCancelled() -> Bool { observedCancellation }
}

private final class AgentAPITestSecretStore: SecretStoring, @unchecked Sendable {
    private let value: Data

    init(_ value: String = "remote-test-credential") {
        self.value = Data(value.utf8)
    }

    func write(_: Data, id _: String) {}
    func read(id _: String) -> Data? { value }
    func delete(id _: String) {}
}

private func remoteTester(
    runner: any RemoteAgentCommandRunning,
    credential: String = "remote-test-credential",
    requestTimeout: Duration = .seconds(25)
) -> RemoteAgentAPIConnectivityTester {
    let store = AgentAPITestSecretStore(credential)
    return RemoteAgentAPIConnectivityTester(
        runner: runner,
        secretStoreResolver: { _ in store },
        requestTimeout: requestTimeout
    )
}

@Test func remoteAPIConnectivityTestUsesSecretEnvironmentWithoutPlaintextArguments() async throws {
    let reference = AgentSecretReference(id: "opaque.remote.api", storage: .keychain)
    let profile = AgentAPIProfile(
        name: "Remote Anthropic",
        backend: .claudeCode,
        baseURL: "https://gateway.example/anthropic",
        modelID: "claude-model",
        authenticationMode: .apiKey,
        secretReference: reference
    )
    let response = #"{"status":200,"body":"{\"content\":[{\"type\":\"text\",\"text\":\"OK\"}]}"}"#
    let runner = CapturingAgentAPIRunner(
        result: .init(status: 0, stdout: response, stderr: "")
    )

    let result = try await remoteTester(runner: runner).test(
        profile: profile
    )

    #expect(result.responseSummary == "OK")
    let command = try #require(await runner.command)
    #expect(command.environment["ANTHROPIC_API_KEY"] == .secretReference(reference))
    #expect(command.environment["ANTHROPIC_AUTH_TOKEN"] == nil)
    #expect(!command.arguments.joined().contains(reference.id))
    #expect(!command.arguments.joined().contains("remote-test-credential"))
    #expect(command.arguments.contains("anthropic-api-key"))
    let descriptor = try AgentAPIRequestFactory.descriptor(profile: profile)
    #expect(command.arguments.contains(descriptor.endpoint.absoluteString))
    #expect(command.arguments.contains(descriptor.body.base64EncodedString()))
    let script = command.arguments.joined(separator: "\n")
    #expect(script.contains("redirect: \"manual\""))
    #expect(script.contains("SameOriginRedirectHandler"))
    #expect(script.contains("parsed_destination.username"))
}

@Test func remoteAPIConnectivityTestMapsDependencyTimeoutAndSizeFailures() async throws {
    let profile = AgentAPIProfile(
        name: "Remote Codex",
        backend: .codexCLI,
        baseURL: "https://gateway.example/v1",
        modelID: "responses-model",
        secretReference: .init(id: "opaque.codex.api", storage: .sunShell)
    )
    let dependencyRunner = CapturingAgentAPIRunner(
        result: .init(status: 69, stdout: "", stderr: "")
    )
    await #expect(throws: (any Error).self) {
        try await remoteTester(runner: dependencyRunner).test(
            profile: profile
        )
    }
    let codexCommand = try #require(await dependencyRunner.command)
    let codexReference = try #require(profile.secretReference)
    #expect(codexCommand.environment["SUNSHELL_CODEX_API_KEY"]
            == .secretReference(codexReference))
    #expect(codexCommand.arguments.contains("bearer"))
    let descriptor = try AgentAPIRequestFactory.descriptor(profile: profile)
    #expect(codexCommand.arguments.contains(descriptor.endpoint.absoluteString))
    #expect(codexCommand.arguments.contains(descriptor.body.base64EncodedString()))
    let timeoutRunner = CapturingAgentAPIRunner(
        result: .init(status: 74, stdout: "", stderr: "")
    )
    await #expect(throws: URLError.self) {
        try await remoteTester(runner: timeoutRunner).test(profile: profile)
    }
    let oversizedRunner = CapturingAgentAPIRunner(
        result: .init(status: 75, stdout: "", stderr: "")
    )
    await #expect(throws: AgentAPIProfileError.responseTooLarge) {
        try await remoteTester(runner: oversizedRunner).test(
            profile: profile
        )
    }
    let redirectRunner = CapturingAgentAPIRunner(
        result: .init(status: 76, stdout: "", stderr: "")
    )
    await #expect(throws: AgentAPIProfileError.unsafeRedirect) {
        try await remoteTester(runner: redirectRunner).test(profile: profile)
    }
}

@Test func remoteClaudeBearerTestUsesAuthenticationTokenEnvironment() async throws {
    let reference = AgentSecretReference(id: "opaque.claude.bearer", storage: .sunShell)
    let profile = AgentAPIProfile(
        name: "Claude bearer",
        backend: .claudeCode,
        baseURL: "https://gateway.example/anthropic",
        modelID: "claude-model",
        authenticationMode: .bearerToken,
        secretReference: reference
    )
    let runner = CapturingAgentAPIRunner(
        result: .init(status: 69, stdout: "", stderr: "")
    )

    await #expect(throws: (any Error).self) {
        try await remoteTester(runner: runner).test(profile: profile)
    }

    let command = try #require(await runner.command)
    #expect(command.environment["ANTHROPIC_AUTH_TOKEN"] == .secretReference(reference))
    #expect(command.environment["ANTHROPIC_API_KEY"] == nil)
    #expect(command.arguments.contains("bearer"))
}

@Test func remoteAPIConnectivityTestRedactsCredentialEchoes() async throws {
    let credential = "remote-secret-echo-1937"
    let profile = AgentAPIProfile(
        name: "Remote Codex",
        backend: .codexCLI,
        baseURL: "https://gateway.example/v1",
        modelID: "responses-model",
        secretReference: .init(id: "opaque.codex.api", storage: .sunShell)
    )
    let body = #"{"error":{"message":"rejected remote-secret-echo-1937"}}"#
    let envelope = try JSONSerialization.data(withJSONObject: [
        "status": 401,
        "body": body
    ])
    let runner = CapturingAgentAPIRunner(
        result: .init(status: 0, stdout: String(decoding: envelope, as: UTF8.self), stderr: "")
    )

    do {
        _ = try await remoteTester(runner: runner, credential: credential).test(profile: profile)
        Issue.record("Expected the remote API test to reject HTTP 401")
    } catch {
        #expect(!error.localizedDescription.contains(credential))
        #expect(error.localizedDescription.contains(AgentSecretRedactor.placeholder))
    }
}

@Test func cancellingRemoteAPIConnectivityTestPropagatesToRunner() async throws {
    let profile = AgentAPIProfile(
        name: "Remote Codex",
        backend: .codexCLI,
        baseURL: "https://gateway.example/v1",
        modelID: "responses-model",
        secretReference: .init(id: "opaque.codex.api", storage: .sunShell)
    )
    let runner = CancellableAgentAPIRunner()
    let task = Task {
        try await remoteTester(runner: runner).test(profile: profile)
    }
    await Task.yield()

    task.cancel()

    await #expect(throws: CancellationError.self) {
        try await task.value
    }
    #expect(await runner.wasCancelled())
}

@Test func remoteAPIConnectivityTimeoutCancelsRunner() async throws {
    let profile = AgentAPIProfile(
        name: "Remote Codex",
        backend: .codexCLI,
        baseURL: "https://gateway.example/v1",
        modelID: "responses-model",
        secretReference: .init(id: "opaque.codex.api", storage: .sunShell)
    )
    let runner = CancellableAgentAPIRunner()

    await #expect(throws: URLError.self) {
        try await remoteTester(
            runner: runner,
            requestTimeout: .milliseconds(10)
        ).test(profile: profile)
    }

    #expect(await runner.wasCancelled())
}

@Test func APIProfileSelectionAppliesDefaultsButPreservesExplicitRemoteLogin() {
    let codexDefault = UUID()
    let claudeDefault = UUID()
    var state = RemoteAgentAPIProfileSelectionState(backend: .codexCLI)

    state.applyInitialDefault(codexDefault)
    #expect(state.selectedProfileID == codexDefault)
    state.userSelected(nil)
    state.applyInitialDefault(UUID())
    #expect(state.selectedProfileID == nil)

    state.backendChanged(to: .claudeCode, defaultProfileID: claudeDefault)
    #expect(state.selectedProfileID == nil)
    #expect(state.preservesRemoteCLILogin)

    state.userSelected(claudeDefault)
    state.backendChanged(to: .codexCLI, defaultProfileID: codexDefault)
    #expect(state.selectedProfileID == codexDefault)
}

@Test func APIProfileSelectionKeepsCreatedProfileForCurrentWizard() {
    let created = UUID()
    var state = RemoteAgentAPIProfileSelectionState(backend: .claudeCode)

    state.applyInitialDefault(nil)
    state.profileCreated(created)
    state.applyInitialDefault(UUID())

    #expect(state.selectedProfileID == created)
    #expect(state.hasUserSelection)
}

@Test func targetAPITestGenerationRejectsLateResultsAfterTargetOrProfileChange() {
    let profileA = UUID()
    let profileB = UUID()
    let hostA = UUID()
    let hostB = UUID()
    var state = RemoteAgentAPITestGenerationState()

    let first = state.start(profileID: profileA, hostID: hostA)
    #expect(state.accepts(generation: first, profileID: profileA, hostID: hostA))

    state.cancel()
    #expect(!state.accepts(generation: first, profileID: profileA, hostID: hostA))

    let second = state.start(profileID: profileB, hostID: hostB)
    #expect(!state.accepts(generation: first, profileID: profileA, hostID: hostA))
    #expect(state.accepts(generation: second, profileID: profileB, hostID: hostB))
    #expect(!state.accepts(generation: second, profileID: profileB, hostID: hostA))
}

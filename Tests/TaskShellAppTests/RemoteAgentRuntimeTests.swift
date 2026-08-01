import Foundation
import Testing
@testable import TaskShellApp
import TaskShellCore

@Test func boundedLineDecoderHandlesFragmentsCRLFAndFinalLine() throws {
    var decoder = BoundedLineDecoder(maximumLineBytes: 32)
    #expect(try decoder.append(Data("one\r".utf8)).isEmpty)
    #expect(try decoder.append(Data("\ntwo\npar".utf8)).map { String(decoding: $0, as: UTF8.self) }
            == ["one", "two"])
    #expect(try decoder.append(Data("tial".utf8)).isEmpty)
    #expect(try decoder.finish().map { String(decoding: $0, as: UTF8.self) } == ["partial"])
}

@Test func boundedLineDecoderRejectsOversizedFragmentedLines() throws {
    var decoder = BoundedLineDecoder(maximumLineBytes: 4)
    _ = try decoder.append(Data("1234".utf8))
    #expect(throws: RemoteAgentRuntimeError.outputLineTooLarge(limit: 4)) {
        try decoder.append(Data("5".utf8))
    }
}

@Test func structuredRemoteCommandQuotesCwdArgumentsAndEnvironment() throws {
    let command = RemoteAgentCommand(
        executable: "/opt/bin/codex",
        arguments: ["exec", "$(touch /tmp/should-not-run)", "a'b"],
        environment: ["TERM": .literal("xterm; false")]
    )
    let value = try RemoteAgentShellCommandBuilder.make(
        command: command, workingDirectory: "/srv/project'; false; echo '"
    )

    #expect(value.contains("exec 'env' 'TERM=xterm; false' '/opt/bin/codex'"))
    #expect(value.contains("'$(touch /tmp/should-not-run)'"))
    #expect(value.contains("'a'\\''b'"))
    #expect(value.contains("cd -- '/srv/project'\\''; false; echo '\\'''"))
}

@Test func structuredAgentSecretsUseOnlyTheSSHStdinBootstrap() throws {
    let secret = "test-anthropic-token-7f4a9d"
    let store = MemorySecretStore()
    store.write(Data(secret.utf8), id: "agent-api-token")
    let command = RemoteAgentCommand(
        executable: "/usr/local/bin/claude",
        arguments: ["--print"],
        environment: [
            "ANTHROPIC_BASE_URL": .literal("https://gateway.example/anthropic"),
            "ANTHROPIC_MODEL": .literal("example-model"),
            "ANTHROPIC_AUTH_TOKEN": .secretReference(.init(
                id: "agent-api-token",
                storage: .sunShell
            ))
        ]
    )

    let specification = try OpenSSHRemoteProcessInvocation.make(
        profile: testHost(),
        jumpHosts: [],
        command: command,
        agentSecretStoreResolver: { _ in store }
    )
    defer { specification.askPassBroker?.cancel() }

    let arguments = specification.arguments.joined(separator: "\u{0}")
    let localEnvironment = specification.environment?.values.joined(separator: "\u{0}") ?? ""
    #expect(!arguments.contains(secret))
    #expect(!localEnvironment.contains(secret))
    #expect(arguments.contains("ANTHROPIC_AUTH_TOKEN"))
    #expect(arguments.contains("ANTHROPIC_BASE_URL"))
    #expect(specification.bootstrapInput == Data("\(secret)\n".utf8))
    #expect(specification.redactionSecrets == [secret])
}

@Test func codexSecretAliasExportsOpenAIKeyWithoutPuttingItInArguments() throws {
    let secret = "test-codex-token-c6a18e"
    let store = MemorySecretStore()
    store.write(Data(secret.utf8), id: "codex-api-token")
    let command = RemoteAgentCommand(
        executable: "/usr/local/bin/codex",
        arguments: ["app-server", "--listen", "stdio://"],
        environment: [
            "OPENAI_BASE_URL": .literal("https://gateway.example/v1"),
            "SUNSHELL_CODEX_API_KEY": .secretReference(.init(
                id: "codex-api-token",
                storage: .keychain
            ))
        ]
    )

    let specification = try OpenSSHRemoteProcessInvocation.make(
        profile: testHost(),
        jumpHosts: [],
        command: command,
        agentSecretStoreResolver: { _ in store }
    )
    defer { specification.askPassBroker?.cancel() }

    let arguments = specification.arguments.joined(separator: "\u{0}")
    #expect(!arguments.contains(secret))
    #expect(arguments.contains("OPENAI_API_KEY"))
    #expect(arguments.contains("SUNSHELL_CODEX_API_KEY"))
    #expect(specification.bootstrapInput == Data("\(secret)\n".utf8))
}

@Test func anthropicAPIKeyUsesOnlyTheSSHStdinBootstrap() throws {
    let secret = "test-anthropic-api-key-31e7"
    let store = MemorySecretStore()
    store.write(Data(secret.utf8), id: "anthropic-api-key")
    let command = RemoteAgentCommand(
        executable: "/usr/local/bin/claude",
        arguments: ["--print"],
        environment: [
            "ANTHROPIC_API_KEY": .secretReference(.init(
                id: "anthropic-api-key",
                storage: .sunShell
            ))
        ]
    )

    let specification = try OpenSSHRemoteProcessInvocation.make(
        profile: testHost(),
        jumpHosts: [],
        command: command,
        agentSecretStoreResolver: { _ in store }
    )
    defer { specification.askPassBroker?.cancel() }

    let arguments = specification.arguments.joined(separator: "\u{0}")
    #expect(arguments.contains("ANTHROPIC_API_KEY"))
    #expect(!arguments.contains(secret))
    #expect(specification.bootstrapInput == Data("\(secret)\n".utf8))
    #expect(specification.redactionSecrets == [secret])
}

@Test func structuredSecretsRejectLiteralAndMultilineValues() throws {
    #expect(throws: RemoteAgentRuntimeError.invalidRemoteCommand(
        "ANTHROPIC_AUTH_TOKEN must use a secret reference"
    )) {
        try RemoteAgentShellCommandBuilder.make(
            command: .init(
                executable: "/usr/local/bin/claude",
                environment: ["ANTHROPIC_AUTH_TOKEN": .literal("not-allowed")]
            ),
            workingDirectory: nil
        )
    }

    let store = MemorySecretStore()
    store.write(Data("line-one\nline-two".utf8), id: "multiline")
    #expect(throws: RemoteAgentRuntimeError.invalidRemoteCommand(
        "secret environment value ANTHROPIC_AUTH_TOKEN is invalid"
    )) {
        try OpenSSHRemoteProcessInvocation.make(
            profile: testHost(),
            jumpHosts: [],
            command: .init(
                executable: "/usr/local/bin/claude",
                environment: [
                    "ANTHROPIC_AUTH_TOKEN": .secretReference(.init(
                        id: "multiline",
                        storage: .sunShell
                    ))
                ]
            ),
            agentSecretStoreResolver: { _ in store }
        )
    }
}

@Test func processSupervisorWritesBootstrapFirstAndRedactsJSONAndStderr() async throws {
    let secret = "test-supervisor-secret-42bf91"
    let script = """
    IFS= read -r secret || exit 70
    IFS= read -r protocol || exit 71
    printf '{"secret":"%s","nested":{"value":"prefix-%s"},"protocol":"%s"}\\n' \
    "$secret" "$secret" "$protocol"
    printf 'stderr:%s\\n' "$secret" >&2
    """
    let specification = RemoteProcessSpecification(
        executableURL: URL(fileURLWithPath: "/bin/sh"),
        arguments: ["-c", script],
        environment: ["PATH": "/usr/bin:/bin"],
        bootstrapInput: Data("\(secret)\n".utf8),
        redactionSecrets: [secret]
    )
    #expect(!specification.arguments.joined().contains(secret))
    #expect(!(specification.environment?.values.joined().contains(secret) ?? false))

    let supervisor = RemoteAgentProcessSupervisor(outputFormat: .jsonLines)
    try await supervisor.start(specification)
    try await supervisor.writeLine(Data("protocol-after-bootstrap".utf8))
    await supervisor.closeInput()

    var json: RemoteJSONValue?
    var stderr = ""
    for try await event in supervisor.events {
        switch event {
        case .json(let value): json = value
        case .stderrLine(let value): stderr += value
        case .stdoutLine, .terminated: break
        }
    }

    #expect(json?["secret"]?.stringValue == AgentSecretRedactor.placeholder)
    #expect(json?["nested"]?["value"]?.stringValue == "prefix-\(AgentSecretRedactor.placeholder)")
    #expect(json?["protocol"]?.stringValue == "protocol-after-bootstrap")
    #expect(stderr == "stderr:\(AgentSecretRedactor.placeholder)")
    #expect(!stderr.contains(secret))
}

@Test func processSupervisorRedactsPlainStdoutLines() async throws {
    let secret = "test-line-secret-e0c371"
    let script = """
    IFS= read -r secret || exit 70
    printf 'stdout:%s\\n' "$secret"
    """
    let supervisor = RemoteAgentProcessSupervisor(outputFormat: .lines)
    try await supervisor.start(.init(
        executableURL: URL(fileURLWithPath: "/bin/sh"),
        arguments: ["-c", script],
        environment: ["PATH": "/usr/bin:/bin"],
        bootstrapInput: Data("\(secret)\n".utf8),
        redactionSecrets: [secret]
    ))
    await supervisor.closeInput()

    var stdout = ""
    for try await event in supervisor.events {
        if case .stdoutLine(let value) = event { stdout += value }
    }
    #expect(stdout == "stdout:\(AgentSecretRedactor.placeholder)")
    #expect(!stdout.contains(secret))
}

@Test func processSupervisorStreamsJSONBeforeTheChildClosesStdout() async throws {
    // The child must outlive the whole parallel suite run — stop() below
    // kills it immediately, so the long sleep never adds wall-clock time.
    let script = """
    printf '%s\\n' '{"type":"handshake","ready":true}'
    sleep 60
    """
    let supervisor = RemoteAgentProcessSupervisor(outputFormat: .jsonLines)
    try await supervisor.start(.init(
        executableURL: URL(fileURLWithPath: "/bin/sh"),
        arguments: ["-c", script],
        environment: ["PATH": "/usr/bin:/bin"]
    ))
    let recorder = RemoteProcessEventRecorder()
    let consumer = Task {
        do {
            for try await event in supervisor.events {
                await recorder.append(event)
            }
        } catch {
            await recorder.record(error)
        }
    }

    #expect(await waitUntil(timeout: .milliseconds(750)) {
        await recorder.hasReadyHandshake
    })
    #expect(await recorder.terminatedCount == 0)
    #expect(await recorder.errorDescription == nil)

    await supervisor.stop(gracePeriod: .zero)
    _ = await consumer.result
}

@Test func structuredRemoteAgentSSHUsesTheSavedCredentialThroughAskPass() throws {
    let store = MemorySecretStore()
    store.write(Data("saved-password".utf8), id: "host-secret")
    let host = HostProfile(
        name: "Password host",
        host: "example.test",
        username: "runner",
        authentication: .init(
            kind: .password,
            secretID: "host-secret",
            secretStorage: .sunShell
        )
    )
    let specification = try OpenSSHRemoteProcessInvocation.make(
        profile: host,
        jumpHosts: [],
        command: .init(executable: "/usr/bin/true"),
        credentialStoreOverride: store,
        askPassHelperPath: "/tmp/SunShellAskPass"
    )
    defer { specification.askPassBroker?.cancel() }

    #expect(specification.arguments.contains("BatchMode=no"))
    #expect(!specification.arguments.contains("BatchMode=yes"))
    #expect(specification.arguments.contains("NumberOfPasswordPrompts=1"))
    #expect(specification.environment?["SSH_ASKPASS"] == "/tmp/SunShellAskPass")
    #expect(specification.environment?["SSH_ASKPASS_REQUIRE"] == "force")
    #expect(specification.environment?["TASKSHELL_ASKPASS_TOKEN"]?.isEmpty == false)
    #expect(specification.askPassBroker != nil)
}

@Test func structuredAgentInteractiveAskPassDoesNotBypassHostKeyApproval() throws {
    let host = HostProfile(
        name: "First use",
        host: "new.example.test",
        username: "runner",
        authentication: .init(kind: .password),
        automaticallyTrustNewHostKeys: false
    )
    let specification = try OpenSSHRemoteProcessInvocation.make(
        profile: host,
        jumpHosts: [],
        command: .init(executable: "/usr/bin/true"),
        askPassHelperPath: "/tmp/SunShellAskPass",
        promptResponder: FixedAskPassResponder()
    )
    defer { specification.askPassBroker?.cancel() }

    #expect(specification.arguments.contains("BatchMode=no"))
    #expect(specification.arguments.contains("NumberOfPasswordPrompts=1"))
    #expect(specification.arguments.contains("PreferredAuthentications=keyboard-interactive,password"))
    #expect(specification.arguments.contains("PubkeyAuthentication=no"))
    #expect(!specification.arguments.contains("StrictHostKeyChecking=accept-new"))
    #expect(specification.askPassBroker != nil)
}

@Test func structuredAgentUsesManagedJumpHostRoute() throws {
    let jump = HostProfile(
        name: "Managed jump",
        host: "jump.example.test",
        username: "jump-user",
        authentication: .init(
            kind: .privateKey,
            privateKeyPath: "/managed/jump key"
        )
    )
    let target = HostProfile(
        name: "Agent target",
        host: "agent.example.test",
        port: 2200,
        username: "agent-user",
        authentication: .init(kind: .password)
    )
    let specification = try OpenSSHRemoteProcessInvocation.make(
        profile: target,
        jumpHosts: [jump],
        command: .init(executable: "/usr/bin/true"),
        askPassHelperPath: "/tmp/SunShellAskPass",
        promptResponder: FixedAskPassResponder()
    )
    defer { specification.askPassBroker?.cancel() }

    let route = try #require(specification.arguments.first(where: {
        $0.hasPrefix("ProxyCommand=")
    }))
    #expect(route.contains("/managed/jump key"))
    #expect(route.contains("jump-user@jump.example.test"))
    #expect(route.contains("agent.example.test:2200"))
    #expect(!specification.arguments.contains("-J"))
}

@Test func codexProbeRecognizesTerminalFallbackCapabilities() async throws {
    let runner = FixedRemoteCommandRunner(result: .init(
        status: 0,
        stdout: "path=/usr/local/bin/codex\nversion=codex-cli 1.2\nappServer=0\nexecJSON=0\ntmux=1\ngit=1",
        stderr: ""
    ))
    let driver = CodexRemoteAgentDriver(
        host: testHost(), runner: runner,
        processSpecificationBuilder: RejectingProcessBuilder()
    )

    let info = try await driver.probe()
    #expect(info.executableURL?.path == "/usr/local/bin/codex")
    #expect(info.capabilities.contains(.tmux))
    #expect(info.capabilities.contains(.git))
    #expect(!info.capabilities.contains(.appServer))
    #expect(!info.capabilities.contains(.execJSON))
}

@Test func codexStructuredExecSupportsNonGitDirectoryAndKeepsPromptOnStdin() throws {
    let profileID = UUID(uuid: (
        0x81, 0xD5, 0xEA, 0x6E, 0xB8, 0x8D, 0x44, 0xCF,
        0x9D, 0xA7, 0x35, 0x2D, 0x6B, 0x81, 0x5A, 0x10
    ))
    let secretReference = AgentSecretReference(
        id: "codex-native-api-key",
        storage: .keychain
    )
    let configuration = AgentLaunchConfiguration(
        backend: .codexCLI,
        workingDirectory: "/root",
        model: "custom-responses-model",
        effort: "high",
        approvalPolicy: .onRequest,
        sandboxPolicy: .readOnly,
        additionalDirectories: ["/srv/shared"],
        apiProfile: .init(
            profileID: profileID,
            name: "Responses Gateway",
            backend: .codexCLI,
            baseURL: "https://gateway.example/v1",
            modelID: "custom-responses-model",
            secretReference: secretReference
        )
    )

    let command = try CodexRemoteAgentDriver.structuredExecCommand(
        configuration: configuration,
        executablePath: "/usr/local/bin/codex"
    )
    let expectedGlobalArguments = try AgentAPICommandConfiguration.codexGlobalArguments(
        for: configuration
    )

    #expect(command.executable == "/usr/local/bin/codex")
    #expect(command.arguments == expectedGlobalArguments + [
        "--sandbox", "read-only",
        "--ask-for-approval", "on-request",
        "--model", "custom-responses-model",
        "--config", "model_reasoning_effort=high",
        "--add-dir", "/srv/shared",
        "exec", "--json", "--skip-git-repo-check", "-"
    ])
    #expect(command.environment["SUNSHELL_CODEX_API_KEY"] == .secretReference(secretReference))
    #expect(!command.arguments.contains("inspect this directory"))
}

@Test func codexStructuredExecResumeKeepsFollowUpPromptOffArguments() throws {
    let configuration = AgentLaunchConfiguration(
        backend: .codexCLI,
        workingDirectory: "/root",
        model: "gpt-test",
        approvalPolicy: .never,
        sandboxPolicy: .readOnly
    )
    let command = try CodexRemoteAgentDriver.structuredExecResumeCommand(
        configuration: configuration,
        executablePath: "/usr/local/bin/codex",
        externalSessionID: "019c1234-5678-7890-abcd-ef0123456789"
    )
    let expectedGlobalArguments = try AgentAPICommandConfiguration.codexGlobalArguments(
        for: configuration
    )

    #expect(command.arguments == expectedGlobalArguments + [
        "--sandbox", "read-only",
        "--ask-for-approval", "never",
        "--model", "gpt-test",
        "exec", "resume", "--json", "--skip-git-repo-check",
        "019c1234-5678-7890-abcd-ef0123456789", "-"
    ])
    #expect(!command.arguments.contains("follow up without replay"))
}

@Test func codexExecThreadStartedFixtureRejectsUnsafeIdentifiers() {
    let valid: RemoteJSONValue = .object([
        "type": .string("thread.started"),
        "thread_id": .string("019c1234-5678-7890-abcd-ef0123456789")
    ])
    let controlCharacter: RemoteJSONValue = .object([
        "type": .string("thread.started"),
        "thread_id": .string("thread\n--last")
    ])
    let oversized: RemoteJSONValue = .object([
        "type": .string("thread.started"),
        "thread_id": .string(String(repeating: "a", count: 513))
    ])
    let missing: RemoteJSONValue = .object([
        "type": .string("thread.started")
    ])

    #expect(CodexRemoteAgentDriver.execThreadIdentifier(in: valid)
            == "019c1234-5678-7890-abcd-ef0123456789")
    #expect(CodexRemoteAgentDriver.execThreadIdentifier(in: controlCharacter) == nil)
    #expect(CodexRemoteAgentDriver.execThreadIdentifier(in: oversized) == nil)
    #expect(CodexRemoteAgentDriver.execThreadIdentifier(in: missing) == nil)
    #expect(CodexRemoteAgentDriver.validExecSessionIdentifier("--last") == nil)
    #expect(CodexRemoteAgentDriver.validExecSessionIdentifier("opaque-thread") == nil)
    #expect(CodexRemoteAgentDriver.validSessionIdentifier("opaque-thread") == "opaque-thread")
    #expect(AgentEventStateReducer.sessionState(
        after: .turnCompleted,
        current: .running,
        hasResumableSession: CodexRemoteAgentDriver.execThreadIdentifier(in: missing) != nil
    ) == .completed)
    #expect(throws: RemoteAgentRuntimeError.invalidRemoteCommand(
        "invalid Codex thread identifier"
    )) {
        try CodexRemoteAgentDriver.structuredExecResumeCommand(
            configuration: .init(
                backend: .codexCLI,
                workingDirectory: "/root"
            ),
            executablePath: "/usr/local/bin/codex",
            externalSessionID: "unsafe\n--last"
        )
    }
}

@Test func codexExecFallbackKeepsOneEventStreamAcrossTwoProcesses() async throws {
    let directory = temporaryDirectory("codex-exec-resume")
    try FileManager.default.createDirectory(
        at: directory,
        withIntermediateDirectories: true
    )
    defer { try? FileManager.default.removeItem(at: directory) }
    let builder = CodexExecFixtureProcessBuilder(directory: directory)
    let runner = FixedRemoteCommandRunner(result: .init(
        status: 0,
        stdout: """
        path=/usr/local/bin/codex
        version=codex-cli 0.144.6
        appServer=0
        execJSON=1
        tmux=0
        git=0
        """,
        stderr: ""
    ))
    let driver = CodexRemoteAgentDriver(
        host: testHost(),
        runner: runner,
        processSpecificationBuilder: builder
    )
    let info = try await driver.probe()
    #expect(info.capabilities.contains(.execJSON))
    #expect(info.capabilities.contains(.resume))
    let firstPrompt = "first prompt only"
    let secondPrompt = "second prompt only"
    var session = AgentSession(
        workspaceID: UUID(),
        hostID: testHost().id,
        configuration: .init(backend: .codexCLI, workingDirectory: "/root"),
        state: .starting
    )
    session.turns = [AgentTurn(prompt: firstPrompt, state: .running)]

    let handle = try await driver.start(session: session)
    let stream = await driver.events(for: handle)
    let recorder = AgentEventRecorder()
    let consumer = Task {
        do {
            for try await event in stream {
                await recorder.append(event)
            }
        } catch {
            await recorder.record(error)
        }
    }
    defer {
        consumer.cancel()
    }

    do {
        try await driver.send(.prompt("must not overlap"), to: handle)
        Issue.record("Expected the active exec turn to reject a concurrent prompt")
    } catch let error as RemoteAgentRuntimeError {
        #expect(error == .turnAlreadyRunning)
    }

    #expect(await waitUntil {
        FileManager.default.fileExists(
            atPath: builder.completionMarkerURL(for: 0).path
        )
    })
    // The JSON turn.completed fixture has been written, but the child remains
    // alive behind a deterministic gate. Idle/completed must wait for actual
    // process termination.
    #expect(await recorder.completionCount == 0)
    _ = FileManager.default.createFile(
        atPath: builder.releaseURL(for: 0).path,
        contents: Data()
    )
    #expect(await waitUntil { await recorder.completionCount == 1 })
    #expect(await recorder.externalSessionIDs == [builder.threadID])

    try await driver.send(.prompt(secondPrompt), to: handle)
    #expect(await waitUntil {
        FileManager.default.fileExists(
            atPath: builder.completionMarkerURL(for: 1).path
        )
    })
    #expect(await recorder.completionCount == 1)
    _ = FileManager.default.createFile(
        atPath: builder.releaseURL(for: 1).path,
        contents: Data()
    )
    #expect(await waitUntil { await recorder.completionCount == 2 })

    let commands = builder.commands
    #expect(commands.count == 2)
    #expect(commands[0].arguments.suffix(4) == [
        "exec", "--json", "--skip-git-repo-check", "-"
    ])
    #expect(commands[1].arguments.suffix(6) == [
        "exec", "resume", "--json", "--skip-git-repo-check",
        builder.threadID, "-"
    ])
    #expect(!commands[0].arguments.contains(firstPrompt))
    #expect(!commands[1].arguments.contains(firstPrompt))
    #expect(!commands[1].arguments.contains(secondPrompt))
    #expect(try String(contentsOf: builder.promptURL(for: 0), encoding: .utf8)
            == firstPrompt)
    #expect(try String(contentsOf: builder.promptURL(for: 1), encoding: .utf8)
            == secondPrompt)
    #expect(await recorder.errorDescription == nil)

    await driver.close(handle, force: true)
    _ = await consumer.result
}

@Test func codexDormantExecResumeRejectsPromptAfterInterruptWithoutLaunching() async throws {
    let directory = temporaryDirectory("codex-exec-interrupt")
    try FileManager.default.createDirectory(
        at: directory,
        withIntermediateDirectories: true
    )
    defer { try? FileManager.default.removeItem(at: directory) }
    let builder = CodexExecFixtureProcessBuilder(directory: directory)
    let host = testHost()
    let driver = CodexRemoteAgentDriver(
        host: host,
        runner: FixedRemoteCommandRunner(result: .init(
            status: 0,
            stdout: """
            path=/usr/local/bin/codex
            version=codex-cli 0.144.6
            appServer=0
            execJSON=1
            tmux=0
            git=0
            """,
            stderr: ""
        )),
        processSpecificationBuilder: builder
    )
    let session = AgentSession(
        workspaceID: UUID(),
        hostID: host.id,
        externalSessionID: builder.threadID,
        configuration: .init(backend: .codexCLI, workingDirectory: "/root"),
        state: .interrupted
    )

    let handle = try await driver.resume(session: session)
    await driver.interrupt(handle)
    do {
        try await driver.send(.prompt("must not start"), to: handle)
        Issue.record("Expected interrupted exec resume to reject a prompt")
    } catch let error as RemoteAgentRuntimeError {
        #expect(error == .processNotRunning)
    }
    #expect(builder.commands.isEmpty)
    await driver.close(handle, force: true)
}

@Test func codexCancelledProvisionalStartDoesNotLaunchAProcess() async throws {
    let directory = temporaryDirectory("codex-cancelled-start")
    try FileManager.default.createDirectory(
        at: directory,
        withIntermediateDirectories: true
    )
    defer { try? FileManager.default.removeItem(at: directory) }
    let builder = CodexExecFixtureProcessBuilder(directory: directory)
    let host = testHost()
    let driver = CodexRemoteAgentDriver(
        host: host,
        runner: FixedRemoteCommandRunner(result: .init(
            status: 0,
            stdout: """
            path=/usr/local/bin/codex
            version=codex-cli 0.144.6
            appServer=0
            execJSON=1
            tmux=0
            git=0
            """,
            stderr: ""
        )),
        processSpecificationBuilder: builder
    )
    var session = AgentSession(
        workspaceID: UUID(),
        hostID: host.id,
        configuration: .init(backend: .codexCLI, workingDirectory: "/root"),
        state: .starting
    )
    session.turns = [AgentTurn(prompt: "must not start", state: .running)]
    let provisional = AgentDriverSession(id: session.id, hostID: host.id)

    await driver.close(provisional, force: true)
    do {
        _ = try await driver.start(session: session)
        Issue.record("Expected a cancelled provisional start to stay cancelled")
    } catch let error as RemoteAgentRuntimeError {
        #expect(error == .processNotRunning)
    }
    #expect(builder.commands.isEmpty)
}

@Test func codexAppServerRejectsASecondPromptWhileTheTurnIsActive() async throws {
    let host = testHost()
    let driver = CodexRemoteAgentDriver(
        host: host,
        runner: FixedRemoteCommandRunner(result: .init(
            status: 0,
            stdout: """
            path=/usr/local/bin/codex
            version=codex-cli app-server fixture
            appServer=1
            execJSON=0
            tmux=0
            git=0
            """,
            stderr: ""
        )),
        processSpecificationBuilder: CodexAppServerFixtureProcessBuilder(
            behavior: .stayActive
        )
    )
    var session = AgentSession(
        workspaceID: UUID(),
        hostID: host.id,
        configuration: .init(backend: .codexCLI, workingDirectory: "/root"),
        state: .starting
    )
    session.turns = [AgentTurn(prompt: "first prompt", state: .running)]

    let handle = try await driver.start(session: session)
    do {
        try await driver.send(.prompt("must not overlap"), to: handle)
        Issue.record("Expected app-server to reject a concurrent prompt")
    } catch let error as RemoteAgentRuntimeError {
        #expect(error == .turnAlreadyRunning)
    }
    await driver.close(handle, force: true)
}

@Test func codexAppServerCleanExitFailsAnActiveTurnInsteadOfCompletingIt() async throws {
    let host = testHost()
    let driver = CodexRemoteAgentDriver(
        host: host,
        runner: FixedRemoteCommandRunner(result: .init(
            status: 0,
            stdout: """
            path=/usr/local/bin/codex
            version=codex-cli app-server fixture
            appServer=1
            execJSON=0
            tmux=0
            git=0
            """,
            stderr: ""
        )),
        processSpecificationBuilder: CodexAppServerFixtureProcessBuilder(
            behavior: .exitWhileActive
        )
    )
    var session = AgentSession(
        workspaceID: UUID(),
        hostID: host.id,
        configuration: .init(backend: .codexCLI, workingDirectory: "/root"),
        state: .starting
    )
    session.turns = [AgentTurn(prompt: "active turn", state: .running)]

    let handle = try await driver.start(session: session)
    let stream = await driver.events(for: handle)
    let recorder = AgentEventRecorder()
    let consumer = Task {
        do {
            for try await event in stream {
                await recorder.append(event)
            }
        } catch {
            await recorder.record(error)
        }
    }

    #expect(await waitUntil {
        await recorder.failedDescriptions.count == 1
    })
    _ = await consumer.result
    #expect(await recorder.completionCount == 0)
    #expect(await recorder.failedDescriptions == [
        "Codex app-server disconnected before the current turn completed."
    ])
    #expect(await recorder.errorDescription == nil)
    await driver.close(handle, force: true)
}

@Test func codexAppServerCleanExitAfterACompletedTurnIsNotSilent() async throws {
    let host = testHost()
    let driver = CodexRemoteAgentDriver(
        host: host,
        runner: FixedRemoteCommandRunner(result: .init(
            status: 0,
            stdout: """
            path=/usr/local/bin/codex
            version=codex-cli app-server fixture
            appServer=1
            execJSON=0
            tmux=0
            git=0
            """,
            stderr: ""
        )),
        processSpecificationBuilder: CodexAppServerFixtureProcessBuilder(
            behavior: .completeThenExit
        )
    )
    var session = AgentSession(
        workspaceID: UUID(),
        hostID: host.id,
        configuration: .init(backend: .codexCLI, workingDirectory: "/root"),
        state: .starting
    )
    session.turns = [AgentTurn(prompt: "complete first", state: .running)]

    let handle = try await driver.start(session: session)
    let stream = await driver.events(for: handle)
    let recorder = AgentEventRecorder()
    let consumer = Task {
        do {
            for try await event in stream {
                await recorder.append(event)
            }
        } catch {
            await recorder.record(error)
        }
    }

    #expect(await waitUntil {
        await recorder.failedDescriptions.count == 1
    })
    _ = await consumer.result
    #expect(await recorder.completionCount == 1)
    #expect(await recorder.failedDescriptions == [
        "Codex app-server disconnected with status 0."
    ])
    #expect(AgentEventStateReducer.turnState(
        after: .failed("Codex app-server disconnected with status 0."),
        current: .completed
    ) == .completed)
    #expect(await recorder.errorDescription == nil)
    await driver.close(handle, force: true)
}

@Test func lateOutputCannotReopenFinishedAgentStates() {
    let lateEvents: [AgentEventKind] = [
        .commandOutput(commandID: "codex", stream: .stderr, text: "late diagnostic"),
        .toolOutput(toolID: "tool", stream: .stdout, text: "late output"),
        .usage(.init(inputTokens: 1, outputTokens: 2))
    ]

    for event in lateEvents {
        #expect(AgentEventStateReducer.sessionState(
            after: event,
            current: .failed,
            hasResumableSession: false
        ) == .failed)
        #expect(AgentEventStateReducer.sessionState(
            after: event,
            current: .completed,
            hasResumableSession: false
        ) == .completed)
        #expect(AgentEventStateReducer.sessionState(
            after: event,
            current: .idle,
            hasResumableSession: true
        ) == .idle)
        #expect(AgentEventStateReducer.turnState(
            after: event,
            current: .failed
        ) == .failed)
        #expect(AgentEventStateReducer.turnState(
            after: event,
            current: .completed
        ) == .completed)
    }
}

@Test func explicitAgentStateEventsStillAdvanceTheStateMachine() {
    let approvalID = UUID()
    let request = AgentApprovalRequest(
        id: approvalID,
        kind: .command,
        title: "Run command",
        detail: "Inspect the repository"
    )

    #expect(AgentEventStateReducer.sessionState(
        after: .approvalRequested(request),
        current: .running,
        hasResumableSession: true
    ) == .awaitingApproval)
    #expect(AgentEventStateReducer.sessionState(
        after: .approvalResolved(requestID: approvalID, decision: .approveOnce),
        current: .awaitingApproval,
        hasResumableSession: true
    ) == .running)
    #expect(AgentEventStateReducer.sessionState(
        after: .turnCompleted,
        current: .running,
        hasResumableSession: true
    ) == .idle)
    #expect(AgentEventStateReducer.sessionState(
        after: .turnCompleted,
        current: .running,
        hasResumableSession: false
    ) == .completed)
    #expect(AgentEventStateReducer.sessionState(
        after: .failed("Codex exited with status 1."),
        current: .running,
        hasResumableSession: false
    ) == .failed)
}

private struct FixedAskPassResponder: AskPassPromptResponding {
    func response(to prompt: AskPassPrompt) async throws -> Data {
        Data((prompt.kind == .hostKeyConfirmation ? "yes" : "password").utf8)
    }
}

@Test func claudeProbeDoesNotHideSSHAuthenticationFailure() async throws {
    let runner = FixedRemoteCommandRunner(result: .init(
        status: 255, stdout: "", stderr: "Permission denied (publickey)."
    ))
    let driver = ClaudeRemoteAgentDriver(
        host: testHost(), runner: runner,
        processSpecificationBuilder: RejectingProcessBuilder()
    )

    do {
        _ = try await driver.probe()
        Issue.record("Expected the SSH failure to propagate")
    } catch let error as RemoteAgentRuntimeError {
        #expect(error == .remoteCommandFailed(
            status: 255, message: "Permission denied (publickey)."
        ))
    }
}

@Test func codexAppServerRequestsUseJSONLProtocolShapes() {
    let configuration = AgentLaunchConfiguration(
        backend: .codexCLI, workingDirectory: "/srv/project",
        effort: "high",
        approvalPolicy: .onRequest, sandboxPolicy: .workspaceWrite
    )
    let start = CodexRemoteAgentDriver.threadStart(configuration: configuration)
    #expect(start["method"]?.stringValue == "thread/start")
    #expect(start["params"]?["cwd"]?.stringValue == "/srv/project")
    #expect(start["params"]?["approvalPolicy"]?.stringValue == "on-request")
    #expect(start["params"]?["sandbox"]?.stringValue == "workspace-write")
    #expect(start["params"]?["config"]?["model_reasoning_effort"]?.stringValue == "high")

    let turn = CodexRemoteAgentDriver.turnStart(
        id: 3, threadID: "thread-1", prompt: "inspect only"
    )
    #expect(turn["method"]?.stringValue == "turn/start")
    #expect(turn["params"]?["threadId"]?.stringValue == "thread-1")
    #expect(turn["params"]?["input"]?.arrayValue?.first?["text"]?.stringValue == "inspect only")

    let interrupt = CodexRemoteAgentDriver.turnInterrupt(
        id: 4, threadID: "thread-1", turnID: "turn-1"
    )
    #expect(interrupt["method"]?.stringValue == "turn/interrupt")
    #expect(interrupt["params"]?["turnId"]?.stringValue == "turn-1")
}

@Test func codexJSONLFixturesNormalizeDeltasCommandsUsageAndUnknownEvents() {
    let delta: RemoteJSONValue = .object([
        "method": .string("item/agentMessage/delta"),
        "params": .object(["itemId": .string("message-1"), "delta": .string("hello")])
    ])
    #expect(CodexRemoteAgentDriver.normalizedEvents(delta, redacting: [])
            == [.assistantTextDelta("hello")])

    let command: RemoteJSONValue = .object([
        "method": .string("item/started"),
        "params": .object(["item": .object([
            "id": .string("command-1"), "type": .string("commandExecution"),
            "command": .array([.string("printf"), .string("secret-value")]),
            "cwd": .string("/srv/project")
        ])])
    ])
    #expect(CodexRemoteAgentDriver.normalizedEvents(command, redacting: ["secret-value"])
            == [.commandStarted(.init(
                id: "command-1", redactedCommand: "printf <redacted>",
                workingDirectory: "/srv/project"
            ))])

    let usage: RemoteJSONValue = .object([
        "method": .string("thread/tokenUsage/updated"),
        "params": .object(["tokenUsage": .object(["total": .object([
            "inputTokens": .number(12), "outputTokens": .number(7),
            "cachedInputTokens": .number(2)
        ])])])
    ])
    #expect(CodexRemoteAgentDriver.normalizedEvents(usage, redacting: [])
            == [.usage(.init(inputTokens: 12, outputTokens: 7, cachedInputTokens: 2))])

    let unknown: RemoteJSONValue = .object([
        "method": .string("future/event"), "params": .object(["newField": .bool(true)])
    ])
    #expect(CodexRemoteAgentDriver.normalizedEvents(unknown, redacting: []).isEmpty)
}

@Test func claudeStreamJSONFindsPersistedSessionIdentifiers() {
    let topLevel: RemoteJSONValue = .object([
        "type": .string("system"), "session_id": .string("claude-session-1")
    ])
    let nested: RemoteJSONValue = .object([
        "type": .string("assistant"),
        "message": .object(["session_id": .string("claude-session-2")])
    ])
    #expect(ClaudeRemoteAgentDriver.sessionIdentifier(in: topLevel) == "claude-session-1")
    #expect(ClaudeRemoteAgentDriver.sessionIdentifier(in: nested) == "claude-session-2")
}

@Test func claudeTerminalWriteModeUsesInteractiveManualApprovals() throws {
    let configuration = AgentLaunchConfiguration(
        backend: .claudeCode, workingDirectory: "/srv/project",
        sandboxPolicy: .workspaceWrite
    )
    let command = try ClaudeRemoteAgentDriver.terminalCommand(
        configuration: configuration, externalSessionID: nil,
        executablePath: "/usr/local/bin/claude"
    )
    #expect(command.arguments == ["--permission-mode", "manual"])
}

@MainActor
@Test func agentManagerProbesOnlyTheSelectedBackendAndCachesIt() async throws {
    let recorder = ProbeRecorder()
    let directory = temporaryDirectory("agent-probe")
    defer { try? FileManager.default.removeItem(at: directory) }
    let manager = AgentManager(
        store: AgentSessionStore(baseDirectory: directory),
        driverFactory: RecordingDriverFactory(recorder: recorder)
    )
    let host = testHost()

    _ = try await manager.probe(backend: .codexCLI, host: host)
    _ = try await manager.probe(backend: .codexCLI, host: host)
    #expect(await recorder.values == [.codexCLI])

    _ = try await manager.probe(backend: .codexCLI, host: host, force: true)
    #expect(await recorder.values == [.codexCLI, .codexCLI])
}

@MainActor
@Test func agentManagerSynchronizesStreamedSessionMetadataBeforeNextSend() async throws {
    let directory = temporaryDirectory("agent-streamed-metadata")
    defer { try? FileManager.default.removeItem(at: directory) }
    let recorder = MetadataDriverRecorder()
    let manager = AgentManager(
        store: AgentSessionStore(baseDirectory: directory),
        driverFactory: MetadataDriverFactory(recorder: recorder)
    )
    let host = testHost()
    let sessionID = try await manager.start(
        configuration: .init(
            backend: .codexCLI,
            workingDirectory: "/root"
        ),
        workspaceID: UUID(),
        host: host,
        prompt: "first"
    )

    #expect(await waitUntil {
        await MainActor.run {
            manager.sessions.first(where: { $0.id == sessionID })?.state == .idle
        }
    })
    #expect(manager.sessions.first(where: { $0.id == sessionID })?.externalSessionID
            == MetadataDriver.threadID)

    try await manager.send(.prompt("follow up"), to: sessionID)
    #expect(await recorder.sentExternalSessionIDs == [MetadataDriver.threadID])
    do {
        try await manager.send(.prompt("overlapping follow up"), to: sessionID)
        Issue.record("Expected AgentManager to reject a second active turn")
    } catch let error as RemoteAgentRuntimeError {
        #expect(error == .turnAlreadyRunning)
    }
    #expect(manager.sessions.first(where: { $0.id == sessionID })?.turns.count == 2)
    await manager.shutdown()
}

@MainActor
@Test func terminalAgentSessionSurvivesDetachWithItsTmuxIdentity() async throws {
    let directory = temporaryDirectory("agent-terminal-store")
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = AgentSessionStore(baseDirectory: directory)
    let host = testHost()
    let workspaceID = UUID()
    let identity = TmuxSessionIdentity()
    let configuration = AgentLaunchConfiguration(
        backend: .codexCLI, workingDirectory: "/srv/repository"
    )
    var session = AgentSession(
        workspaceID: workspaceID, hostID: host.id, experience: .terminal,
        driverInfo: .init(
            backend: .codexCLI,
            executableURL: URL(fileURLWithPath: "/usr/local/bin/codex"),
            version: "codex-cli 1.2", capabilities: [.tmux, .git]
        ),
        configuration: configuration, state: .running
    )
    let launch = RemoteAgentLaunch(
        agentSessionID: session.id,
        backend: .codexCLI,
        command: .init(executable: "/usr/local/bin/codex"),
        workingDirectory: configuration.workingDirectory,
        persistence: .tmux(identity), restoreBehavior: .ask
    )
    session.terminalLaunch = launch
    let first = AgentManager(store: store)
    try await first.registerTerminalSession(session)

    let restored = AgentManager(store: store)
    await restored.load()
    let value = try #require(restored.sessions.first)
    #expect(value.experience == .terminal)
    #expect(value.state == .idle)
    #expect(value.terminalLaunch?.agentSessionID == session.id)
    #expect(value.terminalLaunch?.persistence == .tmux(identity))
    #expect(value.driverInfo?.version == "codex-cli 1.2")
    #expect(restored.terminalLaunch(for: session.id) == value.terminalLaunch)
}

@MainActor
@Test func directTerminalAgentRestoresAsInterrupted() async throws {
    let directory = temporaryDirectory("agent-direct-store")
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = AgentSessionStore(baseDirectory: directory)
    let configuration = AgentLaunchConfiguration(backend: .claudeCode, workingDirectory: ".")
    var session = AgentSession(
        workspaceID: UUID(), hostID: UUID(), experience: .terminal,
        configuration: configuration, state: .running
    )
    session.terminalLaunch = RemoteAgentLaunch(
        agentSessionID: session.id, backend: .claudeCode,
        command: .init(executable: "/usr/bin/claude"), persistence: .direct,
        restoreBehavior: .reattach
    )
    let first = AgentManager(store: store)
    try await first.registerTerminalSession(session)

    let restored = AgentManager(store: store)
    await restored.load()
    #expect(restored.sessions.first?.state == .interrupted)
    #expect(restored.sessions.first?.terminalLaunch?.effectiveRestoreBehavior == .never)
}

@MainActor
@Test func nativeIdleAgentRestoresAsInterruptedWithoutAProcess() async throws {
    let directory = temporaryDirectory("agent-native-idle")
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = AgentSessionStore(baseDirectory: directory)
    let session = AgentSession(
        workspaceID: UUID(), hostID: UUID(),
        configuration: .init(backend: .codexCLI, workingDirectory: "/srv/project"),
        state: .idle
    )
    try await store.save(.init(sessions: [session]))

    let manager = AgentManager(store: store)
    await manager.load()
    #expect(manager.sessions.first?.state == .interrupted)
}

@MainActor
@Test func runningNativePromptDefaultsToASteerQueueEntry() async throws {
    let directory = temporaryDirectory("native-steer-manager")
    defer { try? FileManager.default.removeItem(at: directory) }
    let recorder = NativeInputRecorder()
    let manager = AgentManager(
        store: AgentSessionStore(baseDirectory: directory),
        nativeDriverFactory: RecordingNativeDriverFactory(recorder: recorder)
    )
    let configuration = AgentLaunchConfiguration(
        backend: .sunShellNative,
        workingDirectory: directory.path,
        model: "model",
        aiProviderProfile: .init(
            profileID: UUID(),
            name: "Provider",
            baseURL: try #require(URL(string: "https://example.test/v1")),
            dialect: .responses,
            modelID: "model"
        )
    )
    let sessionID = try await manager.start(
        configuration: configuration,
        workspaceID: UUID(),
        prompt: "initial"
    )
    try await manager.send(.prompt("change direction"), to: sessionID)

    let inputs = await recorder.inputs
    let queued = try #require(inputs.last)
    guard case .enqueue(let input) = queued else {
        Issue.record("Expected a queued Native input")
        return
    }
    #expect(input.kind == .steer)
    #expect(input.prompt == "change direction")

    let approvalID = UUID()
    try await manager.respondApproval(
        sessionID: sessionID,
        requestID: approvalID,
        decision: .approveOnce
    )
    let approvalInputs = await recorder.inputs
    #expect(approvalInputs.contains {
        $0 == .approval(
            requestID: approvalID,
            decision: .approveOnce
        )
    })
    #expect(!manager.events(for: sessionID).contains {
        if case .approvalResolved(requestID: approvalID, decision: .approveOnce) = $0.kind {
            return true
        }
        return false
    })
    await manager.shutdown()
}

@MainActor
@Test func agentManagerRejectsResumeTargetMismatch() async throws {
    let directory = temporaryDirectory("native-resume-target")
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = AgentSessionStore(baseDirectory: directory)
    let host = testHost()
    let remoteSession = AgentSession(
        workspaceID: UUID(),
        hostID: host.id,
        configuration: .init(
            backend: .sunShellNative,
            workingDirectory: "/srv/project"
        ),
        state: .interrupted
    )
    let localSession = AgentSession(
        workspaceID: UUID(),
        configuration: .init(
            backend: .sunShellNative,
            workingDirectory: directory.path
        ),
        state: .interrupted
    )
    try await store.save(.init(sessions: [remoteSession, localSession]))
    let manager = AgentManager(store: store)
    await manager.load()

    do {
        try await manager.resume(remoteSession.id)
        Issue.record("Expected a remote session to require its captured host")
    } catch let error as RemoteAgentRuntimeError {
        #expect(error == .capabilityUnavailable(
            "the SSH host captured by this Agent session"
        ))
    }
    do {
        try await manager.resume(localSession.id, host: host)
        Issue.record("Expected a local session to reject an SSH target")
    } catch let error as RemoteAgentRuntimeError {
        #expect(error == .capabilityUnavailable(
            "local execution for this Agent session"
        ))
    }
}

private actor ProbeRecorder {
    private(set) var values: [AgentBackendKind] = []

    func record(_ backend: AgentBackendKind) { values.append(backend) }
}

private actor NativeInputRecorder {
    private(set) var inputs: [AgentInput] = []

    func record(_ input: AgentInput) {
        inputs.append(input)
    }
}

private struct RecordingNativeDriverFactory: NativeAgentDriverFactory {
    let recorder: NativeInputRecorder

    func makeDriver(
        host _: HostProfile?,
        jumpHosts _: [HostProfile]
    ) throws -> any AgentDriver {
        RecordingNativeDriver(recorder: recorder)
    }
}

private struct RecordingNativeDriver: AgentDriver {
    let backend = AgentBackendKind.sunShellNative
    let recorder: NativeInputRecorder

    func probe() async throws -> AgentDriverInfo {
        .init(
            backend: .sunShellNative,
            version: "1",
            capabilities: [.inputQueue, .localExecution]
        )
    }

    func start(session: AgentSession) async throws -> AgentDriverSession {
        .init(
            id: session.id,
            hostID: session.hostID,
            externalSessionID: "native-test"
        )
    }

    func resume(session: AgentSession) async throws -> AgentDriverSession {
        try await start(session: session)
    }

    func send(_ input: AgentInput, to _: AgentDriverSession) async throws {
        await recorder.record(input)
    }

    func events(
        for _: AgentDriverSession
    ) async -> AsyncThrowingStream<AgentEvent, Error> {
        AsyncThrowingStream { _ in }
    }

    func close(_: AgentDriverSession, force _: Bool) async {}
}

private struct RecordingDriverFactory: RemoteAgentDriverFactory {
    let recorder: ProbeRecorder

    func makeDriver(backend: AgentBackendKind, host _: HostProfile,
                    jumpHosts _: [HostProfile]) throws -> any AgentDriver {
        RecordingDriver(backend: backend, recorder: recorder)
    }
}

private struct RecordingDriver: AgentDriver {
    let backend: AgentBackendKind
    let recorder: ProbeRecorder

    func probe() async throws -> AgentDriverInfo {
        await recorder.record(backend)
        return AgentDriverInfo(
            backend: backend, executableURL: URL(fileURLWithPath: "/usr/bin/agent"),
            version: "test"
        )
    }

    func start(session: AgentSession) async throws -> AgentDriverSession {
        .init(id: session.id, hostID: session.hostID)
    }

    func resume(session: AgentSession) async throws -> AgentDriverSession {
        .init(id: session.id, hostID: session.hostID)
    }

    func send(_: AgentInput, to _: AgentDriverSession) async throws {}

    func events(for _: AgentDriverSession) async -> AsyncThrowingStream<AgentEvent, Error> {
        AsyncThrowingStream { $0.finish() }
    }

    func close(_: AgentDriverSession, force _: Bool) async {}
}

private actor MetadataDriverRecorder {
    private(set) var sentExternalSessionIDs: [String?] = []

    func record(_ identifier: String?) {
        sentExternalSessionIDs.append(identifier)
    }
}

private struct MetadataDriverFactory: RemoteAgentDriverFactory {
    let recorder: MetadataDriverRecorder

    func makeDriver(
        backend _: AgentBackendKind,
        host _: HostProfile,
        jumpHosts _: [HostProfile]
    ) throws -> any AgentDriver {
        MetadataDriver(recorder: recorder)
    }
}

private struct MetadataDriver: AgentDriver {
    static let threadID = "019c1234-5678-7890-abcd-ef0123456789"

    let backend = AgentBackendKind.codexCLI
    let recorder: MetadataDriverRecorder

    func probe() async throws -> AgentDriverInfo {
        .init(
            backend: backend,
            executableURL: URL(fileURLWithPath: "/usr/local/bin/codex"),
            version: "codex-cli test",
            capabilities: [.execJSON, .resume]
        )
    }

    func start(session: AgentSession) async throws -> AgentDriverSession {
        .init(id: session.id, hostID: session.hostID)
    }

    func resume(session: AgentSession) async throws -> AgentDriverSession {
        .init(
            id: session.id,
            hostID: session.hostID,
            externalSessionID: session.externalSessionID
        )
    }

    func send(_ input: AgentInput, to session: AgentDriverSession) async throws {
        if case .prompt = input {
            await recorder.record(session.externalSessionID)
        }
    }

    func events(
        for session: AgentDriverSession
    ) async -> AsyncThrowingStream<AgentEvent, Error> {
        AsyncThrowingStream { continuation in
            continuation.yield(.init(
                sessionID: session.id,
                sequence: 0,
                kind: .sessionMetadata(externalSessionID: Self.threadID)
            ))
            continuation.yield(.init(
                sessionID: session.id,
                sequence: 1,
                kind: .turnCompleted
            ))
            continuation.finish()
        }
    }

    func close(_: AgentDriverSession, force _: Bool) async {}
}

private struct FixedRemoteCommandRunner: RemoteAgentCommandRunning {
    var result: RemoteAgentCommandResult

    func run(_: RemoteAgentCommand, workingDirectory _: String?) async throws -> RemoteAgentCommandResult {
        result
    }
}

private struct RejectingProcessBuilder: RemoteAgentProcessSpecificationBuilding {
    func make(command _: RemoteAgentCommand,
              workingDirectory _: String?) throws -> RemoteProcessSpecification {
        throw RemoteAgentRuntimeError.processNotRunning
    }
}

private final class CodexExecFixtureProcessBuilder:
    RemoteAgentProcessSpecificationBuilding,
    @unchecked Sendable {
    let threadID = "019c1234-5678-7890-abcd-ef0123456789"

    private let lock = NSLock()
    private let directory: URL
    private var recordedCommands: [RemoteAgentCommand] = []

    init(directory: URL) {
        self.directory = directory
    }

    var commands: [RemoteAgentCommand] {
        lock.withLock { recordedCommands }
    }

    func promptURL(for index: Int) -> URL {
        directory.appending(path: "prompt-\(index).txt")
    }

    func completionMarkerURL(for index: Int) -> URL {
        directory.appending(path: "completed-json-\(index)")
    }

    func releaseURL(for index: Int) -> URL {
        directory.appending(path: "release-\(index)")
    }

    func make(
        command: RemoteAgentCommand,
        workingDirectory _: String?
    ) throws -> RemoteProcessSpecification {
        let index = lock.withLock {
            let index = recordedCommands.count
            recordedCommands.append(command)
            return index
        }
        let script = """
        prompt=$(cat)
        printf '%s' "$prompt" > "$1"
        printf '%s\\n' '{"type":"thread.started","thread_id":"\(threadID)"}'
        printf '%s\\n' '{"type":"item.completed","item":{"id":"message-\(index)","type":"agent_message","text":"response-\(index)"}}'
        printf '%s\\n' '{"type":"turn.completed"}'
        : > "$2"
        while [ ! -e "$3" ]; do sleep 0.01; done
        """
        return RemoteProcessSpecification(
            executableURL: URL(fileURLWithPath: "/bin/sh"),
            arguments: [
                "-c", script, "codex-exec-fixture",
                promptURL(for: index).path,
                completionMarkerURL(for: index).path,
                releaseURL(for: index).path
            ],
            environment: ["PATH": "/usr/bin:/bin"]
        )
    }
}

private struct CodexAppServerFixtureProcessBuilder:
    RemoteAgentProcessSpecificationBuilding {
    enum Behavior: Sendable {
        case stayActive
        case exitWhileActive
        case completeThenExit
    }

    let behavior: Behavior

    func make(
        command _: RemoteAgentCommand,
        workingDirectory _: String?
    ) throws -> RemoteProcessSpecification {
        let behaviorArgument = switch behavior {
        case .stayActive: "stay-active"
        case .exitWhileActive: "exit-active"
        case .completeThenExit: "complete-then-exit"
        }
        let script = """
        import json
        import sys
        import time

        behavior = sys.argv[1]
        print(json.dumps({"id": 1, "result": {}}), flush=True)
        print(json.dumps({
            "id": 2,
            "result": {
                "thread": {
                    "id": "019c1234-5678-7890-abcd-ef0123456789"
                }
            }
        }), flush=True)
        if behavior == "complete-then-exit":
            print(json.dumps({
                "method": "turn/completed",
                "params": {"turn": {"id": "turn-1"}}
            }), flush=True)
        for line in sys.stdin:
            message = json.loads(line)
            method = message.get("method")
            if method == "turn/start":
                if behavior == "exit-active":
                    time.sleep(0.15)
                    sys.exit(0)
                if behavior == "complete-then-exit":
                    time.sleep(0.15)
                    sys.exit(0)
        """
        return RemoteProcessSpecification(
            executableURL: URL(fileURLWithPath: "/usr/bin/python3"),
            arguments: ["-u", "-c", script, behaviorArgument],
            environment: ["PATH": "/usr/bin:/bin"]
        )
    }
}

private actor RemoteProcessEventRecorder {
    private var events: [RemoteAgentProcessEvent] = []
    private(set) var errorDescription: String?

    var hasReadyHandshake: Bool {
        events.contains { event in
            guard case .json(let value) = event else { return false }
            guard value["type"]?.stringValue == "handshake",
                  let ready = value["ready"],
                  case .bool(true) = ready else { return false }
            return true
        }
    }

    var terminatedCount: Int {
        events.reduce(into: 0) { count, event in
            if case .terminated = event { count += 1 }
        }
    }

    func append(_ event: RemoteAgentProcessEvent) {
        events.append(event)
    }

    func record(_ error: Error) {
        errorDescription = error.localizedDescription
    }
}

private actor AgentEventRecorder {
    private var events: [AgentEvent] = []
    private(set) var errorDescription: String?

    var completionCount: Int {
        events.reduce(into: 0) { count, event in
            if case .turnCompleted = event.kind { count += 1 }
        }
    }

    var externalSessionIDs: [String] {
        events.compactMap { event in
            guard case .sessionMetadata(let identifier) = event.kind else {
                return nil
            }
            return identifier
        }
    }

    var failedDescriptions: [String] {
        events.compactMap { event in
            guard case .failed(let message) = event.kind else { return nil }
            return message
        }
    }

    func append(_ event: AgentEvent) {
        events.append(event)
    }

    func record(_ error: Error) {
        errorDescription = error.localizedDescription
    }
}

private func waitUntil(
    timeout: Duration = .seconds(3),
    condition: @escaping @Sendable () async -> Bool
) async -> Bool {
    let clock = ContinuousClock()
    let deadline = clock.now.advanced(by: timeout)
    while clock.now < deadline {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return await condition()
}

private final class MemorySecretStore: SecretStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Data] = [:]

    func write(_ data: Data, id: String) {
        lock.withLock { values[id] = data }
    }

    func read(id: String) -> Data? {
        lock.withLock { values[id] }
    }

    func delete(id: String) {
        lock.withLock { values[id] = nil }
    }
}

private func testHost() -> HostProfile {
    HostProfile(name: "Test", host: "example.test", username: "runner")
}

private func temporaryDirectory(_ prefix: String) -> URL {
    FileManager.default.temporaryDirectory
        .appending(path: "sunshell-\(prefix)-\(UUID().uuidString)")
}

import Foundation
import Testing
@testable import TaskShellCore

@Test func remoteAgentBootstrapQuotesEveryUntrustedField() throws {
    let identityUUID = try #require(UUID(uuidString: "00000000-0000-0000-0000-000000000001"))
    let identity = TmuxSessionIdentity(id: identityUUID)
    let launch = RemoteAgentLaunch(
        backend: .codexCLI,
        command: .init(executable: "/opt/codex' bin/codex",
                       arguments: ["--model", "x'; touch /tmp/pwned; #"],
                       environment: ["TERM": .literal("xterm-256color")]),
        workingDirectory: "/srv/project'; touch /tmp/cwd-pwned; #",
        persistence: .tmux(identity)
    )
    let nonce = try #require(UUID(uuidString: "00000000-0000-0000-0000-000000000002"))

    let bootstrap = try RemoteAgentTerminalBootstrap.make(launch: launch, nonce: nonce)

    #expect(bootstrap.tmuxSessionName == identity.sessionName)
    #expect(bootstrap.readinessTitle.contains(nonce.uuidString.lowercased()))
    #expect(bootstrap.remoteCommand.contains("tmux new-session -d"))
    #expect(bootstrap.remoteCommand.contains("'\\''"))
    #expect(!bootstrap.remoteCommand.contains("; touch /tmp/pwned; #;"))
    #expect(!bootstrap.remoteCommand.contains("; touch /tmp/cwd-pwned; #;"))
}

@Test func remoteAgentBootstrapRejectsCredentialsAndRelativeExecutables() throws {
    let relative = RemoteAgentLaunch(
        backend: .claudeCode,
        command: .init(executable: "claude"),
        persistence: .direct
    )
    #expect(throws: RemoteAgentTerminalError.invalidExecutable) {
        try RemoteAgentTerminalBootstrap.make(launch: relative)
    }

    let credential = RemoteAgentLaunch(
        backend: .claudeCode,
        command: .init(executable: "/usr/local/bin/claude",
                       environment: ["ANTHROPIC_API_KEY": .literal("not-persisted")]),
        persistence: .direct
    )
    #expect(throws: RemoteAgentTerminalError.sensitiveEnvironmentValue("ANTHROPIC_API_KEY")) {
        try RemoteAgentTerminalBootstrap.make(launch: credential)
    }
}

@Test func remoteAgentTerminalSecretsUseOrderedStdinHandshakeAndCodexAlias() throws {
    let anthropicReference = AgentSecretReference(id: "fixture-anthropic-reference", storage: .sunShell)
    let codexReference = AgentSecretReference(id: "fixture-codex-reference", storage: .keychain)
    let nonce = try #require(UUID(uuidString: "00000000-0000-0000-0000-00000000000a"))
    let launch = RemoteAgentLaunch(
        backend: .claudeCode,
        command: .init(
            executable: "/usr/local/bin/claude",
            arguments: ["--print"],
            environment: [
                "SUNSHELL_CODEX_API_KEY": .secretReference(codexReference),
                "ANTHROPIC_MODEL": .literal("fixture-model"),
                "ANTHROPIC_BASE_URL": .literal("https://gateway.example/anthropic"),
                "ANTHROPIC_AUTH_TOKEN": .secretReference(anthropicReference)
            ]
        ),
        persistence: .direct
    )

    let bootstrap = try RemoteAgentTerminalBootstrap.make(launch: launch, nonce: nonce)

    #expect(bootstrap.orderedSecretReferences == [anthropicReference, codexReference])
    #expect(bootstrap.secretReadinessTitle?.contains(nonce.uuidString.lowercased()) == true)
    #expect(bootstrap.remoteCommand.contains("stty -echo"))
    #expect(bootstrap.remoteCommand.contains("ANTHROPIC_AUTH_TOKEN"))
    #expect(bootstrap.remoteCommand.contains("OPENAI_API_KEY"))
    #expect(bootstrap.remoteCommand.contains("ANTHROPIC_BASE_URL"))
    #expect(!bootstrap.remoteCommand.contains(anthropicReference.id))
    #expect(!bootstrap.remoteCommand.contains(codexReference.id))
}

@Test func remoteAgentTerminalMapsAnthropicAPIKeyForDirectAndTmuxLaunches() throws {
    let reference = AgentSecretReference(id: "opaque-anthropic-api-key", storage: .keychain)
    for persistence in [
        RemoteAgentPersistence.direct,
        .tmux(.init())
    ] {
        let bootstrap = try RemoteAgentTerminalBootstrap.make(launch: .init(
            backend: .claudeCode,
            command: .init(
                executable: "/usr/local/bin/claude",
                arguments: ["--print"],
                environment: ["ANTHROPIC_API_KEY": .secretReference(reference)]
            ),
            workingDirectory: "/srv/project",
            persistence: persistence
        ))

        #expect(bootstrap.orderedSecretReferences == [reference])
        #expect(bootstrap.remoteCommand.contains("ANTHROPIC_API_KEY"))
        #expect(!bootstrap.remoteCommand.contains(reference.id))
    }
}

@Test func tmuxReattachSkipsSecretRequestAndDoesNotStartAnotherAgent() throws {
    let root = FileManager.default.temporaryDirectory
        .appending(path: "sunshell-agent-reattach-\(UUID().uuidString)", directoryHint: .isDirectory)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let staleExecutable = root.appending(path: "removed-agent")
    let fakeTmux = root.appending(path: "tmux")
    let invocationFile = root.appending(path: "tmux-invocations")
    let shellInvocationFile = root.appending(path: "login-shell-invocations")
    let fakeLoginShell = root.appending(path: "login-shell")
    let tmuxScript = """
    #!/bin/sh
    printf '%s\\n' "$1" >> \(ShellQuoting.singleQuote(invocationFile.path))
    case "$1" in
      has-session) exit 0 ;;
      attach-session) exit 0 ;;
      *) exit 91 ;;
    esac
    """
    try Data(tmuxScript.utf8).write(to: fakeTmux)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fakeTmux.path)
    try Data("""
    #!/bin/sh
    printf '%s\\n' "$*" >> \(ShellQuoting.singleQuote(shellInvocationFile.path))
    exit 99
    """.utf8).write(to: fakeLoginShell)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fakeLoginShell.path)

    let reference = AgentSecretReference(id: "fixture-reference", storage: .sunShell)
    let identity = TmuxSessionIdentity()
    let bootstrap = try RemoteAgentTerminalBootstrap.make(launch: .init(
        backend: .claudeCode,
        command: .init(
            executable: staleExecutable.path,
            environment: ["ANTHROPIC_AUTH_TOKEN": .secretReference(reference)]
        ),
        workingDirectory: root.path,
        persistence: .tmux(identity)
    ))
    let process = Process()
    let output = Pipe()
    process.executableURL = URL(fileURLWithPath: "/bin/sh")
    process.arguments = ["-c", bootstrap.remoteCommand]
    process.environment = [
        "PATH": "\(root.path):/usr/bin:/bin",
        "HOME": root.path,
        "SHELL": fakeLoginShell.path
    ]
    process.standardInput = FileHandle.nullDevice
    process.standardOutput = output
    process.standardError = FileHandle.nullDevice
    try process.run()
    process.waitUntilExit()

    let terminalOutput = String(
        decoding: output.fileHandleForReading.readDataToEndOfFile(),
        as: UTF8.self
    )
    let invocations = try String(contentsOf: invocationFile, encoding: .utf8)
    #expect(process.terminationStatus == 0)
    #expect(terminalOutput.contains(bootstrap.readinessTitle))
    #expect(!(bootstrap.secretReadinessTitle.map(terminalOutput.contains) ?? true))
    #expect(invocations.contains("has-session"))
    #expect(invocations.contains("attach-session"))
    #expect(!invocations.contains("new-session"))
    #expect(!FileManager.default.fileExists(atPath: shellInvocationFile.path))
}

@Test func missingPersistedExecutableIsRediscoveredThroughLoginShell() throws {
    let root = FileManager.default.temporaryDirectory
        .appending(path: "sunshell-agent-rediscovery-\(UUID().uuidString)", directoryHint: .isDirectory)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

    let discoveredExecutable = root.appending(path: "codex current")
    let argumentFile = root.appending(path: "agent-arguments")
    try Data("""
    #!/bin/sh
    printf '%s\\n' "$*" > \(ShellQuoting.singleQuote(argumentFile.path))
    """.utf8).write(to: discoveredExecutable)
    try FileManager.default.setAttributes(
        [.posixPermissions: 0o700],
        ofItemAtPath: discoveredExecutable.path
    )

    let probeFile = root.appending(path: "probe-arguments")
    let loginShell = root.appending(path: "login-shell")
    try Data("""
    #!/bin/sh
    printf '%s\\n' "$*" > \(ShellQuoting.singleQuote(probeFile.path))
    printf '%s\\n' \(ShellQuoting.singleQuote(discoveredExecutable.path))
    """.utf8).write(to: loginShell)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: loginShell.path)

    let bootstrap = try RemoteAgentTerminalBootstrap.make(launch: .init(
        backend: .codexCLI,
        command: .init(
            executable: root.appending(path: "old-codex").path,
            arguments: ["exec", "--json"]
        ),
        workingDirectory: root.path,
        persistence: .direct
    ))
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/bin/sh")
    process.arguments = ["-c", bootstrap.remoteCommand]
    process.environment = [
        "HOME": root.path,
        "PATH": "/usr/bin:/bin",
        "SHELL": loginShell.path
    ]
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    try process.run()
    process.waitUntilExit()

    #expect(process.terminationStatus == 0)
    #expect(try String(contentsOf: probeFile, encoding: .utf8)
        .trimmingCharacters(in: .whitespacesAndNewlines) == "-lc command -v codex")
    #expect(try String(contentsOf: argumentFile, encoding: .utf8)
        .trimmingCharacters(in: .whitespacesAndNewlines) == "exec --json")
}

@Test func rediscoveredExecutableRejectsMultilineProbeOutput() throws {
    let root = FileManager.default.temporaryDirectory
        .appending(path: "sunshell-agent-bad-probe-\(UUID().uuidString)", directoryHint: .isDirectory)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

    let executable = root.appending(path: "claude")
    let sentinel = root.appending(path: "agent-ran")
    try Data("""
    #!/bin/sh
    : > \(ShellQuoting.singleQuote(sentinel.path))
    """.utf8).write(to: executable)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
    let loginShell = root.appending(path: "login-shell")
    try Data("""
    #!/bin/sh
    printf '%s\\n%s\\n' \(ShellQuoting.singleQuote(executable.path)) '/tmp/second-result'
    """.utf8).write(to: loginShell)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: loginShell.path)

    let bootstrap = try RemoteAgentTerminalBootstrap.make(launch: .init(
        backend: .claudeCode,
        command: .init(executable: root.appending(path: "removed-claude").path),
        workingDirectory: root.path,
        persistence: .direct
    ))
    let process = Process()
    let errorPipe = Pipe()
    process.executableURL = URL(fileURLWithPath: "/bin/sh")
    process.arguments = ["-c", bootstrap.remoteCommand]
    process.environment = [
        "HOME": root.path,
        "PATH": "/usr/bin:/bin",
        "SHELL": loginShell.path
    ]
    process.standardOutput = FileHandle.nullDevice
    process.standardError = errorPipe
    try process.run()
    process.waitUntilExit()

    let error = String(
        decoding: errorPipe.fileHandleForReading.readDataToEndOfFile(),
        as: UTF8.self
    )
    #expect(process.terminationStatus == 72)
    #expect(error.contains("SunShell: remote Agent executable is unavailable."))
    #expect(!FileManager.default.fileExists(atPath: sentinel.path))
}

@Test func bootstrapDiagnosticsArePermanentConfigurationFailures() throws {
    let diagnostic = "SunShell: remote Agent executable is unavailable."
    let failure = try #require(RemoteAgentTerminalFailureClassifier.classify(output: """
        \(diagnostic)
        Connection to 127.0.0.1 closed.
        """))

    #expect(failure.reason == diagnostic)
    #expect(failure.kind == .configuration)
    #expect(ReconnectPolicy().decision(for: failure.kind, attempt: 0) == .stop(.configuration))
    #expect(RemoteAgentTerminalFailureClassifier.classify(
        output: "Connection to 127.0.0.1 closed."
    ) == nil)
}

@Test func tmuxSecretBootstrapUsesPrivateTemporaryFileWithoutReferencesInCommand() throws {
    let reference = AgentSecretReference(id: "fixture-secret-reference", storage: .keychain)
    let bootstrap = try RemoteAgentTerminalBootstrap.make(launch: .init(
        backend: .codexCLI,
        command: .init(
            executable: "/usr/local/bin/codex",
            environment: ["SUNSHELL_CODEX_API_KEY": .secretReference(reference)]
        ),
        persistence: .tmux(.init())
    ))

    #expect(bootstrap.remoteCommand.contains("chmod 700"))
    #expect(bootstrap.remoteCommand.contains("chmod 600"))
    #expect(bootstrap.remoteCommand.contains("agent-secrets"))
    #expect(bootstrap.remoteCommand.contains("rm -f --"))
    #expect(bootstrap.remoteCommand.contains("OPENAI_API_KEY"))
    #expect(!bootstrap.remoteCommand.contains(reference.id))
}

@Test func newTmuxChildRepeatsExecutableRediscoveryWithAndWithoutSecret() throws {
    let reference = AgentSecretReference(id: "fixture-secret-reference", storage: .keychain)
    let environments: [[String: AgentEnvironmentValue]] = [
        [:],
        ["SUNSHELL_CODEX_API_KEY": .secretReference(reference)]
    ]

    for environment in environments {
        let bootstrap = try RemoteAgentTerminalBootstrap.make(launch: .init(
            backend: .codexCLI,
            command: .init(
                executable: "/removed/codex",
                arguments: ["--version"],
                environment: environment
            ),
            persistence: .tmux(.init())
        ))

        // One probe runs before creating the tmux session; the other is
        // embedded in the child so an older tmux server environment cannot
        // lose the rediscovered executable path.
        #expect(bootstrap.remoteCommand.components(
            separatedBy: "command -v codex"
        ).count == 3)
        #expect(bootstrap.remoteCommand.components(
            separatedBy: "_sunshell_agent_executable="
        ).count >= 3)
        #expect(!bootstrap.remoteCommand.contains(reference.id))
    }
}

@Test func directSecretReadFailureRestoresEchoAndNeverEmitsFinalReady() throws {
    let root = FileManager.default.temporaryDirectory
        .appending(path: "sunshell-agent-secret-failure-\(UUID().uuidString)", directoryHint: .isDirectory)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let agent = root.appending(path: "agent")
    try Data("#!/bin/sh\nexit 0\n".utf8).write(to: agent)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: agent.path)
    let sttyLog = root.appending(path: "stty.log")
    let stty = root.appending(path: "stty")
    try Data("""
    #!/bin/sh
    printf '%s\\n' "$*" >> \(ShellQuoting.singleQuote(sttyLog.path))
    exit 0
    """.utf8).write(to: stty)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: stty.path)
    let bootstrap = try RemoteAgentTerminalBootstrap.make(launch: .init(
        backend: .claudeCode,
        command: .init(
            executable: agent.path,
            environment: [
                "ANTHROPIC_AUTH_TOKEN": .secretReference(.init(
                    id: "fixture-reference",
                    storage: .sunShell
                ))
            ]
        ),
        workingDirectory: root.path,
        persistence: .direct
    ))
    let output = Pipe()
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/bin/sh")
    process.arguments = ["-c", bootstrap.remoteCommand]
    process.environment = ["PATH": "\(root.path):/usr/bin:/bin", "HOME": root.path]
    process.standardInput = FileHandle.nullDevice
    process.standardOutput = output
    process.standardError = FileHandle.nullDevice
    try process.run()
    process.waitUntilExit()

    let terminalOutput = String(
        decoding: output.fileHandleForReading.readDataToEndOfFile(),
        as: UTF8.self
    )
    let calls = try String(contentsOf: sttyLog, encoding: .utf8)
    #expect(process.terminationStatus == 78)
    #expect(bootstrap.secretReadinessTitle.map(terminalOutput.contains) == true)
    #expect(!terminalOutput.contains(bootstrap.readinessTitle))
    #expect(calls.contains("-echo"))
    #expect(calls.contains("\necho\n") || calls.hasSuffix("echo\n"))
}

@Test func openSSHRemoteCommandUsesOneArgumentAndCorrectTTYMode() throws {
    let host = HostProfile(name: "remote", host: "example.test", port: 2222,
                           username: "agent", engine: .openSSH)
    let command = "printf '%s' 'safe command'"
    let tui = try OpenSSHInvocation.makeRemoteCommand(profile: host, command: command,
                                                       allocateTTY: true)
    let structured = try OpenSSHInvocation.makeRemoteCommand(profile: host, command: command,
                                                              allocateTTY: false)

    #expect(tui.arguments.first == "-tt")
    #expect(structured.arguments.first == "-T")
    #expect(tui.arguments.last == command)
    #expect(tui.arguments.filter { $0 == command }.count == 1)
    #expect(tui.arguments.contains("agent@example.test"))
    #expect(tui.arguments.contains("2222"))
}

@Test func openSSHRejectsOptionLikeOrWhitespaceEndpoints() {
    let maliciousUser = HostProfile(name: "bad", host: "example.test",
                                    username: "-oProxyCommand=touch /tmp/pwned")
    let maliciousHost = HostProfile(name: "bad", host: "example.test\n-oProxyCommand=id",
                                    username: "agent")
    #expect(throws: TaskShellError.self) {
        try OpenSSHInvocation.makeRemoteCommand(profile: maliciousUser,
                                                command: "true", allocateTTY: false)
    }
    #expect(throws: TaskShellError.self) {
        try OpenSSHInvocation.make(profile: maliciousHost)
    }
}

@Test func remoteAgentStopOnlyTargetsItsDerivedTmuxSession() throws {
    let identity = TmuxSessionIdentity()
    let durable = RemoteAgentLaunch(backend: .codexCLI,
                                    command: .init(executable: "/usr/bin/codex"),
                                    persistence: .tmux(identity))
    let stop = try RemoteAgentTerminalBootstrap.stopCommand(for: durable)
    #expect(stop.contains("tmux has-session"))
    #expect(stop.contains("tmux kill-session"))
    #expect(stop.contains(identity.sessionName))

    let direct = RemoteAgentLaunch(backend: .codexCLI,
                                   command: .init(executable: "/usr/bin/codex"),
                                   persistence: .direct)
    #expect(throws: RemoteAgentTerminalError.tmuxRequired) {
        try RemoteAgentTerminalBootstrap.stopCommand(for: direct)
    }
}

@Test func directBootstrapPreservesArgumentsAndCannotExecuteInjectedShell() throws {
    let root = FileManager.default.temporaryDirectory
        .appending(path: "sunshell-agent-bootstrap-\(UUID().uuidString)", directoryHint: .isDirectory)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let executable = root.appending(path: "fake agent.sh")
    let argumentsFile = root.appending(path: "arguments.bin")
    let environmentFile = root.appending(path: "environment.txt")
    let sentinel = root.appending(path: "INJECTION-RAN")
    let script = """
    #!/bin/sh
    printf '%s\\0' "$@" > \(ShellQuoting.singleQuote(argumentsFile.path))
    printf '%s' "${CLICOLOR-absent}" > \(ShellQuoting.singleQuote(environmentFile.path))
    """
    try Data(script.utf8).write(to: executable)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
    let malicious = "'; touch \(sentinel.path); $(touch \(sentinel.path)); #"
    let launch = RemoteAgentLaunch(
        backend: .codexCLI,
        command: .init(executable: executable.path,
                       arguments: ["", malicious],
                       environment: ["CLICOLOR": .literal("")]),
        workingDirectory: root.path,
        persistence: .direct
    )
    let bootstrap = try RemoteAgentTerminalBootstrap.make(launch: launch)
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/bin/sh")
    process.arguments = ["-c", bootstrap.remoteCommand]
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    try process.run(); process.waitUntilExit()

    #expect(process.terminationStatus == 0)
    let arguments = try Data(contentsOf: argumentsFile).split(separator: 0, omittingEmptySubsequences: false)
    #expect(arguments.count >= 3)
    #expect(arguments[0].isEmpty)
    #expect(String(decoding: arguments[1], as: UTF8.self) == malicious)
    #expect(try String(contentsOf: environmentFile, encoding: .utf8).isEmpty)
    #expect(!FileManager.default.fileExists(atPath: sentinel.path))
}

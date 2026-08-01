import Foundation

public extension TerminalSession {
    var remoteAgentLaunch: RemoteAgentLaunch? {
        guard case .remoteAgent(let launch) = launchIntent else { return nil }
        return launch
    }

    var isRemoteAgent: Bool { remoteAgentLaunch != nil }
}

public enum RemoteAgentTerminalError: LocalizedError, Equatable, Sendable {
    case invalidExecutable
    case invalidWorkingDirectory
    case invalidArgument
    case invalidEnvironmentName(String)
    case sensitiveEnvironmentValue(String)
    case secretEnvironmentUnsupported(String)
    case tmuxRequired

    public var errorDescription: String? {
        switch self {
        case .invalidExecutable:
            "The remote Agent executable must be an absolute path."
        case .invalidWorkingDirectory:
            "The remote Agent working directory is invalid."
        case .invalidArgument:
            "A remote Agent argument contains an unsupported character."
        case .invalidEnvironmentName(let name):
            "The remote Agent environment name is invalid: \(name)"
        case .sensitiveEnvironmentValue(let name):
            "Agent credentials cannot be stored in a terminal launch: \(name)"
        case .secretEnvironmentUnsupported(let name):
            "Secret references are not expanded into remote terminal launches: \(name)"
        case .tmuxRequired:
            "This Agent session is not backed by tmux."
        }
    }
}

public struct RemoteAgentTerminalBootstrapFailure: Equatable, Sendable {
    public var reason: String
    public var kind: ConnectionFailureKind { .configuration }

    public init(reason: String) {
        self.reason = reason
    }
}

/// Recognizes diagnostics emitted by SunShell's own remote bootstrap. These
/// failures are configuration failures rather than transport disconnects, even
/// when OpenSSH appends a generic "Connection closed" line afterwards.
public enum RemoteAgentTerminalFailureClassifier {
    private static let permanentDiagnostics = [
        "SunShell: remote Agent directory is unavailable.",
        "SunShell: remote Agent executable is unavailable.",
        "SunShell: tmux is required for this durable Agent session.",
        "SunShell: the remote Agent exited during bootstrap.",
        "SunShell: the remote Agent could not receive its credential."
    ]

    public static func classify(output: String) -> RemoteAgentTerminalBootstrapFailure? {
        guard let diagnostic = permanentDiagnostics.first(where: output.contains) else {
            return nil
        }
        return RemoteAgentTerminalBootstrapFailure(reason: diagnostic)
    }
}

/// A fully quoted command passed to OpenSSH as one remote command argument.
/// Prompts are intentionally absent: they are delivered through the CLI's
/// stdin after the SSH process is running.
public struct RemoteAgentTerminalBootstrap: Equatable, Sendable {
    public var remoteCommand: String
    public var readinessTitle: String
    /// A private OSC title emitted only when a newly launched remote process
    /// has disabled PTY echo and is ready to consume credentials from stdin.
    /// Existing tmux sessions skip this control title and attach directly.
    public var secretReadinessTitle: String?
    /// Credential references in the exact order the remote bootstrap reads
    /// newline-terminated values from stdin.
    public var orderedSecretReferences: [AgentSecretReference]
    public var tmuxSessionName: String?

    public init(
        remoteCommand: String,
        readinessTitle: String,
        tmuxSessionName: String?,
        secretReadinessTitle: String? = nil,
        orderedSecretReferences: [AgentSecretReference] = []
    ) {
        self.remoteCommand = remoteCommand
        self.readinessTitle = readinessTitle
        self.secretReadinessTitle = secretReadinessTitle
        self.orderedSecretReferences = orderedSecretReferences
        self.tmuxSessionName = tmuxSessionName
    }

    public static func make(
        launch: RemoteAgentLaunch,
        nonce: UUID = UUID()
    ) throws -> RemoteAgentTerminalBootstrap {
        let executable = launch.command.executable.trimmingCharacters(in: .whitespacesAndNewlines)
        guard executable.hasPrefix("/"), isNonNULValue(executable) else {
            throw RemoteAgentTerminalError.invalidExecutable
        }
        guard launch.command.arguments.allSatisfy(isNonNULValue) else {
            throw RemoteAgentTerminalError.invalidArgument
        }

        let directory = launch.workingDirectory?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "~"
        guard !directory.isEmpty, isNonNULValue(directory) else {
            throw RemoteAgentTerminalError.invalidWorkingDirectory
        }

        let environment = try preparedEnvironment(launch.command.environment)
        let executableSetup = executableRecoveryPieces(
            persistedExecutable: executable,
            backend: launch.backend
        )
        let executableCommand = (["\"$_sunshell_agent_executable\""]
            + launch.command.arguments.map(ShellQuoting.singleQuote)).joined(separator: " ")
        let executeAgentCommand = "exec " + environment.literalPrefix + executableCommand
        // A tmux server can predate this SSH connection and therefore cannot
        // be relied on to inherit a newly exported shell variable. Resolve the
        // executable again inside the tmux child instead of passing the path
        // through tmux's global environment.
        let childAgentCommand = (executableSetup + [executeAgentCommand])
            .joined(separator: "; ")
        let directoryExpression = shellPathExpression(directory)
        let title = "SunShell Agent Ready \(nonce.uuidString.lowercased())"
        let secretTitle = environment.secrets.isEmpty
            ? nil
            : "SunShell Agent Secret Ready \(nonce.uuidString.lowercased())"
        let quotedTitle = ShellQuoting.singleQuote(title)
        let directoryCheck = "if [ ! -d \(directoryExpression) ]; then printf '%s\\n' "
            + ShellQuoting.singleQuote("SunShell: remote Agent directory is unavailable.")
            + " >&2; exit 72; fi"

        var pieces = ["set -eu"]

        let tmuxName: String?
        switch launch.persistence {
        case .direct:
            tmuxName = nil
            pieces.append(directoryCheck)
            pieces.append(contentsOf: executableSetup)
            pieces.append("cd -- \(directoryExpression)")
            if let secretTitle {
                pieces.append(contentsOf: directSecretHandshake(
                    environment.secrets,
                    title: secretTitle
                ))
            }
            pieces.append("printf '\\033]0;%s\\007' \(quotedTitle)")
            pieces.append(executeAgentCommand)
        case .tmux(let identity):
            tmuxName = identity.sessionName
            pieces.append("if ! command -v tmux >/dev/null 2>&1; then printf '%s\\n' "
                + ShellQuoting.singleQuote("SunShell: tmux is required for this durable Agent session.")
                + " >&2; exit 69; fi")
            let tmuxTarget = ShellQuoting.singleQuote(identity.sessionName)
            // Reattachment must not ask for or replay a credential. The
            // secret handshake exists only inside the missing-session branch.
            pieces.append("if tmux has-session -t \(tmuxTarget) 2>/dev/null; then "
                + "printf '\\033]0;%s\\007' \(quotedTitle); "
                + "exec tmux attach-session -t \(tmuxTarget); fi")
            pieces.append(directoryCheck)
            pieces.append(contentsOf: executableSetup)

            let tmuxAgentCommand: String
            if let secretTitle {
                let secretFile = "\"$HOME\"/"
                    + ShellQuoting.singleQuote(
                        ".sunshell/agent-secrets/\(nonce.uuidString.lowercased()).env"
                    )
                pieces.append(contentsOf: tmuxSecretHandshake(
                    environment.secrets,
                    title: secretTitle,
                    secretFile: secretFile
                ))
                let childScript = tmuxChildScript(
                    environment.secrets,
                    secretFile: secretFile,
                    agentCommand: childAgentCommand
                )
                tmuxAgentCommand = "/bin/sh -c " + ShellQuoting.singleQuote(childScript)
            } else {
                tmuxAgentCommand = "/bin/sh -c " + ShellQuoting.singleQuote(childAgentCommand)
            }
            if secretTitle != nil {
                pieces.append("_sunshell_tmux_created=0")
                pieces.append("if tmux new-session -d -s \(tmuxTarget) -c \(directoryExpression) "
                    + ShellQuoting.singleQuote(tmuxAgentCommand)
                    + " 2>/dev/null; then _sunshell_tmux_created=1; "
                    + "elif ! tmux has-session -t \(tmuxTarget) 2>/dev/null; then "
                    + "printf '%s\\n' "
                    + ShellQuoting.singleQuote("SunShell: the remote Agent exited during bootstrap.")
                    + " >&2; exit 70; fi")
                // tmux returns after spawning its child. Wait for that child
                // to read and unlink the credential file before the outer
                // shell disarms cleanup; otherwise a fast parent can race the
                // child's first open(2).
                pieces.append("if [ \"$_sunshell_tmux_created\" -eq 1 ]; then "
                    + "_sunshell_wait=0; "
                    + "while [ -e \"$_sunshell_secret_file\" ] "
                    + "&& [ \"$_sunshell_wait\" -lt 40 ]; do "
                    + "if ! tmux has-session -t \(tmuxTarget) 2>/dev/null; then break; fi; "
                    + "sleep 0.05; _sunshell_wait=$((_sunshell_wait + 1)); done; "
                    + "if [ -e \"$_sunshell_secret_file\" ]; then "
                    + "tmux kill-session -t \(tmuxTarget) 2>/dev/null || :; "
                    + "printf '%s\\n' "
                    + ShellQuoting.singleQuote("SunShell: the remote Agent could not receive its credential.")
                    + " >&2; exit 70; fi; "
                    + "else _sunshell_cleanup; fi")
                pieces.append("_sunshell_secret_file=''")
                pieces.append("trap - EXIT HUP INT TERM")
            } else {
                pieces.append("tmux new-session -d -s \(tmuxTarget) -c \(directoryExpression) "
                    + ShellQuoting.singleQuote(tmuxAgentCommand)
                    + " 2>/dev/null || tmux has-session -t \(tmuxTarget) 2>/dev/null || :")
            }
            pieces.append("if ! tmux has-session -t \(tmuxTarget) 2>/dev/null; then printf '%s\\n' "
                + ShellQuoting.singleQuote("SunShell: the remote Agent exited during bootstrap.")
                + " >&2; exit 70; fi")
            pieces.append("printf '\\033]0;%s\\007' \(quotedTitle)")
            pieces.append("exec tmux attach-session -t \(tmuxTarget)")
        }

        let script = pieces.joined(separator: "; ")
        return .init(remoteCommand: "exec /bin/sh -c " + ShellQuoting.singleQuote(script),
                     readinessTitle: title,
                     tmuxSessionName: tmuxName,
                     secretReadinessTitle: secretTitle,
                     orderedSecretReferences: environment.secrets.map(\.reference))
    }

    public static func stopCommand(for launch: RemoteAgentLaunch) throws -> String {
        guard case .tmux(let identity) = launch.persistence else {
            throw RemoteAgentTerminalError.tmuxRequired
        }
        let target = ShellQuoting.singleQuote(identity.sessionName)
        let script = "if command -v tmux >/dev/null 2>&1 && "
            + "tmux has-session -t \(target) 2>/dev/null; then "
            + "tmux kill-session -t \(target); fi"
        return "exec /bin/sh -c " + ShellQuoting.singleQuote(script)
    }

    private static func executableRecoveryPieces(
        persistedExecutable: String,
        backend: AgentBackendKind
    ) -> [String] {
        let unavailable = "printf '%s\\n' "
            + ShellQuoting.singleQuote("SunShell: remote Agent executable is unavailable.")
            + " >&2; exit 72"
        var pieces = [
            "_sunshell_agent_executable=\(ShellQuoting.singleQuote(persistedExecutable))"
        ]

        if let commandName = discoveryCommandName(for: backend) {
            let staticProbe = ShellQuoting.singleQuote("command -v \(commandName)")
            let invalidShell = "case \"$_sunshell_login_shell\" in /*) : ;; "
                + "*) _sunshell_login_shell=/bin/sh ;; esac"
            let invalidShellControl = "case \"$_sunshell_login_shell\" in *'\n'*|*'\r'*) "
                + "_sunshell_login_shell=/bin/sh ;; esac"
            let discover = "if [ ! -f \"$_sunshell_agent_executable\" ] "
                + "|| [ ! -x \"$_sunshell_agent_executable\" ]; then "
                + "_sunshell_login_shell=${SHELL:-/bin/sh}; "
                + invalidShell + "; " + invalidShellControl + "; "
                + "if [ ! -f \"$_sunshell_login_shell\" ] "
                + "|| [ ! -x \"$_sunshell_login_shell\" ]; then "
                + "_sunshell_login_shell=/bin/sh; fi; "
                + "_sunshell_agent_executable=$(\"$_sunshell_login_shell\" -lc "
                + staticProbe + " 2>/dev/null) || _sunshell_agent_executable=''; fi"
            pieces.append(discover)
        }

        pieces.append(
            "case \"$_sunshell_agent_executable\" in /*) : ;; *) \(unavailable) ;; esac"
        )
        pieces.append(
            "case \"$_sunshell_agent_executable\" in *'\n'*|*'\r'*) \(unavailable) ;; esac"
        )
        pieces.append(
            "if [ ! -f \"$_sunshell_agent_executable\" ] "
                + "|| [ ! -x \"$_sunshell_agent_executable\" ]; then \(unavailable); fi"
        )
        return pieces
    }

    private static func discoveryCommandName(for backend: AgentBackendKind) -> String? {
        switch backend {
        case .sunShellNative:
            nil
        case .codexCLI:
            "codex"
        case .claudeCode:
            "claude"
        case .custom:
            nil
        }
    }

    private struct PreparedEnvironment {
        var literalPrefix: String
        var secrets: [PreparedSecret]
    }

    private struct PreparedSecret {
        var sourceName: String
        var targetName: String
        var reference: AgentSecretReference
    }

    private static func preparedEnvironment(
        _ values: [String: AgentEnvironmentValue]
    ) throws -> PreparedEnvironment {
        guard !values.isEmpty else {
            return PreparedEnvironment(literalPrefix: "", secrets: [])
        }
        var assignments: [String] = []
        var secrets: [PreparedSecret] = []
        for key in values.keys.sorted() {
            guard isEnvironmentName(key) else {
                throw RemoteAgentTerminalError.invalidEnvironmentName(key)
            }
            switch values[key] {
            case .literal(let value):
                guard isAllowedLiteralEnvironmentName(key) else {
                    throw RemoteAgentTerminalError.sensitiveEnvironmentValue(key)
                }
                guard isNonNULValue(value) else { throw RemoteAgentTerminalError.invalidArgument }
                assignments.append(ShellQuoting.singleQuote("\(key)=\(value)"))
            case .secretReference(let reference):
                guard let targetName = secretTargetName(for: key) else {
                    throw RemoteAgentTerminalError.secretEnvironmentUnsupported(key)
                }
                secrets.append(.init(
                    sourceName: key,
                    targetName: targetName,
                    reference: reference
                ))
            case nil:
                break
            }
        }
        return PreparedEnvironment(
            literalPrefix: assignments.isEmpty ? "" : "env \(assignments.joined(separator: " ")) ",
            secrets: secrets
        )
    }

    private static func isEnvironmentName(_ value: String) -> Bool {
        guard let first = value.unicodeScalars.first,
              CharacterSet.letters.union(CharacterSet(charactersIn: "_")).contains(first) else { return false }
        return value.unicodeScalars.dropFirst().allSatisfy {
            CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "_")).contains($0)
        }
    }

    private static func isAllowedLiteralEnvironmentName(_ value: String) -> Bool {
        ["TERM", "COLORTERM", "NO_COLOR", "CLICOLOR", "CLICOLOR_FORCE", "LANG"].contains(value)
            || value.hasPrefix("LC_")
            || ["ANTHROPIC_BASE_URL", "ANTHROPIC_MODEL", "OPENAI_BASE_URL"].contains(value)
    }

    private static func secretTargetName(for sourceName: String) -> String? {
        switch sourceName {
        case "ANTHROPIC_API_KEY":
            "ANTHROPIC_API_KEY"
        case "ANTHROPIC_AUTH_TOKEN":
            "ANTHROPIC_AUTH_TOKEN"
        case "SUNSHELL_CODEX_API_KEY":
            "OPENAI_API_KEY"
        default:
            nil
        }
    }

    private static func directSecretHandshake(
        _ secrets: [PreparedSecret],
        title: String
    ) -> [String] {
        var pieces = secretReadPrelude(title: title)
        pieces.append(contentsOf: exportSecretPieces(secrets))
        return pieces
    }

    private static func secretReadPrelude(title: String) -> [String] {
        [
            "set +x",
            "_sunshell_echo_disabled=0",
            "_sunshell_cleanup() { if [ \"$_sunshell_echo_disabled\" -eq 1 ]; then "
                + "stty echo 2>/dev/null || :; fi; }",
            "trap '_sunshell_cleanup' EXIT",
            "trap '_sunshell_cleanup; exit 129' HUP INT TERM",
            "stty -echo",
            "_sunshell_echo_disabled=1",
            "printf '\\033]0;%s\\007' \(ShellQuoting.singleQuote(title))"
        ]
    }

    private static func exportSecretPieces(_ secrets: [PreparedSecret]) -> [String] {
        var pieces: [String] = []
        for index in secrets.indices {
            pieces.append("IFS= read -r _sunshell_secret_\(index) || exit 78")
        }
        pieces.append("stty echo")
        pieces.append("_sunshell_echo_disabled=0")
        pieces.append("trap - EXIT HUP INT TERM")
        for (index, secret) in secrets.enumerated() {
            pieces.append("\(secret.targetName)=\"$_sunshell_secret_\(index)\"")
            pieces.append("export \(secret.targetName)")
            pieces.append("unset _sunshell_secret_\(index)")
        }
        return pieces
    }

    private static func tmuxSecretHandshake(
        _ secrets: [PreparedSecret],
        title: String,
        secretFile: String
    ) -> [String] {
        let secretDirectory = "\"$HOME\"/" + ShellQuoting.singleQuote(".sunshell/agent-secrets")
        var pieces = [
            "set +x",
            "_sunshell_echo_disabled=0",
            "_sunshell_secret_file=\(secretFile)",
            "_sunshell_cleanup() { if [ \"$_sunshell_echo_disabled\" -eq 1 ]; then "
                + "stty echo 2>/dev/null || :; fi; "
                + "if [ -n \"$_sunshell_secret_file\" ]; then "
                + "rm -f -- \"$_sunshell_secret_file\" 2>/dev/null || :; fi; }",
            "trap '_sunshell_cleanup' EXIT",
            "trap '_sunshell_cleanup; exit 129' HUP INT TERM",
            "(umask 077; mkdir -p \(secretDirectory) && chmod 700 \(secretDirectory) "
                + "&& set -C && : > \"$_sunshell_secret_file\") || exit 78",
            "chmod 600 \"$_sunshell_secret_file\"",
            "stty -echo",
            "_sunshell_echo_disabled=1",
            "printf '\\033]0;%s\\007' \(ShellQuoting.singleQuote(title))"
        ]
        for index in secrets.indices {
            pieces.append("IFS= read -r _sunshell_secret_\(index) || exit 78")
        }
        pieces.append("stty echo")
        pieces.append("_sunshell_echo_disabled=0")
        let writes = secrets.indices.map {
            "printf '%s\\n' \"$_sunshell_secret_\($0)\""
        }.joined(separator: "; ")
        pieces.append("{ \(writes); } >> \"$_sunshell_secret_file\"")
        for index in secrets.indices {
            pieces.append("unset _sunshell_secret_\(index)")
        }
        return pieces
    }

    private static func tmuxChildScript(
        _ secrets: [PreparedSecret],
        secretFile: String,
        agentCommand: String
    ) -> String {
        var pieces = [
            "set -eu",
            "set +x",
            "_sunshell_secret_file=\(secretFile)",
            "exec 3< \"$_sunshell_secret_file\"",
        ]
        for index in secrets.indices {
            pieces.append("IFS= read -r _sunshell_secret_\(index) <&3 || exit 78")
        }
        pieces.append("exec 3<&-")
        for (index, secret) in secrets.enumerated() {
            pieces.append("\(secret.targetName)=\"$_sunshell_secret_\(index)\"")
            pieces.append("export \(secret.targetName)")
            pieces.append("unset _sunshell_secret_\(index)")
        }
        // Unlinking is the acknowledgement consumed by the bounded parent
        // wait above. It happens only after every credential was read and
        // exported successfully, so read failures can never emit final Ready.
        pieces.append("rm -f -- \"$_sunshell_secret_file\"")
        pieces.append(agentCommand)
        return pieces.joined(separator: "; ")
    }

    private static func isNonNULValue(_ value: String) -> Bool {
        !value.unicodeScalars.contains { $0.value == 0 }
    }

    private static func shellPathExpression(_ value: String) -> String {
        if value == "~" { return "\"$HOME\"" }
        if value.hasPrefix("~/") {
            return "\"$HOME\"/" + ShellQuoting.singleQuote(String(value.dropFirst(2)))
        }
        return ShellQuoting.singleQuote(value)
    }
}

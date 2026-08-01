import Foundation
import TaskShellCore

struct AgentInstallationResult: Equatable, Sendable {
    var backend: AgentBackendKind
    var output: String
    var driverInfo: AgentDriverInfo
}

enum AgentInstallationService {
    static func packageName(for backend: AgentBackendKind) throws -> String {
        switch backend {
        case .sunShellNative:
            throw TaskShellError.processFailed(
                String(localized: "SunShell Native is built into the app.")
            )
        case .codexCLI:
            "@openai/codex"
        case .claudeCode:
            "@anthropic-ai/claude-code"
        case .custom:
            throw TaskShellError.processFailed(
                String(localized: "Custom Agents must provide their own installation command.")
            )
        }
    }

    static func executableName(for backend: AgentBackendKind) throws -> String {
        switch backend {
        case .sunShellNative:
            throw TaskShellError.processFailed(
                String(localized: "SunShell Native does not use an external executable.")
            )
        case .codexCLI:
            "codex"
        case .claudeCode:
            "claude"
        case .custom:
            throw TaskShellError.processFailed(
                String(localized: "Custom Agents must provide their own executable.")
            )
        }
    }

    static func displayCommand(for backend: AgentBackendKind) throws -> String {
        "npm install --global \(try packageName(for: backend))"
    }

    static func installationScript(for backend: AgentBackendKind) throws -> String {
        let package = try packageName(for: backend)
        let executable = try executableName(for: backend)
        return """
        set -eu

        if ! command -v npm >/dev/null 2>&1; then
          AS_ROOT=""
          if [ "$(id -u)" -ne 0 ]; then
            if command -v sudo >/dev/null 2>&1; then
              AS_ROOT="sudo"
            else
              echo "Node.js/npm is missing and sudo is unavailable." >&2
              exit 69
            fi
          fi

          if command -v apt-get >/dev/null 2>&1; then
            $AS_ROOT apt-get update
            $AS_ROOT apt-get install -y nodejs npm
          elif command -v dnf >/dev/null 2>&1; then
            $AS_ROOT dnf install -y nodejs npm
          elif command -v yum >/dev/null 2>&1; then
            $AS_ROOT yum install -y nodejs npm
          elif command -v apk >/dev/null 2>&1; then
            $AS_ROOT apk add nodejs npm
          elif command -v brew >/dev/null 2>&1; then
            brew install node
          else
            echo "Install Node.js/npm first, then retry." >&2
            exit 69
          fi
        fi

        if [ "$(id -u)" -eq 0 ]; then
          npm install --global \(package)
        else
          NPM_PREFIX="${HOME}/.local"
          mkdir -p "$NPM_PREFIX/bin"
          npm install --global --prefix "$NPM_PREFIX" \(package)
          case ":${PATH}:" in
            *":${NPM_PREFIX}/bin:"*) ;;
            *)
              PROFILE="${HOME}/.profile"
              MARKER='# Added by SunShell for remote Agent CLIs'
              if ! grep -F "$MARKER" "$PROFILE" >/dev/null 2>&1; then
                printf '\\n%s\\nexport PATH="$HOME/.local/bin:$PATH"\\n' "$MARKER" >> "$PROFILE"
              fi
              export PATH="${NPM_PREFIX}/bin:${PATH}"
              ;;
          esac
        fi
        AGENT_PATH="$(command -v \(executable))"
        printf 'Installed %s at %s\\n' '\(package)' "$AGENT_PATH"
        "\(executable)" --version
        """
    }
}

extension AppModel {
    func testAgentAPIProfile(
        _ profile: AgentAPIProfile,
        on hostID: UUID
    ) async throws -> AgentAPIConnectionTestResult {
        guard let sourceHost = archive.hosts.first(where: { $0.id == hostID }) else {
            throw TaskShellError.processFailed(String(localized: "Connection not found."))
        }
        let host = try usableMaterializedHost(sourceHost)
        let jumpHosts = try JumpHostResolver.resolve(
            for: sourceHost,
            hosts: archive.hosts
        ).map(usableMaterializedHost)
        let runner = OpenSSHRemoteCommandRunner(
            host: host,
            jumpHosts: jumpHosts,
            credentialProvider: credentialPrompts,
            hostKeyApprovalHandler: hostKeyPrompts,
            maximumOutputBytes: RemoteAgentAPIConnectivityTester.maximumTransportOutputBytes,
            maximumLineBytes: RemoteAgentAPIConnectivityTester.maximumTransportOutputBytes
        )
        return try await RemoteAgentAPIConnectivityTester(runner: runner).test(profile: profile)
    }

    func probeRemoteAgent(
        _ backend: AgentBackendKind,
        on hostID: UUID
    ) async throws -> AgentDriverInfo {
        guard let sourceHost = archive.hosts.first(where: { $0.id == hostID }) else {
            throw TaskShellError.processFailed(String(localized: "Connection not found."))
        }
        let host = try usableMaterializedHost(sourceHost)
        let jumpHosts = try JumpHostResolver.resolve(
            for: sourceHost,
            hosts: archive.hosts
        ).map(usableMaterializedHost)
        return try await agents.probe(
            backend: backend,
            host: host,
            jumpHosts: jumpHosts,
            force: true
        )
    }

    func installRemoteAgent(
        _ backend: AgentBackendKind,
        on hostID: UUID
    ) async throws -> AgentInstallationResult {
        guard let sourceHost = archive.hosts.first(where: { $0.id == hostID }) else {
            throw TaskShellError.processFailed(String(localized: "Connection not found."))
        }
        let host = try usableMaterializedHost(sourceHost)
        let jumpHosts = try JumpHostResolver.resolve(
            for: sourceHost,
            hosts: archive.hosts
        ).map(usableMaterializedHost)
        let runner = OpenSSHRemoteCommandRunner(
            host: host,
            jumpHosts: jumpHosts,
            credentialProvider: credentialPrompts,
            hostKeyApprovalHandler: hostKeyPrompts
        )
        let script = try AgentInstallationService.installationScript(for: backend)
        let result = try await runner.run(
            .init(executable: "/bin/sh", arguments: ["-lc", script]),
            workingDirectory: nil
        )
        guard result.status == 0 else {
            let message = result.stderr.isEmpty ? result.stdout : result.stderr
            throw RemoteAgentRuntimeError.remoteCommandFailed(
                status: result.status,
                message: String(message.prefix(4_096))
            )
        }
        let info = try await probeRemoteAgent(backend, on: hostID)
        let output = [result.stdout, result.stderr]
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
        return AgentInstallationResult(
            backend: backend,
            output: output,
            driverInfo: info
        )
    }
}

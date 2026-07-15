import Citadel
import Foundation
import TaskShellCore

/// Citadel-backed transport boundary. The concrete channel wiring is deliberately
/// kept in this module so Citadel/NIOSSH API changes never leak into app state.
public actor CitadelTransport: SSHTransport {
    private var configuration: SSHConnectionConfiguration?

    public init() {}

    public func connect(configuration: SSHConnectionConfiguration) async throws {
        guard configuration.profile.engine == .citadel else {
            throw TaskShellError.unsupported("CitadelTransport received an OpenSSH profile")
        }
        // Authentication material is resolved by the composition root immediately
        // before this call. Milestone 2 wires it to SSHClient.connect and TOFU.
        self.configuration = configuration
    }

    public func openPTY(size: TerminalSize, environment: [String: String]) async throws -> any PTYChannel {
        guard configuration != nil else { throw TaskShellError.processFailed("Connect before opening a PTY.") }
        throw TaskShellError.unsupported("Citadel interactive PTY adapter is not enabled in this milestone")
    }

    public func openSFTP() async throws -> any SFTPChannel {
        throw TaskShellError.unsupported("Citadel SFTP adapter is not enabled in this milestone")
    }

    public func openForward(_ forward: PortForward) async throws -> any ForwardChannel {
        throw TaskShellError.unsupported("Citadel forwarding adapter is not enabled in this milestone")
    }

    public func disconnect() async { configuration = nil }
}

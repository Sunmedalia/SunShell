import Foundation

public enum ForwardValidationError: LocalizedError, Equatable, Sendable {
    case invalidName
    case invalidAddress(String)
    case invalidPort(Int)
    case missingTarget

    public var errorDescription: String? {
        switch self {
        case .invalidName: "A port forward needs a name."
        case .invalidAddress(let value): "Invalid forwarding address: \(value)"
        case .invalidPort(let value): "Invalid forwarding port: \(value)"
        case .missingTarget: "Local and remote forwards require a target host and port."
        }
    }
}

public struct OpenSSHForwardInvocation: Equatable, Sendable {
    public var executable: String
    public var arguments: [String]
    public var environment: [String: String]

    public init(executable: String = "/usr/bin/ssh", arguments: [String], environment: [String: String] = [:]) {
        self.executable = executable; self.arguments = arguments; self.environment = environment
    }

    public static func make(forward: PortForward, profile: HostProfile,
                            jumpHosts: [HostProfile] = []) throws -> Self {
        try validate(forward)
        try OpenSSHProxy.validateCompatibility(profile: profile, jumpHosts: jumpHosts)
        var arguments = [
            "-N", "-T",
            "-o", "ExitOnForwardFailure=yes",
            "-o", "ControlMaster=no",
            "-o", "ControlPath=none",
            "-o", "ConnectTimeout=\(profile.connectionTimeoutSeconds)",
            "-o", "ServerAliveInterval=\(profile.keepaliveSeconds)",
            "-o", "ServerAliveCountMax=3",
            "-o", "NumberOfPasswordPrompts=1"
        ]
        if profile.authentication.secretID == nil {
            arguments += ["-o", "BatchMode=yes"]
        } else {
            arguments += ["-o", "BatchMode=no"]
        }
        if profile.automaticallyTrustNewHostKeys
            || jumpHosts.contains(where: \.automaticallyTrustNewHostKeys) {
            arguments += ["-o", "StrictHostKeyChecking=accept-new"]
        }
        arguments += try OpenSSHProxy.arguments(for: profile)
        if !jumpHosts.isEmpty {
            arguments += ["-J", jumpHosts.map(jumpEndpoint).joined(separator: ",")]
        }
        switch forward.kind {
        case .local:
            arguments += ["-L", try specification(forward)]
        case .remote:
            arguments += ["-R", try specification(forward)]
        case .dynamic:
            arguments += ["-D", try specification(forward)]
        }
        if case .configAlias(let alias) = profile.openSSHSource {
            guard !alias.isEmpty, !alias.hasPrefix("-") else {
                throw TaskShellError.processFailed("Invalid SSH config alias.")
            }
            arguments.append(alias)
        } else {
            guard (1...65535).contains(profile.port) else { throw TaskShellError.invalidPort(profile.port) }
            if profile.port != 22 { arguments += ["-p", String(profile.port)] }
            if profile.authentication.kind == .privateKey, let path = profile.authentication.privateKeyPath {
                arguments += ["-i", path]
            }
            arguments.append("\(profile.username)@\(profile.host)")
        }
        return .init(arguments: arguments)
    }

    public static func validate(_ forward: PortForward) throws {
        guard !forward.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !forward.name.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            throw ForwardValidationError.invalidName
        }
        try validateEndpoint(forward.bindAddress)
        guard (1...65535).contains(forward.bindPort) else {
            throw ForwardValidationError.invalidPort(forward.bindPort)
        }
        guard forward.kind == .dynamic else {
            guard let host = forward.targetHost, !host.isEmpty, let port = forward.targetPort else {
                throw ForwardValidationError.missingTarget
            }
            try validateEndpoint(host)
            guard (1...65535).contains(port) else { throw ForwardValidationError.invalidPort(port) }
            return
        }
    }

    public static func isLoopback(_ address: String) -> Bool {
        let normalized = address.trimmingCharacters(in: CharacterSet(charactersIn: "[]")).lowercased()
        return normalized == "127.0.0.1" || normalized == "::1" || normalized == "localhost"
    }

    private static func specification(_ forward: PortForward) throws -> String {
        let bind = formatHost(forward.bindAddress)
        if forward.kind == .dynamic { return "\(bind):\(forward.bindPort)" }
        guard let targetHost = forward.targetHost, let targetPort = forward.targetPort else {
            throw ForwardValidationError.missingTarget
        }
        return "\(bind):\(forward.bindPort):\(formatHost(targetHost)):\(targetPort)"
    }

    private static func validateEndpoint(_ value: String) throws {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed == value,
              !trimmed.unicodeScalars.contains(where: {
                  CharacterSet.controlCharacters.contains($0) || CharacterSet.whitespacesAndNewlines.contains($0)
              }),
              !trimmed.contains(",") else {
            throw ForwardValidationError.invalidAddress(value)
        }
    }

    private static func formatHost(_ value: String) -> String {
        if value.hasPrefix("[") && value.hasSuffix("]") { return value }
        return value.contains(":") ? "[\(value)]" : value
    }

    private static func jumpEndpoint(_ host: HostProfile) -> String {
        if case .configAlias(let alias) = host.openSSHSource { return alias }
        return "\(host.username)@\(formatHost(host.host)):\(host.port)"
    }
}

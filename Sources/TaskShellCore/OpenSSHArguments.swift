import Foundation

/// Shared OpenSSH argument assembly for every surface that shells out to
/// `/usr/bin/ssh` or `/usr/bin/sftp`: interactive terminals, remote commands,
/// the SFTP file browser and port forwarding.
///
/// These used to be private helpers on `OpenSSHInvocation`, which meant only
/// the terminal expanded a jump chain into a per-hop route. `SFTPInvocation`
/// and `OpenSSHForwardInvocation` emitted a bare `-J`, silently dropping every
/// bastion's identity file, authentication policy and proxy — so a host that
/// connected fine in a terminal failed to list files. One implementation now
/// serves all three.
public enum OpenSSHArguments {
    /// `ssh` spells the destination port `-p`, `sftp` spells it `-P`. Every hop
    /// of a chain is still reached with `/usr/bin/ssh`, so the nested route
    /// itself is identical on all surfaces.
    public enum PortFlag: String, Sendable {
        case ssh = "-p"
        case sftp = "-P"
    }

    /// How the caller intends to answer prompts. OpenSSH batch mode disables
    /// password, passphrase *and* host-key prompts for every hop, so a chain
    /// that can prompt must never use it.
    public enum CredentialPolicy: Sendable, Equatable {
        /// Infer from the chain: interactive when any hop can prompt.
        case automatic
        /// The caller attaches an AskPass broker; never use batch mode.
        case askPass
        /// The caller guarantees no hop can prompt.
        case batch

        public func isInteractive(profile: HostProfile, jumpHosts: [HostProfile]) -> Bool {
            switch self {
            case .askPass: true
            case .batch: false
            case .automatic:
                OpenSSHArguments.requiresInteractiveCredential(profile: profile, jumpHosts: jumpHosts)
            }
        }
    }

    /// Normalizes and validates a whole chain in one place, so every surface
    /// inherits the same trimming and injection checks.
    public static func normalizedChain(
        profile: HostProfile,
        jumpHosts: [HostProfile]
    ) throws -> (profile: HostProfile, jumpHosts: [HostProfile]) {
        let profile = profile.normalizedForConnection()
        let jumpHosts = jumpHosts.map { $0.normalizedForConnection() }
        try OpenSSHProxy.validateCompatibility(profile: profile, jumpHosts: jumpHosts)
        try validateEndpoint(profile)
        try jumpHosts.forEach(validateEndpoint)
        return (profile, jumpHosts)
    }

    public static func validateEndpoint(_ profile: HostProfile) throws {
        if case .configAlias(let alias) = profile.openSSHSource {
            let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._-"))
            guard !alias.isEmpty, !alias.hasPrefix("-"),
                  alias.unicodeScalars.allSatisfy(allowed.contains) else {
                throw TaskShellError.processFailed("Invalid SSH config alias.")
            }
            return
        }
        let usernameCharacters = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._-"))
        let hostCharacters = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: ".-_:%[]"))
        guard !profile.username.isEmpty, !profile.username.hasPrefix("-"),
              profile.username.unicodeScalars.allSatisfy(usernameCharacters.contains),
              !profile.host.isEmpty, !profile.host.hasPrefix("-"),
              profile.host.unicodeScalars.allSatisfy(hostCharacters.contains) else {
            throw TaskShellError.processFailed("Invalid SSH username or host.")
        }
    }

    /// Arguments for the top-level destination only. Jump hosts in a manual
    /// chain receive their own policy from `jumpConnectionArguments`; config
    /// aliases remain governed by the user's live ssh_config.
    public static func hostKeyArguments(profile: HostProfile) -> [String] {
        guard profile.automaticallyTrustNewHostKeys else { return [] }
        return ["-o", "StrictHostKeyChecking=accept-new"]
    }

    @available(*, deprecated, message: "Jump-host trust is applied per hop; use hostKeyArguments(profile:).")
    public static func hostKeyArguments(
        profile: HostProfile,
        jumpHosts _: [HostProfile]
    ) -> [String] {
        hostKeyArguments(profile: profile)
    }

    /// `ssh -J` only carries each jump host's user, address and port. It does
    /// not carry a managed private-key path or the explicit authentication
    /// policy stored in a manual SunShell profile. Build an equivalent nested
    /// ProxyCommand for fully manual routes so every hop receives its own
    /// connection and authentication options. Config aliases keep using `-J`
    /// because their live HostName and ProxyJump values belong to ssh_config.
    public static func jumpRouteArguments(
        profile: HostProfile,
        jumpHosts: [HostProfile]
    ) throws -> [String] {
        guard !jumpHosts.isEmpty else { return [] }
        guard case .manual = profile.openSSHSource,
              jumpHosts.allSatisfy({ if case .manual = $0.openSSHSource { true } else { false } }) else {
            return ["-J", try jumpHosts.map(jumpEndpoint).joined(separator: ",")]
        }

        var command: String?
        for (index, jumpHost) in jumpHosts.enumerated() {
            let destination = index + 1 < jumpHosts.count
                ? jumpHosts[index + 1]
                : profile
            var arguments = try jumpConnectionArguments(
                jumpHost,
                forwardingTo: destination
            )
            if let command {
                arguments += ["-o", "ProxyCommand=\(command)"]
            }
            arguments.append("\(jumpHost.username)@\(jumpHost.host)")
            command = (["/usr/bin/ssh"] + arguments)
                .map(ShellQuoting.singleQuote)
                .joined(separator: " ")
        }
        guard let command else { return [] }
        return ["-o", "ProxyCommand=\(command)"]
    }

    /// The destination tail shared by every surface: an ssh_config alias, or
    /// an explicit port, identity file and `user@host`.
    public static func destinationArguments(
        profile: HostProfile,
        portFlag: PortFlag
    ) throws -> [String] {
        if case .configAlias(let alias) = profile.openSSHSource {
            try validateEndpoint(profile)
            return [alias]
        }
        guard (1...65535).contains(profile.port) else {
            throw TaskShellError.invalidPort(profile.port)
        }
        var arguments: [String] = []
        if profile.port != 22 { arguments += [portFlag.rawValue, String(profile.port)] }
        if profile.authentication.kind == .privateKey,
           let path = profile.authentication.privateKeyPath {
            arguments += ["-i", path]
        }
        arguments.append("\(profile.username)@\(profile.host)")
        return arguments
    }

    /// True when any hop — not only the target — can produce an OpenSSH
    /// prompt. A saved secret must be delivered through AskPass, and a
    /// password hop with no saved secret has to ask the user.
    public static func requiresInteractiveCredential(
        profile: HostProfile,
        jumpHosts: [HostProfile]
    ) -> Bool {
        ([profile] + jumpHosts).contains {
            $0.authentication.secretID != nil || $0.authentication.kind == .password
        }
    }

    public static func hasSavedCredential(
        profile: HostProfile,
        jumpHosts: [HostProfile]
    ) -> Bool {
        ([profile] + jumpHosts).contains { $0.authentication.secretID != nil }
    }

    /// Authentication options shared by interactive terminals and connection
    /// diagnostics. Per-hop manual ProxyCommands apply the equivalent policy
    /// to each jump host in `jumpConnectionArguments`.
    public static func authenticationArguments(
        profile: HostProfile,
        jumpHosts: [HostProfile]
    ) -> [String] {
        let hasSavedCredential = ([profile] + jumpHosts).contains {
            $0.authentication.secretID != nil
        }
        var arguments = [
            "-o", "NumberOfPasswordPrompts=\(hasSavedCredential ? 2 : 1)"
        ]
        guard case .manual = profile.openSSHSource else { return arguments }
        switch profile.authentication.kind {
        case .password:
            arguments += [
                "-o", "PreferredAuthentications=keyboard-interactive,password",
                "-o", "PubkeyAuthentication=no"
            ]
        case .privateKey:
            arguments += [
                "-o", "PreferredAuthentications=publickey",
                "-o", "IdentitiesOnly=yes"
            ]
        case .agent:
            break
        }
        return arguments
    }

    private static func jumpEndpoint(_ host: HostProfile) throws -> String {
        try validateEndpoint(host)
        if case .configAlias(let alias) = host.openSSHSource { return alias }
        return "\(host.username)@\(formatHost(host.host)):\(host.port)"
    }

    private static func jumpConnectionArguments(
        _ profile: HostProfile,
        forwardingTo destination: HostProfile
    ) throws -> [String] {
        try validateEndpoint(profile)
        try validateEndpoint(destination)
        guard (1...65535).contains(profile.port) else {
            throw TaskShellError.invalidPort(profile.port)
        }
        guard (1...65535).contains(destination.port) else {
            throw TaskShellError.invalidPort(destination.port)
        }
        var arguments = [
            "-T",
            "-o", "ConnectTimeout=\(profile.connectionTimeoutSeconds)",
            "-o", "ServerAliveInterval=\(profile.keepaliveSeconds)",
            "-o", "BatchMode=no",
            "-o", "NumberOfPasswordPrompts=2"
        ]
        if profile.automaticallyTrustNewHostKeys {
            arguments += ["-o", "StrictHostKeyChecking=accept-new"]
        }
        arguments += try OpenSSHProxy.arguments(for: profile)
        switch profile.authentication.kind {
        case .password:
            arguments += [
                "-o", "PreferredAuthentications=keyboard-interactive,password",
                "-o", "PubkeyAuthentication=no"
            ]
        case .privateKey:
            arguments += [
                "-o", "PreferredAuthentications=publickey",
                "-o", "IdentitiesOnly=yes"
            ]
            if let path = profile.authentication.privateKeyPath {
                arguments += ["-i", path]
            }
        case .agent:
            break
        }
        if profile.port != 22 {
            arguments += ["-p", String(profile.port)]
        }
        arguments += ["-W", forwardEndpoint(destination)]
        return arguments
    }

    private static func forwardEndpoint(_ profile: HostProfile) -> String {
        "\(formatHost(profile.host)):\(profile.port)"
    }

    private static func formatHost(_ value: String) -> String {
        if value.hasPrefix("[") && value.hasSuffix("]") { return value }
        return value.contains(":") ? "[\(value)]" : value
    }
}

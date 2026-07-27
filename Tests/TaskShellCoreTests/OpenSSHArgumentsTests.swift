import Foundation
import Testing
@testable import TaskShellCore

private enum JumpChainFixture {
    /// gateway (managed key, :2201) -> relay (password, :2202) -> target (:2203)
    static let gateway = HostProfile(
        name: "gateway", host: "gateway.internal", port: 2201, username: "ops",
        authentication: AuthenticationReference(kind: .privateKey, privateKeyPath: "/managed keys/gateway")
    )
    static let relay = HostProfile(
        name: "relay", host: "relay.internal", port: 2202, username: "relay-user",
        authentication: AuthenticationReference(kind: .password)
    )
    static let target = HostProfile(
        name: "target", host: "target.internal", port: 2203, username: "deploy"
    )
    static let dynamicForward = PortForward(
        name: "socks", sessionID: UUID(), kind: .dynamic, bindAddress: "127.0.0.1", bindPort: 1080
    )

    static func proxyRoute(_ arguments: [String]) -> String? {
        arguments.first { $0.hasPrefix("ProxyCommand=") }
    }
}

@Test func sftpAndTerminalShareTheSameManualJumpRoute() throws {
    let chain = [JumpChainFixture.gateway, JumpChainFixture.relay]
    let terminal = try OpenSSHInvocation.make(profile: JumpChainFixture.target, jumpHosts: chain)
    let sftp = try SFTPInvocation.make(profile: JumpChainFixture.target, jumpHosts: chain)
    let forward = try OpenSSHForwardInvocation.make(
        forward: JumpChainFixture.dynamicForward,
        profile: JumpChainFixture.target,
        jumpHosts: chain
    )
    let terminalRoute = try #require(JumpChainFixture.proxyRoute(terminal.arguments))
    #expect(JumpChainFixture.proxyRoute(sftp.arguments) == terminalRoute)
    #expect(JumpChainFixture.proxyRoute(forward.arguments) == terminalRoute)
}

@Test func sftpJumpRouteCarriesEachHopsIdentityAndAuthenticationPolicy() throws {
    let chain = [JumpChainFixture.gateway, JumpChainFixture.relay]
    let arguments = try SFTPInvocation.make(profile: JumpChainFixture.target, jumpHosts: chain).arguments
    let route = try #require(JumpChainFixture.proxyRoute(arguments))
    // The bastion's managed key is exactly what a bare -J dropped.
    #expect(route.contains("/managed keys/gateway"))
    #expect(route.contains("IdentitiesOnly=yes"))
    #expect(route.contains("PreferredAuthentications=publickey"))
    #expect(route.contains("PreferredAuthentications=keyboard-interactive,password"))
    #expect(route.contains("PubkeyAuthentication=no"))
    #expect(route.contains("BatchMode=no"))
    #expect(route.contains("NumberOfPasswordPrompts=2"))
    #expect(route.contains("relay.internal:2202"))
    #expect(route.contains("target.internal:2203"))
    #expect(!arguments.contains("-J"))
}

@Test func sftpKeepsItsOwnPortFlagWhileNestedHopsUseTheSSHPortFlag() throws {
    let arguments = try SFTPInvocation.make(
        profile: JumpChainFixture.target,
        jumpHosts: [JumpChainFixture.relay]
    ).arguments
    #expect(arguments.contains("-P"))
    #expect(!arguments.contains("-p"))
    let route = try #require(JumpChainFixture.proxyRoute(arguments))
    #expect(route.contains("'-p' '2202'"))
}

@Test func configAliasChainsStillUseProxyJumpOnEverySurface() throws {
    let aliasJump = HostProfile(
        name: "gateway", host: "ignored", username: "ignored",
        openSSHSource: .configAlias("gateway")
    )
    let terminal = try OpenSSHInvocation.make(profile: JumpChainFixture.target, jumpHosts: [aliasJump])
    let sftp = try SFTPInvocation.make(profile: JumpChainFixture.target, jumpHosts: [aliasJump])
    let forward = try OpenSSHForwardInvocation.make(
        forward: JumpChainFixture.dynamicForward,
        profile: JumpChainFixture.target,
        jumpHosts: [aliasJump]
    )
    for arguments in [terminal.arguments, sftp.arguments, forward.arguments] {
        #expect(arguments.contains("-J"))
        #expect(arguments.contains("gateway"))
        #expect(JumpChainFixture.proxyRoute(arguments) == nil)
    }
}

@Test func sftpNormalizesAndValidatesEveryHop() throws {
    let padded = HostProfile(name: "target", host: " target.internal \n", port: 2203, username: " deploy\t")
    let invocation = try SFTPInvocation.make(profile: padded)
    #expect(invocation.arguments.last == "deploy@target.internal")

    let injected = HostProfile(name: "evil", host: "gateway.internal", username: "-oProxyCommand=touch /tmp/x")
    #expect(throws: (any Error).self) {
        _ = try SFTPInvocation.make(profile: JumpChainFixture.target, jumpHosts: [injected])
    }

    let separators = HostProfile(name: "evil", host: "a;b", username: "ops")
    #expect(throws: (any Error).self) {
        _ = try SFTPInvocation.make(profile: JumpChainFixture.target, jumpHosts: [separators])
    }

    let badPort = HostProfile(name: "gateway", host: "gateway.internal", port: 0, username: "ops")
    #expect(throws: TaskShellError.invalidPort(0)) {
        _ = try SFTPInvocation.make(profile: JumpChainFixture.target, jumpHosts: [badPort])
    }
}

@Test func sftpSurfacesOpenSSHDiagnosticsInsteadOfSilence() throws {
    let arguments = try SFTPInvocation.make(profile: JumpChainFixture.target).arguments
    // -q forces ssh's LogLevel to QUIET, which swallowed the real failure.
    #expect(!arguments.contains("-q"))
    #expect(arguments.contains("LogLevel=ERROR"))
}

@Test func sftpArgumentsNeverContainSecretMaterial() throws {
    let secretTarget = HostProfile(
        name: "target", host: "target.internal", username: "deploy",
        authentication: AuthenticationReference(kind: .password, secretID: "opaque-target")
    )
    let secretJump = HostProfile(
        name: "gateway", host: "gateway.internal", username: "ops",
        authentication: AuthenticationReference(kind: .password, secretID: "opaque-jump")
    )
    let joined = try SFTPInvocation.make(profile: secretTarget, jumpHosts: [secretJump])
        .arguments.joined(separator: " ")
    #expect(!joined.contains("opaque-target"))
    #expect(!joined.contains("opaque-jump"))
}

@Test func proxyAndJumpChainRemainMutuallyExclusiveOnEverySurface() throws {
    var proxied = JumpChainFixture.target
    proxied.proxy = ProxyConfiguration(kind: .socks5, host: "127.0.0.1", port: 1080)
    #expect(throws: (any Error).self) {
        _ = try SFTPInvocation.make(profile: proxied, jumpHosts: [JumpChainFixture.gateway])
    }
    #expect(throws: (any Error).self) {
        _ = try OpenSSHInvocation.make(profile: proxied, jumpHosts: [JumpChainFixture.gateway])
    }
}

@Test func sftpDiagnosticsDropInformationalNoiseButKeepAuthenticationFailures() {
    let noise = """
        Connected to relay.internal.
        sftp> ls -la "/"
        Warning: Permanently added 'relay.internal' (ED25519) to the list of known hosts.

        """
    #expect(SFTPDiagnostics.sanitize(noise).isEmpty)

    let failure = noise + "ops@relay.internal: Permission denied (publickey,password).\n"
    #expect(SFTPDiagnostics.sanitize(failure) == "ops@relay.internal: Permission denied (publickey,password).")

    let flood = (1...500).map { "line \($0)" }.joined(separator: "\n")
    let bounded = SFTPDiagnostics.sanitize(flood)
    #expect(bounded.split(separator: "\n").count == 20)
    #expect(bounded.hasSuffix("line 500"))
}

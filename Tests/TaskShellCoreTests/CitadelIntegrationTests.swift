#if canImport(Darwin)
import Darwin
import Foundation
import TaskShellCitadel
import TaskShellCore
import Testing

private struct RejectingCredentialProvider: SSHCredentialProviding {
    func credential(for request: SSHCredentialRequest) async throws -> Data {
        throw TaskShellError.processFailed("An unencrypted integration-test key should not request a passphrase.")
    }
}

private struct TrustingHostKeyApprover: HostKeyApprovalHandling {
    func approve(_ request: HostKeyApprovalRequest) async -> HostKeyApproval { .trust }
}

@Test func citadelRejectsOversizedPrivateKeysBeforeConnecting() async throws {
    let directory = FileManager.default.temporaryDirectory
        .appending(path: "citadel-large-key-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }
    let key = directory.appending(path: "oversized-key")
    try Data(
        repeating: 0x41,
        count: SSHPrivateKeyLimits.maximumBytes + 1
    ).write(to: key)
    let profile = HostProfile(
        name: "Oversized",
        host: "127.0.0.1",
        username: "user",
        authentication: .init(kind: .privateKey, privateKeyPath: key.path),
        engine: .citadel
    )
    let transport = CitadelTransport(
        credentialProvider: RejectingCredentialProvider(),
        approvalHandler: TrustingHostKeyApprover()
    )

    await #expect(throws: TaskShellError.processFailed("The private key is too large.")) {
        try await transport.connect(configuration: .init(profile: profile))
    }
}

@Test func citadelConnectsToLocalOpenSSHAndStreamsPTY() async throws {
    guard #available(macOS 15.0, *),
          FileManager.default.isExecutableFile(atPath: "/usr/sbin/sshd"),
          FileManager.default.isExecutableFile(atPath: "/usr/bin/ssh-keygen") else { return }

    let root = FileManager.default.temporaryDirectory.appending(path: "taskshell-citadel-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true,
                                            attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: root) }
    let hostKey = root.appending(path: "host_key")
    let clientKey = root.appending(path: "client_key")
    try runAndWait("/usr/bin/ssh-keygen", ["-q", "-t", "ed25519", "-N", "", "-f", hostKey.path])
    try runAndWait("/usr/bin/ssh-keygen", ["-q", "-t", "ed25519", "-N", "", "-f", clientKey.path])
    let authorizedKeys = root.appending(path: "authorized_keys")
    try FileManager.default.copyItem(at: clientKey.appendingPathExtension("pub"), to: authorizedKeys)
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: authorizedKeys.path)

    let port = try freeTCPPort()
    let config = root.appending(path: "sshd_config")
    try """
    Port \(port)
    ListenAddress 127.0.0.1
    HostKey \(hostKey.path)
    PidFile \(root.appending(path: "sshd.pid").path)
    AuthorizedKeysFile \(authorizedKeys.path)
    StrictModes no
    PasswordAuthentication no
    KbdInteractiveAuthentication no
    PubkeyAuthentication yes
    AuthenticationMethods publickey
    UsePAM no
    LogLevel ERROR
    """.write(to: config, atomically: true, encoding: .utf8)
    try runAndWait("/usr/sbin/sshd", ["-t", "-f", config.path])
    let server = Process()
    server.executableURL = URL(fileURLWithPath: "/usr/sbin/sshd")
    server.arguments = ["-D", "-e", "-f", config.path]
    server.standardOutput = FileHandle.nullDevice
    server.standardError = FileHandle.nullDevice
    try server.run()
    defer { if server.isRunning { server.terminate(); server.waitUntilExit() } }
    try await Task.sleep(for: .milliseconds(250))
    #expect(server.isRunning)

    let knownHosts = HostKeyStore(url: root.appending(path: "known-hosts.json"))
    let transport = CitadelTransport(credentialProvider: RejectingCredentialProvider(),
                                     hostKeyStore: knownHosts,
                                     approvalHandler: TrustingHostKeyApprover())
    let gateway = HostProfile(name: "local gateway", host: "127.0.0.1", port: port,
                              username: NSUserName(),
                              authentication: .init(kind: .privateKey, privateKeyPath: clientKey.path),
                              connectionTimeoutSeconds: 5, engine: .citadel)
    let profile = HostProfile(name: "local Citadel", host: "127.0.0.1", port: port,
                              username: NSUserName(),
                              authentication: .init(kind: .privateKey, privateKeyPath: clientKey.path),
                              connectionTimeoutSeconds: 5, engine: .citadel)
    try await transport.connect(configuration: .init(profile: profile, jumpHosts: [gateway]))
    let channel = try await transport.openPTY(size: .init(columns: 80, rows: 24),
                                              environment: ["TERM": "xterm-256color"])
    try await channel.send(Data("printf 'citadel-pty-ok\\n'; exit\\n".utf8))
    let output = try await collectOutput(channel.output, until: Data("citadel-pty-ok".utf8), timeout: .seconds(5))
    #expect(String(decoding: output, as: UTF8.self).contains("citadel-pty-ok"))
    await channel.close()
    await transport.disconnect()
    #expect(try await knownHosts.trustedRecords().count == 1)
}

private func runAndWait(_ executable: String, _ arguments: [String]) throws {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = arguments
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    try process.run(); process.waitUntilExit()
    guard process.terminationStatus == 0 else {
        throw TaskShellError.processFailed("\(executable) exited with \(process.terminationStatus)")
    }
}

private func freeTCPPort() throws -> Int {
    let descriptor = Darwin.socket(AF_INET, SOCK_STREAM, 0)
    guard descriptor >= 0 else { throw TaskShellError.processFailed("socket") }
    defer { Darwin.close(descriptor) }
    var address = sockaddr_in()
    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    address.sin_family = sa_family_t(AF_INET)
    address.sin_port = 0
    address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
    let result = withUnsafePointer(to: &address) { pointer in
        pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            Darwin.bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
    }
    guard result == 0 else { throw TaskShellError.processFailed("bind") }
    var length = socklen_t(MemoryLayout<sockaddr_in>.size)
    let readResult = withUnsafeMutablePointer(to: &address) { pointer in
        pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            Darwin.getsockname(descriptor, $0, &length)
        }
    }
    guard readResult == 0 else { throw TaskShellError.processFailed("getsockname") }
    return Int(UInt16(bigEndian: address.sin_port))
}

private func collectOutput(_ stream: PTYOutputStream, until marker: Data,
                           timeout: Duration) async throws -> Data {
    try await withThrowingTaskGroup(of: Data.self) { group in
        group.addTask {
            var result = Data()
            for try await chunk in stream {
                result.append(chunk)
                if result.range(of: marker) != nil { return result }
            }
            return result
        }
        group.addTask {
            try await Task.sleep(for: timeout)
            throw TaskShellError.processFailed("Citadel PTY integration test timed out.")
        }
        let result = try await group.next() ?? Data()
        group.cancelAll()
        return result
    }
}
#endif

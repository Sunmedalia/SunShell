#if canImport(Darwin)
import CryptoKit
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

private actor CountingHostKeyApprover: HostKeyApprovalHandling {
    private(set) var calls = 0

    func approve(_ request: HostKeyApprovalRequest) async -> HostKeyApproval {
        calls += 1
        return .trust
    }
}

private struct LocalSSHDTestFixture {
    let root: URL
    let port: Int
    let clientKey: URL
    let server: Process

    static func start(enableSFTP: Bool = false, enableForwarding: Bool = false) async throws -> Self? {
        guard FileManager.default.isExecutableFile(atPath: "/usr/sbin/sshd"),
              FileManager.default.isExecutableFile(atPath: "/usr/bin/ssh-keygen") else { return nil }
        if enableSFTP, !FileManager.default.isExecutableFile(atPath: "/usr/libexec/sftp-server") {
            return nil
        }

        let root = FileManager.default.temporaryDirectory
            .appending(path: "taskshell-citadel-\(UUID().uuidString)")
        try FileManager.default.createDirectory(
            at: root,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let hostKey = root.appending(path: "host_key")
        let clientKey = root.appending(path: "client_key")
        try runAndWait("/usr/bin/ssh-keygen", ["-q", "-t", "ed25519", "-N", "", "-f", hostKey.path])
        try runAndWait("/usr/bin/ssh-keygen", ["-q", "-t", "ed25519", "-N", "", "-f", clientKey.path])
        let authorizedKeys = root.appending(path: "authorized_keys")
        try FileManager.default.copyItem(at: clientKey.appendingPathExtension("pub"), to: authorizedKeys)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: authorizedKeys.path)

        let port = try freeTCPPort()
        var lines = [
            "Port \(port)",
            "ListenAddress 127.0.0.1",
            "HostKey \(hostKey.path)",
            "PidFile \(root.appending(path: "sshd.pid").path)",
            "AuthorizedKeysFile \(authorizedKeys.path)",
            "StrictModes no",
            "PasswordAuthentication no",
            "KbdInteractiveAuthentication no",
            "PubkeyAuthentication yes",
            "AuthenticationMethods publickey",
            "UsePAM no",
            "LogLevel ERROR"
        ]
        if enableSFTP {
            lines.append("Subsystem sftp /usr/libexec/sftp-server")
        }
        if enableForwarding {
            lines.append("AllowTcpForwarding yes")
            lines.append("GatewayPorts no")
        }
        let config = root.appending(path: "sshd_config")
        try lines.joined(separator: "\n").write(to: config, atomically: true, encoding: .utf8)
        try runAndWait("/usr/sbin/sshd", ["-t", "-f", config.path])
        let server = Process()
        server.executableURL = URL(fileURLWithPath: "/usr/sbin/sshd")
        server.arguments = ["-D", "-e", "-f", config.path]
        server.standardOutput = FileHandle.nullDevice
        server.standardError = FileHandle.nullDevice
        try server.run()
        try await Task.sleep(for: .milliseconds(250))
        guard server.isRunning else {
            try? FileManager.default.removeItem(at: root)
            throw TaskShellError.processFailed("Local sshd failed to stay running.")
        }
        return Self(root: root, port: port, clientKey: clientKey, server: server)
    }

    func makeProfile(
        name: String,
        portOverride: Int? = nil,
        keepaliveSeconds: Int = 30,
        automaticallyTrustNewHostKeys: Bool = false
    ) -> HostProfile {
        HostProfile(
            name: name,
            host: "127.0.0.1",
            port: portOverride ?? port,
            username: NSUserName(),
            authentication: .init(kind: .privateKey, privateKeyPath: clientKey.path),
            keepaliveSeconds: keepaliveSeconds,
            connectionTimeoutSeconds: 5,
            engine: .citadel,
            automaticallyTrustNewHostKeys: automaticallyTrustNewHostKeys
        )
    }

    func stop() {
        if server.isRunning {
            server.terminate()
            server.waitUntilExit()
        }
        try? FileManager.default.removeItem(at: root)
    }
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

@Suite(.serialized)
struct CitadelSSHDIntegrationTests {
    @Test func citadelConnectsToLocalOpenSSHAndStreamsPTY() async throws {
        guard #available(macOS 15.0, *),
              let fixture = try await LocalSSHDTestFixture.start() else { return }
        defer { fixture.stop() }

        let knownHosts = HostKeyStore(url: fixture.root.appending(path: "known-hosts.json"))
        let transport = CitadelTransport(
            credentialProvider: RejectingCredentialProvider(),
            hostKeyStore: knownHosts,
            approvalHandler: TrustingHostKeyApprover()
        )
        let gateway = fixture.makeProfile(name: "local gateway")
        let profile = fixture.makeProfile(name: "local Citadel")
        try await transport.connect(configuration: .init(profile: profile, jumpHosts: [gateway]))
        let channel = try await transport.openPTY(
            size: .init(columns: 80, rows: 24),
            environment: ["TERM": "xterm-256color"]
        )
        try await channel.send(Data("printf 'citadel-pty-ok\\n'; exit\\n".utf8))
        let output = try await collectOutput(
            channel.output,
            until: Data("citadel-pty-ok".utf8),
            timeout: .seconds(5)
        )
        #expect(String(decoding: output, as: UTF8.self).contains("citadel-pty-ok"))
        await channel.close()
        await transport.disconnect()
        #expect(try await knownHosts.trustedRecords().count == 1)
    }

    @Test func citadelConnectionPoolDeduplicatesConcurrentAcquiresAndHonorsAutoTrustAndIdleEviction() async throws {
        guard #available(macOS 15.0, *),
              let fixture = try await LocalSSHDTestFixture.start() else { return }
        defer { fixture.stop() }

        let knownHosts = HostKeyStore(url: fixture.root.appending(path: "known-hosts-pool.json"))
        let approver = CountingHostKeyApprover()
        let pool = CitadelConnectionPool(
            credentialProvider: RejectingCredentialProvider(),
            hostKeyStore: knownHosts,
            approvalHandler: approver,
            idleTimeout: .milliseconds(250)
        )
        let gateway = fixture.makeProfile(name: "pool gateway", automaticallyTrustNewHostKeys: true)
        let target = fixture.makeProfile(name: "pool target", automaticallyTrustNewHostKeys: true)
        let configuration = SSHConnectionConfiguration(profile: target, jumpHosts: [gateway])
        let key = SSHConnectionKey(configuration: configuration)

        let leases = try await withThrowingTaskGroup(of: (any SSHConnectionLease).self) { group in
            for _ in 0..<3 {
                group.addTask {
                    try await pool.acquire(configuration: configuration)
                }
            }
            var acquired: [any SSHConnectionLease] = []
            for try await lease in group {
                acquired.append(lease)
            }
            return acquired
        }

        #expect(leases.count == 3)
        #expect(await pool.totalConnectionsCreated() == 1)
        #expect(await pool.activeConnectionCount() == 1)
        #expect(await pool.leaseCount(for: key) == 3)
        #expect(await approver.calls == 0)
        #expect(try await knownHosts.trustedRecords().count == 1)

        for lease in leases {
            await lease.release()
        }
        #expect(await pool.leaseCount(for: key) == 0)
        try await Task.sleep(for: .milliseconds(450))
        #expect(await pool.activeConnectionCount() == 0)
        await pool.disconnectAll()
    }

    @Test func citadelSFTPChannelSupportsStreamingTransfersDirectoryOpsAndHandleRecycling() async throws {
        guard #available(macOS 15.0, *),
              let fixture = try await LocalSSHDTestFixture.start(enableSFTP: true) else { return }
        defer { fixture.stop() }

        let knownHosts = HostKeyStore(url: fixture.root.appending(path: "known-hosts-sftp.json"))
        let pool = CitadelConnectionPool(
            credentialProvider: RejectingCredentialProvider(),
            hostKeyStore: knownHosts,
            approvalHandler: TrustingHostKeyApprover(),
            idleTimeout: .seconds(5)
        )

        do {
            let profile = fixture.makeProfile(name: "local SFTP", automaticallyTrustNewHostKeys: true)
            let lease = try await pool.acquire(configuration: .init(profile: profile))
            let sftp = try await lease.openSFTP()

            let remoteRoot = fixture.root.appending(path: "sftp-workspace")
            try await sftp.createDirectory(path: remoteRoot.path)

            // Streaming upload (256 KiB) with progress verification
            let payload = Data((0..<(256 * 1_024)).map { UInt8($0 & 0xFF) })
            let localUpload = fixture.root.appending(path: "upload-source.bin")
            try payload.write(to: localUpload)
            let remoteFile = remoteRoot.appending(path: "streamed.bin")
            let uploadProgress = ProgressRecorder()
            try await sftp.upload(
                localURL: localUpload,
                remotePath: remoteFile.path,
                recursive: false,
                onProgress: { uploadProgress.record($0) }
            )
            let uploadSamples = uploadProgress.values
            #expect(!uploadSamples.isEmpty)
            #expect(uploadSamples.last == Int64(payload.count))
            #expect(zip(uploadSamples, uploadSamples.dropFirst()).allSatisfy { $0 <= $1 })

            // Exercise > maxListOperationsPerSubchannel (48) consecutive listings to prove
            // SFTP subchannel recycling prevents server-side handle exhaustion.
            var latestEntries: [RemoteFileEntry] = []
            for _ in 0..<55 {
                latestEntries = try await sftp.list(path: remoteRoot.path)
            }
            #expect(latestEntries.map(\.name) == ["streamed.bin"])
            #expect(latestEntries.first?.size == Int64(payload.count))
            #expect(latestEntries.first?.kind == .file)

            // Streaming download with progress + SHA-256 verification
            let localDownload = fixture.root.appending(path: "download-dest.bin")
            let downloadProgress = ProgressRecorder()
            try await sftp.download(
                remotePath: remoteFile.path,
                localURL: localDownload,
                recursive: false,
                onProgress: { downloadProgress.record($0) }
            )
            #expect(downloadProgress.values.last == Int64(payload.count))
            let downloadedData = try Data(contentsOf: localDownload)
            #expect(SHA256.hash(data: downloadedData) == SHA256.hash(data: payload))

            // Permissions, rename, recursive upload & download, recursive remove
            try await sftp.changePermissions(path: remoteFile.path, mode: "600")
            let attributes = try FileManager.default.attributesOfItem(atPath: remoteFile.path)
            let posix = try #require(attributes[.posixPermissions] as? NSNumber)
            #expect(posix.intValue & 0o777 == 0o600)

            let renamedRemote = remoteRoot.appending(path: "renamed.bin")
            try await sftp.rename(from: remoteFile.path, to: renamedRemote.path)
            #expect(!FileManager.default.fileExists(atPath: remoteFile.path))
            #expect(FileManager.default.fileExists(atPath: renamedRemote.path))

            let localFolder = fixture.root.appending(path: "nested-src")
            let nestedSub = localFolder.appending(path: "sub")
            try FileManager.default.createDirectory(at: nestedSub, withIntermediateDirectories: true)
            try Data("alpha".utf8).write(to: localFolder.appending(path: "a.txt"))
            try Data("beta".utf8).write(to: nestedSub.appending(path: "b.txt"))

            let remoteFolder = remoteRoot.appending(path: "nested-remote")
            try await sftp.upload(localURL: localFolder, remotePath: remoteFolder.path, recursive: true)
            let downloadedFolder = fixture.root.appending(path: "nested-downloaded")
            try await sftp.download(remotePath: remoteFolder.path, localURL: downloadedFolder, recursive: true)
            #expect(try String(contentsOf: downloadedFolder.appending(path: "a.txt"), encoding: .utf8) == "alpha")
            #expect(
                try String(
                    contentsOf: downloadedFolder.appending(path: "sub/b.txt"),
                    encoding: .utf8
                ) == "beta"
            )

            try await sftp.remove(path: remoteRoot.path, recursive: true)
            #expect(!FileManager.default.fileExists(atPath: remoteRoot.path))

            await sftp.close()
            await lease.release()
            await pool.disconnectAll()
        } catch {
            await pool.disconnectAll()
            throw error
        }
    }

    @Test func citadelForwardChannelSupportsLocalRemoteAndDynamicSOCKS5() async throws {
        guard #available(macOS 15.0, *),
              let fixture = try await LocalSSHDTestFixture.start(enableForwarding: true) else { return }
        defer { fixture.stop() }

        let echoServer = try LoopbackEchoServer()
        defer { echoServer.stop() }

        let knownHosts = HostKeyStore(url: fixture.root.appending(path: "known-hosts-fwd.json"))
        let pool = CitadelConnectionPool(
            credentialProvider: RejectingCredentialProvider(),
            hostKeyStore: knownHosts,
            approvalHandler: TrustingHostKeyApprover(),
            idleTimeout: .seconds(5)
        )

        do {
            let profile = fixture.makeProfile(name: "local Forward", automaticallyTrustNewHostKeys: true)
            let lease = try await pool.acquire(configuration: .init(profile: profile))

            // 1. Local port forward (-L)
            let localBindPort = try freeTCPPort()
            let localSpec = PortForward(
                name: "Local Echo",
                sessionID: UUID(),
                kind: .local,
                bindAddress: "127.0.0.1",
                bindPort: localBindPort,
                targetHost: "127.0.0.1",
                targetPort: echoServer.port
            )
            let localForward = try await lease.openForward(localSpec)
            #expect(localForward.boundPort == localBindPort)
            let localResponse = try sendLoopbackTCP(
                port: localBindPort,
                payload: Data("citadel-local-ok\n".utf8),
                expectedBytes: 17
            )
            #expect(String(decoding: localResponse, as: UTF8.self) == "citadel-local-ok\n")
            await localForward.close()

            // 2. Remote port forward (-R) — verifies CitadelSSHChannelDataCodec bridge
            let remoteBindPort = try freeTCPPort()
            let remoteSpec = PortForward(
                name: "Remote Echo",
                sessionID: UUID(),
                kind: .remote,
                bindAddress: "127.0.0.1",
                bindPort: remoteBindPort,
                targetHost: "127.0.0.1",
                targetPort: echoServer.port
            )
            let remoteForward = try await lease.openForward(remoteSpec)
            #expect(remoteForward.boundPort == remoteBindPort)
            let remoteResponse = try sendLoopbackTCP(
                port: remoteBindPort,
                payload: Data("citadel-remote-ok\n".utf8),
                expectedBytes: 18
            )
            #expect(String(decoding: remoteResponse, as: UTF8.self) == "citadel-remote-ok\n")
            await remoteForward.close()

            // 3. Dynamic SOCKS5 forward (-D) with pipelined payload after CONNECT
            let socksPort = try freeTCPPort()
            let socksSpec = PortForward(
                name: "Dynamic SOCKS5",
                sessionID: UUID(),
                kind: .dynamic,
                bindAddress: "127.0.0.1",
                bindPort: socksPort
            )
            let socksForward = try await lease.openForward(socksSpec)
            #expect(socksForward.boundPort == socksPort)
            let socksResponse = try sendSOCKS5Echo(
                socksPort: socksPort,
                targetPort: echoServer.port,
                payload: Data("citadel-socks5-ok\n".utf8)
            )
            #expect(String(decoding: socksResponse, as: UTF8.self) == "citadel-socks5-ok\n")

            // Verify dropping the underlying SSH connection wakes `waitForTermination()` with an error.
            let waitTask = Task {
                try await socksForward.waitForTermination()
            }
            await pool.disconnectAll()
            do {
                try await waitTask.value
                Issue.record("Expected waitForTermination to fail when the SSH pool disconnects")
            } catch {
                #expect(!error.localizedDescription.isEmpty)
            }
            await socksForward.close()
            await lease.release()
        } catch {
            await pool.disconnectAll()
            throw error
        }
    }

    @Test func citadelForwardPreservesHalfClosureAndSupportsImmediateRemoteRestart() async throws {
        guard #available(macOS 15.0, *),
              let fixture = try await LocalSSHDTestFixture.start(enableForwarding: true) else { return }
        defer { fixture.stop() }

        let halfCloseServer = try LoopbackHalfCloseServer()
        defer { halfCloseServer.stop() }

        let knownHosts = HostKeyStore(url: fixture.root.appending(path: "known-hosts-halfclose.json"))
        let pool = CitadelConnectionPool(
            credentialProvider: RejectingCredentialProvider(),
            hostKeyStore: knownHosts,
            approvalHandler: TrustingHostKeyApprover(),
            idleTimeout: .seconds(5)
        )

        do {
            let profile = fixture.makeProfile(name: "HalfClose Forward", automaticallyTrustNewHostKeys: true)
            let lease = try await pool.acquire(configuration: .init(profile: profile))

            // 1. Local forward (-L) must propagate client SHUT_WR as SSH_MSG_CHANNEL_EOF
            //    and keep the reverse direction open for the server's post-EOF reply.
            let localPort = try freeTCPPort()
            let localForward = try await lease.openForward(PortForward(
                name: "Local HalfClose",
                sessionID: UUID(),
                kind: .local,
                bindAddress: "127.0.0.1",
                bindPort: localPort,
                targetHost: "127.0.0.1",
                targetPort: halfCloseServer.port
            ))
            let localReply = try sendHalfCloseTCP(
                port: localPort,
                payload: Data("half-close-local".utf8)
            )
            #expect(String(decoding: localReply, as: UTF8.self) == "eof-ack:half-close-local")
            await localForward.close()

            // 2. Remote forward (-R) must propagate half-closure AND support immediate
            //    restart on the same lease & remote port right after `close()`.
            let remotePort = try freeTCPPort()
            let remoteSpec = PortForward(
                name: "Remote HalfClose",
                sessionID: UUID(),
                kind: .remote,
                bindAddress: "127.0.0.1",
                bindPort: remotePort,
                targetHost: "127.0.0.1",
                targetPort: halfCloseServer.port
            )
            let remoteForward = try await lease.openForward(remoteSpec)
            let remoteReply = try sendHalfCloseTCP(
                port: remotePort,
                payload: Data("half-close-remote".utf8)
            )
            #expect(String(decoding: remoteReply, as: UTF8.self) == "eof-ack:half-close-remote")
            await remoteForward.close()

            // Immediate restart with zero sleep on the exact same pooled lease & port.
            let restartedRemote = try await lease.openForward(remoteSpec)
            #expect(restartedRemote.boundPort == remotePort)
            let restartedReply = try sendHalfCloseTCP(
                port: remotePort,
                payload: Data("restarted-remote".utf8)
            )
            #expect(String(decoding: restartedReply, as: UTF8.self) == "eof-ack:restarted-remote")
            await restartedRemote.close()

            // 3. Dynamic SOCKS5 (-D) must also propagate half-closure cleanly.
            let socksPort = try freeTCPPort()
            let socksForward = try await lease.openForward(PortForward(
                name: "SOCKS5 HalfClose",
                sessionID: UUID(),
                kind: .dynamic,
                bindAddress: "127.0.0.1",
                bindPort: socksPort
            ))
            let socksReply = try sendSOCKS5HalfClose(
                socksPort: socksPort,
                targetPort: halfCloseServer.port,
                payload: Data("half-close-socks5".utf8)
            )
            #expect(String(decoding: socksReply, as: UTF8.self) == "eof-ack:half-close-socks5")
            await socksForward.close()

            await lease.release()
            await pool.disconnectAll()
        } catch {
            await pool.disconnectAll()
            throw error
        }
    }

    @Test func citadelConnectionPoolKeepaliveDetectsSilentBlackholeDisconnect() async throws {
        guard #available(macOS 15.0, *),
              let fixture = try await LocalSSHDTestFixture.start(enableForwarding: true) else { return }
        defer { fixture.stop() }

        let echoServer = try LoopbackEchoServer()
        defer { echoServer.stop() }
        let blackholeProxy = try LoopbackBlackholeProxy(upstreamPort: fixture.port)
        defer { blackholeProxy.stop() }

        let knownHosts = HostKeyStore(url: fixture.root.appending(path: "known-hosts-keepalive.json"))
        let pool = CitadelConnectionPool(
            credentialProvider: RejectingCredentialProvider(),
            hostKeyStore: knownHosts,
            approvalHandler: TrustingHostKeyApprover(),
            idleTimeout: .seconds(5),
            keepaliveIntervalOverride: .milliseconds(150),
            keepaliveProbeTimeoutOverride: .milliseconds(150),
            maximumMissedKeepalives: 2
        )

        do {
            let profile = fixture.makeProfile(
                name: "Blackhole Keepalive",
                portOverride: blackholeProxy.port,
                keepaliveSeconds: 1,
                automaticallyTrustNewHostKeys: true
            )
            let lease = try await pool.acquire(configuration: .init(profile: profile))
            let localPort = try freeTCPPort()
            let forward = try await lease.openForward(PortForward(
                name: "Keepalive Probe Forward",
                sessionID: UUID(),
                kind: .local,
                bindAddress: "127.0.0.1",
                bindPort: localPort,
                targetHost: "127.0.0.1",
                targetPort: echoServer.port
            ))

            // Verify live traffic and let at least one healthy keepalive probe pass first.
            let initialEcho = try sendLoopbackTCP(
                port: localPort,
                payload: Data("alive\n".utf8),
                expectedBytes: 6
            )
            #expect(String(decoding: initialEcho, as: UTF8.self) == "alive\n")
            try await Task.sleep(for: .milliseconds(250))
            #expect(await lease.isAlive)
            #expect(await pool.activeConnectionCount() == 1)

            // Silently blackhole all bytes without closing TCP sockets.
            let terminationTask = Task {
                try await forward.waitForTermination()
            }
            blackholeProxy.enableBlackhole()

            let detectedDisconnect = try await withThrowingTaskGroup(of: Bool.self) { group in
                group.addTask {
                    do {
                        try await terminationTask.value
                        return true
                    } catch {
                        return true
                    }
                }
                group.addTask {
                    try await Task.sleep(for: .seconds(4))
                    return false
                }
                let result = try await group.next() ?? false
                group.cancelAll()
                return result
            }
            #expect(detectedDisconnect)

            for _ in 0..<40 {
                if await pool.activeConnectionCount() == 0, !(await lease.isAlive) { break }
                try await Task.sleep(for: .milliseconds(25))
            }
            #expect(await pool.activeConnectionCount() == 0)
            #expect(!(await lease.isAlive))

            await forward.close()
            await lease.release()
            await pool.disconnectAll()
        } catch {
            await pool.disconnectAll()
            throw error
        }
    }
}

private final class ProgressRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var samples: [Int64] = []

    var values: [Int64] {
        lock.withLock { samples }
    }

    func record(_ value: Int64) {
        lock.withLock { samples.append(value) }
    }
}

private final class LoopbackEchoServer: @unchecked Sendable {
    let port: Int
    private let listenFD: Int32
    private let lock = NSLock()
    private let stoppedSemaphore = DispatchSemaphore(value: 0)
    private var stopped = false

    init() throws {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw TaskShellError.processFailed("echo socket failed") }
        var reuse: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0
        address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0, Darwin.listen(fd, 16) == 0 else {
            Darwin.close(fd)
            throw TaskShellError.processFailed("echo listen failed")
        }
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let gotName = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.getsockname(fd, $0, &length)
            }
        }
        guard gotName == 0 else {
            Darwin.close(fd)
            throw TaskShellError.processFailed("echo getsockname failed")
        }
        self.listenFD = fd
        self.port = Int(UInt16(bigEndian: address.sin_port))
        Thread.detachNewThread {
            self.acceptLoop()
        }
    }

    func stop() {
        let shouldWait = lock.withLock { () -> Bool in
            guard !stopped else { return false }
            stopped = true
            return true
        }
        if shouldWait {
            _ = stoppedSemaphore.wait(timeout: .now() + .seconds(2))
        }
    }

    private func acceptLoop() {
        defer {
            Darwin.close(listenFD)
            stoppedSemaphore.signal()
        }
        while !lock.withLock({ stopped }) {
            var pfd = pollfd(fd: listenFD, events: Int16(POLLIN), revents: 0)
            let ready = Darwin.poll(&pfd, 1, 50)
            if ready <= 0 { continue }
            let clientFD = Darwin.accept(listenFD, nil, nil)
            if clientFD < 0 { break }
            Thread.detachNewThread {
                var buffer = [UInt8](repeating: 0, count: 4_096)
                while true {
                    let readCount = Darwin.read(clientFD, &buffer, buffer.count)
                    if readCount <= 0 { break }
                    var offset = 0
                    while offset < readCount {
                        let written = buffer.withUnsafeBytes { raw in
                            Darwin.write(
                                clientFD,
                                raw.baseAddress?.advanced(by: offset),
                                readCount - offset
                            )
                        }
                        if written <= 0 { break }
                        offset += written
                    }
                }
                Darwin.close(clientFD)
            }
        }
    }
}

private func connectLoopbackTCP(port: Int) throws -> Int32 {
    let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
    guard fd >= 0 else { throw TaskShellError.processFailed("client socket failed") }
    var timeout = timeval(tv_sec: 5, tv_usec: 0)
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
    var address = sockaddr_in()
    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    address.sin_family = sa_family_t(AF_INET)
    address.sin_port = UInt16(port).bigEndian
    address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
    let connected = withUnsafePointer(to: &address) { pointer in
        pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
    }
    guard connected == 0 else {
        Darwin.close(fd)
        throw TaskShellError.processFailed("TCP connect to 127.0.0.1:\(port) failed with errno \(errno)")
    }
    return fd
}

private func writeAll(fd: Int32, data: Data) throws {
    var offset = 0
    while offset < data.count {
        let written = data.withUnsafeBytes { raw in
            Darwin.write(fd, raw.baseAddress?.advanced(by: offset), data.count - offset)
        }
        guard written > 0 else {
            throw TaskShellError.processFailed("TCP write failed")
        }
        offset += written
    }
}

private func readExact(fd: Int32, count: Int) throws -> Data {
    var result = Data()
    result.reserveCapacity(count)
    var buffer = [UInt8](repeating: 0, count: max(count, 64))
    while result.count < count {
        let remaining = count - result.count
        let readCount = Darwin.read(fd, &buffer, min(remaining, buffer.count))
        guard readCount > 0 else {
            throw TaskShellError.processFailed("TCP read ended early after \(result.count)/\(count) bytes")
        }
        result.append(contentsOf: buffer.prefix(readCount))
    }
    return result
}

private func sendLoopbackTCP(port: Int, payload: Data, expectedBytes: Int) throws -> Data {
    let fd = try connectLoopbackTCP(port: port)
    defer { Darwin.close(fd) }
    try writeAll(fd: fd, data: payload)
    return try readExact(fd: fd, count: expectedBytes)
}

private func sendSOCKS5Echo(socksPort: Int, targetPort: Int, payload: Data) throws -> Data {
    let fd = try connectLoopbackTCP(port: socksPort)
    defer { Darwin.close(fd) }
    try writeAll(fd: fd, data: Data([0x05, 0x01, 0x00]))
    let greetingReply = try readExact(fd: fd, count: 2)
    guard greetingReply == Data([0x05, 0x00]) else {
        throw TaskShellError.processFailed("Unexpected SOCKS5 greeting reply")
    }
    var connectAndPayload = Data([
        0x05, 0x01, 0x00, 0x01,
        127, 0, 0, 1,
        UInt8((targetPort >> 8) & 0xFF),
        UInt8(targetPort & 0xFF)
    ])
    connectAndPayload.append(payload)
    try writeAll(fd: fd, data: connectAndPayload)
    let connectReply = try readExact(fd: fd, count: 10)
    guard connectReply.prefix(2) == Data([0x05, 0x00]) else {
        throw TaskShellError.processFailed("SOCKS5 CONNECT rejected with status \(connectReply[1])")
    }
    return try readExact(fd: fd, count: payload.count)
}

private func readAllUntilEOF(fd: Int32) throws -> Data {
    var result = Data()
    var buffer = [UInt8](repeating: 0, count: 4_096)
    while true {
        let readCount = Darwin.read(fd, &buffer, buffer.count)
        if readCount == 0 {
            return result
        }
        guard readCount > 0 else {
            throw TaskShellError.processFailed("TCP read until EOF failed with errno \(errno)")
        }
        result.append(contentsOf: buffer.prefix(readCount))
    }
}

private func sendHalfCloseTCP(port: Int, payload: Data) throws -> Data {
    let fd = try connectLoopbackTCP(port: port)
    defer { Darwin.close(fd) }
    try writeAll(fd: fd, data: payload)
    guard Darwin.shutdown(fd, SHUT_WR) == 0 else {
        throw TaskShellError.processFailed("TCP shutdown(SHUT_WR) failed")
    }
    return try readAllUntilEOF(fd: fd)
}

private func sendSOCKS5HalfClose(socksPort: Int, targetPort: Int, payload: Data) throws -> Data {
    let fd = try connectLoopbackTCP(port: socksPort)
    defer { Darwin.close(fd) }
    try writeAll(fd: fd, data: Data([0x05, 0x01, 0x00]))
    let greetingReply = try readExact(fd: fd, count: 2)
    guard greetingReply == Data([0x05, 0x00]) else {
        throw TaskShellError.processFailed("Unexpected SOCKS5 greeting reply")
    }
    let connectRequest = Data([
        0x05, 0x01, 0x00, 0x01,
        127, 0, 0, 1,
        UInt8((targetPort >> 8) & 0xFF),
        UInt8(targetPort & 0xFF)
    ])
    try writeAll(fd: fd, data: connectRequest)
    let connectReply = try readExact(fd: fd, count: 10)
    guard connectReply.prefix(2) == Data([0x05, 0x00]) else {
        throw TaskShellError.processFailed("SOCKS5 CONNECT rejected with status \(connectReply[1])")
    }
    try writeAll(fd: fd, data: payload)
    guard Darwin.shutdown(fd, SHUT_WR) == 0 else {
        throw TaskShellError.processFailed("SOCKS5 shutdown(SHUT_WR) failed")
    }
    return try readAllUntilEOF(fd: fd)
}

/// Reads until peer EOF (`read() == 0`) and only then writes back `"eof-ack:" + received`.
private final class LoopbackHalfCloseServer: @unchecked Sendable {
    let port: Int
    private let listenFD: Int32
    private let lock = NSLock()
    private let stoppedSemaphore = DispatchSemaphore(value: 0)
    private var stopped = false

    init() throws {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw TaskShellError.processFailed("half-close socket failed") }
        var reuse: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0
        address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0, Darwin.listen(fd, 16) == 0 else {
            Darwin.close(fd)
            throw TaskShellError.processFailed("half-close listen failed")
        }
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let gotName = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.getsockname(fd, $0, &length)
            }
        }
        guard gotName == 0 else {
            Darwin.close(fd)
            throw TaskShellError.processFailed("half-close getsockname failed")
        }
        self.listenFD = fd
        self.port = Int(UInt16(bigEndian: address.sin_port))
        Thread.detachNewThread {
            self.acceptLoop()
        }
    }

    func stop() {
        let shouldWait = lock.withLock { () -> Bool in
            guard !stopped else { return false }
            stopped = true
            return true
        }
        if shouldWait {
            _ = stoppedSemaphore.wait(timeout: .now() + .seconds(2))
        }
    }

    private func acceptLoop() {
        defer {
            Darwin.close(listenFD)
            stoppedSemaphore.signal()
        }
        while !lock.withLock({ stopped }) {
            var pfd = pollfd(fd: listenFD, events: Int16(POLLIN), revents: 0)
            let ready = Darwin.poll(&pfd, 1, 50)
            if ready <= 0 { continue }
            let clientFD = Darwin.accept(listenFD, nil, nil)
            if clientFD < 0 { break }
            Thread.detachNewThread {
                defer { Darwin.close(clientFD) }
                var received = Data()
                var buffer = [UInt8](repeating: 0, count: 4_096)
                while true {
                    let readCount = Darwin.read(clientFD, &buffer, buffer.count)
                    if readCount == 0 { break }
                    if readCount < 0 { return }
                    received.append(contentsOf: buffer.prefix(readCount))
                }
                var reply = Data("eof-ack:".utf8)
                reply.append(received)
                _ = try? writeAll(fd: clientFD, data: reply)
            }
        }
    }
}

/// Forwards loopback TCP bytes to `upstreamPort` until `enableBlackhole()` is called,
/// after which it silently stops forwarding without sending TCP FIN or RST.
private final class LoopbackBlackholeProxy: @unchecked Sendable {
    let port: Int
    private let upstreamPort: Int
    private let listenFD: Int32
    private let lock = NSLock()
    private let stoppedSemaphore = DispatchSemaphore(value: 0)
    private var stopped = false
    private var blackholed = false

    init(upstreamPort: Int) throws {
        self.upstreamPort = upstreamPort
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw TaskShellError.processFailed("proxy socket failed") }
        var reuse: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0
        address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0, Darwin.listen(fd, 8) == 0 else {
            Darwin.close(fd)
            throw TaskShellError.processFailed("proxy listen failed")
        }
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let gotName = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.getsockname(fd, $0, &length)
            }
        }
        guard gotName == 0 else {
            Darwin.close(fd)
            throw TaskShellError.processFailed("proxy getsockname failed")
        }
        self.listenFD = fd
        self.port = Int(UInt16(bigEndian: address.sin_port))
        Thread.detachNewThread {
            self.acceptLoop()
        }
    }

    func enableBlackhole() {
        lock.withLock { blackholed = true }
    }

    func stop() {
        let shouldWait = lock.withLock { () -> Bool in
            guard !stopped else { return false }
            stopped = true
            return true
        }
        if shouldWait {
            _ = stoppedSemaphore.wait(timeout: .now() + .seconds(2))
        }
    }

    private func acceptLoop() {
        defer {
            Darwin.close(listenFD)
            stoppedSemaphore.signal()
        }
        while !lock.withLock({ stopped }) {
            var pfd = pollfd(fd: listenFD, events: Int16(POLLIN), revents: 0)
            let ready = Darwin.poll(&pfd, 1, 50)
            if ready <= 0 { continue }
            let clientFD = Darwin.accept(listenFD, nil, nil)
            if clientFD < 0 { break }
            Thread.detachNewThread {
                self.bridgeConnection(clientFD: clientFD)
            }
        }
    }

    private func bridgeConnection(clientFD: Int32) {
        defer { Darwin.close(clientFD) }
        guard let upstreamFD = try? connectLoopbackTCP(port: upstreamPort) else { return }
        defer { Darwin.close(upstreamFD) }
        var buffer = [UInt8](repeating: 0, count: 8_192)
        while !lock.withLock({ stopped }) {
            if lock.withLock({ blackholed }) {
                usleep(25_000)
                continue
            }
            var pfds = [
                pollfd(fd: clientFD, events: Int16(POLLIN), revents: 0),
                pollfd(fd: upstreamFD, events: Int16(POLLIN), revents: 0)
            ]
            let ready = Darwin.poll(&pfds, 2, 25)
            if ready <= 0 { continue }
            if lock.withLock({ blackholed }) { continue }
            if (pfds[0].revents & Int16(POLLIN | POLLHUP | POLLERR)) != 0 {
                let count = Darwin.read(clientFD, &buffer, buffer.count)
                if count <= 0 { break }
                if (try? writeAll(fd: upstreamFD, data: Data(buffer.prefix(count)))) == nil { break }
            }
            if (pfds[1].revents & Int16(POLLIN | POLLHUP | POLLERR)) != 0 {
                let count = Darwin.read(upstreamFD, &buffer, buffer.count)
                if count <= 0 { break }
                if (try? writeAll(fd: clientFD, data: Data(buffer.prefix(count)))) == nil { break }
            }
        }
    }
}

private func runAndWait(_ executable: String, _ arguments: [String]) throws {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = arguments
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    try process.run()
    process.waitUntilExit()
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

private func collectOutput(
    _ stream: PTYOutputStream,
    until marker: Data,
    timeout: Duration
) async throws -> Data {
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

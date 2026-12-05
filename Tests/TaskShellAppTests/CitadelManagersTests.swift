import Foundation
import Testing
@testable import TaskShellApp
import TaskShellCore

@MainActor
@Test func sftpManagerUsesCitadelPoolAndReusesBrowseSession() async {
    let sftpChannel = MockCitadelSFTPChannel(
        homePath: "/home/dev",
        entriesByPath: [
            "/home/dev": [
                RemoteFileEntry(
                    name: "src",
                    path: "/home/dev/src",
                    kind: .directory,
                    size: 0,
                    permissions: "drwxr-xr-x",
                    owner: "dev",
                    group: "staff",
                    modifiedDescription: "Jul 15 10:00"
                )
            ],
            "/home/dev/src": [
                RemoteFileEntry(
                    name: "main.swift",
                    path: "/home/dev/src/main.swift",
                    kind: .file,
                    size: 42,
                    permissions: "-rw-r--r--",
                    owner: "dev",
                    group: "staff",
                    modifiedDescription: "Jul 15 10:01"
                )
            ]
        ]
    )
    let pool = MockSSHConnectionPool(sftpChannel: sftpChannel)
    let manager = SFTPManager()
    manager.configureCitadelPool(pool, isCitadelAvailable: { true })

    let host = HostProfile(
        name: "Citadel Host",
        host: "example.internal",
        username: "dev",
        authentication: .init(kind: .password, secretID: "sec-1"),
        engine: .citadel
    )
    let session = TerminalSession(kind: .ssh(hostID: host.id), title: "Dev")

    await manager.load(session: session, host: host, jumpHosts: [])
    #expect(manager.state(for: session.id).currentPath == "/home/dev")
    #expect(manager.state(for: session.id).entries.map(\.name) == ["src"])

    await manager.navigate(to: "/home/dev/src", session: session, host: host, jumpHosts: [])
    #expect(manager.state(for: session.id).currentPath == "/home/dev/src")
    #expect(manager.state(for: session.id).entries.map(\.name) == ["main.swift"])

    #expect(await pool.acquireCount == 1)
    #expect(await pool.openSFTPCount == 1)
    await manager.closeAllSessions()
    #expect(await sftpChannel.closeCount == 1)
    #expect(await pool.releaseCount == 1)
}

@MainActor
@Test func sftpManagerFallsBackToOpenSSHOnUnsupportedCitadelErrorOrMacOS14Gate() async {
    let fallbackClient = MockFallbackSFTPClient(homePath: "/fallback")
    let unsupportedPool = MockSSHConnectionPool(
        acquireError: TaskShellError.unsupported("ECDSA key unsupported")
    )
    let host = HostProfile(
        name: "Citadel ECDSA",
        host: "example.internal",
        username: "dev",
        authentication: .init(kind: .password, secretID: "sec-1"),
        engine: .citadel
    )
    let session = TerminalSession(kind: .ssh(hostID: host.id), title: "Dev")

    let manager = SFTPManager()
    manager.configureCitadelPool(unsupportedPool, isCitadelAvailable: { true })
    manager.openSSHClientFactoryOverride = { _, _ in fallbackClient }

    await manager.load(session: session, host: host, jumpHosts: [])
    #expect(manager.state(for: session.id).currentPath == "/fallback")
    #expect(await unsupportedPool.acquireCount == 1)
    #expect(await fallbackClient.listCount == 1)

    // Unified macOS 15+ gate: when unavailable, never invokes Citadel pool at all.
    let gatedPool = MockSSHConnectionPool()
    let gatedManager = SFTPManager()
    gatedManager.configureCitadelPool(gatedPool, isCitadelAvailable: { false })
    gatedManager.openSSHClientFactoryOverride = { _, _ in fallbackClient }
    await gatedManager.load(session: session, host: host, jumpHosts: [])
    #expect(gatedManager.state(for: session.id).currentPath == "/fallback")
    #expect(await gatedPool.acquireCount == 0)
}

@MainActor
@Test func sftpManagerReportsLiveCitadelUploadProgressAndReleasesTransferLease() async throws {
    let tempFile = FileManager.default.temporaryDirectory
        .appending(path: "sunshell-upload-\(UUID().uuidString).bin")
    let payload = Data(repeating: 0x5A, count: 128 * 1_024)
    try payload.write(to: tempFile)
    defer { try? FileManager.default.removeItem(at: tempFile) }

    let sftpChannel = MockCitadelSFTPChannel(homePath: "/uploads", entriesByPath: ["/uploads": []])
    let pool = MockSSHConnectionPool(sftpChannel: sftpChannel)
    let manager = SFTPManager()
    manager.configureCitadelPool(pool, isCitadelAvailable: { true })

    let host = HostProfile(
        name: "Citadel Host",
        host: "example.internal",
        username: "dev",
        authentication: .init(kind: .password, secretID: "sec-1"),
        engine: .citadel
    )
    manager.appHostResolver = { $0 == host.id ? host : nil }
    manager.appJumpResolver = { _ in [] }
    let session = TerminalSession(kind: .ssh(hostID: host.id), title: "Upload")
    await manager.load(session: session, host: host, jumpHosts: [])

    manager.enqueueUpload(urls: [tempFile], session: session, host: host)

    for _ in 0..<40 {
        if manager.jobs.first?.state == .completed { break }
        try await Task.sleep(for: .milliseconds(25))
    }

    let job = try #require(manager.jobs.first)
    #expect(job.state == .completed)
    #expect(job.completedBytes == Int64(payload.count))
    #expect(await sftpChannel.uploadCount == 1)
    await manager.closeAllSessions()
}

@MainActor
@Test func sftpManagerCancelsTransferDuringAcquireAndBeforeInstallingDownload() async throws {
    let tempDir = FileManager.default.temporaryDirectory
        .appending(path: "sunshell-cancel-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let existingDestination = tempDir.appending(path: "existing.txt")
    try Data("original-contents".utf8).write(to: existingDestination)
    let uploadSource = tempDir.appending(path: "upload.txt")
    try Data("upload-payload".utf8).write(to: uploadSource)

    let host = HostProfile(
        name: "Citadel Cancel",
        host: "example.internal",
        username: "dev",
        authentication: .init(kind: .password, secretID: "sec-1"),
        engine: .citadel
    )
    let session = TerminalSession(kind: .ssh(hostID: host.id), title: "Cancel")

    // 1. Cancel a download while `pool.acquire` is suspended: transfer never starts
    // and the existing destination file remains intact.
    let acquireGate = AsyncGate()
    let sftpChannel = MockCitadelSFTPChannel(homePath: "/remote", entriesByPath: ["/remote": []])
    let pool = MockSSHConnectionPool(sftpChannel: sftpChannel, acquireGate: acquireGate)
    let manager = SFTPManager()
    manager.configureCitadelPool(pool, isCitadelAvailable: { true })
    manager.appHostResolver = { $0 == host.id ? host : nil }
    manager.appJumpResolver = { _ in [] }

    let remoteEntry = RemoteFileEntry(
        name: "existing.txt",
        path: "/remote/existing.txt",
        kind: .file,
        size: 32,
        permissions: "-rw-r--r--",
        owner: "dev",
        group: "staff",
        modifiedDescription: "Jul 15 10:00"
    )
    manager.enqueueDownload(entry: remoteEntry, destination: existingDestination, session: session, host: host)

    for _ in 0..<40 {
        if await pool.acquireCount == 1, manager.jobs.first?.state == .running { break }
        try await Task.sleep(for: .milliseconds(20))
    }
    let downloadJob = try #require(manager.jobs.first)
    #expect(downloadJob.state == .running)
    manager.cancel(downloadJob.id)
    #expect(manager.jobs.first?.state == .cancelled)

    await acquireGate.open()
    for _ in 0..<40 {
        if await pool.releaseCount >= 1 { break }
        try await Task.sleep(for: .milliseconds(20))
    }
    try await Task.sleep(for: .milliseconds(40))
    #expect(await sftpChannel.downloadCount == 0)
    #expect(await pool.releaseCount == 1)
    #expect(manager.jobs.first?.state == .cancelled)
    #expect(try String(contentsOf: existingDestination, encoding: .utf8) == "original-contents")

    // 2. Cancel an upload while `pool.acquire` is suspended: upload never executes.
    let uploadGate = AsyncGate()
    let uploadChannel = MockCitadelSFTPChannel(homePath: "/remote", entriesByPath: ["/remote": []])
    let uploadPool = MockSSHConnectionPool(sftpChannel: uploadChannel, acquireGate: uploadGate)
    let uploadManager = SFTPManager()
    uploadManager.configureCitadelPool(uploadPool, isCitadelAvailable: { true })
    uploadManager.appHostResolver = { $0 == host.id ? host : nil }
    uploadManager.appJumpResolver = { _ in [] }

    uploadManager.enqueueUpload(urls: [uploadSource], session: session, host: host)
    for _ in 0..<40 {
        if await uploadPool.acquireCount == 1, uploadManager.jobs.first?.state == .running { break }
        try await Task.sleep(for: .milliseconds(20))
    }
    let uploadJob = try #require(uploadManager.jobs.first)
    uploadManager.cancel(uploadJob.id)
    await uploadGate.open()
    for _ in 0..<40 {
        if await uploadPool.releaseCount >= 1 { break }
        try await Task.sleep(for: .milliseconds(20))
    }
    try await Task.sleep(for: .milliseconds(40))
    #expect(await uploadChannel.uploadCount == 0)
    #expect(await uploadPool.releaseCount == 1)
    #expect(uploadManager.jobs.first?.state == .cancelled)

    // 3. Cancel while download is in flight right before `installDownload`:
    // partial file is deleted and existing destination is not overwritten.
    let downloadGate = AsyncGate()
    let slowDownloadChannel = MockCitadelSFTPChannel(
        homePath: "/remote",
        entriesByPath: ["/remote": []],
        downloadGate: downloadGate
    )
    let slowPool = MockSSHConnectionPool(sftpChannel: slowDownloadChannel)
    let slowManager = SFTPManager()
    slowManager.configureCitadelPool(slowPool, isCitadelAvailable: { true })
    slowManager.appHostResolver = { $0 == host.id ? host : nil }
    slowManager.appJumpResolver = { _ in [] }

    slowManager.enqueueDownload(entry: remoteEntry, destination: existingDestination, session: session, host: host)
    for _ in 0..<40 {
        if await slowDownloadChannel.downloadCount == 1 { break }
        try await Task.sleep(for: .milliseconds(20))
    }
    let slowJob = try #require(slowManager.jobs.first)
    slowManager.cancel(slowJob.id)
    await downloadGate.open()
    for _ in 0..<40 {
        if await slowPool.releaseCount >= 1 { break }
        try await Task.sleep(for: .milliseconds(20))
    }
    try await Task.sleep(for: .milliseconds(40))
    #expect(slowManager.jobs.first?.state == .cancelled)
    #expect(try String(contentsOf: existingDestination, encoding: .utf8) == "original-contents")
    let leftoverPartials = try FileManager.default.contentsOfDirectory(atPath: tempDir.path)
        .filter { $0.contains(".taskshell-part-") }
    #expect(leftoverPartials.isEmpty)
}

@MainActor
@Test func sftpManagerCoalescesConcurrentBrowseOpensAndGuardsSessionDiscardByIdentity() async throws {
    let entries: [String: [RemoteFileEntry]] = [
        "/home/dev": [
            RemoteFileEntry(
                name: "src",
                path: "/home/dev/src",
                kind: .directory,
                size: 0,
                permissions: "drwxr-xr-x",
                owner: "dev",
                group: "staff",
                modifiedDescription: "Jul 15 10:00"
            )
        ]
    ]
    let acquireGate = AsyncGate()
    let firstChannel = MockCitadelSFTPChannel(homePath: "/home/dev", entriesByPath: entries)
    let pool = MockSSHConnectionPool(sftpChannel: firstChannel, acquireGate: acquireGate)
    let manager = SFTPManager()
    manager.configureCitadelPool(pool, isCitadelAvailable: { true })

    let host = HostProfile(
        name: "Citadel Concurrent",
        host: "example.internal",
        username: "dev",
        authentication: .init(kind: .password, secretID: "sec-1"),
        engine: .citadel
    )
    let sessionA = TerminalSession(kind: .ssh(hostID: host.id), title: "Pane A")
    let sessionB = TerminalSession(kind: .ssh(hostID: host.id), title: "Pane B")

    // Two concurrent first-browse operations share a single in-flight open.
    let loadA = Task { await manager.load(session: sessionA, host: host, jumpHosts: []) }
    let loadB = Task { await manager.load(session: sessionB, host: host, jumpHosts: []) }
    for _ in 0..<40 {
        if await pool.acquireCount == 1 { break }
        try await Task.sleep(for: .milliseconds(15))
    }
    try await Task.sleep(for: .milliseconds(30))
    await acquireGate.open()
    await loadA.value
    await loadB.value

    #expect(manager.state(for: sessionA.id).currentPath == "/home/dev")
    #expect(manager.state(for: sessionB.id).currentPath == "/home/dev")
    #expect(manager.state(for: sessionA.id).error == nil)
    #expect(manager.state(for: sessionB.id).error == nil)
    #expect(await pool.acquireCount == 1)
    #expect(await pool.openSFTPCount == 1)
    #expect(await firstChannel.closeCount == 0)

    // Verify a failing operation on an older channel cannot evict a newer healthy session.
    let staleFailGate = AsyncGate()
    await firstChannel.configureListFailure(path: "/stale", gate: staleFailGate, deactivateOnFail: true)
    let staleNav = Task {
        await manager.navigate(to: "/stale", session: sessionA, host: host, jumpHosts: [])
    }
    for _ in 0..<40 {
        if await firstChannel.waitingOnStaleList { break }
        try await Task.sleep(for: .milliseconds(15))
    }

    let replacementChannel = MockCitadelSFTPChannel(homePath: "/home/dev", entriesByPath: entries)
    await pool.setSFTPChannel(replacementChannel)
    manager.invalidateHost(host.id)
    await manager.load(session: sessionB, host: host, jumpHosts: [], force: true)
    #expect(await pool.openSFTPCount == 2)

    await staleFailGate.open()
    await staleNav.value

    #expect(await replacementChannel.closeCount == 0)
    await manager.load(session: sessionB, host: host, jumpHosts: [], force: true)
    #expect(await pool.openSFTPCount == 2)
    await manager.closeAllSessions()
}

@MainActor
@Test func forwardManagerUsesCitadelPoolTracksUnexpectedDisconnectAndCleansUpOnStop() async throws {
    let forwardChannel = MockCitadelForwardChannel(boundPort: 18080)
    let pool = MockSSHConnectionPool(forwardChannel: forwardChannel)
    let manager = ForwardManager()
    manager.configureCitadelPool(pool, isCitadelAvailable: { true })

    var restoreEvents: [(UUID, Bool)] = []
    manager.onRestoreIntentChanged = { id, intent in
        restoreEvents.append((id, intent))
    }

    let host = HostProfile(
        name: "Citadel Forward",
        host: "example.internal",
        username: "dev",
        authentication: .init(kind: .password, secretID: "sec-1"),
        engine: .citadel
    )
    let forward = PortForward(
        name: "API",
        sessionID: UUID(),
        kind: .local,
        bindAddress: "127.0.0.1",
        bindPort: 18080,
        targetHost: "127.0.0.1",
        targetPort: 8080
    )

    await manager.start(forward, host: host, jumpHosts: [])
    guard case .running = manager.state(for: forward.id) else {
        Issue.record("Expected Citadel forward to enter .running immediately")
        return
    }
    #expect(restoreEvents.last?.0 == forward.id && restoreEvents.last?.1 == true)
    #expect(await pool.acquireCount == 1)
    #expect(await pool.openForwardCount == 1)

    // Simulate unexpected SSH transport drop.
    await forwardChannel.failTermination(TaskShellError.processFailed("SSH transport dropped"))
    for _ in 0..<40 {
        if case .failed = manager.state(for: forward.id) { break }
        try await Task.sleep(for: .milliseconds(20))
    }
    guard case .failed(let message) = manager.state(for: forward.id) else {
        Issue.record("Expected Citadel forward to transition to .failed on unexpected drop")
        return
    }
    #expect(message.contains("SSH transport dropped"))

    // Restart and explicitly stop — verifies channel close and lease release.
    let secondChannel = MockCitadelForwardChannel(boundPort: 18080)
    await pool.setForwardChannel(secondChannel)
    await manager.start(forward, host: host, jumpHosts: [])
    guard case .running = manager.state(for: forward.id) else {
        Issue.record("Expected restarted Citadel forward to run")
        return
    }
    manager.stop(forward.id)
    #expect(manager.state(for: forward.id) == .stopped)
    #expect(restoreEvents.last?.0 == forward.id && restoreEvents.last?.1 == false)
    for _ in 0..<40 {
        if await secondChannel.closeCount == 1 { break }
        try await Task.sleep(for: .milliseconds(20))
    }
    #expect(await secondChannel.closeCount == 1)
}

@MainActor
@Test func forwardManagerWaitsForPendingCitadelCleanupBeforeRestartingSameForward() async throws {
    let closeGate = AsyncGate()
    let firstChannel = MockCitadelForwardChannel(boundPort: 19090, closeGate: closeGate)
    let secondChannel = MockCitadelForwardChannel(boundPort: 19090)
    let pool = MockSSHConnectionPool(forwardChannel: firstChannel)
    let manager = ForwardManager()
    manager.configureCitadelPool(pool, isCitadelAvailable: { true })

    let host = HostProfile(
        name: "Citadel Remote Restart",
        host: "example.internal",
        username: "dev",
        authentication: .init(kind: .password, secretID: "sec-1"),
        engine: .citadel
    )
    let forward = PortForward(
        name: "Remote API",
        sessionID: UUID(),
        kind: .remote,
        bindAddress: "127.0.0.1",
        bindPort: 19090,
        targetHost: "127.0.0.1",
        targetPort: 8080
    )

    await manager.start(forward, host: host, jumpHosts: [])
    #expect(await pool.openForwardCount == 1)

    await pool.setForwardChannel(secondChannel)
    manager.stop(forward.id)
    let restartTask = Task {
        await manager.start(forward, host: host, jumpHosts: [])
    }

    // While the previous channel's `close()` is still in progress, the restart must wait
    // instead of racing `openForward` against the previous teardown.
    try await Task.sleep(for: .milliseconds(60))
    #expect(await pool.openForwardCount == 1)
    #expect(await firstChannel.closeStarted)

    await closeGate.open()
    await restartTask.value

    #expect(await firstChannel.closeCount == 1)
    #expect(await pool.openForwardCount == 2)
    guard case .running = manager.state(for: forward.id) else {
        Issue.record("Expected restarted forward to reach .running after prior cleanup completed")
        return
    }
    manager.stop(forward.id)
}

@MainActor
@Test func forwardManagerFallsBackToOpenSSHOnUnsupportedErrorOrMacOS14Gate() async {
    let unsupportedPool = MockSSHConnectionPool(
        acquireError: TaskShellError.unsupported("Unsupported key type")
    )
    let manager = ForwardManager()
    manager.configureCitadelPool(unsupportedPool, isCitadelAvailable: { true })
    var openSSHStarts = 0
    manager.openSSHStartOverride = { _, _, _ in
        openSSHStarts += 1
    }

    let host = HostProfile(
        name: "Citadel Host",
        host: "example.internal",
        username: "dev",
        authentication: .init(kind: .password, secretID: "sec-1"),
        engine: .citadel
    )
    let forward = PortForward(
        name: "SOCKS",
        sessionID: UUID(),
        kind: .dynamic,
        bindAddress: "127.0.0.1",
        bindPort: 1080
    )

    await manager.start(forward, host: host, jumpHosts: [])
    #expect(openSSHStarts == 1)
    #expect(await unsupportedPool.acquireCount == 1)

    // macOS 14 gate skips Citadel entirely.
    let gatedPool = MockSSHConnectionPool()
    let gatedManager = ForwardManager()
    gatedManager.configureCitadelPool(gatedPool, isCitadelAvailable: { false })
    var gatedOpenSSHStarts = 0
    gatedManager.openSSHStartOverride = { _, _, _ in
        gatedOpenSSHStarts += 1
    }
    await gatedManager.start(forward, host: host, jumpHosts: [])
    #expect(gatedOpenSSHStarts == 1)
    #expect(await gatedPool.acquireCount == 0)
}

// MARK: - In-memory mocks

private actor AsyncGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        guard !isOpen else { return }
        await withCheckedContinuation { continuation in
            if isOpen {
                continuation.resume()
            } else {
                waiters.append(continuation)
            }
        }
    }

    func open() {
        guard !isOpen else { return }
        isOpen = true
        let pending = waiters
        waiters.removeAll()
        for waiter in pending {
            waiter.resume()
        }
    }
}

private actor MockSSHConnectionPool: SSHConnectionPooling {
    private(set) var acquireCount = 0
    private(set) var openSFTPCount = 0
    private(set) var openForwardCount = 0
    private(set) var releaseCount = 0
    private let acquireError: Error?
    private let acquireGate: AsyncGate?
    private var sftpChannel: MockCitadelSFTPChannel
    private var forwardChannel: MockCitadelForwardChannel

    init(
        acquireError: Error? = nil,
        sftpChannel: MockCitadelSFTPChannel = MockCitadelSFTPChannel(homePath: "/", entriesByPath: [:]),
        forwardChannel: MockCitadelForwardChannel = MockCitadelForwardChannel(boundPort: 8080),
        acquireGate: AsyncGate? = nil
    ) {
        self.acquireError = acquireError
        self.sftpChannel = sftpChannel
        self.forwardChannel = forwardChannel
        self.acquireGate = acquireGate
    }

    func setSFTPChannel(_ channel: MockCitadelSFTPChannel) {
        self.sftpChannel = channel
    }

    func setForwardChannel(_ channel: MockCitadelForwardChannel) {
        self.forwardChannel = channel
    }

    func acquire(configuration: SSHConnectionConfiguration) async throws -> any SSHConnectionLease {
        acquireCount += 1
        if let acquireGate {
            await acquireGate.wait()
        }
        if let acquireError { throw acquireError }
        return MockSSHConnectionLease(
            key: SSHConnectionKey(configuration: configuration),
            pool: self,
            sftpChannel: sftpChannel,
            forwardChannel: forwardChannel
        )
    }

    func invalidate(hostID: UUID) async {}
    func invalidate(key: SSHConnectionKey) async {}
    func disconnectAll() async {}

    func recordOpenSFTP() { openSFTPCount += 1 }
    func recordOpenForward() { openForwardCount += 1 }
    func recordRelease() { releaseCount += 1 }
}

private actor MockSSHConnectionLease: SSHConnectionLease {
    nonisolated let key: SSHConnectionKey
    private let pool: MockSSHConnectionPool
    private let sftpChannel: MockCitadelSFTPChannel
    private let forwardChannel: MockCitadelForwardChannel
    private var released = false

    init(
        key: SSHConnectionKey,
        pool: MockSSHConnectionPool,
        sftpChannel: MockCitadelSFTPChannel,
        forwardChannel: MockCitadelForwardChannel
    ) {
        self.key = key
        self.pool = pool
        self.sftpChannel = sftpChannel
        self.forwardChannel = forwardChannel
    }

    var isAlive: Bool { !released }

    func openPTY(size: TerminalSize, environment: [String: String]) async throws -> any PTYChannel {
        throw TaskShellError.unsupported("Mock PTY unused")
    }

    func openSFTP() async throws -> any SFTPChannel {
        await pool.recordOpenSFTP()
        return sftpChannel
    }

    func openForward(_ forward: PortForward) async throws -> any ForwardChannel {
        await pool.recordOpenForward()
        return forwardChannel
    }

    func invalidateAndRelease() async {
        await release()
    }

    func release() async {
        guard !released else { return }
        released = true
        await pool.recordRelease()
    }
}

private actor MockCitadelSFTPChannel: SFTPChannel {
    private let homePath: String
    private let entriesByPath: [String: [RemoteFileEntry]]
    private let downloadGate: AsyncGate?
    private(set) var closeCount = 0
    private(set) var uploadCount = 0
    private(set) var downloadCount = 0
    private(set) var waitingOnStaleList = false
    private var failListPath: String?
    private var failListGate: AsyncGate?
    private var deactivateOnListFail = false
    private var active = true

    init(
        homePath: String,
        entriesByPath: [String: [RemoteFileEntry]],
        downloadGate: AsyncGate? = nil
    ) {
        self.homePath = homePath
        self.entriesByPath = entriesByPath
        self.downloadGate = downloadGate
    }

    var isActive: Bool { active }

    func configureListFailure(path: String, gate: AsyncGate, deactivateOnFail: Bool) {
        failListPath = path
        failListGate = gate
        deactivateOnListFail = deactivateOnFail
    }

    func close() async {
        active = false
        closeCount += 1
    }

    func workingDirectory() async throws -> String { homePath }

    func list(path: String) async throws -> [RemoteFileEntry] {
        if path == failListPath, let gate = failListGate {
            waitingOnStaleList = true
            await gate.wait()
            if deactivateOnListFail { active = false }
            throw TaskShellError.processFailed("Stale channel failed")
        }
        return entriesByPath[path] ?? []
    }

    func upload(localURL: URL, remotePath: String, recursive: Bool) async throws {
        try await upload(localURL: localURL, remotePath: remotePath, recursive: recursive, onProgress: nil)
    }

    func upload(
        localURL: URL,
        remotePath: String,
        recursive: Bool,
        onProgress: (@Sendable (Int64) -> Void)?
    ) async throws {
        uploadCount += 1
        let data = try Data(contentsOf: localURL)
        onProgress?(Int64(data.count / 2))
        onProgress?(Int64(data.count))
    }

    func download(remotePath: String, localURL: URL, recursive: Bool) async throws {
        try await download(remotePath: remotePath, localURL: localURL, recursive: recursive, onProgress: nil)
    }

    func download(
        remotePath: String,
        localURL: URL,
        recursive: Bool,
        onProgress: (@Sendable (Int64) -> Void)?
    ) async throws {
        downloadCount += 1
        try Data("new-downloaded-bytes".utf8).write(to: localURL)
        if let downloadGate {
            await downloadGate.wait()
        }
        onProgress?(20)
    }
    func rename(from: String, to: String) async throws {}
    func remove(path: String, recursive: Bool) async throws {}
    func createDirectory(path: String) async throws {}
    func changePermissions(path: String, mode: String) async throws {}
    func cancelCurrentOperation() async {}
}

private actor MockFallbackSFTPClient: SFTPClient {
    private let homePath: String
    private(set) var listCount = 0

    init(homePath: String) {
        self.homePath = homePath
    }

    func workingDirectory() async throws -> String { homePath }
    func list(path: String) async throws -> [RemoteFileEntry] {
        listCount += 1
        return []
    }
    func upload(localURL: URL, remotePath: String, recursive: Bool) async throws {}
    func download(remotePath: String, localURL: URL, recursive: Bool) async throws {}
    func rename(from: String, to: String) async throws {}
    func remove(path: String, recursive: Bool) async throws {}
    func createDirectory(path: String) async throws {}
    func changePermissions(path: String, mode: String) async throws {}
    func cancelCurrentOperation() async {}
}

private actor MockCitadelForwardChannel: ForwardChannel {
    nonisolated let boundPort: Int
    private let closeGate: AsyncGate?
    private(set) var closeStarted = false
    private(set) var closeCount = 0
    private var terminated = false
    private var terminationError: Error?
    private var waiter: CheckedContinuation<Void, Error>?

    init(boundPort: Int, closeGate: AsyncGate? = nil) {
        self.boundPort = boundPort
        self.closeGate = closeGate
    }

    func waitForTermination() async throws {
        if terminated {
            if let terminationError { throw terminationError }
            return
        }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            if terminated {
                if let terminationError {
                    continuation.resume(throwing: terminationError)
                } else {
                    continuation.resume()
                }
            } else {
                waiter = continuation
            }
        }
    }

    func failTermination(_ error: Error) {
        guard !terminated else { return }
        terminated = true
        terminationError = error
        waiter?.resume(throwing: error)
        waiter = nil
    }

    func close() async {
        closeStarted = true
        if let closeGate {
            await closeGate.wait()
        }
        closeCount += 1
        guard !terminated else { return }
        terminated = true
        waiter?.resume()
        waiter = nil
    }
}

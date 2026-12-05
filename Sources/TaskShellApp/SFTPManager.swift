import AppKit
import Foundation
import Observation
import TaskShellCore

struct SFTPBrowserState: Equatable {
    var currentPath = ""
    var homePath = ""
    var entries: [RemoteFileEntry] = []
    var backHistory: [String] = []
    var forwardHistory: [String] = []
    var isLoading = false
    var error: String?

    var canGoBack: Bool { !backHistory.isEmpty }
    var canGoForward: Bool { !forwardHistory.isEmpty }
}

@MainActor @Observable
final class SFTPManager {
    private(set) var browsers: [UUID: SFTPBrowserState] = [:]
    private(set) var jobs: [TransferJob] = []
    var onJobsChanged: (([TransferJob]) -> Void)?
    var onDirectoryChanged: ((UUID, String) -> Void)?

    private struct PooledSFTPSession {
        let id = UUID()
        let lease: any SSHConnectionLease
        let channel: any SFTPChannel
    }

    private struct TransferClientLease {
        let client: any SFTPClient
        let reportsProgress: Bool
        let cleanup: @Sendable () async -> Void
    }

    private var queueTask: Task<Void, Never>?
    private var currentTransferClient: (any SFTPClient)?
    private var activeTransferJobID: UUID?
    private var activeTransferTask: Task<Void, Never>?
    private var cancelledJobIDs: Set<UUID> = []
    private var navigationTokens: [UUID: UUID] = [:]
    private var credentialProvider: (any SSHCredentialProviding)?
    private var hostKeyApprovalHandler: (any HostKeyApprovalHandling)?
    private var citadelPool: (any SSHConnectionPooling)?
    private var citadelAvailabilityProvider: () -> Bool = {
        TransportSelectionPolicy.isCitadelSupportedOnCurrentOS
    }
    private var pooledSessions: [SSHConnectionKey: PooledSFTPSession] = [:]
    private var inFlightPooledOpens: [SSHConnectionKey: Task<PooledSFTPSession, Error>] = [:]
    private var invalidationGeneration: UInt64 = 0
    var openSSHClientFactoryOverride: ((HostProfile, [HostProfile]) throws -> any SFTPClient)?

    /// Routes every hop's OpenSSH prompt into the same native credential and
    /// host-key UI the terminal uses, so a bastion that needs a password or a
    /// first-use host key can be answered while browsing files.
    func configureOpenSSHAskPass(credentialProvider: any SSHCredentialProviding,
                                 hostKeyApprovalHandler: any HostKeyApprovalHandling) {
        self.credentialProvider = credentialProvider
        self.hostKeyApprovalHandler = hostKeyApprovalHandler
    }

    /// Enables native Citadel SFTP backed by the shared SSH connection pool.
    /// Profiles ineligible for Citadel (or failing with `.unsupported`) fall
    /// back transparently to `/usr/bin/sftp`.
    func configureCitadelPool(
        _ pool: any SSHConnectionPooling,
        isCitadelAvailable: (() -> Bool)? = nil
    ) {
        self.citadelPool = pool
        if let isCitadelAvailable {
            self.citadelAvailabilityProvider = isCitadelAvailable
        }
    }

    func invalidateHost(_ hostID: UUID) {
        invalidationGeneration &+= 1
        let matchingInFlight = inFlightPooledOpens.keys.filter { $0.hostIDs.contains(hostID) }
        for key in matchingInFlight {
            inFlightPooledOpens.removeValue(forKey: key)?.cancel()
        }
        let matchingKeys = pooledSessions.keys.filter { $0.hostIDs.contains(hostID) }
        for key in matchingKeys {
            guard let session = pooledSessions.removeValue(forKey: key) else { continue }
            Task {
                await session.channel.close()
                await session.lease.release()
            }
        }
    }

    func closeAllSessions() async {
        invalidationGeneration &+= 1
        let pending = Array(inFlightPooledOpens.values)
        inFlightPooledOpens.removeAll()
        for task in pending { task.cancel() }
        let sessions = Array(pooledSessions.values)
        pooledSessions.removeAll()
        for session in sessions {
            await session.channel.close()
            await session.lease.release()
        }
    }

    func restoreJobs(_ saved: [TransferJob]) { jobs = saved }
    func state(for sessionID: UUID) -> SFTPBrowserState { browsers[sessionID] ?? .init() }

    func load(session: TerminalSession, host: HostProfile, jumpHosts: [HostProfile], force: Bool = false) async {
        if !force, let state = browsers[session.id], !state.entries.isEmpty || state.isLoading { return }
        await navigate(to: session.sftpDirectory, session: session, host: host, jumpHosts: jumpHosts)
    }

    func navigate(to requestedPath: String?, session: TerminalSession, host: HostProfile,
                  jumpHosts: [HostProfile]) async {
        let token = beginNavigation(session.id)
        let previous = state(for: session.id)
        do {
            let result = try await directory(path: requestedPath, knownHome: previous.homePath,
                                             host: host, jumpHosts: jumpHosts)
            guard navigationTokens[session.id] == token else { return }
            var state = previous
            if state.homePath.isEmpty { state.homePath = result.homePath }
            if !state.currentPath.isEmpty, state.currentPath != result.path {
                state.backHistory.append(state.currentPath)
                state.backHistory = Array(state.backHistory.suffix(50))
                state.forwardHistory.removeAll()
            }
            apply(result, to: &state, sessionID: session.id)
        } catch {
            finishNavigationFailure(error, token: token, sessionID: session.id)
        }
    }

    func goBack(session: TerminalSession, host: HostProfile, jumpHosts: [HostProfile]) async {
        let previous = state(for: session.id)
        guard let target = previous.backHistory.last else { return }
        await navigateHistory(to: target, direction: .back, previous: previous,
                              session: session, host: host, jumpHosts: jumpHosts)
    }

    func goForward(session: TerminalSession, host: HostProfile, jumpHosts: [HostProfile]) async {
        let previous = state(for: session.id)
        guard let target = previous.forwardHistory.last else { return }
        await navigateHistory(to: target, direction: .forward, previous: previous,
                              session: session, host: host, jumpHosts: jumpHosts)
    }

    func goHome(session: TerminalSession, host: HostProfile, jumpHosts: [HostProfile]) async {
        let home = state(for: session.id).homePath
        await navigate(to: home.isEmpty ? nil : home, session: session, host: host, jumpHosts: jumpHosts)
    }

    func createDirectory(name: String, session: TerminalSession, host: HostProfile,
                         jumpHosts: [HostProfile]) async throws {
        try SFTPPathQuoting.validateLeafName(name)
        let current = state(for: session.id).currentPath
        let path = SFTPPathQuoting.join(directory: current, name: name)
        try await withClient(host: host, jumpHosts: jumpHosts) { try await $0.createDirectory(path: path) }
        await navigate(to: current, session: session, host: host, jumpHosts: jumpHosts)
    }

    func rename(_ entry: RemoteFileEntry, newName: String, session: TerminalSession,
                host: HostProfile, jumpHosts: [HostProfile]) async throws {
        try SFTPPathQuoting.validateLeafName(newName)
        let destination = SFTPPathQuoting.join(directory: state(for: session.id).currentPath, name: newName)
        try await withClient(host: host, jumpHosts: jumpHosts) { try await $0.rename(from: entry.path, to: destination) }
        await navigate(to: state(for: session.id).currentPath, session: session, host: host, jumpHosts: jumpHosts)
    }

    func remove(_ entry: RemoteFileEntry, session: TerminalSession, host: HostProfile,
                jumpHosts: [HostProfile]) async throws {
        try await remove([entry], session: session, host: host, jumpHosts: jumpHosts)
    }

    func remove(_ entries: [RemoteFileEntry], session: TerminalSession, host: HostProfile,
                jumpHosts: [HostProfile]) async throws {
        try await withClient(host: host, jumpHosts: jumpHosts) {
            for entry in entries {
                try await $0.remove(path: entry.path, recursive: entry.kind == .directory)
            }
        }
        await navigate(to: state(for: session.id).currentPath, session: session, host: host, jumpHosts: jumpHosts)
    }

    func changePermissions(_ entries: [RemoteFileEntry], mode: String, session: TerminalSession,
                           host: HostProfile, jumpHosts: [HostProfile]) async throws {
        let validated = try SFTPPermissions.validate(mode)
        try await withClient(host: host, jumpHosts: jumpHosts) { client in
            try await client.changePermissions(paths: entries.map(\.path), mode: validated)
        }
        await navigate(to: state(for: session.id).currentPath, session: session, host: host, jumpHosts: jumpHosts)
    }

    func enqueueUpload(urls: [URL], session: TerminalSession, host: HostProfile) {
        let remoteDirectory = state(for: session.id).currentPath
        for url in urls {
            let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey])
            jobs.append(.init(hostID: host.id, sessionID: session.id, direction: .upload,
                              source: url.path, destination: SFTPPathQuoting.join(directory: remoteDirectory, name: url.lastPathComponent),
                              isDirectory: values?.isDirectory == true, totalBytes: values?.fileSize.map(Int64.init)))
        }
        jobsDidChange(); processQueue()
    }

    func enqueueDownload(entry: RemoteFileEntry, destination: URL, session: TerminalSession, host: HostProfile) {
        jobs.append(.init(hostID: host.id, sessionID: session.id, direction: .download,
                          source: entry.path, destination: destination.path,
                          isDirectory: entry.kind == .directory, totalBytes: entry.kind == .file ? entry.size : nil))
        jobsDidChange(); processQueue()
    }

    func enqueueDownloads(entries: [RemoteFileEntry], destinationDirectory: URL,
                          session: TerminalSession, host: HostProfile) {
        for entry in entries {
            enqueueDownload(entry: entry, destination: destinationDirectory.appending(path: entry.name),
                            session: session, host: host)
        }
    }

    func readTextFile(_ entry: RemoteFileEntry, host: HostProfile,
                      jumpHosts: [HostProfile], maximumBytes: Int) async throws -> String {
        guard entry.kind == .file else { throw AIError.binaryFile }
        guard entry.size <= Int64(maximumBytes) else { throw AIError.attachmentTooLarge }
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "sunshell-ai-\(UUID().uuidString)", directoryHint: .isDirectory)
        let target = directory.appending(path: "attachment")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        try await withClient(host: host, jumpHosts: jumpHosts) {
            try await $0.download(remotePath: entry.path, localURL: target, recursive: false)
        }
        let data = try Data(contentsOf: target)
        guard data.count <= maximumBytes else { throw AIError.attachmentTooLarge }
        return try AIContextSanitizer.decodeText(data)
    }

    func retry(_ id: UUID) {
        guard let index = jobs.firstIndex(where: { $0.id == id && ($0.state == .failed || $0.state == .cancelled) }) else { return }
        cancelledJobIDs.remove(id)
        jobs[index].state = .queued; jobs[index].error = nil; jobs[index].completedBytes = 0; jobs[index].retryCount += 1
        jobsDidChange(); processQueue()
    }

    func cancel(_ id: UUID) {
        let wasRunning = jobs.first(where: { $0.id == id })?.state == .running || activeTransferJobID == id
        if wasRunning { cancelledJobIDs.insert(id) }
        if let index = jobs.firstIndex(where: { $0.id == id }) { jobs[index].state = .cancelled; jobs[index].error = nil; jobsDidChange() }
        if activeTransferJobID == id {
            activeTransferTask?.cancel()
            let client = currentTransferClient
            if let client {
                Task { await client.cancelCurrentOperation() }
            }
        }
    }

    func clearFinished() {
        jobs.removeAll { $0.state == .completed || $0.state == .cancelled }
        jobsDidChange()
    }

    func removeJob(_ id: UUID) {
        guard jobs.first(where: { $0.id == id })?.state != .running else { return }
        jobs.removeAll { $0.id == id }
        jobsDidChange()
    }

    func revealDownload(_ job: TransferJob) {
        guard job.direction == .download else { return }
        NSWorkspace.shared.selectFile(job.destination, inFileViewerRootedAtPath: "")
    }

    private enum HistoryDirection { case back, forward }

    private func navigateHistory(to target: String, direction: HistoryDirection, previous: SFTPBrowserState,
                                 session: TerminalSession, host: HostProfile,
                                 jumpHosts: [HostProfile]) async {
        let token = beginNavigation(session.id)
        do {
            let result = try await directory(path: target, knownHome: previous.homePath,
                                             host: host, jumpHosts: jumpHosts)
            guard navigationTokens[session.id] == token else { return }
            var state = previous
            switch direction {
            case .back:
                _ = state.backHistory.popLast()
                if !state.currentPath.isEmpty { state.forwardHistory.append(state.currentPath) }
            case .forward:
                _ = state.forwardHistory.popLast()
                if !state.currentPath.isEmpty { state.backHistory.append(state.currentPath) }
            }
            apply(result, to: &state, sessionID: session.id)
        } catch {
            finishNavigationFailure(error, token: token, sessionID: session.id)
        }
    }

    private func beginNavigation(_ sessionID: UUID) -> UUID {
        let token = UUID()
        navigationTokens[sessionID] = token
        var state = browsers[sessionID] ?? .init()
        state.isLoading = true
        state.error = nil
        browsers[sessionID] = state
        return token
    }

    private func directory(path requestedPath: String?, knownHome: String, host: HostProfile,
                           jumpHosts: [HostProfile]) async throws -> (path: String, homePath: String,
                                                                      entries: [RemoteFileEntry]) {
        try await withClient(host: host, jumpHosts: jumpHosts) { client in
            if knownHome.isEmpty {
                return try await client.initialDirectory(path: requestedPath)
            }
            let home = knownHome
            let path: String
            if let requestedPath, !requestedPath.isEmpty { path = requestedPath }
            else { path = home }
            return (path, home, try await client.list(path: path))
        }
    }

    private func apply(_ result: (path: String, homePath: String, entries: [RemoteFileEntry]),
                       to state: inout SFTPBrowserState, sessionID: UUID) {
        state.currentPath = result.path
        state.entries = result.entries
        state.isLoading = false
        state.error = nil
        browsers[sessionID] = state
        navigationTokens.removeValue(forKey: sessionID)
        onDirectoryChanged?(sessionID, result.path)
    }

    private func finishNavigationFailure(_ error: Error, token: UUID, sessionID: UUID) {
        guard navigationTokens[sessionID] == token else { return }
        var state = browsers[sessionID] ?? .init()
        state.isLoading = false
        state.error = error.localizedDescription
        browsers[sessionID] = state
        navigationTokens.removeValue(forKey: sessionID)
    }

    private func processQueue() {
        guard queueTask == nil else { return }
        queueTask = Task { [weak self] in
            guard let self else { return }
            while let job = self.jobs.first(where: { $0.state == .queued }) {
                await self.run(jobID: job.id)
            }
            self.queueTask = nil
        }
    }

    private func run(jobID: UUID) async {
        guard let index = jobs.firstIndex(where: { $0.id == jobID }),
              let host = appHostResolver?(jobs[index].hostID) else {
            fail(jobID, "The connection for this transfer no longer exists."); return
        }
        guard jobs[index].state == .queued, !cancelledJobIDs.contains(jobID) else {
            cancelledJobIDs.remove(jobID)
            return
        }
        let job = jobs[index]
        let jumpHosts = appJumpResolver?(host) ?? []
        jobs[index].state = .running; jobs[index].error = nil; jobsDidChange()
        let attemptTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.executeTransferAttempt(job: job, host: host, jumpHosts: jumpHosts)
        }
        activeTransferJobID = job.id
        activeTransferTask = attemptTask
        await attemptTask.value
        if activeTransferJobID == job.id {
            activeTransferJobID = nil
            activeTransferTask = nil
        }
    }

    private func executeTransferAttempt(
        job: TransferJob,
        host: HostProfile,
        jumpHosts: [HostProfile]
    ) async {
        let partialURL = URL(fileURLWithPath: job.destination + ".taskshell-part-" + job.id.uuidString)
        var progressTask: Task<Void, Never>?
        var transferLease: TransferClientLease?
        let isCancelled: () -> Bool = { [weak self] in
            Task.isCancelled || self?.cancelledJobIDs.contains(job.id) == true
        }
        do {
            let acquired = try await acquireTransferClient(host: host, jumpHosts: jumpHosts)
            transferLease = acquired
            guard !isCancelled() else {
                await acquired.cleanup()
                transferLease = nil
                cancelledJobIDs.remove(job.id)
                return
            }
            currentTransferClient = acquired.client
            let progressCallback = makeProgressCallback(jobID: job.id)
            if job.direction == .upload {
                try await acquired.client.upload(
                    localURL: URL(fileURLWithPath: job.source),
                    remotePath: job.destination,
                    recursive: job.isDirectory,
                    onProgress: acquired.reportsProgress ? progressCallback : nil
                )
            } else {
                try? FileManager.default.removeItem(at: partialURL)
                if !acquired.reportsProgress {
                    progressTask = startDownloadProgress(jobID: job.id, partialURL: partialURL)
                }
                try await acquired.client.download(
                    remotePath: job.source,
                    localURL: partialURL,
                    recursive: job.isDirectory,
                    onProgress: acquired.reportsProgress ? progressCallback : nil
                )
                progressTask?.cancel()
                guard !isCancelled() else {
                    try? FileManager.default.removeItem(at: partialURL)
                    currentTransferClient = nil
                    await acquired.cleanup()
                    transferLease = nil
                    cancelledJobIDs.remove(job.id)
                    return
                }
                try installDownload(partialURL: partialURL, destination: URL(fileURLWithPath: job.destination))
            }
            currentTransferClient = nil
            await acquired.cleanup()
            transferLease = nil
            guard !isCancelled() else {
                try? FileManager.default.removeItem(at: partialURL)
                cancelledJobIDs.remove(job.id)
                return
            }
            if let current = jobs.firstIndex(where: { $0.id == job.id }) {
                jobs[current].state = .completed
                jobs[current].completedBytes = jobs[current].totalBytes ?? jobs[current].completedBytes
                jobsDidChange()
            }
        } catch {
            progressTask?.cancel(); try? FileManager.default.removeItem(at: partialURL)
            currentTransferClient = nil
            if let transferLease { await transferLease.cleanup() }
            if Task.isCancelled || cancelledJobIDs.remove(job.id) != nil { return }
            fail(job.id, error.localizedDescription)
        }
    }

    var appHostResolver: ((UUID) -> HostProfile?)?
    var appJumpResolver: ((HostProfile) -> [HostProfile])?

    private func fail(_ id: UUID, _ message: String) {
        guard let index = jobs.firstIndex(where: { $0.id == id }) else { return }
        jobs[index].state = .failed; jobs[index].error = message; jobsDidChange()
    }

    private func startDownloadProgress(jobID: UUID, partialURL: URL) -> Task<Void, Never> {
        Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(250))
                let size = ((try? FileManager.default.attributesOfItem(atPath: partialURL.path)[.size]) as? NSNumber)?.int64Value ?? 0
                guard let self, let index = self.jobs.firstIndex(where: { $0.id == jobID }) else { continue }
                self.jobs[index].completedBytes = size
            }
        }
    }

    private func installDownload(partialURL: URL, destination: URL) throws {
        if FileManager.default.fileExists(atPath: destination.path) {
            _ = try FileManager.default.replaceItemAt(destination, withItemAt: partialURL)
        } else {
            try FileManager.default.moveItem(at: partialURL, to: destination)
        }
    }

    private func jobsDidChange() {
        let completed = jobs.filter { $0.state == .completed }.sorted { $0.createdAt > $1.createdAt }
        if completed.count > 50 {
            let keep = Set(completed.prefix(50).map(\.id))
            jobs.removeAll { $0.state == .completed && !keep.contains($0.id) }
        }
        onJobsChanged?(jobs)
    }

    private func withClient<T>(host: HostProfile, jumpHosts: [HostProfile],
                               operation: (any SFTPClient) async throws -> T) async throws -> T {
        if shouldUseCitadel(host: host, jumpHosts: jumpHosts) {
            let key = SSHConnectionKey(profile: host, jumpHosts: jumpHosts)
            do {
                let session = try await borrowPooledCitadelSession(key: key, host: host, jumpHosts: jumpHosts)
                do {
                    return try await operation(session.channel)
                } catch {
                    if !(await session.channel.isActive) {
                        await discardPooledSession(for: key, expectedSessionID: session.id)
                    }
                    throw error
                }
            } catch let error as TaskShellError where Self.shouldFallbackToOpenSSH(error) {
                // Transparently fall back to OpenSSH for unsupported Citadel algorithms/keys.
            }
        }
        return try await operation(try makeOpenSSHClient(host: host, jumpHosts: jumpHosts))
    }

    private func acquireTransferClient(
        host: HostProfile,
        jumpHosts: [HostProfile]
    ) async throws -> TransferClientLease {
        if shouldUseCitadel(host: host, jumpHosts: jumpHosts), let pool = citadelPool {
            do {
                try Task.checkCancellation()
                let configuration = SSHConnectionConfiguration(profile: host, jumpHosts: jumpHosts)
                let lease = try await pool.acquire(configuration: configuration)
                do {
                    try Task.checkCancellation()
                    let channel = try await lease.openSFTP()
                    return TransferClientLease(client: channel, reportsProgress: true) {
                        await channel.close()
                        await lease.release()
                    }
                } catch {
                    await lease.release()
                    throw error
                }
            } catch let error as TaskShellError where Self.shouldFallbackToOpenSSH(error) {
                // Fall back cleanly to `/usr/bin/sftp`.
            }
        }
        try Task.checkCancellation()
        let openSSH = try makeOpenSSHClient(host: host, jumpHosts: jumpHosts)
        return TransferClientLease(client: openSSH, reportsProgress: false) {}
    }

    private func borrowPooledCitadelSession(
        key: SSHConnectionKey,
        host: HostProfile,
        jumpHosts: [HostProfile]
    ) async throws -> PooledSFTPSession {
        if let existing = pooledSessions[key] {
            if await existing.lease.isAlive, await existing.channel.isActive {
                return existing
            }
            await discardPooledSession(for: key, expectedSessionID: existing.id)
        }
        if let inFlight = inFlightPooledOpens[key] {
            return try await inFlight.value
        }
        guard let pool = citadelPool else {
            throw TaskShellError.unsupported("Citadel SFTP pool is not configured.")
        }
        let openGeneration = invalidationGeneration
        let configuration = SSHConnectionConfiguration(profile: host, jumpHosts: jumpHosts)
        let openTask = Task<PooledSFTPSession, Error> { @MainActor [weak self] in
            let lease = try await pool.acquire(configuration: configuration)
            do {
                let channel = try await lease.openSFTP()
                let session = PooledSFTPSession(lease: lease, channel: channel)
                guard let self, self.invalidationGeneration == openGeneration, !Task.isCancelled else {
                    await channel.close()
                    await lease.release()
                    throw CancellationError()
                }
                if let existing = self.pooledSessions[key] {
                    await channel.close()
                    await lease.release()
                    return existing
                }
                self.pooledSessions[key] = session
                return session
            } catch {
                await lease.release()
                throw error
            }
        }
        inFlightPooledOpens[key] = openTask
        defer {
            if inFlightPooledOpens[key] == openTask {
                inFlightPooledOpens.removeValue(forKey: key)
            }
        }
        return try await openTask.value
    }

    private func discardPooledSession(for key: SSHConnectionKey, expectedSessionID: UUID) async {
        guard let session = pooledSessions[key], session.id == expectedSessionID else { return }
        pooledSessions.removeValue(forKey: key)
        await session.channel.close()
        await session.lease.release()
    }

    private func shouldUseCitadel(host: HostProfile, jumpHosts: [HostProfile]) -> Bool {
        guard citadelPool != nil else { return false }
        return TransportSelectionPolicy.select(
            profile: host,
            jumpHosts: jumpHosts,
            capability: .sftp,
            isCitadelAvailable: citadelAvailabilityProvider()
        ).engine == .citadel
    }

    private static func shouldFallbackToOpenSSH(_ error: TaskShellError) -> Bool {
        if case .unsupported = error { return true }
        return false
    }

    private func makeProgressCallback(jobID: UUID) -> @Sendable (Int64) -> Void {
        let throttle = TransferProgressThrottle()
        return { [weak self] completedBytes in
            guard throttle.shouldEmit(bytes: completedBytes) else { return }
            Task { @MainActor [weak self] in
                guard let self, let index = self.jobs.firstIndex(where: { $0.id == jobID }),
                      self.jobs[index].state == .running else { return }
                self.jobs[index].completedBytes = max(self.jobs[index].completedBytes, completedBytes)
            }
        }
    }

    private func makeOpenSSHClient(host: HostProfile, jumpHosts: [HostProfile]) throws -> any SFTPClient {
        if let override = openSSHClientFactoryOverride {
            return try override(host, jumpHosts)
        }
        let responderProviders = credentialProvider.flatMap { provider in
            hostKeyApprovalHandler.map { (credentials: provider, approvals: $0) }
        }
        // Deliberately `.automatic` rather than forcing AskPass: batch mode is
        // what gives sftp strict per-command exit codes, and the file browser
        // only runs against an already-connected session, so both hops' host
        // keys are known by then. Only a chain that can actually prompt gives
        // that up.
        let baseInvocation = try SFTPInvocation.make(profile: host, jumpHosts: jumpHosts,
                                                     credentialPolicy: .automatic)
        let secretID = host.authentication.secretID
        guard OpenSSHArguments.requiresInteractiveCredential(profile: host, jumpHosts: jumpHosts) else {
            return OpenSSHSFTPClient(invocation: baseInvocation)
        }
        let secretStore = credentialStore(for: host.authentication.secretStorage)
        let helperPath = askPassHelperPath()
        // Each hop may need its own prompt, so allow the chain a full timeout per hop.
        let timeout = TimeInterval((jumpHosts.count + 1) * (host.connectionTimeoutSeconds + 15))
        return OpenSSHSFTPClient {
            var invocation = baseInvocation
            let broker: AskPassBroker
            if let responderProviders {
                broker = AskPassBroker(secretID: nil, promptResponder: OpenSSHAskPassResponder(
                    target: host,
                    jumpHosts: jumpHosts,
                    credentialProvider: responderProviders.credentials,
                    hostKeyApprovalHandler: responderProviders.approvals
                ))
            } else {
                broker = AskPassBroker(secretID: secretID, secretStore: secretStore)
            }
            let environment = try broker.start(timeout: max(90, timeout))
            environment.prepareOpenSSH(arguments: &invocation.arguments)
            invocation.environment.merge(environment.variables(helperPath: helperPath)) { _, new in new }
            return SFTPExecutionContext(invocation: invocation) { broker.cancel() }
        }
    }

    private func askPassHelperPath() -> String {
        let bundled = Bundle.main.bundleURL.appending(path: "Contents/Helpers/SunShellAskPass").path
        if FileManager.default.isExecutableFile(atPath: bundled) { return bundled }
        return Bundle.main.executableURL?.deletingLastPathComponent().appending(path: "SunShellAskPass").path ?? bundled
    }
}

private final class TransferProgressThrottle: @unchecked Sendable {
    private let lock = NSLock()
    private var lastEmit: ContinuousClock.Instant?
    private var lastBytes: Int64 = 0

    func shouldEmit(bytes: Int64) -> Bool {
        let now = ContinuousClock.now
        lock.lock()
        defer { lock.unlock() }
        guard let previous = lastEmit else {
            lastEmit = now
            lastBytes = bytes
            return true
        }
        if previous.duration(to: now) >= .milliseconds(100) || (bytes - lastBytes) >= 64 * 1_024 {
            lastEmit = now
            lastBytes = bytes
            return true
        }
        return false
    }
}

import AppKit
import Foundation
import Observation
import TaskShellCore

struct SFTPBrowserState: Equatable {
    var currentPath = ""
    var entries: [RemoteFileEntry] = []
    var isLoading = false
    var error: String?
}

@MainActor @Observable
final class SFTPManager {
    private(set) var browsers: [UUID: SFTPBrowserState] = [:]
    private(set) var jobs: [TransferJob] = []
    var onJobsChanged: (([TransferJob]) -> Void)?
    var onDirectoryChanged: ((UUID, String) -> Void)?

    private let secretStore = ApplicationSecretStore()
    private var queueTask: Task<Void, Never>?
    private var currentTransferClient: (any SFTPClient)?
    private var cancelledJobIDs: Set<UUID> = []

    func restoreJobs(_ saved: [TransferJob]) { jobs = saved }
    func state(for sessionID: UUID) -> SFTPBrowserState { browsers[sessionID] ?? .init() }

    func load(session: TerminalSession, host: HostProfile, jumpHosts: [HostProfile], force: Bool = false) async {
        if !force, let state = browsers[session.id], !state.entries.isEmpty || state.isLoading { return }
        await navigate(to: session.sftpDirectory, session: session, host: host, jumpHosts: jumpHosts)
    }

    func navigate(to requestedPath: String?, session: TerminalSession, host: HostProfile,
                  jumpHosts: [HostProfile]) async {
        var state = browsers[session.id] ?? .init(); state.isLoading = true; state.error = nil
        browsers[session.id] = state
        do {
            let result = try await withClient(host: host, jumpHosts: jumpHosts) { client -> (String, [RemoteFileEntry]) in
                let path: String
                if let requestedPath, !requestedPath.isEmpty { path = requestedPath }
                else { path = try await client.workingDirectory() }
                return (path, try await client.list(path: path))
            }
            state.currentPath = result.0; state.entries = result.1; state.isLoading = false
            browsers[session.id] = state; onDirectoryChanged?(session.id, result.0)
        } catch {
            state.isLoading = false; state.error = error.localizedDescription; browsers[session.id] = state
        }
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
        try await withClient(host: host, jumpHosts: jumpHosts) {
            try await $0.remove(path: entry.path, recursive: entry.kind == .directory)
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

    func retry(_ id: UUID) {
        guard let index = jobs.firstIndex(where: { $0.id == id && ($0.state == .failed || $0.state == .cancelled) }) else { return }
        cancelledJobIDs.remove(id)
        jobs[index].state = .queued; jobs[index].error = nil; jobs[index].completedBytes = 0; jobs[index].retryCount += 1
        jobsDidChange(); processQueue()
    }

    func cancel(_ id: UUID) {
        let wasRunning = jobs.first(where: { $0.id == id })?.state == .running
        if wasRunning { cancelledJobIDs.insert(id) }
        if let index = jobs.firstIndex(where: { $0.id == id }) { jobs[index].state = .cancelled; jobs[index].error = nil; jobsDidChange() }
        if wasRunning { Task { await currentTransferClient?.cancelCurrentOperation() } }
    }

    func clearFinished() {
        jobs.removeAll { $0.state == .completed || $0.state == .cancelled }
        jobsDidChange()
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
        let job = jobs[index]
        let jumpHosts = appJumpResolver?(host) ?? []
        jobs[index].state = .running; jobs[index].error = nil; jobsDidChange()
        let partialURL = URL(fileURLWithPath: job.destination + ".taskshell-part-" + job.id.uuidString)
        var progressTask: Task<Void, Never>?
        do {
            let pair = try makeClient(host: host, jumpHosts: jumpHosts); currentTransferClient = pair.client
            defer { pair.broker?.cancel(); currentTransferClient = nil }
            if job.direction == .upload {
                try await pair.client.upload(localURL: URL(fileURLWithPath: job.source), remotePath: job.destination,
                                             recursive: job.isDirectory)
            } else {
                try? FileManager.default.removeItem(at: partialURL)
                progressTask = startDownloadProgress(jobID: job.id, partialURL: partialURL)
                try await pair.client.download(remotePath: job.source, localURL: partialURL, recursive: job.isDirectory)
                progressTask?.cancel()
                try installDownload(partialURL: partialURL, destination: URL(fileURLWithPath: job.destination))
            }
            guard cancelledJobIDs.remove(job.id) == nil else { try? FileManager.default.removeItem(at: partialURL); return }
            if let current = jobs.firstIndex(where: { $0.id == job.id }) {
                jobs[current].state = .completed
                jobs[current].completedBytes = jobs[current].totalBytes ?? jobs[current].completedBytes
                jobsDidChange()
            }
        } catch {
            progressTask?.cancel(); try? FileManager.default.removeItem(at: partialURL)
            if cancelledJobIDs.remove(job.id) != nil { return }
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
        let pair = try makeClient(host: host, jumpHosts: jumpHosts)
        defer { pair.broker?.cancel() }
        return try await operation(pair.client)
    }

    private func makeClient(host: HostProfile, jumpHosts: [HostProfile]) throws -> (client: any SFTPClient, broker: AskPassBroker?) {
        var invocation = try SFTPInvocation.make(profile: host, jumpHosts: jumpHosts)
        var broker: AskPassBroker?
        if let secretID = host.authentication.secretID {
            let value = AskPassBroker(secretID: secretID, secretStore: secretStore)
            let environment = try value.start()
            invocation.environment.merge(environment.variables(helperPath: askPassHelperPath())) { _, new in new }
            broker = value
        }
        return (OpenSSHSFTPClient(invocation: invocation), broker)
    }

    private func askPassHelperPath() -> String {
        let bundled = Bundle.main.bundleURL.appending(path: "Contents/Helpers/SunShellAskPass").path
        if FileManager.default.isExecutableFile(atPath: bundled) { return bundled }
        return Bundle.main.executableURL?.deletingLastPathComponent().appending(path: "SunShellAskPass").path ?? bundled
    }
}

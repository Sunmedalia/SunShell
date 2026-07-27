import CoreServices
import Darwin
import Foundation
import TaskShellCore

enum GitRuntimeError: LocalizedError, Equatable {
    case commandFailed(status: Int32, message: String)
    case launchFailed(String)
    case timedOut(seconds: Int)
    case outputTooLarge(limit: Int)
    case cancelled
    case repositoryUnavailable

    var errorDescription: String? {
        switch self {
        case .commandFailed(let status, let message):
            message.isEmpty
                ? String(localized: "Git exited with status \(status).")
                : message
        case .launchFailed(let detail):
            String(localized: "Git could not start: \(detail)")
        case .timedOut(let seconds):
            String(localized: "Git did not finish within \(seconds) seconds.")
        case .outputTooLarge(let limit):
            String(localized: "Git output exceeded the \(limit / 1_048_576) MB safety limit.")
        case .cancelled:
            String(localized: "The Git operation was cancelled.")
        case .repositoryUnavailable:
            String(localized: "The active terminal is not inside a Git repository.")
        }
    }
}

struct GitCommandOutput: Sendable, Equatable {
    var status: Int32
    var stdout: Data
    var stderr: Data

    var stdoutString: String {
        String(decoding: stdout, as: UTF8.self)
    }

    var stderrString: String {
        String(decoding: stderr, as: UTF8.self)
    }
}

private final class GitProcessController: @unchecked Sendable {
    private let lock = NSLock()
    private var process: Process?
    private var processGroupID: pid_t?

    func set(_ value: Process?, processGroupID: pid_t? = nil) {
        lock.lock()
        process = value
        self.processGroupID = processGroupID
        lock.unlock()
    }

    func terminate() {
        lock.lock()
        let current = process
        let groupID = processGroupID
        lock.unlock()
        guard let current, current.isRunning else { return }
        if let groupID {
            Darwin.kill(-groupID, SIGTERM)
        } else {
            current.terminate()
        }
    }

    func kill() {
        lock.lock()
        let current = process
        let groupID = processGroupID
        lock.unlock()
        guard let current, current.isRunning else { return }
        if let groupID {
            Darwin.kill(-groupID, SIGKILL)
        } else {
            Darwin.kill(current.processIdentifier, SIGKILL)
        }
    }
}

actor GitRawProcessExecutor {
    static let shared = GitRawProcessExecutor()

    func run(
        _ specification: RemoteProcessSpecification,
        input: Data?,
        timeout: TimeInterval,
        maximumOutputBytes: Int
    ) async throws -> GitCommandOutput {
        let fileManager = FileManager.default
        let outputURL = fileManager.temporaryDirectory
            .appending(path: "sunshell-git-\(UUID().uuidString).out")
        let errorURL = fileManager.temporaryDirectory
            .appending(path: "sunshell-git-\(UUID().uuidString).err")
        _ = fileManager.createFile(atPath: outputURL.path, contents: nil)
        _ = fileManager.createFile(atPath: errorURL.path, contents: nil)
        defer {
            try? fileManager.removeItem(at: outputURL)
            try? fileManager.removeItem(at: errorURL)
            specification.askPassBroker?.cancel()
        }

        let process = Process()
        let inputPipe = Pipe()
        let outputHandle = try FileHandle(forWritingTo: outputURL)
        let errorHandle = try FileHandle(forWritingTo: errorURL)
        process.executableURL = specification.executableURL
        process.arguments = specification.arguments
        process.environment = specification.environment
        process.currentDirectoryURL = specification.currentDirectoryURL
        process.standardInput = inputPipe
        process.standardOutput = outputHandle
        process.standardError = errorHandle

        let controller = GitProcessController()
        controller.set(process)
        defer {
            controller.set(nil)
            try? inputPipe.fileHandleForWriting.close()
            try? outputHandle.close()
            try? errorHandle.close()
        }

        return try await withTaskCancellationHandler {
            guard !Task.isCancelled else { throw GitRuntimeError.cancelled }
            do {
                try process.run()
            } catch {
                throw GitRuntimeError.launchFailed(error.localizedDescription)
            }
            let processID = process.processIdentifier
            let processGroupID = Darwin.setpgid(processID, processID) == 0
                ? processID : nil
            controller.set(process, processGroupID: processGroupID)

            do {
                if !specification.bootstrapInput.isEmpty {
                    try inputPipe.fileHandleForWriting.write(
                        contentsOf: specification.bootstrapInput
                    )
                }
                if let input, !input.isEmpty {
                    try inputPipe.fileHandleForWriting.write(contentsOf: input)
                }
                try inputPipe.fileHandleForWriting.close()
            } catch {
                await Self.stop(process, controller: controller)
                throw GitRuntimeError.commandFailed(
                    status: -1,
                    message: error.localizedDescription
                )
            }

            let startedAt = Date()
            while process.isRunning {
                guard !Task.isCancelled else {
                    await Self.stop(process, controller: controller)
                    throw GitRuntimeError.cancelled
                }
                if Date().timeIntervalSince(startedAt) >= timeout {
                    await Self.stop(process, controller: controller)
                    throw GitRuntimeError.timedOut(
                        seconds: max(1, Int(ceil(timeout)))
                    )
                }
                let outputSize = Self.fileSize(outputURL)
                let errorSize = Self.fileSize(errorURL)
                if outputSize + errorSize > maximumOutputBytes {
                    await Self.stop(process, controller: controller)
                    throw GitRuntimeError.outputTooLarge(limit: maximumOutputBytes)
                }
                try await Task.sleep(for: .milliseconds(25))
            }

            try? outputHandle.synchronize()
            try? errorHandle.synchronize()
            let stdout = (try? Data(contentsOf: outputURL)) ?? Data()
            let stderr = (try? Data(contentsOf: errorURL)) ?? Data()
            guard stdout.count + stderr.count <= maximumOutputBytes else {
                throw GitRuntimeError.outputTooLarge(limit: maximumOutputBytes)
            }
            return GitCommandOutput(
                status: process.terminationStatus,
                stdout: stdout,
                stderr: stderr
            )
        } onCancel: {
            controller.terminate()
        }
    }

    private static func fileSize(_ url: URL) -> Int {
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        if let value = attributes?[.size] as? NSNumber {
            return value.intValue
        }
        return 0
    }

    private static func stop(
        _ process: Process,
        controller: GitProcessController
    ) async {
        controller.terminate()
        for _ in 0..<40 where process.isRunning {
            try? await Task.sleep(for: .milliseconds(25))
        }
        if process.isRunning {
            controller.kill()
        }
        for _ in 0..<40 where process.isRunning {
            try? await Task.sleep(for: .milliseconds(25))
        }
    }
}

@MainActor
final class GitCommandService {
    static let maximumOutputBytes = 4 * 1_024 * 1_024

    private var credentialProvider: (any SSHCredentialProviding)?
    private var hostKeyApprovalHandler: (any HostKeyApprovalHandling)?

    func configureOpenSSHAskPass(
        credentialProvider: any SSHCredentialProviding,
        hostKeyApprovalHandler: any HostKeyApprovalHandling
    ) {
        self.credentialProvider = credentialProvider
        self.hostKeyApprovalHandler = hostKeyApprovalHandler
    }

    func runGit(
        arguments: [String],
        in repository: GitRepository,
        input: Data? = nil,
        timeout: TimeInterval = 30,
        allowedExitCodes: Set<Int32> = [0]
    ) async throws -> GitCommandOutput {
        try await run(
            executable: "git",
            arguments: [
                "-c", "color.ui=false",
                "-c", "core.quotepath=false"
            ] + arguments,
            workingDirectory: repository.root,
            transport: repository.transport,
            input: input,
            timeout: timeout,
            allowedExitCodes: allowedExitCodes
        )
    }

    func runGit(
        arguments: [String],
        in context: GitTerminalContext,
        input: Data? = nil,
        timeout: TimeInterval = 30,
        allowedExitCodes: Set<Int32> = [0]
    ) async throws -> GitCommandOutput {
        try await run(
            executable: "git",
            arguments: [
                "-c", "color.ui=false",
                "-c", "core.quotepath=false"
            ] + arguments,
            workingDirectory: context.directory,
            transport: context.transport,
            input: input,
            timeout: timeout,
            allowedExitCodes: allowedExitCodes
        )
    }

    func runUtility(
        executable: String,
        arguments: [String],
        in repository: GitRepository,
        timeout: TimeInterval = 30
    ) async throws -> GitCommandOutput {
        try await run(
            executable: executable,
            arguments: arguments,
            workingDirectory: repository.root,
            transport: repository.transport,
            input: nil,
            timeout: timeout,
            allowedExitCodes: [0]
        )
    }

    func remoteMonitorSpecification(for repository: GitRepository) throws -> RemoteProcessSpecification {
        guard case .remote(let host, let jumpHosts) = repository.transport else {
            throw GitRuntimeError.repositoryUnavailable
        }
        let script = """
        while :; do
          git -c color.ui=false -c core.quotepath=false status \
        --porcelain=v2 -z --branch --untracked-files=all | git hash-object --stdin
          sleep 2
        done
        """
        let builder = OpenSSHRemoteProcessSpecificationBuilder(
            host: host,
            jumpHosts: jumpHosts,
            credentialProvider: credentialProvider,
            hostKeyApprovalHandler: hostKeyApprovalHandler
        )
        return try builder.make(
            command: RemoteAgentCommand(
                executable: "/bin/sh",
                arguments: ["-c", script],
                environment: ["LC_ALL": .literal("C"), "NO_COLOR": .literal("1")]
            ),
            workingDirectory: repository.root
        )
    }

    private func run(
        executable: String,
        arguments: [String],
        workingDirectory: String,
        transport: GitRepositoryTransport,
        input: Data?,
        timeout: TimeInterval,
        allowedExitCodes: Set<Int32>
    ) async throws -> GitCommandOutput {
        let specification: RemoteProcessSpecification
        switch transport {
        case .local:
            let path: String
            switch executable {
            case "git":
                path = "/usr/bin/git"
            default:
                path = executable
            }
            var environment = ProcessInfo.processInfo.environment
            environment["LC_ALL"] = "C"
            environment["NO_COLOR"] = "1"
            environment["GIT_TERMINAL_PROMPT"] = "0"
            specification = RemoteProcessSpecification(
                executableURL: URL(fileURLWithPath: path),
                arguments: arguments,
                environment: environment,
                currentDirectoryURL: URL(fileURLWithPath: workingDirectory)
            )
        case .remote(let host, let jumpHosts):
            let builder = OpenSSHRemoteProcessSpecificationBuilder(
                host: host,
                jumpHosts: jumpHosts,
                credentialProvider: credentialProvider,
                hostKeyApprovalHandler: hostKeyApprovalHandler
            )
            specification = try builder.make(
                command: RemoteAgentCommand(
                    executable: executable,
                    arguments: arguments,
                    environment: ["LC_ALL": .literal("C"), "NO_COLOR": .literal("1")]
                ),
                workingDirectory: workingDirectory
            )
        }

        let output = try await GitRawProcessExecutor.shared.run(
            specification,
            input: input,
            timeout: timeout,
            maximumOutputBytes: Self.maximumOutputBytes
        )
        guard allowedExitCodes.contains(output.status) else {
            let message = Self.safeError(output.stderrString.isEmpty
                                         ? output.stdoutString : output.stderrString)
            throw GitRuntimeError.commandFailed(status: output.status, message: message)
        }
        return output
    }

    private static func safeError(_ value: String) -> String {
        String(value.prefix(8_192)).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

final class GitFileSystemWatcher: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.sunshell.git-fsevents", qos: .utility)
    private let onChange: @Sendable () -> Void
    private var stream: FSEventStreamRef?

    init(paths: [String], onChange: @escaping @Sendable () -> Void) {
        self.onChange = onChange
        start(paths: Array(Set(paths)).filter { !$0.isEmpty })
    }

    deinit {
        guard let stream else { return }
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
    }

    fileprivate func didReceiveEvent() {
        onChange()
    }

    private func start(paths: [String]) {
        guard !paths.isEmpty else { return }
        var context = FSEventStreamContext(
            version: 0,
            info: Unmanaged.passUnretained(self).toOpaque(),
            retain: nil,
            release: nil,
            copyDescription: nil
        )
        let flags = FSEventStreamCreateFlags(
            kFSEventStreamCreateFlagFileEvents
                | kFSEventStreamCreateFlagWatchRoot
                | kFSEventStreamCreateFlagNoDefer
        )
        guard let created = FSEventStreamCreate(
            kCFAllocatorDefault,
            gitFileSystemEventCallback,
            &context,
            paths as CFArray,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
            0.15,
            flags
        ) else {
            return
        }
        stream = created
        FSEventStreamSetDispatchQueue(created, queue)
        FSEventStreamStart(created)
    }
}

private let gitFileSystemEventCallback: FSEventStreamCallback = {
    _, callbackInfo, _, _, _, _ in
    guard let callbackInfo else { return }
    let watcher = Unmanaged<GitFileSystemWatcher>
        .fromOpaque(callbackInfo)
        .takeUnretainedValue()
    watcher.didReceiveEvent()
}

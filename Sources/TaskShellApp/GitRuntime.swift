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
    var wasTruncated: Bool = false

    var stdoutString: String {
        String(decoding: stdout, as: UTF8.self)
    }

    var stderrString: String {
        String(decoding: stderr, as: UTF8.self)
    }
}

enum GitOutputPolicy: Sendable, Equatable {
    case complete(maximumBytes: Int)
    case truncate(maximumBytes: Int)

    var maximumBytes: Int {
        switch self {
        case .complete(let maximumBytes), .truncate(let maximumBytes):
            max(1, maximumBytes)
        }
    }

    var allowsTruncation: Bool {
        if case .truncate = self { return true }
        return false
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
        outputPolicy: GitOutputPolicy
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
            var wasTruncated = false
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
                if outputSize + errorSize > outputPolicy.maximumBytes {
                    await Self.stop(process, controller: controller)
                    guard outputPolicy.allowsTruncation else {
                        throw GitRuntimeError.outputTooLarge(limit: outputPolicy.maximumBytes)
                    }
                    wasTruncated = true
                    break
                }
                try await Task.sleep(for: .milliseconds(25))
            }

            try? outputHandle.synchronize()
            try? errorHandle.synchronize()
            let stdout = Self.prefix(
                of: outputURL,
                maximumBytes: outputPolicy.maximumBytes
            )
            let remainingBytes = max(0, outputPolicy.maximumBytes - stdout.count)
            let stderr = Self.prefix(of: errorURL, maximumBytes: remainingBytes)
            let totalSize = Self.fileSize(outputURL) + Self.fileSize(errorURL)
            if totalSize > outputPolicy.maximumBytes {
                guard outputPolicy.allowsTruncation else {
                    throw GitRuntimeError.outputTooLarge(limit: outputPolicy.maximumBytes)
                }
                wasTruncated = true
            }
            return GitCommandOutput(
                status: process.terminationStatus,
                stdout: stdout,
                stderr: stderr,
                wasTruncated: wasTruncated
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

    private static func prefix(of url: URL, maximumBytes: Int) -> Data {
        guard maximumBytes > 0,
              let handle = try? FileHandle(forReadingFrom: url) else {
            return Data()
        }
        defer { try? handle.close() }
        return (try? handle.read(upToCount: maximumBytes)) ?? Data()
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
protocol GitCommandRunning: AnyObject {
    func configureOpenSSHAskPass(
        credentialProvider: any SSHCredentialProviding,
        hostKeyApprovalHandler: any HostKeyApprovalHandling
    )

    func executeGit(
        arguments: [String],
        in repository: GitRepository,
        input: Data?,
        timeout: TimeInterval,
        allowedExitCodes: Set<Int32>,
        outputPolicy: GitOutputPolicy
    ) async throws -> GitCommandOutput

    func executeGit(
        arguments: [String],
        in context: GitTerminalContext,
        input: Data?,
        timeout: TimeInterval,
        allowedExitCodes: Set<Int32>,
        outputPolicy: GitOutputPolicy
    ) async throws -> GitCommandOutput

    func executeUtility(
        executable: String,
        arguments: [String],
        in repository: GitRepository,
        timeout: TimeInterval,
        outputPolicy: GitOutputPolicy
    ) async throws -> GitCommandOutput

    func remoteMonitorSpecification(
        for repository: GitRepository
    ) throws -> RemoteProcessSpecification
}

extension GitCommandRunning {
    func runGit(
        arguments: [String],
        in repository: GitRepository,
        input: Data? = nil,
        timeout: TimeInterval = 30,
        allowedExitCodes: Set<Int32> = [0],
        outputPolicy: GitOutputPolicy = .complete(
            maximumBytes: GitCommandService.maximumOutputBytes
        )
    ) async throws -> GitCommandOutput {
        try await executeGit(
            arguments: arguments,
            in: repository,
            input: input,
            timeout: timeout,
            allowedExitCodes: allowedExitCodes,
            outputPolicy: outputPolicy
        )
    }

    func runGit(
        arguments: [String],
        in context: GitTerminalContext,
        input: Data? = nil,
        timeout: TimeInterval = 30,
        allowedExitCodes: Set<Int32> = [0],
        outputPolicy: GitOutputPolicy = .complete(
            maximumBytes: GitCommandService.maximumOutputBytes
        )
    ) async throws -> GitCommandOutput {
        try await executeGit(
            arguments: arguments,
            in: context,
            input: input,
            timeout: timeout,
            allowedExitCodes: allowedExitCodes,
            outputPolicy: outputPolicy
        )
    }

    func runUtility(
        executable: String,
        arguments: [String],
        in repository: GitRepository,
        timeout: TimeInterval = 30,
        outputPolicy: GitOutputPolicy = .complete(
            maximumBytes: GitCommandService.maximumOutputBytes
        )
    ) async throws -> GitCommandOutput {
        try await executeUtility(
            executable: executable,
            arguments: arguments,
            in: repository,
            timeout: timeout,
            outputPolicy: outputPolicy
        )
    }
}

@MainActor
final class GitCommandService: GitCommandRunning {
    static let maximumOutputBytes = 4 * 1_024 * 1_024
    static let maximumMetadataOutputBytes = 32 * 1_024 * 1_024

    private var credentialProvider: (any SSHCredentialProviding)?
    private var hostKeyApprovalHandler: (any HostKeyApprovalHandling)?

    func configureOpenSSHAskPass(
        credentialProvider: any SSHCredentialProviding,
        hostKeyApprovalHandler: any HostKeyApprovalHandling
    ) {
        self.credentialProvider = credentialProvider
        self.hostKeyApprovalHandler = hostKeyApprovalHandler
    }

    func executeGit(
        arguments: [String],
        in repository: GitRepository,
        input: Data?,
        timeout: TimeInterval,
        allowedExitCodes: Set<Int32>,
        outputPolicy: GitOutputPolicy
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
            allowedExitCodes: allowedExitCodes,
            outputPolicy: outputPolicy
        )
    }

    func executeGit(
        arguments: [String],
        in context: GitTerminalContext,
        input: Data?,
        timeout: TimeInterval,
        allowedExitCodes: Set<Int32>,
        outputPolicy: GitOutputPolicy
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
            allowedExitCodes: allowedExitCodes,
            outputPolicy: outputPolicy
        )
    }

    func executeUtility(
        executable: String,
        arguments: [String],
        in repository: GitRepository,
        timeout: TimeInterval,
        outputPolicy: GitOutputPolicy
    ) async throws -> GitCommandOutput {
        try await run(
            executable: executable,
            arguments: arguments,
            workingDirectory: repository.root,
            transport: repository.transport,
            input: nil,
            timeout: timeout,
            allowedExitCodes: [0],
            outputPolicy: outputPolicy
        )
    }

    func remoteMonitorSpecification(for repository: GitRepository) throws -> RemoteProcessSpecification {
        guard case .remote(let host, let jumpHosts) = repository.transport else {
            throw GitRuntimeError.repositoryUnavailable
        }
        let script = """
        status_file=$(mktemp "${TMPDIR:-/tmp}/sunshell-git-status.XXXXXX") || exit 1
        trap 'rm -f "$status_file"' EXIT HUP INT TERM
        previous_hash=
        stable_count=0
        delay=2
        while :; do
          if ! git -c color.ui=false -c core.quotepath=false status \
        --porcelain=v2 -z --branch --untracked-files=all >"$status_file"; then
            exit 1
          fi
          status_hash=$(git hash-object "$status_file") || exit 1
          if [ "$status_hash" != "$previous_hash" ]; then
            status_bytes=$(wc -c <"$status_file" | tr -d '[:space:]')
            printf 'CHANGE %s %s ' "$status_hash" "$status_bytes"
            base64 <"$status_file" | tr -d '\\r\\n'
            printf '\\n'
            previous_hash=$status_hash
            stable_count=0
            delay=2
          else
            printf 'SAME %s\\n' "$status_hash"
            stable_count=$((stable_count + 1))
            if [ "$stable_count" -ge 12 ]; then
              delay=10
            elif [ "$stable_count" -ge 3 ]; then
              delay=5
            fi
          fi
          sleep "$delay"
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
        allowedExitCodes: Set<Int32>,
        outputPolicy: GitOutputPolicy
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
            outputPolicy: outputPolicy
        )
        guard output.wasTruncated || allowedExitCodes.contains(output.status) else {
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
    private(set) var isRunning = false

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
        FSEventStreamSetDispatchQueue(created, queue)
        guard FSEventStreamStart(created) else {
            FSEventStreamInvalidate(created)
            FSEventStreamRelease(created)
            return
        }
        stream = created
        isRunning = true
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

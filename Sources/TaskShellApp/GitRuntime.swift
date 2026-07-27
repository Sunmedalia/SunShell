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

struct GitByteStream: Sendable {
    var chunks: AsyncThrowingStream<Data, Error>
    var cancel: @Sendable () -> Void
}

struct GitIncrementalUTF8Decoder: Sendable {
    private var pending = Data()

    mutating func decode(_ data: Data) -> String {
        pending.append(data)
        let retainedCount = Self.incompleteSuffixLength(in: pending)
        let decodedCount = pending.count - retainedCount
        guard decodedCount > 0 else { return "" }
        let value = String(decoding: pending.prefix(decodedCount), as: UTF8.self)
        pending = Data(pending.suffix(retainedCount))
        return value
    }

    mutating func finish() -> String {
        defer { pending.removeAll(keepingCapacity: false) }
        return String(decoding: pending, as: UTF8.self)
    }

    private static func incompleteSuffixLength(in data: Data) -> Int {
        guard let last = data.last, last >= 0x80 else { return 0 }
        let bytes = Array(data.suffix(4))
        var continuationCount = 0
        var index = bytes.count - 1
        while index >= 0, bytes[index] & 0xC0 == 0x80 {
            continuationCount += 1
            index -= 1
        }
        guard index >= 0 else {
            return min(bytes.count, 3)
        }
        let lead = bytes[index]
        let expectedCount: Int
        switch lead {
        case 0xC2...0xDF:
            expectedCount = 2
        case 0xE0...0xEF:
            expectedCount = 3
        case 0xF0...0xF4:
            expectedCount = 4
        default:
            return 0
        }
        let availableCount = continuationCount + 1
        return availableCount < expectedCount ? availableCount : 0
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

struct GitSnapshotRequest: Sendable, Equatable {
    var scopes: GitRefreshScope
    var selectedChange: GitChangeSelection?
    var historyOffset: Int
    var diffMaximumBytes: Int
    var diffMaximumLineCount: Int
    var sourceRevision: UInt64

    init(
        scopes: GitRefreshScope,
        selectedChange: GitChangeSelection? = nil,
        historyOffset: Int = 0,
        diffMaximumBytes: Int = 2 * 1_024 * 1_024,
        diffMaximumLineCount: Int = 5_000,
        sourceRevision: UInt64 = 0
    ) {
        self.scopes = scopes
        self.selectedChange = selectedChange
        self.historyOffset = max(0, historyOffset)
        self.diffMaximumBytes = max(1, diffMaximumBytes)
        self.diffMaximumLineCount = max(1, diffMaximumLineCount)
        self.sourceRevision = sourceRevision
    }
}

struct GitRawSnapshot: Sendable, Equatable {
    var status: GitCommandOutput? = nil
    var references: GitCommandOutput? = nil
    var remotes: GitCommandOutput? = nil
    var history: GitCommandOutput? = nil
    var selectedDiff: GitCommandOutput? = nil
}

struct GitParsedSnapshot: Sendable, Equatable {
    var status: GitStatusSnapshot?
    var branches: [GitBranch]?
    var remotes: [String]?
    var commits: [GitCommit]?
    var selectedDiff: GitDiffDocument?

    func hasConsistentHead(for request: GitSnapshotRequest) -> Bool {
        guard request.scopes.contains(.status), let status else {
            return true
        }
        if request.scopes.contains(.history), request.historyOffset == 0,
           let commits, status.branch.oid != commits.first?.hash {
            return false
        }
        if request.scopes.contains(.references), let branches,
           let currentBranch = branches.first(where: \.isCurrent),
           status.branch.oid != currentBranch.oid {
            return false
        }
        return true
    }
}

enum GitDiffCommandBuilder {
    static func arguments(for selection: GitChangeSelection) -> [String] {
        let common = [
            "--no-color", "--no-ext-diff", "--no-textconv", "--find-renames"
        ]
        if selection.file.isUntracked {
            return [
                "--no-optional-locks", "diff", "--no-index"
            ] + common + ["--", "/dev/null", selection.file.path]
        }
        let paths = [selection.file.originalPath, selection.file.path]
            .compactMap { $0 }
        return ["--no-optional-locks", "diff"]
            + (selection.area == .staged ? ["--cached"] : [])
            + common
            + ["--"] + paths
    }
}

actor GitDataWorker {
    func parseMonitorRecord(_ line: String) throws -> GitRemoteMonitorRecord {
        try GitRemoteMonitorRecord.parse(line)
    }

    func parse(
        _ snapshot: GitRawSnapshot,
        request: GitSnapshotRequest
    ) throws -> GitParsedSnapshot {
        guard !request.scopes.contains(.status) || snapshot.status != nil,
              !request.scopes.contains(.references) || snapshot.references != nil,
              !request.scopes.contains(.remotes) || snapshot.remotes != nil,
              !request.scopes.contains(.history) || snapshot.history != nil,
              !request.scopes.contains(.selectedDiff)
                || request.selectedChange == nil
                || snapshot.selectedDiff != nil else {
            throw GitParsingError.malformedSnapshot
        }
        let status = try snapshot.status.map {
            try Self.requireSuccess($0)
            return try GitOutputParser.status($0.stdout)
        }
        let branches = try snapshot.references.map {
            try Self.requireSuccess($0)
            return GitOutputParser.branches($0.stdout)
        }
        let remotes = try snapshot.remotes.map {
            try Self.requireSuccess($0)
            return $0.stdoutString
                .split(whereSeparator: \.isNewline)
                .map(String.init)
        }
        let commits = try snapshot.history.map {
            guard $0.status == 0 || $0.status == 128 else {
                throw Self.failure($0)
            }
            return $0.status == 0 ? GitOutputParser.log($0.stdout) : []
        }
        let selectedDiff = try snapshot.selectedDiff.map {
            let allowed: Set<Int32> = request.selectedChange?.file.isUntracked == true
                ? [0, 1] : [0]
            guard $0.wasTruncated || allowed.contains($0.status) else {
                throw Self.failure($0)
            }
            let structurallySafe = request.selectedChange?.file.originalPath == nil
                && request.selectedChange?.file.isConflicted != true
            return GitOutputParser.diff(
                $0.stdoutString,
                truncated: $0.wasTruncated,
                maximumLineCount: request.diffMaximumLineCount,
                includeHunks: true,
                includeLines: false,
                sourceRevision: request.sourceRevision,
                structurallySafeForHunks: structurallySafe
            )
        }
        return GitParsedSnapshot(
            status: status,
            branches: branches,
            remotes: remotes,
            commits: commits,
            selectedDiff: selectedDiff
        )
    }

    func parseDiff(
        _ output: GitCommandOutput,
        selection: GitChangeSelection,
        maximumLineCount: Int,
        includeHunks: Bool,
        sourceRevision: UInt64
    ) throws -> GitDiffDocument {
        let allowed: Set<Int32> = selection.file.isUntracked ? [0, 1] : [0]
        guard output.wasTruncated || allowed.contains(output.status) else {
            throw Self.failure(output)
        }
        return GitOutputParser.diff(
            output.stdoutString,
            truncated: output.wasTruncated,
            maximumLineCount: maximumLineCount,
            includeHunks: includeHunks,
            includeLines: false,
            sourceRevision: sourceRevision,
            structurallySafeForHunks: selection.file.originalPath == nil
                && !selection.file.isConflicted
        )
    }

    func filterFiles(_ files: [GitFileStatus], query: String) -> [GitFileStatus] {
        let value = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return files }
        var result: [GitFileStatus] = []
        result.reserveCapacity(min(files.count, 512))
        for (index, file) in files.enumerated() {
            if index.isMultiple(of: 512), Task.isCancelled { return [] }
            if file.path.localizedCaseInsensitiveContains(value)
                || (file.originalPath?.localizedCaseInsensitiveContains(value) ?? false) {
                result.append(file)
            }
        }
        return result
    }

    func filterStatus(
        _ status: GitStatusSnapshot,
        query: String
    ) -> GitStatusSnapshot {
        GitStatusSnapshot(
            branch: status.branch,
            files: filterFiles(status.files, query: query)
        )
    }

    func filterBranches(_ branches: [GitBranch], query: String) -> [GitBranch] {
        let value = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return branches }
        var result: [GitBranch] = []
        result.reserveCapacity(min(branches.count, 512))
        for (index, branch) in branches.enumerated() {
            if index.isMultiple(of: 512), Task.isCancelled { return [] }
            if branch.shortName.localizedCaseInsensitiveContains(value)
                || branch.subject.localizedCaseInsensitiveContains(value) {
                result.append(branch)
            }
        }
        return result
    }

    func filterBranchCollection(
        _ branches: [GitBranch],
        query: String
    ) -> GitBranchCollection {
        GitBranchCollection(filterBranches(branches, query: query))
    }

    func boundedText(
        _ data: Data,
        maximumLineCount: Int
    ) -> (value: String, wasTruncated: Bool) {
        let value = String(decoding: data, as: UTF8.self)
        let lines = value.split(
            separator: "\n",
            omittingEmptySubsequences: false
        )
        guard lines.count > maximumLineCount else {
            return (value, false)
        }
        return (
            lines.prefix(maximumLineCount).joined(separator: "\n") + "\n",
            true
        )
    }

    private static func requireSuccess(_ output: GitCommandOutput) throws {
        guard output.status == 0 else { throw failure(output) }
    }

    private static func failure(_ output: GitCommandOutput) -> GitRuntimeError {
        let message = output.stderrString.isEmpty
            ? output.stdoutString : output.stderrString
        return .commandFailed(
            status: output.status,
            message: String(message.prefix(8_192))
                .trimmingCharacters(in: .whitespacesAndNewlines)
        )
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

    private enum OutputStream {
        case stdout
        case stderr
    }

    private actor OutputAccumulator {
        private let limit: Int
        private var standardOutput = Data()
        private var standardError = Data()
        private var exceededLimit = false

        init(limit: Int) {
            self.limit = max(1, limit)
        }

        func append(_ data: Data, to stream: OutputStream) -> Bool {
            guard !data.isEmpty else { return exceededLimit }
            let used = standardOutput.count + standardError.count
            let remaining = max(0, limit - used)
            if remaining > 0 {
                let prefix = data.prefix(remaining)
                switch stream {
                case .stdout:
                    standardOutput.append(contentsOf: prefix)
                case .stderr:
                    standardError.append(contentsOf: prefix)
                }
            }
            if data.count > remaining {
                exceededLimit = true
            }
            return exceededLimit
        }

        func snapshot() -> (stdout: Data, stderr: Data, exceededLimit: Bool) {
            (standardOutput, standardError, exceededLimit)
        }
    }

    func run(
        _ specification: RemoteProcessSpecification,
        input: Data?,
        timeout: TimeInterval,
        outputPolicy: GitOutputPolicy
    ) async throws -> GitCommandOutput {
        let process = Process()
        let inputPipe = Pipe()
        let outputPipe = Pipe()
        let errorPipe = Pipe()
        process.executableURL = specification.executableURL
        process.arguments = specification.arguments
        process.environment = specification.environment
        process.currentDirectoryURL = specification.currentDirectoryURL
        process.standardInput = inputPipe
        process.standardOutput = outputPipe
        process.standardError = errorPipe

        let controller = GitProcessController()
        controller.set(process)
        defer {
            controller.set(nil)
            try? inputPipe.fileHandleForWriting.close()
            try? inputPipe.fileHandleForReading.close()
            try? outputPipe.fileHandleForReading.close()
            try? outputPipe.fileHandleForWriting.close()
            try? errorPipe.fileHandleForReading.close()
            try? errorPipe.fileHandleForWriting.close()
            specification.askPassBroker?.cancel()
        }

        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            do {
                try process.run()
            } catch {
                throw GitRuntimeError.launchFailed(error.localizedDescription)
            }
            let processID = process.processIdentifier
            let processGroupID = Darwin.setpgid(processID, processID) == 0
                ? processID : nil
            controller.set(process, processGroupID: processGroupID)
            try? inputPipe.fileHandleForReading.close()
            try? outputPipe.fileHandleForWriting.close()
            try? errorPipe.fileHandleForWriting.close()

            let accumulator = OutputAccumulator(limit: outputPolicy.maximumBytes)
            let outputReader = Self.makeReader(
                handle: outputPipe.fileHandleForReading,
                stream: .stdout,
                accumulator: accumulator,
                controller: controller
            )
            let errorReader = Self.makeReader(
                handle: errorPipe.fileHandleForReading,
                stream: .stderr,
                accumulator: accumulator,
                controller: controller
            )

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
                    _ = await outputReader.result
                    _ = await errorReader.result
                    throw CancellationError()
                }
                if Date().timeIntervalSince(startedAt) >= timeout {
                    await Self.stop(process, controller: controller)
                    _ = await outputReader.result
                    _ = await errorReader.result
                    throw GitRuntimeError.timedOut(
                        seconds: max(1, Int(ceil(timeout)))
                    )
                }
                try await Task.sleep(for: .milliseconds(25))
            }

            _ = await outputReader.result
            _ = await errorReader.result
            try Task.checkCancellation()
            let captured = await accumulator.snapshot()
            if captured.exceededLimit {
                guard outputPolicy.allowsTruncation else {
                    throw GitRuntimeError.outputTooLarge(limit: outputPolicy.maximumBytes)
                }
            }
            return GitCommandOutput(
                status: process.terminationStatus,
                stdout: captured.stdout,
                stderr: captured.stderr,
                wasTruncated: captured.exceededLimit
            )
        } onCancel: {
            controller.terminate()
        }
    }

    nonisolated func stream(
        _ specification: RemoteProcessSpecification,
        input: Data?,
        timeout: TimeInterval,
        maximumOutputBytes: Int,
        allowedExitCodes: Set<Int32>
    ) -> GitByteStream {
        let controller = GitProcessController()
        var captured: AsyncThrowingStream<Data, Error>.Continuation?
        let stream = AsyncThrowingStream<Data, Error>(
            bufferingPolicy: .unbounded
        ) { captured = $0 }
        guard let continuation = captured else {
            preconditionFailure("AsyncThrowingStream did not install its continuation")
        }
        let task = Task.detached(priority: .userInitiated) {
            await Self.runStreamingProcess(
                specification,
                input: input,
                timeout: timeout,
                maximumOutputBytes: max(1, maximumOutputBytes),
                allowedExitCodes: allowedExitCodes,
                controller: controller,
                continuation: continuation
            )
        }
        continuation.onTermination = { @Sendable _ in
            task.cancel()
            controller.terminate()
        }
        return GitByteStream(
            chunks: stream,
            cancel: {
                task.cancel()
                controller.terminate()
            }
        )
    }

    private nonisolated static func makeReader(
        handle: FileHandle,
        stream: OutputStream,
        accumulator: OutputAccumulator,
        controller: GitProcessController
    ) -> Task<Void, Never> {
        Task.detached(priority: .userInitiated) {
            let descriptor = handle.fileDescriptor
            var storage = [UInt8](repeating: 0, count: 64 * 1_024)
            while !Task.isCancelled {
                let count = storage.withUnsafeMutableBytes {
                    Darwin.read(descriptor, $0.baseAddress, $0.count)
                }
                if count > 0 {
                    let shouldStop = await accumulator.append(
                        Data(storage.prefix(count)),
                        to: stream
                    )
                    if shouldStop {
                        controller.terminate()
                    }
                    continue
                }
                if count == -1, errno == EINTR { continue }
                break
            }
        }
    }

    private nonisolated static func runStreamingProcess(
        _ specification: RemoteProcessSpecification,
        input: Data?,
        timeout: TimeInterval,
        maximumOutputBytes: Int,
        allowedExitCodes: Set<Int32>,
        controller: GitProcessController,
        continuation: AsyncThrowingStream<Data, Error>.Continuation
    ) async {
        let process = Process()
        let inputPipe = Pipe()
        let outputPipe = Pipe()
        let errorPipe = Pipe()
        process.executableURL = specification.executableURL
        process.arguments = specification.arguments
        process.environment = specification.environment
        process.currentDirectoryURL = specification.currentDirectoryURL
        process.standardInput = inputPipe
        process.standardOutput = outputPipe
        process.standardError = errorPipe
        controller.set(process)

        defer {
            controller.set(nil)
            try? inputPipe.fileHandleForWriting.close()
            try? inputPipe.fileHandleForReading.close()
            try? outputPipe.fileHandleForReading.close()
            try? outputPipe.fileHandleForWriting.close()
            try? errorPipe.fileHandleForReading.close()
            try? errorPipe.fileHandleForWriting.close()
            specification.askPassBroker?.cancel()
        }

        do {
            try Task.checkCancellation()
            do {
                try process.run()
            } catch {
                throw GitRuntimeError.launchFailed(error.localizedDescription)
            }
            let identifier = process.processIdentifier
            let groupID = Darwin.setpgid(identifier, identifier) == 0 ? identifier : nil
            controller.set(process, processGroupID: groupID)
            try? inputPipe.fileHandleForReading.close()
            try? outputPipe.fileHandleForWriting.close()
            try? errorPipe.fileHandleForWriting.close()

            let errorCollector = GitStreamingErrorCollector()
            let outputReader = Task.detached(priority: .userInitiated) {
                let descriptor = outputPipe.fileHandleForReading.fileDescriptor
                var storage = [UInt8](repeating: 0, count: 64 * 1_024)
                var emitted = 0
                while !Task.isCancelled {
                    let count = storage.withUnsafeMutableBytes {
                        Darwin.read(descriptor, $0.baseAddress, $0.count)
                    }
                    if count > 0 {
                        let remaining = maximumOutputBytes - emitted
                        guard remaining > 0 else {
                            controller.terminate()
                            return true
                        }
                        let accepted = min(count, remaining)
                        continuation.yield(Data(storage.prefix(accepted)))
                        emitted += accepted
                        if accepted < count {
                            controller.terminate()
                            return true
                        }
                        continue
                    }
                    if count == -1, errno == EINTR { continue }
                    return false
                }
                return false
            }
            let errorReader = Task.detached(priority: .utility) {
                let descriptor = errorPipe.fileHandleForReading.fileDescriptor
                var storage = [UInt8](repeating: 0, count: 16 * 1_024)
                while !Task.isCancelled {
                    let count = storage.withUnsafeMutableBytes {
                        Darwin.read(descriptor, $0.baseAddress, $0.count)
                    }
                    if count > 0 {
                        await errorCollector.append(Data(storage.prefix(count)))
                        continue
                    }
                    if count == -1, errno == EINTR { continue }
                    return
                }
            }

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
                await stop(process, controller: controller)
                throw GitRuntimeError.commandFailed(
                    status: -1,
                    message: error.localizedDescription
                )
            }

            let startedAt = Date()
            while process.isRunning {
                try Task.checkCancellation()
                if Date().timeIntervalSince(startedAt) >= timeout {
                    await stop(process, controller: controller)
                    throw GitRuntimeError.timedOut(
                        seconds: max(1, Int(ceil(timeout)))
                    )
                }
                try await Task.sleep(for: .milliseconds(25))
            }
            try Task.checkCancellation()
            let exceeded = await outputReader.value
            await errorReader.value
            if exceeded {
                throw GitRuntimeError.outputTooLarge(limit: maximumOutputBytes)
            }
            guard allowedExitCodes.contains(process.terminationStatus) else {
                let message = await errorCollector.value()
                throw GitRuntimeError.commandFailed(
                    status: process.terminationStatus,
                    message: message
                )
            }
            continuation.finish()
        } catch is CancellationError {
            await stop(process, controller: controller)
            continuation.finish(throwing: CancellationError())
        } catch {
            await stop(process, controller: controller)
            continuation.finish(throwing: error)
        }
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

private actor GitStreamingErrorCollector {
    private var data = Data()

    func append(_ value: Data) {
        guard data.count < 1_048_576 else { return }
        data.append(contentsOf: value.prefix(1_048_576 - data.count))
    }

    func value() -> String {
        String(decoding: data, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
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

    func loadSnapshot(
        _ request: GitSnapshotRequest,
        in repository: GitRepository
    ) async throws -> GitRawSnapshot

    func streamGit(
        arguments: [String],
        in repository: GitRepository,
        timeout: TimeInterval,
        maximumOutputBytes: Int,
        allowedExitCodes: Set<Int32>
    ) async throws -> GitByteStream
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

    func loadSnapshot(
        _ request: GitSnapshotRequest,
        in repository: GitRepository
    ) async throws -> GitRawSnapshot {
        try await loadSnapshotDirect(request, in: repository)
    }

    func loadSnapshotDirect(
        _ request: GitSnapshotRequest,
        in repository: GitRepository
    ) async throws -> GitRawSnapshot {
        var snapshot = GitRawSnapshot()
        if request.scopes.contains(.status) {
            snapshot.status = try await runGit(
                arguments: [
                    "--no-optional-locks",
                    "status", "--porcelain=v2", "-z", "--branch",
                    "--untracked-files=all"
                ],
                in: repository,
                outputPolicy: .complete(
                    maximumBytes: GitCommandService.maximumMetadataOutputBytes
                )
            )
        }
        if request.scopes.contains(.references) {
            snapshot.references = try await runGit(
                arguments: [
                    "--no-optional-locks",
                    "for-each-ref",
                    "--format=%(refname)%00%(refname:short)%00%(objectname)%00"
                        + "%(upstream:short)%00%(upstream:track)%00%(HEAD)%00"
                        + "%(subject)%00%(worktreepath)%00",
                    "refs/heads", "refs/remotes"
                ],
                in: repository,
                outputPolicy: .complete(
                    maximumBytes: GitCommandService.maximumMetadataOutputBytes
                )
            )
        }
        if request.scopes.contains(.remotes) {
            snapshot.remotes = try await runGit(
                arguments: ["--no-optional-locks", "remote"],
                in: repository,
                outputPolicy: .complete(
                    maximumBytes: GitCommandService.maximumMetadataOutputBytes
                )
            )
        }
        if request.scopes.contains(.history) {
            let format = "%H%x00%an%x00%aI%x00%s%x00"
            snapshot.history = try await runGit(
                arguments: [
                    "--no-optional-locks", "--no-pager", "log",
                    "--max-count=100",
                    "--skip=\(request.historyOffset)",
                    "--date=iso-strict",
                    "--pretty=format:\(format)"
                ],
                in: repository,
                allowedExitCodes: [0, 128],
                outputPolicy: .complete(
                    maximumBytes: GitCommandService.maximumMetadataOutputBytes
                )
            )
        }
        if request.scopes.contains(.selectedDiff),
           let selection = request.selectedChange {
            snapshot.selectedDiff = try await runGit(
                arguments: GitDiffCommandBuilder.arguments(for: selection),
                in: repository,
                allowedExitCodes: selection.file.isUntracked ? [0, 1] : [0],
                outputPolicy: .truncate(maximumBytes: request.diffMaximumBytes)
            )
        }
        return snapshot
    }

    func streamGit(
        arguments: [String],
        in repository: GitRepository,
        timeout: TimeInterval,
        maximumOutputBytes: Int,
        allowedExitCodes: Set<Int32>
    ) async throws -> GitByteStream {
        throw GitRuntimeError.launchFailed(
            "Streaming is not supported by this Git command runner."
        )
    }
}

@MainActor
final class GitCommandService: GitCommandRunning {
    static let maximumOutputBytes = 4 * 1_024 * 1_024
    static let maximumMetadataOutputBytes = 32 * 1_024 * 1_024
    static let maximumSnapshotOutputBytes = 72 * 1_024 * 1_024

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

    func loadSnapshot(
        _ request: GitSnapshotRequest,
        in repository: GitRepository
    ) async throws -> GitRawSnapshot {
        guard case .remote = repository.transport else {
            async let status = loadLocalSnapshotSection(
                .status,
                request: request,
                repository: repository
            )
            async let references = loadLocalSnapshotSection(
                .references,
                request: request,
                repository: repository
            )
            async let remotes = loadLocalSnapshotSection(
                .remotes,
                request: request,
                repository: repository
            )
            async let history = loadLocalSnapshotSection(
                .history,
                request: request,
                repository: repository
            )
            async let selectedDiff = loadLocalSnapshotSection(
                .selectedDiff,
                request: request,
                repository: repository
            )
            let values = try await (
                status,
                references,
                remotes,
                history,
                selectedDiff
            )
            return GitRawSnapshot(
                status: values.0?.status,
                references: values.1?.references,
                remotes: values.2?.remotes,
                history: values.3?.history,
                selectedDiff: values.4?.selectedDiff
            )
        }
        let scopeNames = [
            request.scopes.contains(.status) ? "status" : nil,
            request.scopes.contains(.references) ? "references" : nil,
            request.scopes.contains(.remotes) ? "remotes" : nil,
            request.scopes.contains(.history) ? "history" : nil,
            request.scopes.contains(.selectedDiff) && request.selectedChange != nil
                ? "diff" : nil
        ].compactMap { $0 }.joined(separator: ",")
        let selection = request.selectedChange
        let diffArea: String
        if selection?.file.isUntracked == true {
            diffArea = "untracked"
        } else if selection?.area == .staged {
            diffArea = "staged"
        } else {
            diffArea = "working"
        }
        let output = try await runUtility(
            executable: "/bin/sh",
            arguments: [
                "-c", Self.snapshotScript, "sunshell-git-snapshot",
                scopeNames,
                String(request.historyOffset),
                diffArea,
                selection?.file.path ?? "",
                selection?.file.originalPath ?? "",
                String(request.diffMaximumBytes)
            ],
            in: repository,
            timeout: 45,
            outputPolicy: .complete(maximumBytes: Self.maximumSnapshotOutputBytes)
        )
        return try await GitSnapshotEnvelopeDecoder.shared.parse(output.stdout)
    }

    private func loadLocalSnapshotSection(
        _ scope: GitRefreshScope,
        request: GitSnapshotRequest,
        repository: GitRepository
    ) async throws -> GitRawSnapshot? {
        guard request.scopes.contains(scope) else { return nil }
        var sectionRequest = request
        sectionRequest.scopes = scope
        return try await loadSnapshotDirect(sectionRequest, in: repository)
    }

    func streamGit(
        arguments: [String],
        in repository: GitRepository,
        timeout: TimeInterval,
        maximumOutputBytes: Int,
        allowedExitCodes: Set<Int32>
    ) async throws -> GitByteStream {
        let specification = try makeSpecification(
            executable: "git",
            arguments: [
                "-c", "color.ui=false",
                "-c", "core.quotepath=false"
            ] + arguments,
            workingDirectory: repository.root,
            transport: repository.transport
        )
        return GitRawProcessExecutor.shared.stream(
            specification,
            input: nil,
            timeout: timeout,
            maximumOutputBytes: maximumOutputBytes,
            allowedExitCodes: allowedExitCodes
        )
    }

    func remoteMonitorSpecification(for repository: GitRepository) throws -> RemoteProcessSpecification {
        guard case .remote(let host, let jumpHosts) = repository.transport else {
            throw GitRuntimeError.repositoryUnavailable
        }
        let script = """
        umask 077
        monitor_dir=$(mktemp -d "${TMPDIR:-/tmp}/sunshell-git-monitor.XXXXXX") || exit 1
        trap 'rm -rf "$monitor_dir"' EXIT HUP INT TERM
        status_file="$monitor_dir/status"
        references_file="$monitor_dir/references"
        remotes_file="$monitor_dir/remotes"
        optional_locks=
        if git --no-optional-locks version >/dev/null 2>&1; then
          optional_locks=--no-optional-locks
        fi
        previous_status_hash=
        previous_references_hash=
        previous_remotes_hash=
        stable_count=0
        delay=2
        while :; do
          if ! git -c color.ui=false -c core.quotepath=false $optional_locks status \
        --porcelain=v2 -z --branch --untracked-files=all >"$status_file"; then
            exit 1
          fi
          if ! git -c color.ui=false -c core.quotepath=false $optional_locks \
        for-each-ref --format='%(refname)%00%(objectname)%00%(upstream:short)%00%(upstream:track)%00' \
        refs/heads refs/remotes >"$references_file"; then
            exit 1
          fi
          if ! git -c color.ui=false -c core.quotepath=false $optional_locks \
        remote >"$remotes_file"; then
            exit 1
          fi
          status_hash=$(git hash-object "$status_file") || exit 1
          references_hash=$(git hash-object "$references_file") || exit 1
          remotes_hash=$(git hash-object "$remotes_file") || exit 1
          if [ "$status_hash" != "$previous_status_hash" ] \
        || [ "$references_hash" != "$previous_references_hash" ] \
        || [ "$remotes_hash" != "$previous_remotes_hash" ]; then
            status_bytes=$(wc -c <"$status_file" | tr -d '[:space:]')
            printf 'CHANGE %s %s %s %s ' \
        "$status_hash" "$references_hash" "$remotes_hash" "$status_bytes"
            base64 <"$status_file" | tr -d '\\r\\n'
            printf '\\n'
            previous_status_hash=$status_hash
            previous_references_hash=$references_hash
            previous_remotes_hash=$remotes_hash
            stable_count=0
            delay=2
          else
            printf 'SAME %s %s %s\\n' \
        "$status_hash" "$references_hash" "$remotes_hash"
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
        let specification = try makeSpecification(
            executable: executable,
            arguments: arguments,
            workingDirectory: workingDirectory,
            transport: transport
        )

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

    private func makeSpecification(
        executable: String,
        arguments: [String],
        workingDirectory: String,
        transport: GitRepositoryTransport
    ) throws -> RemoteProcessSpecification {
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
            return RemoteProcessSpecification(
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
            return try builder.make(
                command: RemoteAgentCommand(
                    executable: executable,
                    arguments: arguments,
                    environment: ["LC_ALL": .literal("C"), "NO_COLOR": .literal("1")]
                ),
                workingDirectory: workingDirectory
            )
        }
    }

    private static func safeError(_ value: String) -> String {
        String(value.prefix(8_192)).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static let snapshotScript = """
    set +e
    umask 077
    scopes=$1
    history_offset=$2
    diff_area=$3
    diff_path=$4
    original_path=$5
    diff_limit=$6
    snapshot_dir=$(mktemp -d "${TMPDIR:-/tmp}/sunshell-git-snapshot.XXXXXX") || exit 1
    trap 'rm -rf "$snapshot_dir"' EXIT HUP INT TERM
    optional_locks=
    if git --no-optional-locks version >/dev/null 2>&1; then
      optional_locks=--no-optional-locks
    fi
    run_git() {
      git -c color.ui=false -c core.quotepath=false $optional_locks "$@"
    }
    requested() {
      case ",$scopes," in
        *",$1,"*) return 0 ;;
        *) return 1 ;;
      esac
    }
    run_section() {
      section=$1
      shift
      "$@" >"$snapshot_dir/$section.out" 2>"$snapshot_dir/$section.err"
      printf '%s' "$?" >"$snapshot_dir/$section.status"
      printf '0' >"$snapshot_dir/$section.truncated"
    }
    if requested status; then
      run_section status run_git status --porcelain=v2 -z --branch --untracked-files=all
    fi
    if requested references; then
      run_section references run_git for-each-ref \
        '--format=%(refname)%00%(refname:short)%00%(objectname)%00%(upstream:short)%00%(upstream:track)%00%(HEAD)%00%(subject)%00%(worktreepath)%00' \
        refs/heads refs/remotes
    fi
    if requested remotes; then
      run_section remotes run_git remote
    fi
    if requested history; then
      run_section history run_git --no-pager log --max-count=100 \
        "--skip=$history_offset" --date=iso-strict \
        '--pretty=format:%H%x00%an%x00%aI%x00%s%x00'
    fi
    capture_diff() {
      rm -f "$snapshot_dir/diff.pipe"
      mkfifo "$snapshot_dir/diff.pipe" || exit 1
      "$@" >"$snapshot_dir/diff.pipe" 2>"$snapshot_dir/diff.err" &
      diff_pid=$!
      head -c "$diff_cap" <"$snapshot_dir/diff.pipe" >"$snapshot_dir/diff.out"
      wait "$diff_pid"
      diff_status=$?
      rm -f "$snapshot_dir/diff.pipe"
      printf '%s' "$diff_status" >"$snapshot_dir/diff.status"
    }
    if requested diff; then
      diff_cap=$((diff_limit + 1))
      if [ "$diff_area" = untracked ]; then
        capture_diff run_git diff --no-index --no-color --no-ext-diff \
          --no-textconv --find-renames -- /dev/null "$diff_path"
      elif [ "$diff_area" = staged ]; then
        if [ -n "$original_path" ]; then
          capture_diff run_git diff --cached --no-color --no-ext-diff \
            --no-textconv --find-renames -- "$original_path" "$diff_path"
        else
          capture_diff run_git diff --cached --no-color --no-ext-diff \
            --no-textconv --find-renames -- "$diff_path"
        fi
      else
        if [ -n "$original_path" ]; then
          capture_diff run_git diff --no-color --no-ext-diff --no-textconv \
            --find-renames -- "$original_path" "$diff_path"
        else
          capture_diff run_git diff --no-color --no-ext-diff --no-textconv \
            --find-renames -- "$diff_path"
        fi
      fi
      diff_size=$(wc -c <"$snapshot_dir/diff.out" | tr -d '[:space:]')
      if [ "$diff_size" -gt "$diff_limit" ]; then
        head -c "$diff_limit" "$snapshot_dir/diff.out" >"$snapshot_dir/diff.trim"
        mv "$snapshot_dir/diff.trim" "$snapshot_dir/diff.out"
        printf '1' >"$snapshot_dir/diff.truncated"
      else
        printf '0' >"$snapshot_dir/diff.truncated"
      fi
    fi
    emit_section() {
      section=$1
      status=$(cat "$snapshot_dir/$section.status")
      truncated=$(cat "$snapshot_dir/$section.truncated")
      output_size=$(wc -c <"$snapshot_dir/$section.out" | tr -d '[:space:]')
      error_size=$(wc -c <"$snapshot_dir/$section.err" | tr -d '[:space:]')
      printf 'SECTION %s %s %s %s %s\\n' \
        "$section" "$status" "$truncated" "$output_size" "$error_size"
      cat "$snapshot_dir/$section.out"
      cat "$snapshot_dir/$section.err"
    }
    printf 'SUNSHELL-GIT-SNAPSHOT 1\\n'
    for section in status references remotes history diff; do
      if requested "$section"; then emit_section "$section"; fi
    done
    printf 'END\\n'
    """
}

enum GitSnapshotEnvelope {
    static func parse(_ data: Data) throws -> GitRawSnapshot {
        var cursor = data.startIndex
        guard try readLine(in: data, cursor: &cursor) == "SUNSHELL-GIT-SNAPSHOT 1" else {
            throw GitParsingError.malformedSnapshot
        }
        var snapshot = GitRawSnapshot()
        var seen: Set<String> = []
        while cursor < data.endIndex {
            let header = try readLine(in: data, cursor: &cursor)
            if header == "END" {
                guard cursor == data.endIndex else {
                    throw GitParsingError.malformedSnapshot
                }
                return snapshot
            }
            let fields = header.split(
                separator: " ",
                omittingEmptySubsequences: false
            )
            guard fields.count == 6, fields[0] == "SECTION",
                  let status = Int32(fields[2]),
                  let outputSize = Int(fields[4]),
                  let errorSize = Int(fields[5]),
                  outputSize >= 0, errorSize >= 0 else {
                throw GitParsingError.malformedSnapshot
            }
            let name = String(fields[1])
            guard !seen.contains(name),
                  fields[3] == "0" || fields[3] == "1" else {
                throw GitParsingError.malformedSnapshot
            }
            seen.insert(name)
            let output = try readBytes(outputSize, in: data, cursor: &cursor)
            let error = try readBytes(errorSize, in: data, cursor: &cursor)
            let value = GitCommandOutput(
                status: status,
                stdout: output,
                stderr: error,
                wasTruncated: fields[3] == "1"
            )
            switch name {
            case "status":
                snapshot.status = value
            case "references":
                snapshot.references = value
            case "remotes":
                snapshot.remotes = value
            case "history":
                snapshot.history = value
            case "diff":
                snapshot.selectedDiff = value
            default:
                throw GitParsingError.malformedSnapshot
            }
        }
        throw GitParsingError.malformedSnapshot
    }

    private static func readLine(
        in data: Data,
        cursor: inout Data.Index
    ) throws -> String {
        guard cursor <= data.endIndex,
              let newline = data[cursor...].firstIndex(of: 0x0A) else {
            throw GitParsingError.malformedSnapshot
        }
        let value = String(decoding: data[cursor..<newline], as: UTF8.self)
        cursor = data.index(after: newline)
        return value
    }

    private static func readBytes(
        _ count: Int,
        in data: Data,
        cursor: inout Data.Index
    ) throws -> Data {
        guard count >= 0,
              let end = data.index(cursor, offsetBy: count, limitedBy: data.endIndex) else {
            throw GitParsingError.malformedSnapshot
        }
        let value = Data(data[cursor..<end])
        cursor = end
        return value
    }
}

private actor GitSnapshotEnvelopeDecoder {
    static let shared = GitSnapshotEnvelopeDecoder()

    func parse(_ data: Data) throws -> GitRawSnapshot {
        try GitSnapshotEnvelope.parse(data)
    }
}

struct GitFileSystemEvent: Sendable, Equatable {
    var path: String
    var flags: FSEventStreamEventFlags
}

enum GitFileSystemEventClassifier {
    static func scopes(
        for events: [GitFileSystemEvent],
        repository: GitRepository
    ) -> GitRefreshScope {
        var scopes: GitRefreshScope = []
        let root = normalizedDirectory(repository.root)
        let privateDirectory = normalizedDirectory(repository.gitDirectory)
        let commonDirectory = normalizedDirectory(
            repository.commonGitDirectory.isEmpty
                ? repository.gitDirectory : repository.commonGitDirectory
        )
        let mustReloadAll = FSEventStreamEventFlags(
            kFSEventStreamEventFlagMustScanSubDirs
                | kFSEventStreamEventFlagUserDropped
                | kFSEventStreamEventFlagKernelDropped
                | kFSEventStreamEventFlagRootChanged
        )
        for event in events {
            if event.flags & mustReloadAll != 0 {
                scopes.formUnion([
                    .status, .references, .remotes, .history, .selectedDiff
                ])
                continue
            }
            let path = URL(fileURLWithPath: event.path).standardizedFileURL.path
            let inPrivateDirectory = isInside(path, directory: privateDirectory)
            let inCommonDirectory = isInside(path, directory: commonDirectory)
            if inPrivateDirectory || inCommonDirectory {
                scopes.insert(.status)
                let relativeBase = inPrivateDirectory ? privateDirectory : commonDirectory
                let relative = String(path.dropFirst(relativeBase.count))
                    .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                if relative == "config" || relative.hasPrefix("config.worktree") {
                    scopes.formUnion([.references, .remotes])
                }
                if relative == "HEAD"
                    || relative == "packed-refs"
                    || relative.hasPrefix("refs/")
                    || relative.hasPrefix("logs/") {
                    scopes.formUnion([.references, .history])
                }
                if relative == "index" || relative.hasPrefix("index.") {
                    scopes.insert(.selectedDiff)
                }
                if relative.isEmpty {
                    scopes.formUnion([.references, .remotes, .history, .selectedDiff])
                }
            } else if isInside(path, directory: root) {
                scopes.formUnion([.status, .selectedDiff])
            }
        }
        return scopes
    }

    private static func normalizedDirectory(_ value: String) -> String {
        URL(fileURLWithPath: value).standardizedFileURL.path
    }

    private static func isInside(_ path: String, directory: String) -> Bool {
        path == directory || path.hasPrefix(directory + "/")
    }
}

final class GitFileSystemWatcher: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.sunshell.git-fsevents", qos: .utility)
    private let onChange: @Sendable ([GitFileSystemEvent]) -> Void
    private var stream: FSEventStreamRef?
    private(set) var isRunning = false

    init(
        paths: [String],
        onChange: @escaping @Sendable ([GitFileSystemEvent]) -> Void
    ) {
        self.onChange = onChange
        start(paths: Array(Set(paths)).filter { !$0.isEmpty })
    }

    deinit {
        guard let stream else { return }
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
    }

    fileprivate func didReceiveEvents(_ events: [GitFileSystemEvent]) {
        onChange(events)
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
                | kFSEventStreamCreateFlagUseCFTypes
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
    _, callbackInfo, eventCount, eventPaths, eventFlags, _ in
    guard let callbackInfo else { return }
    let watcher = Unmanaged<GitFileSystemWatcher>
        .fromOpaque(callbackInfo)
        .takeUnretainedValue()
    let values = Unmanaged<CFArray>
        .fromOpaque(eventPaths)
        .takeUnretainedValue()
    var events: [GitFileSystemEvent] = []
    events.reserveCapacity(eventCount)
    for index in 0..<eventCount {
        guard let rawValue = CFArrayGetValueAtIndex(values, index) else { continue }
        let path = unsafeBitCast(rawValue, to: CFString.self) as String
        events.append(
            GitFileSystemEvent(
                path: path,
                flags: eventFlags[index]
            )
        )
    }
    watcher.didReceiveEvents(events)
}

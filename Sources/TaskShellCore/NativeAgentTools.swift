import CryptoKit
import Darwin
import Foundation

public enum AgentExecutionTargetKind: String, Codable, Sendable {
    case local
    case ssh
}

public struct AgentDirectoryEntry: Codable, Hashable, Sendable {
    public var name: String
    public var path: String
    public var isDirectory: Bool
    public var isSymbolicLink: Bool
    public var size: Int64?

    public init(
        name: String,
        path: String,
        isDirectory: Bool,
        isSymbolicLink: Bool = false,
        size: Int64? = nil
    ) {
        self.name = name
        self.path = path
        self.isDirectory = isDirectory
        self.isSymbolicLink = isSymbolicLink
        self.size = size
    }
}

public struct AgentSearchMatch: Codable, Hashable, Sendable {
    public var path: String
    public var line: Int
    public var text: String

    public init(path: String, line: Int, text: String) {
        self.path = path
        self.line = line
        self.text = text
    }
}

public struct AgentShellResult: Codable, Hashable, Sendable {
    public var exitCode: Int32?
    public var stdout: String
    public var stderr: String
    public var timedOut: Bool
    public var outputTruncated: Bool

    public init(
        exitCode: Int32?,
        stdout: String,
        stderr: String,
        timedOut: Bool = false,
        outputTruncated: Bool = false
    ) {
        self.exitCode = exitCode
        self.stdout = stdout
        self.stderr = stderr
        self.timedOut = timedOut
        self.outputTruncated = outputTruncated
    }
}

/// Filesystem/process operations available to the Native tool layer.
///
/// SSH implementations live in TaskShellApp so credentials and OpenSSH
/// adapters remain outside the dependency-light core.
public protocol AgentExecutionTarget: Sendable {
    var kind: AgentExecutionTargetKind { get }

    func canonicalPath(
        _ path: String,
        relativeTo workingDirectory: String,
        allowMissingLeaf: Bool
    ) async throws -> String
    func readFile(at path: String, maximumBytes: Int) async throws -> Data
    func listDirectory(at path: String, maximumEntries: Int) async throws -> [AgentDirectoryEntry]
    func search(
        pattern: String,
        path: String,
        glob: String?,
        maximumResults: Int
    ) async throws -> [AgentSearchMatch]
    func writeFileAtomically(
        at path: String,
        data: Data,
        expectedSHA256: String?
    ) async throws
    func runShell(
        command: String,
        workingDirectory: String,
        timeoutSeconds: Int,
        maximumOutputBytes: Int
    ) async throws -> AgentShellResult
}

public struct LocalAgentExecutionTarget: AgentExecutionTarget, @unchecked Sendable {
    public let kind = AgentExecutionTargetKind.local
    private let fileManager: FileManager

    public init(fileManager: FileManager = .default) {
        self.fileManager = fileManager
    }

    public func canonicalPath(
        _ path: String,
        relativeTo workingDirectory: String,
        allowMissingLeaf: Bool
    ) async throws -> String {
        let expanded = Self.expandHome(path)
        let source: URL
        if expanded.hasPrefix("/") {
            source = URL(fileURLWithPath: expanded)
        } else {
            source = URL(
                fileURLWithPath: Self.expandHome(workingDirectory),
                isDirectory: true
            )
                .appending(path: expanded)
        }
        let standardized = source.standardizedFileURL
        if fileManager.fileExists(atPath: standardized.path) {
            return standardized.resolvingSymlinksInPath().standardizedFileURL.path
        }
        guard allowMissingLeaf else {
            throw NativeAgentError.pathNotFound(standardized.path)
        }
        let parent = standardized.deletingLastPathComponent()
        guard fileManager.fileExists(atPath: parent.path) else {
            throw NativeAgentError.pathNotFound(parent.path)
        }
        return parent.resolvingSymlinksInPath()
            .appending(path: standardized.lastPathComponent)
            .standardizedFileURL.path
    }

    public func readFile(at path: String, maximumBytes: Int) async throws -> Data {
        let attributes = try fileManager.attributesOfItem(atPath: path)
        if let size = attributes[.size] as? NSNumber, size.intValue > maximumBytes {
            throw NativeAgentError.fileTooLarge(limit: maximumBytes)
        }
        let data = try Data(contentsOf: URL(fileURLWithPath: path), options: [.mappedIfSafe])
        guard data.count <= maximumBytes else {
            throw NativeAgentError.fileTooLarge(limit: maximumBytes)
        }
        return data
    }

    public func listDirectory(
        at path: String,
        maximumEntries: Int
    ) async throws -> [AgentDirectoryEntry] {
        let keys: Set<URLResourceKey> = [
            .isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey
        ]
        guard maximumEntries >= 0 else {
            throw NativeAgentError.tooManyResults(limit: maximumEntries)
        }
        var enumerationError: Error?
        guard let enumerator = fileManager.enumerator(
            at: URL(fileURLWithPath: path, isDirectory: true),
            includingPropertiesForKeys: Array(keys),
            options: [.skipsSubdirectoryDescendants],
            errorHandler: { _, error in
                enumerationError = error
                return false
            }
        ) else {
            throw CocoaError(.fileReadUnknown)
        }
        let readLimit = maximumEntries == Int.max
            ? Int.max
            : maximumEntries + 1
        var values: [URL] = []
        values.reserveCapacity(min(readLimit, 512))
        while values.count < readLimit,
              let url = enumerator.nextObject() as? URL {
            values.append(url)
        }
        if let enumerationError { throw enumerationError }
        guard values.count <= maximumEntries else {
            throw NativeAgentError.tooManyResults(limit: maximumEntries)
        }
        values.sort {
            $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending
        }
        return try values.map { url in
            let resource = try url.resourceValues(forKeys: keys)
            return AgentDirectoryEntry(
                name: url.lastPathComponent,
                path: url.path,
                isDirectory: resource.isDirectory == true,
                isSymbolicLink: resource.isSymbolicLink == true,
                size: resource.fileSize.map(Int64.init)
            )
        }
    }

    public func search(
        pattern: String,
        path: String,
        glob: String?,
        maximumResults: Int
    ) async throws -> [AgentSearchMatch] {
        if let executable = Self.ripgrepExecutable() {
            let task = Task.detached(priority: .userInitiated) {
                try Self.ripgrepSearch(
                    executable: executable,
                    pattern: pattern,
                    path: path,
                    glob: glob,
                    maximumResults: maximumResults
                )
            }
            return try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                task.cancel()
            }
        }
        let task = Task.detached(priority: .userInitiated) {
            try searchSynchronously(
                pattern: pattern,
                path: path,
                glob: glob,
                maximumResults: maximumResults
            )
        }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    private func searchSynchronously(
        pattern: String,
        path: String,
        glob: String?,
        maximumResults: Int
    ) throws -> [AgentSearchMatch] {
        let expression: NSRegularExpression
        do {
            expression = try NSRegularExpression(pattern: pattern)
        } catch {
            throw NativeAgentError.invalidArguments("pattern is not a valid regular expression")
        }
        let root = URL(fileURLWithPath: path)
        let properties: [URLResourceKey] = [
            .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey
        ]
        guard let enumerator = fileManager.enumerator(
            at: root,
            includingPropertiesForKeys: properties,
            options: [.skipsPackageDescendants],
            errorHandler: { _, _ in true }
        ) else {
            throw NativeAgentError.pathNotFound(path)
        }
        var output: [AgentSearchMatch] = []
        for case let url as URL in enumerator {
            try Task.checkCancellation()
            let resource = try? url.resourceValues(forKeys: Set(properties))
            guard resource?.isRegularFile == true, resource?.isSymbolicLink != true,
                  (resource?.fileSize ?? 0) <= 1_048_576,
                  Self.matchesGlob(url.lastPathComponent, glob: glob),
                  let data = try? Data(contentsOf: url),
                  let value = String(data: data, encoding: .utf8) else {
                continue
            }
            for (index, line) in value.split(
                separator: "\n",
                omittingEmptySubsequences: false
            ).enumerated() {
                let text = String(line)
                let range = NSRange(text.startIndex..<text.endIndex, in: text)
                if expression.firstMatch(in: text, range: range) != nil {
                    output.append(.init(path: url.path, line: index + 1, text: text))
                    if output.count >= maximumResults { return output }
                }
            }
        }
        return output
    }

    private static func ripgrepExecutable() -> URL? {
        let candidates = [
            "/opt/homebrew/bin/rg",
            "/usr/local/bin/rg",
            "/opt/local/bin/rg",
            "/usr/bin/rg",
            "/run/current-system/sw/bin/rg"
        ]
        var seen: Set<String> = []
        for path in candidates {
            let url = URL(fileURLWithPath: path).standardizedFileURL
            guard seen.insert(url.path).inserted,
                  FileManager.default.isExecutableFile(atPath: url.path) else {
                continue
            }
            return url
        }
        return nil
    }

    private static func ripgrepSearch(
        executable: URL,
        pattern: String,
        path: String,
        glob: String?,
        maximumResults: Int
    ) throws -> [AgentSearchMatch] {
        let directory = FileManager.default.temporaryDirectory.appending(
            path: "sunshell-native-search-\(UUID().uuidString)",
            directoryHint: .isDirectory
        )
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        defer { try? FileManager.default.removeItem(at: directory) }
        let stdoutURL = directory.appending(path: "stdout")
        let stderrURL = directory.appending(path: "stderr")
        guard FileManager.default.createFile(
            atPath: stdoutURL.path,
            contents: nil,
            attributes: [.posixPermissions: 0o600]
        ), FileManager.default.createFile(
            atPath: stderrURL.path,
            contents: nil,
            attributes: [.posixPermissions: 0o600]
        ) else {
            throw CocoaError(.fileWriteUnknown)
        }
        let stdout = try FileHandle(forWritingTo: stdoutURL)
        let stderr = try FileHandle(forWritingTo: stderrURL)
        defer {
            try? stdout.close()
            try? stderr.close()
        }
        var arguments = [
            "--json",
            "--no-messages",
            "--max-count",
            String(maximumResults)
        ]
        if let glob, !glob.isEmpty {
            arguments += ["--glob", glob]
        }
        arguments += ["--", pattern, path]
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.environment = ["LC_ALL": "C"]
        process.standardOutput = stdout
        process.standardError = stderr
        try process.run()

        let maximumOutputBytes = 4 * 1_024 * 1_024
        var exceededOutputLimit = false
        while process.isRunning {
            if Task.isCancelled {
                process.terminate()
                process.waitUntilExit()
                throw CancellationError()
            }
            let attributes = try? FileManager.default.attributesOfItem(
                atPath: stdoutURL.path
            )
            let size = (attributes?[.size] as? NSNumber)?.intValue ?? 0
            if size > maximumOutputBytes {
                exceededOutputLimit = true
                process.terminate()
                break
            }
            Thread.sleep(forTimeInterval: 0.01)
        }
        process.waitUntilExit()
        try stdout.synchronize()
        try stderr.synchronize()
        let data = try Data(contentsOf: stdoutURL, options: [.mappedIfSafe])
        let matches = parseRipgrep(
            data.prefix(maximumOutputBytes),
            maximumResults: maximumResults
        )
        if process.terminationStatus > 1, !exceededOutputLimit {
            let errorData = try Data(contentsOf: stderrURL, options: [.mappedIfSafe])
            let message = String(decoding: errorData.prefix(2_048), as: UTF8.self)
            throw NativeAgentError.invalidArguments(
                message.isEmpty ? "ripgrep failed" : message
            )
        }
        return matches
    }

    private static func parseRipgrep(
        _ data: Data.SubSequence,
        maximumResults: Int
    ) -> [AgentSearchMatch] {
        var output: [AgentSearchMatch] = []
        for line in data.split(separator: 0x0A) {
            guard output.count < maximumResults,
                  let object = try? JSONSerialization.jsonObject(
                    with: Data(line)
                  ) as? [String: Any],
                  object["type"] as? String == "match",
                  let value = object["data"] as? [String: Any],
                  let path = (value["path"] as? [String: Any])?["text"]
                    as? String,
                  let lineNumber = (value["line_number"] as? NSNumber)?.intValue,
                  let text = (value["lines"] as? [String: Any])?["text"]
                    as? String else {
                continue
            }
            output.append(
                .init(
                    path: path,
                    line: lineNumber,
                    text: text.trimmingCharacters(in: .newlines)
                )
            )
        }
        return output
    }

    public func writeFileAtomically(
        at path: String,
        data: Data,
        expectedSHA256: String?
    ) async throws {
        try Task.checkCancellation()
        let url = URL(fileURLWithPath: path)
        let exists = fileManager.fileExists(atPath: path)
        var permissions: NSNumber = 0o644
        if exists {
            let current = try Data(contentsOf: url)
            guard let expectedSHA256,
                  NativeAgentDigest.sha256(current) == expectedSHA256.lowercased() else {
                throw NativeAgentError.digestConflict(path)
            }
            if let value = try fileManager.attributesOfItem(atPath: path)[.posixPermissions]
                as? NSNumber {
                permissions = value
            }
        } else if expectedSHA256 != nil {
            throw NativeAgentError.digestConflict(path)
        }

        let temporary = url.deletingLastPathComponent()
            .appending(path: ".sunshell-agent-\(UUID().uuidString).tmp")
        do {
            guard fileManager.createFile(
                atPath: temporary.path,
                contents: data,
                attributes: [.posixPermissions: permissions]
            ) else {
                throw CocoaError(.fileWriteUnknown)
            }
            let handle = try FileHandle(forWritingTo: temporary)
            try handle.synchronize()
            try handle.close()
            if exists {
                guard let expectedSHA256,
                      let current = try? Data(contentsOf: url),
                      NativeAgentDigest.sha256(current)
                        == expectedSHA256.lowercased() else {
                    throw NativeAgentError.digestConflict(path)
                }
                try Task.checkCancellation()
                _ = try fileManager.replaceItemAt(
                    url,
                    withItemAt: temporary,
                    backupItemName: nil,
                    options: []
                )
            } else {
                try Task.checkCancellation()
                try fileManager.moveItem(at: temporary, to: url)
            }
            try fileManager.setAttributes(
                [.posixPermissions: permissions],
                ofItemAtPath: url.path
            )
        } catch {
            try? fileManager.removeItem(at: temporary)
            throw error
        }
    }

    public func runShell(
        command: String,
        workingDirectory: String,
        timeoutSeconds: Int,
        maximumOutputBytes: Int
    ) async throws -> AgentShellResult {
        let task = Task.detached(priority: .userInitiated) {
            try Self.runShellBlocking(
                command: command,
                workingDirectory: workingDirectory,
                timeoutSeconds: timeoutSeconds,
                maximumOutputBytes: maximumOutputBytes
            )
        }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    private static func runShellBlocking(
        command: String,
        workingDirectory: String,
        timeoutSeconds: Int,
        maximumOutputBytes: Int
    ) throws -> AgentShellResult {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "sunshell-native-shell-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        defer { try? FileManager.default.removeItem(at: directory) }
        let stdoutURL = directory.appending(path: "stdout")
        let stderrURL = directory.appending(path: "stderr")
        guard FileManager.default.createFile(
            atPath: stdoutURL.path,
            contents: nil,
            attributes: [.posixPermissions: 0o600]
        ), FileManager.default.createFile(
            atPath: stderrURL.path,
            contents: nil,
            attributes: [.posixPermissions: 0o600]
        ) else {
            throw CocoaError(.fileWriteUnknown)
        }
        let stdoutHandle = try FileHandle(forWritingTo: stdoutURL)
        let stderrHandle = try FileHandle(forWritingTo: stderrURL)
        defer {
            try? stdoutHandle.close()
            try? stderrHandle.close()
        }
        let processID = try Self.spawnShell(
            command: command,
            workingDirectory: workingDirectory,
            stdout: stdoutHandle.fileDescriptor,
            stderr: stderrHandle.fileDescriptor
        )
        var rawStatus: Int32 = 0
        var processWasReaped = false

        func pollProcess() throws -> Bool {
            while true {
                let result = Darwin.waitpid(processID, &rawStatus, WNOHANG)
                if result == processID {
                    processWasReaped = true
                    return false
                }
                if result == 0 { return true }
                if result == -1, errno == EINTR { continue }
                if result == -1, errno == ECHILD {
                    processWasReaped = true
                    return false
                }
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        }

        func reapProcess() {
            guard !processWasReaped else { return }
            while Darwin.waitpid(processID, &rawStatus, 0) == -1, errno == EINTR {}
            processWasReaped = true
        }

        func terminateProcessGroup() {
            _ = Darwin.kill(-processID, SIGTERM)
            let deadline = Date().addingTimeInterval(0.2)
            while !processWasReaped, Date() < deadline {
                do {
                    if try !pollProcess() { break }
                } catch {
                    break
                }
                Thread.sleep(forTimeInterval: 0.01)
            }
            // The group can outlive its shell when a command launches children.
            _ = Darwin.kill(-processID, SIGKILL)
            reapProcess()
        }
        defer {
            if !processWasReaped {
                terminateProcessGroup()
            }
        }

        func fileSize(_ url: URL) -> Int {
            let attributes = try? FileManager.default.attributesOfItem(
                atPath: url.path
            )
            return (attributes?[.size] as? NSNumber)?.intValue ?? 0
        }

        let deadline = Date().addingTimeInterval(TimeInterval(timeoutSeconds))
        var timedOut = false
        var outputTruncated = false
        var cancelled = false
        while try pollProcess() {
            if Date() >= deadline {
                timedOut = true
                terminateProcessGroup()
                break
            }
            if fileSize(stdoutURL) + fileSize(stderrURL) > maximumOutputBytes {
                outputTruncated = true
                terminateProcessGroup()
                break
            }
            if Task.isCancelled {
                cancelled = true
                terminateProcessGroup()
                break
            }
            Thread.sleep(forTimeInterval: 0.02)
        }
        // Do not permit background children to escape after the shell exits.
        _ = Darwin.kill(-processID, SIGKILL)
        if cancelled { throw CancellationError() }
        try stdoutHandle.synchronize()
        try stderrHandle.synchronize()
        let total = fileSize(stdoutURL) + fileSize(stderrURL)
        let stdoutData = try Self.readPrefix(
            from: stdoutURL,
            maximumBytes: maximumOutputBytes
        )
        let remaining = max(0, maximumOutputBytes - stdoutData.count)
        let stderrData = try Self.readPrefix(
            from: stderrURL,
            maximumBytes: remaining
        )
        return .init(
            exitCode: timedOut || outputTruncated
                ? nil
                : Self.exitCode(fromWaitStatus: rawStatus),
            stdout: String(decoding: stdoutData, as: UTF8.self),
            stderr: String(decoding: stderrData, as: UTF8.self),
            timedOut: timedOut,
            outputTruncated: outputTruncated || total > maximumOutputBytes
        )
    }

    private static func spawnShell(
        command: String,
        workingDirectory: String,
        stdout: Int32,
        stderr: Int32
    ) throws -> pid_t {
        var fileActions: posix_spawn_file_actions_t?
        try checkPOSIX(posix_spawn_file_actions_init(&fileActions))
        defer { posix_spawn_file_actions_destroy(&fileActions) }

        let chdirResult = workingDirectory.withCString { path in
            if #available(macOS 26.0, *) {
                posix_spawn_file_actions_addchdir(&fileActions, path)
            } else {
                posix_spawn_file_actions_addchdir_np(&fileActions, path)
            }
        }
        try checkPOSIX(chdirResult)
        try checkPOSIX(
            posix_spawn_file_actions_addopen(
                &fileActions,
                STDIN_FILENO,
                "/dev/null",
                O_RDONLY,
                0
            )
        )
        try checkPOSIX(
            posix_spawn_file_actions_adddup2(
                &fileActions,
                stdout,
                STDOUT_FILENO
            )
        )
        try checkPOSIX(
            posix_spawn_file_actions_adddup2(
                &fileActions,
                stderr,
                STDERR_FILENO
            )
        )

        var attributes: posix_spawnattr_t?
        try checkPOSIX(posix_spawnattr_init(&attributes))
        defer { posix_spawnattr_destroy(&attributes) }
        let flags = Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT)
        try checkPOSIX(posix_spawnattr_setflags(&attributes, flags))
        try checkPOSIX(posix_spawnattr_setpgroup(&attributes, 0))

        var arguments: [UnsafeMutablePointer<CChar>?] = [
            strdup("/bin/sh"),
            strdup("-lc"),
            strdup(command),
            nil
        ]
        defer {
            for argument in arguments {
                free(argument)
            }
        }
        guard arguments.dropLast().allSatisfy({ $0 != nil }) else {
            throw POSIXError(.ENOMEM)
        }
        var processID: pid_t = 0
        let result = arguments.withUnsafeMutableBufferPointer { buffer in
            posix_spawn(
                &processID,
                "/bin/sh",
                &fileActions,
                &attributes,
                buffer.baseAddress,
                environ
            )
        }
        try checkPOSIX(result)
        return processID
    }

    private static func checkPOSIX(_ result: Int32) throws {
        guard result == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: result) ?? .EIO)
        }
    }

    private static func exitCode(fromWaitStatus status: Int32) -> Int32 {
        let signal = status & 0x7F
        if signal == 0 {
            return (status >> 8) & 0xFF
        }
        return 128 + signal
    }

    private static func readPrefix(from url: URL, maximumBytes: Int) throws -> Data {
        guard maximumBytes > 0 else { return Data() }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        return try handle.read(upToCount: maximumBytes) ?? Data()
    }

    private static func expandHome(_ value: String) -> String {
        if value == "~" { return FileManager.default.homeDirectoryForCurrentUser.path }
        if value.hasPrefix("~/") {
            return FileManager.default.homeDirectoryForCurrentUser
                .appending(path: String(value.dropFirst(2))).path
        }
        return value
    }

    private static func matchesGlob(_ name: String, glob: String?) -> Bool {
        guard let glob, !glob.isEmpty else { return true }
        let escaped = NSRegularExpression.escapedPattern(for: glob)
            .replacingOccurrences(of: "\\*", with: ".*")
            .replacingOccurrences(of: "\\?", with: ".")
        return name.range(of: "^\(escaped)$", options: .regularExpression) != nil
    }
}

public enum NativeAgentDigest {
    public static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

public struct NativeAgentToolAuthorization: Hashable, Sendable {
    public var cacheKey: String
    public var request: AgentApprovalRequest?

    public init(cacheKey: String, request: AgentApprovalRequest? = nil) {
        self.cacheKey = cacheKey
        self.request = request
    }
}

public struct NativeAgentToolOutcome: Sendable, Equatable {
    public var result: AgentModelToolResult
    public var invocation: AgentToolInvocation
    public var command: AgentCommandExecution?
    public var stdout: String?
    public var stderr: String?
    public var exitCode: Int32?
    public var fileChange: AgentFileChange?

    public init(
        result: AgentModelToolResult,
        invocation: AgentToolInvocation,
        command: AgentCommandExecution? = nil,
        stdout: String? = nil,
        stderr: String? = nil,
        exitCode: Int32? = nil,
        fileChange: AgentFileChange? = nil
    ) {
        self.result = result
        self.invocation = invocation
        self.command = command
        self.stdout = stdout
        self.stderr = stderr
        self.exitCode = exitCode
        self.fileChange = fileChange
    }
}

public actor NativeAgentToolExecutor {
    public static let maximumReadBytes = 1_048_576
    public static let maximumReadLines = 2_000
    public static let maximumDirectoryEntries = 500
    public static let maximumSearchResults = 200
    public static let maximumShellOutputBytes = 1_048_576

    public let configuration: AgentLaunchConfiguration
    public let target: any AgentExecutionTarget
    private let workingRoot: String
    private let roots: [String]
    private var observedDigests: [String: String] = [:]

    public init(
        configuration: AgentLaunchConfiguration,
        target: any AgentExecutionTarget
    ) async throws {
        self.configuration = configuration
        self.target = target
        let base = try await target.canonicalPath(
            configuration.workingDirectory,
            relativeTo: ".",
            allowMissingLeaf: false
        )
        workingRoot = base
        var canonical = [base]
        for value in configuration.additionalDirectories {
            let path = try await target.canonicalPath(
                value,
                relativeTo: base,
                allowMissingLeaf: false
            )
            if !canonical.contains(path) { canonical.append(path) }
        }
        roots = canonical
    }

    public var toolDefinitions: [AgentToolDefinition] {
        var values = [
            Self.readDefinition,
            Self.listDefinition,
            Self.searchDefinition
        ]
        switch configuration.sandboxPolicy {
        case .readOnly:
            break
        case .workspaceWrite:
            values += [Self.editDefinition, Self.writeDefinition]
        case .dangerFullAccess:
            values += [Self.editDefinition, Self.writeDefinition, Self.shellDefinition]
        }
        return values
    }

    public func authorization(
        for call: AgentModelToolCall
    ) async -> Result<NativeAgentToolAuthorization, Error> {
        do {
            try validateArguments(for: call)
            try validateAvailability(call.name)
            let key = try await authorizationKey(for: call)
            let mutating = ["edit", "write", "shell"].contains(call.name)
            let external = try await accessesOutsideRoots(call)
            let needsApproval: Bool
            switch configuration.approvalPolicy {
            case .never:
                needsApproval = false
            case .untrusted:
                needsApproval = mutating || external
            case .onRequest:
                needsApproval = call.name == "shell" || external
            }
            guard needsApproval else {
                return .success(.init(cacheKey: key))
            }
            let kind: AgentApprovalKind = call.name == "shell" ? .command : .fileSystem
            let detail = try call.arguments.encodedString()
            let command = call.name == "shell"
                ? AgentCommandExecution(
                    id: call.id,
                    redactedCommand: call.arguments["command"]?.stringValue ?? "",
                    workingDirectory: call.arguments["cwd"]?.stringValue
                )
                : nil
            return .success(.init(
                cacheKey: key,
                request: .init(
                    kind: kind,
                    title: "Allow \(call.name)",
                    detail: detail,
                    command: command
                )
            ))
        } catch {
            return .failure(error)
        }
    }

    public func execute(
        _ call: AgentModelToolCall,
        expectedAuthorizationKey: String? = nil
    ) async -> NativeAgentToolOutcome {
        let invocation = AgentToolInvocation(
            id: call.id,
            name: call.name,
            inputSummary: try? call.arguments.encodedString()
        )
        guard !Task.isCancelled else {
            return failure(
                call,
                invocation: invocation,
                message: NativeAgentError.cancelled.localizedDescription
            )
        }
        guard call.argumentsComplete else {
            return failure(
                call,
                invocation: invocation,
                message: "The provider truncated this tool call; it was not executed."
            )
        }
        do {
            try validateArguments(for: call)
            try validateAvailability(call.name)
            if let expectedAuthorizationKey {
                let currentAuthorizationKey = try await authorizationKey(
                    for: call
                )
                guard currentAuthorizationKey == expectedAuthorizationKey else {
                    throw NativeAgentError.invalidArguments(
                        "the tool target changed after authorization"
                    )
                }
            }
            switch call.name {
            case "read":
                return try await read(call, invocation: invocation)
            case "list":
                return try await list(call, invocation: invocation)
            case "search":
                return try await search(call, invocation: invocation)
            case "edit":
                return try await edit(call, invocation: invocation)
            case "write":
                return try await write(call, invocation: invocation)
            case "shell":
                return try await shell(call, invocation: invocation)
            default:
                throw NativeAgentError.unknownTool(call.name)
            }
        } catch {
            return failure(call, invocation: invocation, message: error.localizedDescription)
        }
    }

    private func read(
        _ call: AgentModelToolCall,
        invocation: AgentToolInvocation
    ) async throws -> NativeAgentToolOutcome {
        let path = try requiredString("path", from: call.arguments)
        let startLine = max(
            1,
            try optionalInt("startLine", from: call.arguments) ?? 1
        )
        let lineCount = min(
            Self.maximumReadLines,
            max(1, try optionalInt("lineCount", from: call.arguments) ?? 400)
        )
        let canonical = try await checkedPath(path, allowMissingLeaf: false)
        let data = try await target.readFile(at: canonical, maximumBytes: Self.maximumReadBytes)
        guard let text = String(data: data, encoding: .utf8) else {
            throw NativeAgentError.invalidUTF8
        }
        let digest = NativeAgentDigest.sha256(data)
        observedDigests[canonical] = digest
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        let lower = min(lines.count, startLine - 1)
        let upper = min(lines.count, lower + lineCount)
        let selection = lines[lower..<upper].enumerated().map {
            "\(lower + $0.offset + 1): \($0.element)"
        }.joined(separator: "\n")
        let payload: JSONValue = .object([
            "path": .string(canonical),
            "sha256": .string(digest),
            "startLine": .number(Double(startLine)),
            "lineCount": .number(Double(upper - lower)),
            "text": .string(selection)
        ])
        return success(call, invocation: invocation, content: try payload.encodedString())
    }

    private func list(
        _ call: AgentModelToolCall,
        invocation: AgentToolInvocation
    ) async throws -> NativeAgentToolOutcome {
        let source = call.arguments["path"]?.stringValue ?? "."
        let path = try await checkedPath(source, allowMissingLeaf: false)
        let entries = try await target.listDirectory(
            at: path,
            maximumEntries: Self.maximumDirectoryEntries
        )
        let payload: JSONValue = .array(entries.map {
            .object([
                "name": .string($0.name),
                "path": .string($0.path),
                "kind": .string($0.isDirectory ? "directory" : "file"),
                "symbolicLink": .bool($0.isSymbolicLink),
                "size": $0.size.map { .number(Double($0)) } ?? .null
            ])
        })
        return success(call, invocation: invocation, content: try payload.encodedString())
    }

    private func search(
        _ call: AgentModelToolCall,
        invocation: AgentToolInvocation
    ) async throws -> NativeAgentToolOutcome {
        let pattern = try requiredString("pattern", from: call.arguments)
        let source = call.arguments["path"]?.stringValue ?? "."
        let maximum = min(
            Self.maximumSearchResults,
            max(1, try optionalInt("maxResults", from: call.arguments) ?? 100)
        )
        let path = try await checkedPath(source, allowMissingLeaf: false)
        let matches = try await target.search(
            pattern: pattern,
            path: path,
            glob: call.arguments["glob"]?.stringValue,
            maximumResults: maximum
        )
        let payload: JSONValue = .array(matches.map {
            .object([
                "path": .string($0.path),
                "line": .number(Double($0.line)),
                "text": .string($0.text)
            ])
        })
        return success(call, invocation: invocation, content: try payload.encodedString())
    }

    private func edit(
        _ call: AgentModelToolCall,
        invocation: AgentToolInvocation
    ) async throws -> NativeAgentToolOutcome {
        try requireWriteTool("edit")
        let source = try requiredString("path", from: call.arguments)
        let oldText = try requiredString("oldText", from: call.arguments, allowEmpty: false)
        let newText = try requiredString("newText", from: call.arguments, allowEmpty: true)
        let expected = try requiredDigest(from: call.arguments)
        let path = try await checkedPath(source, allowMissingLeaf: false, forWrite: true)
        guard observedDigests[path] == expected else {
            throw NativeAgentError.digestConflict(path)
        }
        let data = try await target.readFile(at: path, maximumBytes: Self.maximumReadBytes)
        guard NativeAgentDigest.sha256(data) == expected,
              let text = String(data: data, encoding: .utf8) else {
            throw NativeAgentError.digestConflict(path)
        }
        let matches = text.components(separatedBy: oldText).count - 1
        guard matches == 1 else {
            throw NativeAgentError.replacementNotUnique(matches: matches)
        }
        let replacement = text.replacingOccurrences(of: oldText, with: newText)
        guard let replacementData = replacement.data(using: .utf8) else {
            throw NativeAgentError.invalidUTF8
        }
        try Task.checkCancellation()
        try await target.writeFileAtomically(
            at: path,
            data: replacementData,
            expectedSHA256: expected
        )
        let digest = NativeAgentDigest.sha256(replacementData)
        observedDigests[path] = digest
        let content = try JSONValue.object([
            "path": .string(path),
            "sha256": .string(digest)
        ]).encodedString()
        return success(
            call,
            invocation: invocation,
            content: content,
            fileChange: .init(path: path, kind: .modified)
        )
    }

    private func write(
        _ call: AgentModelToolCall,
        invocation: AgentToolInvocation
    ) async throws -> NativeAgentToolOutcome {
        try requireWriteTool("write")
        let source = try requiredString("path", from: call.arguments)
        let content = try requiredString("content", from: call.arguments, allowEmpty: true)
        let expected = call.arguments["expectedSHA256"]?.stringValue
        let path = try await checkedPath(source, allowMissingLeaf: true, forWrite: true)
        let existed: Bool
        do {
            _ = try await target.readFile(at: path, maximumBytes: Self.maximumReadBytes)
            existed = true
        } catch {
            existed = false
        }
        if existed {
            guard let expected, observedDigests[path] == expected.lowercased() else {
                throw NativeAgentError.digestConflict(path)
            }
        } else if let expected, !expected.isEmpty {
            throw NativeAgentError.digestConflict(path)
        }
        guard let data = content.data(using: .utf8) else {
            throw NativeAgentError.invalidUTF8
        }
        try Task.checkCancellation()
        try await target.writeFileAtomically(
            at: path,
            data: data,
            expectedSHA256: existed ? expected?.lowercased() : nil
        )
        let digest = NativeAgentDigest.sha256(data)
        observedDigests[path] = digest
        let output = try JSONValue.object([
            "path": .string(path),
            "sha256": .string(digest)
        ]).encodedString()
        return success(
            call,
            invocation: invocation,
            content: output,
            fileChange: .init(path: path, kind: existed ? .modified : .created)
        )
    }

    private func shell(
        _ call: AgentModelToolCall,
        invocation: AgentToolInvocation
    ) async throws -> NativeAgentToolOutcome {
        guard configuration.sandboxPolicy == .dangerFullAccess else {
            throw NativeAgentError.toolUnavailable("shell")
        }
        let command = try requiredString("command", from: call.arguments)
        let source = call.arguments["cwd"]?.stringValue ?? workingRoot
        let cwd = try await target.canonicalPath(
            source,
            relativeTo: workingRoot,
            allowMissingLeaf: false
        )
        let timeout = min(
            300,
            max(1, try optionalInt("timeoutSeconds", from: call.arguments) ?? 60)
        )
        let execution = AgentCommandExecution(
            id: call.id,
            redactedCommand: command,
            workingDirectory: cwd
        )
        try Task.checkCancellation()
        let value = try await target.runShell(
            command: command,
            workingDirectory: cwd,
            timeoutSeconds: timeout,
            maximumOutputBytes: Self.maximumShellOutputBytes
        )
        let payload: JSONValue = .object([
            "exitCode": value.exitCode.map { .number(Double($0)) } ?? .null,
            "stdout": .string(value.stdout),
            "stderr": .string(value.stderr),
            "timedOut": .bool(value.timedOut),
            "outputTruncated": .bool(value.outputTruncated)
        ])
        let result = AgentModelToolResult(
            toolCallID: call.id,
            toolName: call.name,
            content: try payload.encodedString(),
            isError: value.timedOut || value.exitCode != 0
        )
        return .init(
            result: result,
            invocation: invocation,
            command: execution,
            stdout: value.stdout,
            stderr: value.stderr,
            exitCode: value.exitCode
        )
    }

    private func authorizationKey(for call: AgentModelToolCall) async throws -> String {
        var object = call.arguments.objectValue ?? [:]
        if let source = object["path"]?.stringValue {
            object["path"] = .string(
                try await checkedPath(
                    source,
                    allowMissingLeaf: call.name == "write",
                    forWrite: ["edit", "write"].contains(call.name)
                )
            )
        }
        if call.name == "shell" {
            let source = object["cwd"]?.stringValue ?? workingRoot
            object["cwd"] = .string(
                try await target.canonicalPath(
                    source,
                    relativeTo: workingRoot,
                    allowMissingLeaf: false
                )
            )
        }
        return "\(target.kind.rawValue):\(call.name):"
            + (try JSONValue.object(object).encodedString())
    }

    private func accessesOutsideRoots(_ call: AgentModelToolCall) async throws -> Bool {
        let source: String?
        if call.name == "shell" {
            source = call.arguments["cwd"]?.stringValue ?? workingRoot
        } else {
            source = call.arguments["path"]?.stringValue
        }
        guard let source else { return false }
        let path = try await target.canonicalPath(
            source,
            relativeTo: workingRoot,
            allowMissingLeaf: call.name == "write"
        )
        return !isInsideRoots(path)
    }

    private func checkedPath(
        _ source: String,
        allowMissingLeaf: Bool,
        forWrite: Bool = false
    ) async throws -> String {
        let path = try await target.canonicalPath(
            source,
            relativeTo: workingRoot,
            allowMissingLeaf: allowMissingLeaf
        )
        if configuration.sandboxPolicy != .dangerFullAccess, !isInsideRoots(path) {
            throw NativeAgentError.pathOutsideSandbox(path)
        }
        if forWrite, configuration.sandboxPolicy == .readOnly {
            throw NativeAgentError.toolUnavailable("write")
        }
        return path
    }

    private func isInsideRoots(_ path: String) -> Bool {
        roots.contains { root in
            path == root || path.hasPrefix(root.hasSuffix("/") ? root : root + "/")
        }
    }

    private func requiredString(
        _ key: String,
        from arguments: JSONValue,
        allowEmpty: Bool = false
    ) throws -> String {
        guard let value = arguments[key]?.stringValue,
              allowEmpty || !value.isEmpty else {
            throw NativeAgentError.invalidArguments("\(key) must be a string")
        }
        guard !value.contains("\0") else {
            throw NativeAgentError.invalidArguments("\(key) contains NUL")
        }
        return value
    }

    private func optionalInt(_ key: String, from arguments: JSONValue) throws -> Int? {
        guard let value = arguments[key] else { return nil }
        if case .null = value { return nil }
        guard let integer = value.intValue else {
            throw NativeAgentError.invalidArguments("\(key) must be an integer")
        }
        return integer
    }

    private func requiredDigest(from arguments: JSONValue) throws -> String {
        let value = try requiredString("expectedSHA256", from: arguments).lowercased()
        guard value.count == 64, value.allSatisfy(\.isHexDigit) else {
            throw NativeAgentError.invalidArguments("expectedSHA256 must be a SHA-256 hex digest")
        }
        return value
    }

    private func requireWriteTool(_ name: String) throws {
        guard configuration.sandboxPolicy != .readOnly else {
            throw NativeAgentError.toolUnavailable(name)
        }
    }

    private func validateArguments(for call: AgentModelToolCall) throws {
        guard let object = call.arguments.objectValue else {
            throw NativeAgentError.invalidArguments("arguments must be a JSON object")
        }
        let allowed: Set<String>
        switch call.name {
        case "read":
            allowed = ["path", "startLine", "lineCount"]
            _ = try requiredString("path", from: call.arguments)
            if let start = try optionalInt("startLine", from: call.arguments), start < 1 {
                throw NativeAgentError.invalidArguments("startLine must be positive")
            }
            if let count = try optionalInt("lineCount", from: call.arguments), count < 1 {
                throw NativeAgentError.invalidArguments("lineCount must be positive")
            }
        case "list":
            allowed = ["path"]
            _ = try optionalString("path", from: call.arguments)
        case "search":
            allowed = ["pattern", "path", "glob", "maxResults"]
            let pattern = try requiredString("pattern", from: call.arguments)
            do {
                _ = try NSRegularExpression(pattern: pattern)
            } catch {
                throw NativeAgentError.invalidArguments(
                    "pattern is not a valid regular expression"
                )
            }
            _ = try optionalString("path", from: call.arguments)
            _ = try optionalString("glob", from: call.arguments, allowEmpty: true)
            if let maximum = try optionalInt("maxResults", from: call.arguments),
               maximum < 1 {
                throw NativeAgentError.invalidArguments("maxResults must be positive")
            }
        case "edit":
            allowed = ["path", "oldText", "newText", "expectedSHA256"]
            _ = try requiredString("path", from: call.arguments)
            _ = try requiredString("oldText", from: call.arguments)
            _ = try requiredString("newText", from: call.arguments, allowEmpty: true)
            _ = try requiredDigest(from: call.arguments)
        case "write":
            allowed = ["path", "content", "expectedSHA256"]
            _ = try requiredString("path", from: call.arguments)
            _ = try requiredString("content", from: call.arguments, allowEmpty: true)
            if let digest = try optionalString(
                "expectedSHA256",
                from: call.arguments,
                allowEmpty: true
            ), !digest.isEmpty,
               !Self.isDigest(digest) {
                throw NativeAgentError.invalidArguments(
                    "expectedSHA256 must be a SHA-256 hex digest"
                )
            }
        case "shell":
            allowed = ["command", "cwd", "timeoutSeconds"]
            _ = try requiredString("command", from: call.arguments)
            _ = try optionalString("cwd", from: call.arguments)
            if let timeout = try optionalInt("timeoutSeconds", from: call.arguments),
               timeout < 1 {
                throw NativeAgentError.invalidArguments("timeoutSeconds must be positive")
            }
        default:
            throw NativeAgentError.unknownTool(call.name)
        }
        let unexpected = Set(object.keys).subtracting(allowed)
        guard unexpected.isEmpty else {
            throw NativeAgentError.invalidArguments(
                "unexpected properties: \(unexpected.sorted().joined(separator: ", "))"
            )
        }
    }

    private func optionalString(
        _ key: String,
        from arguments: JSONValue,
        allowEmpty: Bool = false
    ) throws -> String? {
        guard let raw = arguments[key] else { return nil }
        if case .null = raw { return nil }
        guard let value = raw.stringValue, allowEmpty || !value.isEmpty else {
            throw NativeAgentError.invalidArguments("\(key) must be a string")
        }
        guard !value.contains("\0") else {
            throw NativeAgentError.invalidArguments("\(key) contains NUL")
        }
        return value
    }

    private func validateAvailability(_ name: String) throws {
        switch name {
        case "read", "list", "search":
            break
        case "edit", "write":
            try requireWriteTool(name)
        case "shell":
            guard configuration.sandboxPolicy == .dangerFullAccess else {
                throw NativeAgentError.toolUnavailable(name)
            }
        default:
            throw NativeAgentError.unknownTool(name)
        }
    }

    private static func isDigest(_ value: String) -> Bool {
        value.count == 64 && value.allSatisfy(\.isHexDigit)
    }

    private func success(
        _ call: AgentModelToolCall,
        invocation: AgentToolInvocation,
        content: String,
        fileChange: AgentFileChange? = nil
    ) -> NativeAgentToolOutcome {
        .init(
            result: .init(
                toolCallID: call.id,
                toolName: call.name,
                content: content
            ),
            invocation: invocation,
            fileChange: fileChange
        )
    }

    private func failure(
        _ call: AgentModelToolCall,
        invocation: AgentToolInvocation,
        message: String
    ) -> NativeAgentToolOutcome {
        .init(
            result: .init(
                toolCallID: call.id,
                toolName: call.name,
                content: message,
                isError: true
            ),
            invocation: invocation
        )
    }

    private static let readDefinition = definition(
        name: "read",
        description: "Read UTF-8 text with numbered lines and a SHA-256 digest.",
        properties: [
            "path": stringSchema("File path."),
            "startLine": integerSchema("First 1-based line."),
            "lineCount": integerSchema("Lines to return; maximum 2000.")
        ],
        required: ["path"]
    )
    private static let listDefinition = definition(
        name: "list",
        description: "List one directory level.",
        properties: ["path": stringSchema("Directory path.")],
        required: []
    )
    private static let searchDefinition = definition(
        name: "search",
        description: "Search UTF-8 files using a regular expression.",
        properties: [
            "pattern": stringSchema("Regular expression."),
            "path": stringSchema("Directory to search."),
            "glob": stringSchema("Optional filename glob."),
            "maxResults": integerSchema("Maximum matches; capped at 200.")
        ],
        required: ["pattern"]
    )
    private static let editDefinition = definition(
        name: "edit",
        description: "Replace one unique exact string in a previously read file.",
        properties: [
            "path": stringSchema("File path."),
            "oldText": stringSchema("Unique exact text."),
            "newText": stringSchema("Replacement text."),
            "expectedSHA256": stringSchema("Digest returned by read.")
        ],
        required: ["path", "oldText", "newText", "expectedSHA256"]
    )
    private static let writeDefinition = definition(
        name: "write",
        description: "Atomically create or replace a UTF-8 file.",
        properties: [
            "path": stringSchema("File path."),
            "content": stringSchema("Complete new content."),
            "expectedSHA256": stringSchema("Required when replacing an existing file.")
        ],
        required: ["path", "content"]
    )
    private static let shellDefinition = definition(
        name: "shell",
        description: "Run a shell command. Available only with Full Access.",
        properties: [
            "command": stringSchema("Shell command."),
            "cwd": stringSchema("Working directory."),
            "timeoutSeconds": integerSchema("Timeout; maximum 300 seconds.")
        ],
        required: ["command"]
    )

    private static func definition(
        name: String,
        description: String,
        properties: [String: JSONValue],
        required: [String]
    ) -> AgentToolDefinition {
        .init(
            name: name,
            description: description,
            inputSchema: .object([
                "type": .string("object"),
                "additionalProperties": .bool(false),
                "properties": .object(properties),
                "required": .array(required.map(JSONValue.string))
            ])
        )
    }

    private static func stringSchema(_ description: String) -> JSONValue {
        .object(["type": .string("string"), "description": .string(description)])
    }

    private static func integerSchema(_ description: String) -> JSONValue {
        .object(["type": .string("integer"), "description": .string(description)])
    }
}

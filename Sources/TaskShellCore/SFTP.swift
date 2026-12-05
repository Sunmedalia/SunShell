import Foundation

public enum RemoteFileKind: String, Codable, Hashable, Sendable { case file, directory, symbolicLink, other }

public struct RemoteFileEntry: Identifiable, Codable, Hashable, Sendable {
    public var id: String { path }
    public var name: String
    public var path: String
    public var kind: RemoteFileKind
    public var size: Int64
    public var permissions: String
    public var owner: String
    public var group: String
    public var modifiedDescription: String

    public init(name: String, path: String, kind: RemoteFileKind, size: Int64,
                permissions: String, owner: String, group: String, modifiedDescription: String) {
        self.name = name; self.path = path; self.kind = kind; self.size = size
        self.permissions = permissions; self.owner = owner; self.group = group
        self.modifiedDescription = modifiedDescription
    }
}

public enum SFTPError: LocalizedError, Equatable, Sendable {
    case invalidPath
    case invalidPermissions
    case processLaunch(String)
    case commandFailed(String)
    case malformedListing(String)
    case cancelled

    public var errorDescription: String? {
        switch self {
        case .invalidPath: "The path contains characters that SFTP batch mode cannot safely represent."
        case .invalidPermissions: "Permissions must contain three or four octal digits."
        case .processLaunch(let reason): "Could not launch SFTP: \(reason)"
        case .commandFailed(let reason): reason.isEmpty ? "The SFTP command failed." : reason
        case .malformedListing(let line): "Could not read an SFTP directory entry: \(line)"
        case .cancelled: "The SFTP operation was cancelled."
        }
    }
}

public enum SFTPPathQuoting {
    public static func validateLeafName(_ name: String) throws {
        guard !name.isEmpty, name != ".", name != "..", !name.contains("/"),
              !name.unicodeScalars.contains(where: { $0.value == 0 || CharacterSet.newlines.contains($0) }) else {
            throw SFTPError.invalidPath
        }
    }

    public static func quote(_ path: String) throws -> String {
        guard !path.unicodeScalars.contains(where: { $0.value == 0 || CharacterSet.newlines.contains($0) }) else {
            throw SFTPError.invalidPath
        }
        return "\"" + path.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    public static func join(directory: String, name: String) -> String {
        let base = directory == "/" ? "" : directory.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return "/" + [base, name].filter { !$0.isEmpty }.joined(separator: "/")
    }

    public static func parent(of path: String) -> String {
        let isAbsolute = path.hasPrefix("/")
        let normalized = path.count > 1 ? path.trimmingCharacters(in: CharacterSet(charactersIn: "/")) : path
        let parent = (normalized as NSString).deletingLastPathComponent
        if parent.isEmpty || parent == "/" { return isAbsolute ? "/" : "." }
        return isAbsolute ? "/" + parent : parent
    }

    public static func breadcrumbPaths(for path: String) -> [(name: String, path: String)] {
        guard path.hasPrefix("/") else { return [(path, path)] }
        var result = [(name: "/", path: "/")]
        var current = ""
        for component in path.split(separator: "/") {
            current += "/" + component
            result.append((String(component), current))
        }
        return result
    }
}

public enum SFTPPermissions {
    public static func validate(_ value: String) throws -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count == 3 || trimmed.count == 4,
              trimmed.allSatisfy({ ("0"..."7").contains($0) }) else { throw SFTPError.invalidPermissions }
        return trimmed
    }
}

public enum SFTPCommand: Equatable, Sendable {
    case printWorkingDirectory
    case list(String)
    case upload(local: String, remote: String, recursive: Bool)
    case download(remote: String, local: String, recursive: Bool)
    case rename(from: String, to: String)
    case removeFile(String)
    case removeDirectory(String)
    case createDirectory(String)
    case changePermissions(mode: String, path: String)

    public func batchLine() throws -> String {
        switch self {
        case .printWorkingDirectory: return "pwd"
        case .list(let path): return "ls -la \(try SFTPPathQuoting.quote(path))"
        case .upload(let local, let remote, let recursive):
            return "put \(recursive ? "-R " : "")\(try SFTPPathQuoting.quote(local)) \(try SFTPPathQuoting.quote(remote))"
        case .download(let remote, let local, let recursive):
            return "get \(recursive ? "-R " : "")\(try SFTPPathQuoting.quote(remote)) \(try SFTPPathQuoting.quote(local))"
        case .rename(let from, let to): return "rename \(try SFTPPathQuoting.quote(from)) \(try SFTPPathQuoting.quote(to))"
        case .removeFile(let path): return "rm \(try SFTPPathQuoting.quote(path))"
        case .removeDirectory(let path): return "rmdir \(try SFTPPathQuoting.quote(path))"
        case .createDirectory(let path): return "mkdir \(try SFTPPathQuoting.quote(path))"
        case .changePermissions(let mode, let path):
            return "chmod \(try SFTPPermissions.validate(mode)) \(try SFTPPathQuoting.quote(path))"
        }
    }
}

public struct SFTPInvocation: Equatable, Sendable {
    public var executable: String
    public var arguments: [String]
    public var environment: [String: String]

    public init(executable: String = "/usr/bin/sftp", arguments: [String], environment: [String: String] = [:]) {
        self.executable = executable; self.arguments = arguments; self.environment = environment
    }

    public static func make(
        profile: HostProfile,
        jumpHosts: [HostProfile] = [],
        credentialPolicy: OpenSSHArguments.CredentialPolicy = .automatic
    ) throws -> Self {
        let (profile, jumpHosts) = try OpenSSHArguments.normalizedChain(profile: profile, jumpHosts: jumpHosts)
        let interactive = credentialPolicy.isInteractive(profile: profile, jumpHosts: jumpHosts)
        // sftp -q forces ssh's LogLevel to QUIET, and -o LogLevel cannot win
        // against it, so an authentication failure anywhere in the chain
        // surfaced as a content-free "The SFTP command failed." ERROR keeps the
        // real diagnostic while still dropping banners and
        // "Warning: Permanently added ..." noise.
        var arguments = ["-o", "LogLevel=ERROR"]
        // OpenSSH's sftp -b enables SSH BatchMode, which intentionally disables
        // password, passphrase and host-key prompts for *every* hop, not just
        // the target. Any chain that can prompt is therefore driven through
        // SSH_ASKPASS instead.
        if !interactive { arguments += ["-b", "-"] }
        arguments += ["-o", "ConnectTimeout=\(profile.connectionTimeoutSeconds)",
                      "-o", "ServerAliveInterval=\(profile.keepaliveSeconds)",
                      "-o", "NumberOfPasswordPrompts="
                          + (OpenSSHArguments.hasSavedCredential(profile: profile, jumpHosts: jumpHosts) ? "2" : "1")]
        arguments += OpenSSHArguments.hostKeyArguments(profile: profile)
        arguments += try OpenSSHProxy.arguments(for: profile)
        arguments += try OpenSSHArguments.jumpRouteArguments(profile: profile, jumpHosts: jumpHosts)
        arguments += try OpenSSHArguments.destinationArguments(profile: profile, portFlag: .sftp)
        return .init(arguments: arguments)
    }

    public static func localServer(_ executable: String = "/usr/libexec/sftp-server") -> Self {
        .init(arguments: ["-q", "-b", "-", "-D", executable])
    }
}

/// Filters OpenSSH's own chatter out of sftp's stderr so a real failure is
/// visible and informational output is never mistaken for one.
///
/// Without `-q`, sftp announces itself on stderr ("Connected to host." or
/// "Attached to ...") and echoes `sftp> cmd` on stdout. `OpenSSHSFTPClient`
/// treats any non-empty stderr as a failure in interactive mode, so those lines
/// have to be dropped here or every interactive operation would fail.
public enum SFTPDiagnostics {
    private static let informationalPrefixes = [
        "sftp>",
        "Connected to ",
        "Attached to ",
        "Warning: Permanently added "
    ]

    public static func sanitize(
        _ value: String,
        maximumLines: Int = 20,
        maximumCharacters: Int = 4_000
    ) -> String {
        let meaningful = value.split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { line in
                !line.isEmpty && !informationalPrefixes.contains(where: line.hasPrefix)
            }
        // The real failure is the last thing OpenSSH prints, so keep the tail.
        let tail = meaningful.suffix(maximumLines).joined(separator: "\n")
        guard tail.count > maximumCharacters else { return tail }
        return String(tail.suffix(maximumCharacters))
    }
}

public struct SFTPExecutionContext: @unchecked Sendable {
    public var invocation: SFTPInvocation
    public var cleanup: @Sendable () -> Void

    public init(invocation: SFTPInvocation, cleanup: @escaping @Sendable () -> Void = {}) {
        self.invocation = invocation
        self.cleanup = cleanup
    }
}

public protocol SFTPClient: Sendable {
    func workingDirectory() async throws -> String
    func list(path: String) async throws -> [RemoteFileEntry]
    func initialDirectory(path: String?) async throws -> (path: String, homePath: String,
                                                           entries: [RemoteFileEntry])
    func upload(localURL: URL, remotePath: String, recursive: Bool) async throws
    func download(remotePath: String, localURL: URL, recursive: Bool) async throws
    func upload(localURL: URL, remotePath: String, recursive: Bool,
                onProgress: (@Sendable (Int64) -> Void)?) async throws
    func download(remotePath: String, localURL: URL, recursive: Bool,
                  onProgress: (@Sendable (Int64) -> Void)?) async throws
    func rename(from: String, to: String) async throws
    func remove(path: String, recursive: Bool) async throws
    func createDirectory(path: String) async throws
    func changePermissions(path: String, mode: String) async throws
    func changePermissions(paths: [String], mode: String) async throws
    func cancelCurrentOperation() async
}

public extension SFTPClient {
    func initialDirectory(path: String?) async throws -> (path: String, homePath: String,
                                                           entries: [RemoteFileEntry]) {
        let home = try await workingDirectory()
        let target = path.flatMap { $0.isEmpty ? nil : $0 } ?? home
        return (target, home, try await list(path: target))
    }

    func upload(localURL: URL, remotePath: String, recursive: Bool,
                onProgress: (@Sendable (Int64) -> Void)?) async throws {
        try await upload(localURL: localURL, remotePath: remotePath, recursive: recursive)
    }

    func download(remotePath: String, localURL: URL, recursive: Bool,
                  onProgress: (@Sendable (Int64) -> Void)?) async throws {
        try await download(remotePath: remotePath, localURL: localURL, recursive: recursive)
    }

    func changePermissions(paths: [String], mode: String) async throws {
        for path in paths { try await changePermissions(path: path, mode: mode) }
    }
}

public actor OpenSSHSFTPClient: SFTPClient {
    private static let maximumMetadataOutputBytes = 16 * 1_024 * 1_024
    private static let diagnosticTailBytes = 64 * 1_024
    private let invocationProvider: @Sendable () throws -> SFTPExecutionContext
    private let processController = SFTPProcessController()

    public init(invocation: SFTPInvocation) {
        invocationProvider = { SFTPExecutionContext(invocation: invocation) }
    }

    public init(invocationProvider: @escaping @Sendable () throws -> SFTPExecutionContext) {
        self.invocationProvider = invocationProvider
    }

    public func workingDirectory() async throws -> String {
        let output = try await execute([.printWorkingDirectory])
        guard let line = output.split(separator: "\n").map(String.init)
            .first(where: { $0.hasPrefix("Remote working directory:") }) else {
            throw SFTPError.commandFailed("SFTP did not report a working directory.")
        }
        return line.replacingOccurrences(of: "Remote working directory:", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public func list(path: String) async throws -> [RemoteFileEntry] {
        let output = try await execute([.list(path)])
        return try SFTPListingParser.parse(output, requestedPath: path)
    }

    public func initialDirectory(path: String?) async throws -> (path: String, homePath: String,
                                                                  entries: [RemoteFileEntry]) {
        let requested = path.flatMap { $0.isEmpty ? nil : $0 }
        let output = try await execute([.printWorkingDirectory, .list(requested ?? ".")])
        guard let line = output.split(separator: "\n").map(String.init)
            .first(where: { $0.hasPrefix("Remote working directory:") }) else {
            throw SFTPError.commandFailed("SFTP did not report a working directory.")
        }
        let home = line.replacingOccurrences(of: "Remote working directory:", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let target = requested ?? home
        return (target, home, try SFTPListingParser.parse(output, requestedPath: target))
    }

    public func upload(localURL: URL, remotePath: String, recursive: Bool) async throws {
        _ = try await execute([.upload(local: localURL.path, remote: remotePath, recursive: recursive)])
    }

    public func download(remotePath: String, localURL: URL, recursive: Bool) async throws {
        _ = try await execute([.download(remote: remotePath, local: localURL.path, recursive: recursive)])
    }

    public func rename(from: String, to: String) async throws { _ = try await execute([.rename(from: from, to: to)]) }
    public func createDirectory(path: String) async throws { _ = try await execute([.createDirectory(path)]) }
    public func changePermissions(path: String, mode: String) async throws {
        _ = try await execute([.changePermissions(mode: mode, path: path)])
    }
    public func changePermissions(paths: [String], mode: String) async throws {
        guard !paths.isEmpty else { return }
        _ = try await execute(paths.map { .changePermissions(mode: mode, path: $0) })
    }

    public func remove(path: String, recursive: Bool) async throws {
        if recursive {
            for entry in try await list(path: path) {
                try await remove(path: entry.path, recursive: entry.kind == .directory)
            }
            _ = try await execute([.removeDirectory(path)])
        } else {
            _ = try await execute([.removeFile(path)])
        }
    }

    nonisolated public func cancelCurrentOperation() async { processController.terminate() }

    private func execute(_ commands: [SFTPCommand]) async throws -> String {
        let context = try invocationProvider()
        let invocation = context.invocation
        defer { context.cleanup() }
        let batch = try commands.map { try $0.batchLine() }.joined(separator: "\n") + "\nquit\n"
        let input = Pipe(); let process = Process()
        let needsCompleteOutput = commands.contains { command in
            switch command {
            case .printWorkingDirectory, .list:
                true
            default:
                false
            }
        }
        let stdout = BoundedPipeCapture(
            mode: needsCompleteOutput
                ? .complete(maximumBytes: Self.maximumMetadataOutputBytes)
                : .tail(capacity: Self.diagnosticTailBytes),
            onLimitExceeded: { [processController] in
                processController.terminate()
            }
        )
        let stderr = BoundedPipeCapture(
            mode: .tail(capacity: Self.diagnosticTailBytes)
        )
        defer {
            stdout.cancel()
            stderr.cancel()
        }
        process.executableURL = URL(fileURLWithPath: invocation.executable)
        process.arguments = invocation.arguments
        var environment = ProcessInfo.processInfo.environment
        environment.merge(invocation.environment) { _, new in new }
        process.environment = environment
        process.standardInput = input
        process.standardOutput = stdout.pipe
        process.standardError = stderr.pipe
        processController.set(process)
        let termination = SFTPProcessTerminationObserver()
        process.terminationHandler = { _ in termination.markTerminated() }
        defer {
            process.terminationHandler = nil
            processController.set(nil)
            try? input.fileHandleForWriting.close()
        }
        try await withTaskCancellationHandler {
            guard !Task.isCancelled else { throw SFTPError.cancelled }
            do {
                try process.run()
                stdout.closeParentWriter()
                stderr.closeParentWriter()
            }
            catch { throw SFTPError.processLaunch(error.localizedDescription) }
            do {
                try input.fileHandleForWriting.write(contentsOf: Data(batch.utf8))
                try input.fileHandleForWriting.close()
            } catch {
                processController.terminate()
                await termination.wait()
                throw SFTPError.commandFailed(error.localizedDescription)
            }
            if Task.isCancelled { processController.terminate() }
            await termination.wait()
        } onCancel: {
            processController.terminate()
        }
        let capturedOutput = stdout.finish()
        let capturedError = stderr.finish()
        let stdoutText = String(decoding: capturedOutput.data, as: UTF8.self)
        let stderrText = String(decoding: capturedError.data, as: UTF8.self)
        guard !Task.isCancelled else { throw SFTPError.cancelled }
        guard !capturedOutput.exceededLimit else {
            throw SFTPError.commandFailed(
                String(localized: "The SFTP response exceeded the 16777216-byte safety limit.")
            )
        }
        let interactiveError = !invocation.arguments.contains("-b")
            && !Self.sanitizedError(stderrText).isEmpty
        guard process.terminationStatus == 0, !interactiveError else {
            throw SFTPError.commandFailed(
                Self.sanitizedError(stderrText.isEmpty ? stdoutText : stderrText)
            )
        }
        return stdoutText
    }

    private static func sanitizedError(_ value: String) -> String {
        SFTPDiagnostics.sanitize(value)
    }
}

private final class SFTPProcessController: @unchecked Sendable {
    private let lock = NSLock()
    private var process: Process?
    func set(_ value: Process?) { lock.lock(); process = value; lock.unlock() }
    func terminate() {
        lock.lock(); let value = process; lock.unlock()
        if value?.isRunning == true { value?.terminate() }
    }
}

private final class SFTPProcessTerminationObserver: @unchecked Sendable {
    private let lock = NSLock()
    private var terminated = false
    private var waiter: CheckedContinuation<Void, Never>?

    func markTerminated() {
        lock.lock()
        terminated = true
        let continuation = waiter
        waiter = nil
        lock.unlock()
        continuation?.resume()
    }

    func wait() async {
        await withCheckedContinuation { continuation in
            lock.lock()
            if terminated {
                lock.unlock()
                continuation.resume()
            } else {
                waiter = continuation
                lock.unlock()
            }
        }
    }
}

public enum SFTPListingParser {
    public static func parse(_ output: String, requestedPath: String) throws -> [RemoteFileEntry] {
        var entries: [RemoteFileEntry] = []
        for line in output.split(separator: "\n", omittingEmptySubsequences: true).map(String.init) {
            let permissionToken = line.prefix { !$0.isWhitespace }
            guard permissionToken.count == 10, let first = permissionToken.first, "-dlbcps".contains(first) else { continue }
            let fields = line.split(maxSplits: 8, omittingEmptySubsequences: true, whereSeparator: { $0.isWhitespace })
            guard fields.count == 9, let size = Int64(fields[4]) else { throw SFTPError.malformedListing(line) }
            let permissions = String(fields[0]); let listedPath = String(fields[8])
            // `ls -l` renders symbolic links as "name -> target". The target is
            // metadata, not part of the entry path, and must never be used by a
            // later rename/download/delete command.
            let pathField = permissions.first == "l"
                ? listedPath.components(separatedBy: " -> ").first ?? listedPath
                : listedPath
            // URL(fileURLWithPath:) standardizes `.` and `..` to `/`, which
            // accidentally exposed both pseudo entries as real folders.
            let name = (pathField as NSString).lastPathComponent
            guard name != ".", name != ".." else { continue }
            let kind: RemoteFileKind = switch permissions.first {
            case "d": .directory; case "-": .file; case "l": .symbolicLink; default: .other
            }
            let path = pathField.hasPrefix("/") ? pathField : SFTPPathQuoting.join(directory: requestedPath, name: name)
            entries.append(.init(name: name, path: path, kind: kind, size: size, permissions: permissions,
                                 owner: String(fields[2]), group: String(fields[3]),
                                 modifiedDescription: "\(fields[5]) \(fields[6]) \(fields[7])"))
        }
        return entries.sorted {
            if $0.kind == .directory && $1.kind != .directory { return true }
            if $0.kind != .directory && $1.kind == .directory { return false }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }
}

/// Formats SFTP v3 POSIX mode bits and longname metadata into the same display
/// representation produced by `SFTPListingParser`.
public enum SFTPModeFormatter {
    public struct LongnameMetadata: Equatable, Sendable {
        public var permissions: String?
        public var owner: String
        public var group: String
        public var modifiedDescription: String
    }

    public static func kind(from mode: UInt32?, longname: String) -> RemoteFileKind {
        if let mode {
            let fileType = mode & 0o170000
            switch fileType {
            case 0o040000: return .directory
            case 0o100000: return .file
            case 0o120000: return .symbolicLink
            case 0: break
            default: return .other
            }
        }
        if let prefix = longname.first {
            switch prefix {
            case "d": return .directory
            case "-": return .file
            case "l": return .symbolicLink
            case "b", "c", "p", "s": return .other
            default: break
            }
        }
        return .other
    }

    public static func permissionsString(from mode: UInt32?, longname: String, kind: RemoteFileKind) -> String {
        if let parsed = parseLongname(longname).permissions {
            return parsed
        }
        let typeCharacter: Character = switch mode.map({ $0 & 0o170000 }) {
        case 0o040000: "d"
        case 0o100000: "-"
        case 0o120000: "l"
        case 0o060000: "b"
        case 0o020000: "c"
        case 0o010000: "p"
        case 0o140000: "s"
        default:
            switch kind {
            case .directory: "d"
            case .file: "-"
            case .symbolicLink: "l"
            case .other: "?"
            }
        }
        guard let mode else { return "\(typeCharacter)---------" }
        var chars: [Character] = [typeCharacter]
        chars.append((mode & 0o0400) != 0 ? "r" : "-")
        chars.append((mode & 0o0200) != 0 ? "w" : "-")
        if (mode & 0o4000) != 0 {
            chars.append((mode & 0o0100) != 0 ? "s" : "S")
        } else {
            chars.append((mode & 0o0100) != 0 ? "x" : "-")
        }
        chars.append((mode & 0o0040) != 0 ? "r" : "-")
        chars.append((mode & 0o0020) != 0 ? "w" : "-")
        if (mode & 0o2000) != 0 {
            chars.append((mode & 0o0010) != 0 ? "s" : "S")
        } else {
            chars.append((mode & 0o0010) != 0 ? "x" : "-")
        }
        chars.append((mode & 0o0004) != 0 ? "r" : "-")
        chars.append((mode & 0o0002) != 0 ? "w" : "-")
        if (mode & 0o1000) != 0 {
            chars.append((mode & 0o0001) != 0 ? "t" : "T")
        } else {
            chars.append((mode & 0o0001) != 0 ? "x" : "-")
        }
        return String(chars)
    }

    public static func parseLongname(_ longname: String) -> LongnameMetadata {
        let fields = longname.split(maxSplits: 8, omittingEmptySubsequences: true, whereSeparator: \.isWhitespace)
        guard fields.count >= 8 else {
            return LongnameMetadata(permissions: nil, owner: "", group: "", modifiedDescription: "")
        }
        let permissionToken = String(fields[0])
        let validPermissions = permissionToken.count == 10
            && permissionToken.first.map({ "-dlbcps".contains($0) }) == true
            ? permissionToken
            : nil
        return LongnameMetadata(
            permissions: validPermissions,
            owner: String(fields[2]),
            group: String(fields[3]),
            modifiedDescription: "\(fields[5]) \(fields[6]) \(fields[7])"
        )
    }

    public static func formatModifiedDate(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "MMM dd HH:mm"
        return formatter.string(from: date)
    }
}

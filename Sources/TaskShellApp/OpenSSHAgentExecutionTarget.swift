import Foundation
import TaskShellCore

struct OpenSSHAgentExecutionTarget: AgentExecutionTarget, Sendable {
    let kind = AgentExecutionTargetKind.ssh

    private let runner: any RemoteAgentCommandRunning
    private let sftpFactory: @Sendable () throws -> any SFTPClient

    init(
        host: HostProfile,
        jumpHosts: [HostProfile],
        credentialProvider: (any SSHCredentialProviding)? = nil,
        hostKeyApprovalHandler: (any HostKeyApprovalHandling)? = nil
    ) {
        runner = OpenSSHRemoteCommandRunner(
            host: host,
            jumpHosts: jumpHosts,
            credentialProvider: credentialProvider,
            hostKeyApprovalHandler: hostKeyApprovalHandler
        )
        sftpFactory = {
            try Self.makeSFTPClient(
                host: host,
                jumpHosts: jumpHosts,
                credentialProvider: credentialProvider,
                hostKeyApprovalHandler: hostKeyApprovalHandler
            )
        }
    }

    init(
        runner: any RemoteAgentCommandRunning,
        sftpFactory: @escaping @Sendable () throws -> any SFTPClient
    ) {
        self.runner = runner
        self.sftpFactory = sftpFactory
    }

    func canonicalPath(
        _ path: String,
        relativeTo workingDirectory: String,
        allowMissingLeaf: Bool
    ) async throws -> String {
        let script = """
        set -eu
        p=$1
        cwd=$2
        missing=$3
        case "$p" in
          "~") p=$HOME ;;
          "~/"*) p=$HOME/${p#~/} ;;
          /*) ;;
          *) p=$cwd/$p ;;
        esac
        if command -v python3 >/dev/null 2>&1; then
          exec python3 -c 'import os,sys
        p=os.path.realpath(sys.argv[1])
        if sys.argv[2] != "1" and not os.path.exists(p):
            raise SystemExit(44)
        if sys.argv[2] == "1" and not os.path.isdir(os.path.dirname(p)):
            raise SystemExit(44)
        print(p, end="")' "$p" "$missing"
        fi
        if command -v realpath >/dev/null 2>&1; then
          if [ "$missing" = 1 ]; then
            resolved=$(realpath -m -- "$p" 2>/dev/null) || exit 44
            [ -d "$(dirname "$resolved")" ] || exit 44
            printf '%s' "$resolved"
            exit 0
          else
            exec realpath -- "$p"
          fi
        fi
        if [ -L "$p" ]; then
          echo 'cannot safely resolve a symbolic link without realpath or python3' >&2
          exit 45
        fi
        if [ "$missing" != 1 ] && [ ! -e "$p" ]; then exit 44; fi
        d=$(dirname "$p")
        b=$(basename "$p")
        d=$(cd -P -- "$d" 2>/dev/null && pwd -P) || exit 44
        printf '%s/%s' "$d" "$b"
        """
        let result = try await runner.run(
            .init(
                executable: "/bin/sh",
                arguments: [
                    "-c", script, "sunshell-canonical",
                    path, workingDirectory, allowMissingLeaf ? "1" : "0"
                ]
            ),
            workingDirectory: nil
        )
        guard result.status == 0, result.stdout.hasPrefix("/") else {
            if result.status == 44 {
                throw NativeAgentError.pathNotFound(path)
            }
            throw RemoteAgentRuntimeError.remoteCommandFailed(
                status: result.status,
                message: String(result.stderr.prefix(2_048))
            )
        }
        return result.stdout
    }

    func readFile(at path: String, maximumBytes: Int) async throws -> Data {
        let sizeResult = try await runner.run(
            .init(
                executable: "/bin/sh",
                arguments: [
                    "-c",
                    "set -eu; [ -f \"$1\" ] || exit 44; wc -c < \"$1\"",
                    "sunshell-read-size",
                    path
                ]
            ),
            workingDirectory: nil
        )
        guard sizeResult.status == 0,
              let remoteSize = Int(
                sizeResult.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
              ),
              remoteSize >= 0 else {
            if sizeResult.status == 44 {
                throw NativeAgentError.pathNotFound(path)
            }
            throw RemoteAgentRuntimeError.remoteCommandFailed(
                status: sizeResult.status,
                message: String(sizeResult.stderr.prefix(2_048))
            )
        }
        guard remoteSize <= maximumBytes else {
            throw NativeAgentError.fileTooLarge(limit: maximumBytes)
        }
        let directory = try privateTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let local = directory.appending(path: "download")
        let client = try sftpFactory()
        try await withTaskCancellationHandler {
            try await client.download(
                remotePath: path,
                localURL: local,
                recursive: false
            )
        } onCancel: {
            Task { await client.cancelCurrentOperation() }
        }
        let attributes = try FileManager.default.attributesOfItem(atPath: local.path)
        if let size = attributes[.size] as? NSNumber, size.intValue > maximumBytes {
            throw NativeAgentError.fileTooLarge(limit: maximumBytes)
        }
        let data = try Data(contentsOf: local, options: [.mappedIfSafe])
        guard data.count <= maximumBytes else {
            throw NativeAgentError.fileTooLarge(limit: maximumBytes)
        }
        return data
    }

    func listDirectory(
        at path: String,
        maximumEntries: Int
    ) async throws -> [AgentDirectoryEntry] {
        let client = try sftpFactory()
        let entries = try await withTaskCancellationHandler {
            try await client.list(path: path)
        } onCancel: {
            Task { await client.cancelCurrentOperation() }
        }
        guard entries.count <= maximumEntries else {
            throw NativeAgentError.tooManyResults(limit: maximumEntries)
        }
        return entries.sorted {
            $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }.map {
            .init(
                name: $0.name,
                path: $0.path,
                isDirectory: $0.kind == .directory,
                isSymbolicLink: $0.kind == .symbolicLink,
                size: $0.size
            )
        }
    }

    func search(
        pattern: String,
        path: String,
        glob: String?,
        maximumResults: Int
    ) async throws -> [AgentSearchMatch] {
        let script = """
        set -eu
        pattern=$1
        path=$2
        glob=$3
        maximum=$4
        if command -v rg >/dev/null 2>&1; then
          if [ -n "$glob" ]; then
            exec rg --json --no-messages --glob "$glob" -m "$maximum" -- "$pattern" "$path"
          else
            exec rg --json --no-messages -m "$maximum" -- "$pattern" "$path"
          fi
        fi
        if [ -n "$glob" ]; then
          exec grep -r -n -E -m "$maximum" --include="$glob" -- "$pattern" "$path"
        else
          exec grep -r -n -E -m "$maximum" -- "$pattern" "$path"
        fi
        """
        let result = try await runner.run(
            .init(
                executable: "/bin/sh",
                arguments: [
                    "-c", script, "sunshell-search",
                    pattern, path, glob ?? "", String(maximumResults)
                ]
            ),
            workingDirectory: nil
        )
        guard result.status == 0 || result.status == 1 else {
            throw RemoteAgentRuntimeError.remoteCommandFailed(
                status: result.status,
                message: String(result.stderr.prefix(2_048))
            )
        }
        if result.stdout.isEmpty { return [] }
        if result.stdout.contains("\"type\":\"") {
            return parseRipgrepJSON(result.stdout, maximumResults: maximumResults)
        }
        return parseGrep(result.stdout, maximumResults: maximumResults)
    }

    func writeFileAtomically(
        at path: String,
        data: Data,
        expectedSHA256: String?
    ) async throws {
        let directory = try privateTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let local = directory.appending(path: "upload")
        guard FileManager.default.createFile(
            atPath: local.path,
            contents: data,
            attributes: [.posixPermissions: 0o600]
        ) else {
            throw CocoaError(.fileWriteUnknown)
        }
        let remoteTemporary = URL(fileURLWithPath: path)
            .deletingLastPathComponent()
            .appending(path: ".sunshell-agent-\(UUID().uuidString).tmp").path
        let client = try sftpFactory()
        do {
            try await withTaskCancellationHandler {
                try await client.upload(
                    localURL: local,
                    remotePath: remoteTemporary,
                    recursive: false
                )
            } onCancel: {
                Task { await client.cancelCurrentOperation() }
            }
            try Task.checkCancellation()
            let script = """
            set -eu
            target=$1
            temporary=$2
            expected=$3
            cleanup() { rm -f -- "$temporary"; }
            trap cleanup EXIT HUP INT TERM
            if [ "$expected" = "-" ]; then
              [ ! -e "$target" ] || exit 73
              mode=600
            else
              [ -f "$target" ] || exit 73
              if command -v sha256sum >/dev/null 2>&1; then
                actual=$(sha256sum -- "$target" | awk '{print $1}')
              elif command -v shasum >/dev/null 2>&1; then
                actual=$(shasum -a 256 -- "$target" | awk '{print $1}')
              else
                echo 'sha256sum or shasum is required for safe overwrite' >&2
                exit 74
              fi
              [ "$actual" = "$expected" ] || exit 73
              mode=$(stat -c '%a' -- "$target" 2>/dev/null || stat -f '%Lp' "$target")
            fi
            chmod "$mode" "$temporary"
            mv -f -- "$temporary" "$target"
            trap - EXIT HUP INT TERM
            """
            let result = try await runner.run(
                .init(
                    executable: "/bin/sh",
                    arguments: [
                        "-c", script, "sunshell-write",
                        path, remoteTemporary, expectedSHA256 ?? "-"
                    ]
                ),
                workingDirectory: nil
            )
            guard result.status == 0 else {
                if result.status == 73 {
                    throw NativeAgentError.digestConflict(path)
                }
                throw RemoteAgentRuntimeError.remoteCommandFailed(
                    status: result.status,
                    message: String(result.stderr.prefix(2_048))
                )
            }
        } catch {
            try? await client.remove(path: remoteTemporary, recursive: false)
            throw error
        }
    }

    func runShell(
        command: String,
        workingDirectory: String,
        timeoutSeconds: Int,
        maximumOutputBytes: Int
    ) async throws -> AgentShellResult {
        enum RaceResult: Sendable {
            case command(RemoteAgentCommandResult)
            case timeout
        }
        let value = try await withThrowingTaskGroup(
            of: RaceResult.self,
            returning: RaceResult.self
        ) { group in
            group.addTask {
                .command(
                    try await runner.run(
                        .init(
                            executable: "/bin/sh",
                            arguments: ["-lc", command]
                        ),
                        workingDirectory: workingDirectory
                    )
                )
            }
            group.addTask {
                try await Task.sleep(for: .seconds(timeoutSeconds))
                return .timeout
            }
            guard let first = try await group.next() else {
                throw NativeAgentError.cancelled
            }
            group.cancelAll()
            return first
        }
        switch value {
        case .timeout:
            return .init(
                exitCode: nil,
                stdout: "",
                stderr: "",
                timedOut: true
            )
        case .command(let result):
            let stdoutData = Data(result.stdout.utf8)
            let stderrData = Data(result.stderr.utf8)
            let total = stdoutData.count + stderrData.count
            let stdoutCount = min(stdoutData.count, maximumOutputBytes)
            let remaining = max(0, maximumOutputBytes - stdoutCount)
            let stderrCount = min(stderrData.count, remaining)
            return .init(
                exitCode: result.status,
                stdout: String(decoding: stdoutData.prefix(stdoutCount), as: UTF8.self),
                stderr: String(decoding: stderrData.prefix(stderrCount), as: UTF8.self),
                outputTruncated: total > maximumOutputBytes
            )
        }
    }

    func loadProjectContext(
        configuration: AgentLaunchConfiguration,
        contextWindowTokens: Int
    ) async -> AgentProjectContextSnapshot {
        let cwd: String
        do {
            cwd = try await canonicalPath(
                configuration.workingDirectory,
                relativeTo: ".",
                allowMissingLeaf: false
            )
        } catch {
            return .init(
                workingDirectory: configuration.workingDirectory,
                sources: [],
                omittedPaths: [configuration.workingDirectory]
            )
        }
        let git = try? await runner.run(
            .init(
                executable: "/usr/bin/env",
                arguments: ["git", "-C", cwd, "rev-parse", "--show-toplevel"]
            ),
            workingDirectory: nil
        )
        let root = git.flatMap { result -> String? in
            guard result.status == 0 else { return nil }
            return result.stdout
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .nilIfEmpty
        }
        let directories = Self.ancestorPaths(cwd: cwd, stopAt: root)
        var candidates: [
            (path: String, data: Data, originalByteCount: Int)
        ] = []
        var omitted: [String] = []
        for directory in directories {
            for name in ["AGENTS.md", "CLAUDE.md"] {
                let path = directory == "/" ? "/\(name)" : "\(directory)/\(name)"
                do {
                    let value = try await readProjectContextPrefix(at: path)
                    candidates.append(
                        (path, value.data, value.originalByteCount)
                    )
                } catch let error as NativeAgentError {
                    // A missing optional instruction file is not an omission.
                    if case .pathNotFound = error { continue }
                    omitted.append(path)
                } catch {
                    omitted.append(path)
                }
            }
        }
        let tokenBudget = max(0, contextWindowTokens / 4)
        let maximumBytes = AgentProjectContextLoader.maximumTotalBytes
        let byteBudget = tokenBudget >= maximumBytes / 4
            ? maximumBytes
            : tokenBudget * 4
        var remainingBytes = byteBudget
        var remainingTokens = tokenBudget
        var selected: [String: AgentProjectContextSource] = [:]
        for candidate in candidates.reversed() {
            var data = Data(
                candidate.data.prefix(
                    min(
                        candidate.data.count,
                        AgentProjectContextLoader.maximumFileBytes,
                        remainingBytes
                    )
                )
            )
            var decoded = String(data: data, encoding: .utf8)
            // A byte prefix can end inside one UTF-8 scalar. Remove only the
            // incomplete suffix; invalid data elsewhere remains rejected.
            for _ in 0..<3 where decoded == nil && !data.isEmpty
                && (candidate.data.count > data.count
                    || candidate.originalByteCount > data.count) {
                data.removeLast()
                decoded = String(data: data, encoding: .utf8)
            }
            guard var text = decoded else {
                omitted.append(candidate.path)
                continue
            }
            if NativeAgentTokenEstimator.estimate(text) > remainingTokens {
                text = Self.prefix(text, tokenBudget: remainingTokens)
            }
            guard !text.isEmpty else {
                omitted.append(candidate.path)
                continue
            }
            selected[candidate.path] = .init(
                path: candidate.path,
                content: text,
                originalByteCount: candidate.originalByteCount,
                wasTruncated: text.utf8.count < candidate.originalByteCount
            )
            remainingBytes -= text.utf8.count
            remainingTokens -= NativeAgentTokenEstimator.estimate(text)
        }
        var seenOmitted: Set<String> = []
        let allOmitted = (
            candidates.map(\.path).filter { selected[$0] == nil } + omitted
        ).filter { seenOmitted.insert($0).inserted }
        return .init(
            workingDirectory: cwd,
            sources: candidates.compactMap { selected[$0.path] },
            omittedPaths: allOmitted
        )
    }

    private func readProjectContextPrefix(
        at path: String
    ) async throws -> (data: Data, originalByteCount: Int) {
        let script = """
        set -eu
        path=$1
        if command -v python3 >/dev/null 2>&1; then
          exec python3 -c 'import base64,sys
        import os,stat
        path=sys.argv[1]
        try:
            flags=os.O_RDONLY | getattr(os, "O_CLOEXEC", 0)
            if hasattr(os, "O_NOFOLLOW"):
                flags |= os.O_NOFOLLOW
            elif stat.S_ISLNK(os.lstat(path).st_mode):
                raise SystemExit(45)
            descriptor=os.open(path, flags)
        except FileNotFoundError:
            raise SystemExit(44)
        except OSError:
            raise SystemExit(45)
        try:
            value=os.fstat(descriptor)
            if not stat.S_ISREG(value.st_mode):
                raise SystemExit(45)
            print(value.st_size)
            with os.fdopen(os.dup(descriptor), "rb") as source:
                print(base64.b64encode(source.read(32768)).decode())
        finally:
            os.close(descriptor)' "$path"
        fi
        [ ! -L "$path" ] || exit 45
        [ -f "$path" ] || exit 44
        size=$(wc -c < "$path" | tr -d '[:space:]')
        printf '%s\\n' "$size"
        if command -v base64 >/dev/null 2>&1; then
          dd if="$path" bs=32768 count=1 2>/dev/null | base64
        else
          exit 74
        fi
        """
        let result = try await runner.run(
            .init(
                executable: "/bin/sh",
                arguments: ["-c", script, "sunshell-context", path]
            ),
            workingDirectory: nil
        )
        guard result.status == 0,
              let separator = result.stdout.firstIndex(of: "\n"),
              let size = Int(result.stdout[..<separator]),
              size >= 0,
              let data = Data(
                base64Encoded: String(result.stdout[result.stdout.index(after: separator)...]),
                options: [.ignoreUnknownCharacters]
              ) else {
            if result.status == 44 { throw NativeAgentError.pathNotFound(path) }
            throw RemoteAgentRuntimeError.remoteCommandFailed(
                status: result.status,
                message: String(result.stderr.prefix(2_048))
            )
        }
        return (data, size)
    }

    private func parseRipgrepJSON(
        _ output: String,
        maximumResults: Int
    ) -> [AgentSearchMatch] {
        var matches: [AgentSearchMatch] = []
        for line in output.split(whereSeparator: \.isNewline) {
            guard matches.count < maximumResults,
                  let data = String(line).data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  object["type"] as? String == "match",
                  let value = object["data"] as? [String: Any],
                  let path = (value["path"] as? [String: Any])?["text"] as? String,
                  let number = (value["line_number"] as? NSNumber)?.intValue,
                  let text = (value["lines"] as? [String: Any])?["text"] as? String else {
                continue
            }
            matches.append(
                .init(
                    path: path,
                    line: number,
                    text: text.trimmingCharacters(in: .newlines)
                )
            )
        }
        return matches
    }

    private func parseGrep(
        _ output: String,
        maximumResults: Int
    ) -> [AgentSearchMatch] {
        output.split(whereSeparator: \.isNewline).prefix(maximumResults).compactMap { line in
            let value = String(line)
            guard let first = value.firstIndex(of: ":"),
                  let second = value[value.index(after: first)...].firstIndex(of: ":"),
                  let number = Int(value[value.index(after: first)..<second]) else {
                return nil
            }
            return .init(
                path: String(value[..<first]),
                line: number,
                text: String(value[value.index(after: second)...])
            )
        }
    }

    private func privateTemporaryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appending(
            path: "sunshell-native-ssh-\(UUID().uuidString)",
            directoryHint: .isDirectory
        )
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        return directory
    }

    private static func ancestorPaths(cwd: String, stopAt root: String?) -> [String] {
        var result: [String] = []
        var current = cwd
        var seen: Set<String> = []
        while seen.insert(current).inserted {
            result.append(current)
            if current == root { break }
            let parent = URL(fileURLWithPath: current).deletingLastPathComponent().path
            if parent == current { break }
            current = parent
        }
        return result.reversed()
    }

    private static func prefix(_ value: String, tokenBudget: Int) -> String {
        guard tokenBudget > 0 else { return "" }
        var lower = 0
        var upper = value.count
        while lower < upper {
            let middle = (lower + upper + 1) / 2
            let end = value.index(value.startIndex, offsetBy: middle)
            let candidate = String(value[..<end])
            if NativeAgentTokenEstimator.estimate(candidate) <= tokenBudget {
                lower = middle
            } else {
                upper = middle - 1
            }
        }
        let end = value.index(value.startIndex, offsetBy: lower)
        return String(value[..<end])
    }

    private static func makeSFTPClient(
        host: HostProfile,
        jumpHosts: [HostProfile],
        credentialProvider: (any SSHCredentialProviding)?,
        hostKeyApprovalHandler: (any HostKeyApprovalHandling)?
    ) throws -> any SFTPClient {
        let base = try SFTPInvocation.make(
            profile: host,
            jumpHosts: jumpHosts,
            credentialPolicy: .automatic
        )
        guard OpenSSHArguments.requiresInteractiveCredential(
            profile: host,
            jumpHosts: jumpHosts
        ) else {
            return OpenSSHSFTPClient(invocation: base)
        }
        return OpenSSHSFTPClient {
            var invocation = base
            let broker: AskPassBroker
            if let credentialProvider, let hostKeyApprovalHandler {
                broker = AskPassBroker(
                    secretID: nil,
                    promptResponder: OpenSSHAskPassResponder(
                        target: host,
                        jumpHosts: jumpHosts,
                        credentialProvider: credentialProvider,
                        hostKeyApprovalHandler: hostKeyApprovalHandler
                    )
                )
            } else {
                broker = AskPassBroker(
                    secretID: host.authentication.secretID,
                    secretStore: credentialStore(
                        for: host.authentication.secretStorage
                    )
                )
            }
            let environment = try broker.start(
                timeout: TimeInterval(
                    max(90, (jumpHosts.count + 1) * (host.connectionTimeoutSeconds + 15))
                )
            )
            environment.prepareOpenSSH(arguments: &invocation.arguments)
            invocation.environment.merge(
                environment.variables(helperPath: askPassHelperPath())
            ) { _, new in new }
            return SFTPExecutionContext(invocation: invocation) { broker.cancel() }
        }
    }

    private static func askPassHelperPath() -> String {
        let bundled = Bundle.main.bundleURL
            .appending(path: "Contents/Helpers/SunShellAskPass").path
        if FileManager.default.isExecutableFile(atPath: bundled) { return bundled }
        return Bundle.main.executableURL?.deletingLastPathComponent()
            .appending(path: "SunShellAskPass").path ?? bundled
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

import Foundation
import Testing
@testable import TaskShellApp
import TaskShellCore

@Test func remoteProjectContextStopsAtTrimmedGitRootAndKeepsOriginalSize() async {
    let rootContent = Data(String(repeating: "root ", count: 8_000).utf8)
    let closeContent = Data("closest remote instructions".utf8)
    let runner = ProjectContextRemoteRunner(files: [
        "/repo/AGENTS.md": (rootContent, 40_000),
        "/repo/Sources/Feature/CLAUDE.md": (closeContent, closeContent.count)
    ])
    let target = OpenSSHAgentExecutionTarget(
        runner: runner,
        sftpFactory: {
            throw RemoteAgentRuntimeError.processNotRunning
        }
    )
    let snapshot = await target.loadProjectContext(
        configuration: .init(
            backend: .sunShellNative,
            workingDirectory: "/repo/Sources/Feature"
        ),
        contextWindowTokens: 128_000
    )

    #expect(snapshot.workingDirectory == "/repo/Sources/Feature")
    #expect(snapshot.sources.map(\.path) == [
        "/repo/AGENTS.md",
        "/repo/Sources/Feature/CLAUDE.md"
    ])
    #expect(snapshot.sources[0].originalByteCount == 40_000)
    #expect(snapshot.sources[0].wasTruncated)
    let requested = await runner.requestedContextPaths()
    #expect(Set(requested) == [
        "/repo/AGENTS.md",
        "/repo/CLAUDE.md",
        "/repo/Sources/AGENTS.md",
        "/repo/Sources/CLAUDE.md",
        "/repo/Sources/Feature/AGENTS.md",
        "/repo/Sources/Feature/CLAUDE.md"
    ])
}

@Test func remoteNativeShellTimeoutCancelsTheSSHCommand() async throws {
    let runner = CancellableRemoteRunner()
    let target = OpenSSHAgentExecutionTarget(
        runner: runner,
        sftpFactory: {
            throw RemoteAgentRuntimeError.processNotRunning
        }
    )
    let result = try await target.runShell(
        command: "sleep 60",
        workingDirectory: "/repo",
        timeoutSeconds: 1,
        maximumOutputBytes: 1_024
    )

    #expect(result.timedOut)
    #expect(await runner.cancellationCount() == 1)
}

@Test func remoteNativeWriteUploadsAdjacentTemporaryAndCommitsDigest() async throws {
    let runner = AtomicWriteRemoteRunner(status: 0)
    let sftp = RecordingSFTPClient()
    let target = OpenSSHAgentExecutionTarget(
        runner: runner,
        sftpFactory: { sftp }
    )
    let expected = String(repeating: "a", count: 64)
    let content = Data("replacement".utf8)

    try await target.writeFileAtomically(
        at: "/repo/file.txt",
        data: content,
        expectedSHA256: expected
    )

    let upload = try #require(await sftp.uploadValue())
    #expect(upload.data == content)
    #expect(upload.remotePath.hasPrefix("/repo/.sunshell-agent-"))
    #expect(upload.remotePath.hasSuffix(".tmp"))
    let arguments = try #require(await runner.lastArguments())
    #expect(Array(arguments.suffix(3)) == [
        "/repo/file.txt",
        upload.remotePath,
        expected
    ])
    #expect(await sftp.removedPaths().isEmpty)
}

@Test func remoteNativeWriteRemovesTemporaryAfterDigestConflict() async throws {
    let runner = AtomicWriteRemoteRunner(status: 73)
    let sftp = RecordingSFTPClient()
    let target = OpenSSHAgentExecutionTarget(
        runner: runner,
        sftpFactory: { sftp }
    )

    do {
        try await target.writeFileAtomically(
            at: "/repo/file.txt",
            data: Data("replacement".utf8),
            expectedSHA256: String(repeating: "b", count: 64)
        )
        Issue.record("Expected a remote digest conflict")
    } catch let error as NativeAgentError {
        #expect(error == .digestConflict("/repo/file.txt"))
    }

    let upload = try #require(await sftp.uploadValue())
    #expect(await sftp.removedPaths() == [upload.remotePath])
}

@Test func remoteNativeReadRejectsAnInvalidNegativeSize() async throws {
    let target = OpenSSHAgentExecutionTarget(
        runner: NegativeFileSizeRemoteRunner(),
        sftpFactory: {
            Issue.record("SFTP must not run after an invalid size response")
            throw RemoteAgentRuntimeError.processNotRunning
        }
    )

    do {
        _ = try await target.readFile(
            at: "/repo/file.txt",
            maximumBytes: 1_024
        )
        Issue.record("Expected the invalid remote size to fail")
    } catch let error as RemoteAgentRuntimeError {
        guard case .remoteCommandFailed(let status, _) = error else {
            Issue.record("Expected a remote command failure")
            return
        }
        #expect(status == 0)
    }
}

private actor ProjectContextRemoteRunner: RemoteAgentCommandRunning {
    private let files: [String: (data: Data, originalByteCount: Int)]
    private var requestedPaths: [String] = []

    init(files: [String: (Data, Int)]) {
        self.files = files
    }

    func run(
        _ command: RemoteAgentCommand,
        workingDirectory _: String?
    ) async throws -> RemoteAgentCommandResult {
        if command.executable == "/usr/bin/env" {
            return .init(status: 0, stdout: "/repo\n", stderr: "")
        }
        if command.arguments.contains("sunshell-canonical") {
            return .init(
                status: 0,
                stdout: "/repo/Sources/Feature",
                stderr: ""
            )
        }
        if command.arguments.contains("sunshell-context"),
           let path = command.arguments.last {
            requestedPaths.append(path)
            guard let value = files[path] else {
                return .init(status: 44, stdout: "", stderr: "")
            }
            return .init(
                status: 0,
                stdout: "\(value.originalByteCount)\n\(value.data.base64EncodedString())",
                stderr: ""
            )
        }
        return .init(status: 1, stdout: "", stderr: "unexpected command")
    }

    func requestedContextPaths() -> [String] {
        requestedPaths
    }
}

private actor AtomicWriteRemoteRunner: RemoteAgentCommandRunning {
    private let status: Int32
    private var arguments: [String]?

    init(status: Int32) {
        self.status = status
    }

    func run(
        _ command: RemoteAgentCommand,
        workingDirectory _: String?
    ) async throws -> RemoteAgentCommandResult {
        arguments = command.arguments
        return .init(status: status, stdout: "", stderr: "")
    }

    func lastArguments() -> [String]? {
        arguments
    }
}

private actor RecordingSFTPClient: SFTPClient {
    struct Upload: Sendable {
        var data: Data
        var remotePath: String
    }

    private var upload: Upload?
    private var removals: [String] = []

    func workingDirectory() async throws -> String { "/" }
    func list(path _: String) async throws -> [RemoteFileEntry] { [] }

    func upload(
        localURL: URL,
        remotePath: String,
        recursive _: Bool
    ) async throws {
        upload = .init(
            data: try Data(contentsOf: localURL),
            remotePath: remotePath
        )
    }

    func download(
        remotePath _: String,
        localURL _: URL,
        recursive _: Bool
    ) async throws {}

    func rename(from _: String, to _: String) async throws {}

    func remove(path: String, recursive _: Bool) async throws {
        removals.append(path)
    }

    func createDirectory(path _: String) async throws {}
    func changePermissions(path _: String, mode _: String) async throws {}
    func cancelCurrentOperation() async {}

    func uploadValue() -> Upload? {
        upload
    }

    func removedPaths() -> [String] {
        removals
    }
}

private actor CancellableRemoteRunner: RemoteAgentCommandRunning {
    private var cancellations = 0

    func run(
        _: RemoteAgentCommand,
        workingDirectory _: String?
    ) async throws -> RemoteAgentCommandResult {
        do {
            try await Task.sleep(for: .seconds(60))
            return .init(status: 0, stdout: "", stderr: "")
        } catch is CancellationError {
            cancellations += 1
            throw CancellationError()
        }
    }

    func cancellationCount() -> Int {
        cancellations
    }
}

private struct NegativeFileSizeRemoteRunner: RemoteAgentCommandRunning {
    func run(
        _: RemoteAgentCommand,
        workingDirectory _: String?
    ) async throws -> RemoteAgentCommandResult {
        .init(status: 0, stdout: "-1", stderr: "invalid size")
    }
}

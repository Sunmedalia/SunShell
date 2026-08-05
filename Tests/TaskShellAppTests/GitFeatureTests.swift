import Foundation
import Darwin
import Testing
@testable import TaskShellApp
import TaskShellCore

private actor GitMemoryStore: WorkspaceStoring {
    private var archive = WorkspaceArchive(workspaces: [])

    func load() throws -> WorkspaceArchive { archive }
    func save(_ archive: WorkspaceArchive) throws { self.archive = archive }
    func snapshot(_ archive: WorkspaceArchive) throws { self.archive = archive }
}

@MainActor
private final class TestGitCommandRunner: GitCommandRunning {
    struct Call: Equatable {
        var arguments: [String]
        var workingDirectory: String
    }

    private(set) var calls: [Call] = []
    private(set) var addStarted = false
    private(set) var addWasCancelled = false
    private(set) var addWorkingDirectories: [String] = []
    var blocksAdd = false

    func configureOpenSSHAskPass(
        credentialProvider: any SSHCredentialProviding,
        hostKeyApprovalHandler: any HostKeyApprovalHandling
    ) {}

    func executeGit(
        arguments: [String],
        in repository: GitRepository,
        input: Data?,
        timeout: TimeInterval,
        allowedExitCodes: Set<Int32>,
        outputPolicy: GitOutputPolicy
    ) async throws -> GitCommandOutput {
        calls.append(Call(arguments: arguments, workingDirectory: repository.root))
        if arguments.first == "add" {
            addStarted = true
            addWorkingDirectories.append(repository.root)
            if blocksAdd {
                do {
                    try await Task.sleep(for: .milliseconds(250))
                } catch {
                    addWasCancelled = true
                    throw CancellationError()
                }
            }
        }
        if arguments.contains("status") {
            return GitCommandOutput(status: 0, stdout: Self.statusData(), stderr: Data())
        }
        return GitCommandOutput(status: 0, stdout: Data(), stderr: Data())
    }

    func executeGit(
        arguments: [String],
        in context: GitTerminalContext,
        input: Data?,
        timeout: TimeInterval,
        allowedExitCodes: Set<Int32>,
        outputPolicy: GitOutputPolicy
    ) async throws -> GitCommandOutput {
        calls.append(Call(arguments: arguments, workingDirectory: context.directory))
        let value = """
        \(context.directory)
        \(context.directory)/.git
        \(context.directory)/.git

        """
        return GitCommandOutput(
            status: 0,
            stdout: Data(value.utf8),
            stderr: Data()
        )
    }

    func executeUtility(
        executable: String,
        arguments: [String],
        in repository: GitRepository,
        timeout: TimeInterval,
        outputPolicy: GitOutputPolicy
    ) async throws -> GitCommandOutput {
        calls.append(Call(arguments: [executable] + arguments, workingDirectory: repository.root))
        return GitCommandOutput(status: 0, stdout: Data(), stderr: Data())
    }

    func remoteMonitorSpecification(
        for repository: GitRepository
    ) throws -> RemoteProcessSpecification {
        throw GitRuntimeError.repositoryUnavailable
    }

    func resetCalls() {
        calls = []
    }

    private static func statusData() -> Data {
        var data = Data()
        for value in [
            "# branch.oid aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
            "# branch.head main"
        ] {
            data.append(Data(value.utf8))
            data.append(0)
        }
        return data
    }
}

@Test func gitStatusParserPreservesNULTerminatedPathsAndBranchMetadata() throws {
    var data = Data()
    func append(_ value: String) {
        data.append(Data(value.utf8))
        data.append(0)
    }

    append("# branch.oid 0123456789abcdef")
    append("# branch.head feature/parser")
    append("# branch.upstream origin/feature/parser")
    append("# branch.ab +3 -2")
    append("1 .M N... 100644 100644 100644 abcdef abcdef folder/a b\n雪.swift")
    append("? -leading name.txt")
    append("2 R. N... 100644 100644 100644 abcdef abcdef R100 renamed file.swift")
    append("old file.swift")
    append("u UU N... 100644 100644 100644 100644 a b c conflict.txt")

    let snapshot = try GitOutputParser.status(data)

    #expect(snapshot.branch.name == "feature/parser")
    #expect(snapshot.branch.upstream == "origin/feature/parser")
    #expect(snapshot.branch.ahead == 3)
    #expect(snapshot.branch.behind == 2)
    #expect(snapshot.files.contains { $0.path == "folder/a b\n雪.swift" })
    #expect(snapshot.untracked.map(\.path) == ["-leading name.txt"])
    #expect(snapshot.staged.contains {
        $0.path == "renamed file.swift" && $0.originalPath == "old file.swift"
    })
    #expect(snapshot.conflicts.map(\.path) == ["conflict.txt"])
}

@Test func gitDiffParserBuildsIndependentlyApplicableHunks() {
    let patch = """
    diff --git a/demo.txt b/demo.txt
    index 1111111..2222222 100644
    --- a/demo.txt
    +++ b/demo.txt
    @@ -1,3 +1,3 @@
     one
    -two
    +TWO
     three
    @@ -8,2 +8,3 @@
     eight
    +nine
     ten

    """

    let document = GitOutputParser.diff(patch)

    #expect(document.hunks.count == 2)
    #expect(document.hunks[0].patch.contains("--- a/demo.txt"))
    #expect(document.hunks[0].patch.contains("@@ -1,3 +1,3 @@"))
    #expect(!document.hunks[0].patch.contains("@@ -8,2 +8,3 @@"))
    #expect(document.lines.contains { $0.kind == .addition && $0.text == "+TWO" })
    #expect(document.lines.contains { $0.kind == .deletion && $0.text == "-two" })
}

@Test func gitDiffParserMarksBinaryAndLineLimitedDocuments() {
    let binary = GitOutputParser.diff(
        "diff --git a/image.png b/image.png\nBinary files a/image.png and b/image.png differ\n"
    )
    #expect(binary.isBinary)
    #expect(binary.hunks.isEmpty)

    let patch = (0..<30).map { "+line \($0)" }.joined(separator: "\n")
    let limited = GitOutputParser.diff(patch, maximumLineCount: 10)
    #expect(limited.isTruncated)
    #expect(limited.lines.count == 10)
}

@Test func renameDiffIncludesBothPathsAndDisablesUnsafeHunkOperations() {
    let file = GitFileStatus(
        path: "new name.swift",
        originalPath: "old name.swift",
        indexCode: "R",
        workTreeCode: ".",
        kind: .renamed,
        isUntracked: false,
        isConflicted: false
    )
    let selection = GitChangeSelection(file: file, area: .staged)
    let arguments = GitDiffCommandBuilder.arguments(for: selection)

    #expect(arguments.contains("--cached"))
    #expect(Array(arguments.suffix(2)) == ["old name.swift", "new name.swift"])

    let document = GitOutputParser.diff(
        """
        diff --git a/old name.swift b/new name.swift
        --- a/old name.swift
        +++ b/new name.swift
        @@ -1 +1 @@
        -old
        +new

        """,
        structurallySafeForHunks: false
    )
    #expect(document.hunks.isEmpty)
    #expect(!document.supportsHunkOperations)
}

@Test func incrementalUTF8DecoderPreservesSplitScalars() {
    let source = Data("ASCII 雪 😀 done".utf8)
    var decoder = GitIncrementalUTF8Decoder()
    var result = ""
    for byte in source {
        result += decoder.decode(Data([byte]))
    }
    result += decoder.finish()
    #expect(result == "ASCII 雪 😀 done")
}

@Test func parsedSnapshotRejectsAHeadChangeDuringBatchedRefresh() {
    let oldHead = String(repeating: "a", count: 40)
    let newHead = String(repeating: "b", count: 40)
    let request = GitSnapshotRequest(scopes: [.status, .history])
    let status = GitStatusSnapshot(
        branch: GitBranchSummary(
            oid: oldHead,
            name: "main",
            ahead: 0,
            behind: 0
        )
    )
    let stale = GitParsedSnapshot(
        status: status,
        commits: [
            GitCommit(
                hash: newHead,
                authorName: "SunShell Tests",
                authoredAt: nil,
                subject: "new head"
            )
        ]
    )
    let coherent = GitParsedSnapshot(
        status: status,
        commits: [
            GitCommit(
                hash: oldHead,
                authorName: "SunShell Tests",
                authoredAt: nil,
                subject: "old head"
            )
        ]
    )

    #expect(!stale.hasConsistentHead(for: request))
    #expect(coherent.hasConsistentHead(for: request))
}

@Test func gitFileEventsCoverWorktreePrivateAndCommonMetadata() {
    let repository = GitRepository(
        sessionID: UUID(),
        root: "/tmp/project",
        gitDirectory: "/tmp/project/.git/worktrees/linked",
        commonGitDirectory: "/tmp/project/.git",
        transport: .local
    )
    let worktreeScopes = GitFileSystemEventClassifier.scopes(
        for: [GitFileSystemEvent(path: "/tmp/project/Sources/App.swift", flags: 0)],
        repository: repository
    )
    #expect(worktreeScopes.contains(.status))
    #expect(worktreeScopes.contains(.selectedDiff))

    let privateIndexScopes = GitFileSystemEventClassifier.scopes(
        for: [
            GitFileSystemEvent(
                path: "/tmp/project/.git/worktrees/linked/index",
                flags: 0
            )
        ],
        repository: repository
    )
    #expect(privateIndexScopes.contains(.selectedDiff))

    let referenceScopes = GitFileSystemEventClassifier.scopes(
        for: [GitFileSystemEvent(path: "/tmp/project/.git/refs/heads/main", flags: 0)],
        repository: repository
    )
    #expect(referenceScopes.contains(.references))
    #expect(referenceScopes.contains(.history))

    let remoteScopes = GitFileSystemEventClassifier.scopes(
        for: [GitFileSystemEvent(path: "/tmp/project/.git/config", flags: 0)],
        repository: repository
    )
    #expect(remoteScopes.contains(.remotes))
}

@Test func gitWorkerHandlesLargeRepositoryBaselineOffActor() async throws {
    var statusData = Data()
    statusData.reserveCapacity(1_200_000)
    for header in [
        "# branch.oid aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
        "# branch.head main"
    ] {
        statusData.append(Data(header.utf8))
        statusData.append(0)
    }
    for index in 0..<10_000 {
        let record = "1 .M N... 100644 100644 100644 a b Sources/File\(index).swift"
        statusData.append(Data(record.utf8))
        statusData.append(0)
    }

    var referenceData = Data()
    referenceData.reserveCapacity(8_000_000)
    for index in 0..<50_000 {
        for value in [
            "refs/heads/perf-\(index)",
            "perf-\(index)",
            "aaaaaaaa",
            "",
            "",
            index == 0 ? "*" : " ",
            "Performance branch \(index)",
            index == 0 ? "/tmp/project" : ""
        ] {
            referenceData.append(Data(value.utf8))
            referenceData.append(0)
        }
    }
    let request = GitSnapshotRequest(scopes: [.status, .references])
    let worker = GitDataWorker()
    let parsed = try await worker.parse(
        GitRawSnapshot(
            status: GitCommandOutput(status: 0, stdout: statusData, stderr: Data()),
            references: GitCommandOutput(
                status: 0,
                stdout: referenceData,
                stderr: Data()
            )
        ),
        request: request
    )

    #expect(parsed.status?.files.count == 10_000)
    #expect(parsed.branches?.count == 50_000)
    let matchingFiles = await worker.filterFiles(
        parsed.status?.files ?? [],
        query: "File9999"
    )
    let matchingBranches = await worker.filterBranches(
        parsed.branches ?? [],
        query: "perf-49999"
    )
    #expect(matchingFiles.count == 1)
    #expect(matchingBranches.count == 1)
}

@Test func remoteGitMonitorRecordPreservesNULStatusPayload() throws {
    var status = Data()
    for value in [
        "# branch.oid abcdef",
        "# branch.head main",
        "? folder/a b\n雪.swift"
    ] {
        status.append(Data(value.utf8))
        status.append(0)
    }
    let line = "CHANGE abcdef \(status.count) \(status.base64EncodedString())"
    let record = try GitRemoteMonitorRecord.parse(line)
    guard case .changed(let fingerprint, let snapshot) = record else {
        Issue.record("Expected changed monitor record")
        return
    }
    #expect(fingerprint.status == "abcdef")
    #expect(fingerprint.references.isEmpty)
    #expect(fingerprint.remotes.isEmpty)
    #expect(snapshot.untracked.map(\.path) == ["folder/a b\n雪.swift"])
    #expect(
        try GitRemoteMonitorRecord.parse("SAME abcdef")
            == .unchanged(
                GitRemoteMonitorRecord.Fingerprint(
                    status: "abcdef",
                    references: "",
                    remotes: ""
                )
            )
    )

    let current = try GitRemoteMonitorRecord.parse(
        "CHANGE status refs remotes \(status.count) \(status.base64EncodedString())"
    )
    guard case .changed(let currentFingerprint, _) = current else {
        Issue.record("Expected current changed monitor record")
        return
    }
    #expect(currentFingerprint.references == "refs")
    #expect(currentFingerprint.remotes == "remotes")
}

@Test func gitLogAndBranchParsersKeepStructuredFields() {
    var logData = Data()
    for value in [
        "aaaaaaaaaaaaaaaa", "Ada", "2026-07-26T10:00:00+08:00", "Subject"
    ] {
        logData.append(Data(value.utf8))
        logData.append(0)
    }
    let commits = GitOutputParser.log(logData)
    #expect(commits.count == 1)
    #expect(commits[0].authorName == "Ada")
    #expect(commits[0].subject == "Subject")
    #expect(commits[0].authoredAt != nil)

    var branchData = Data()
    for value in [
        "refs/heads/main", "main", "aaaaaaaa", "origin/main",
        "[ahead 2, behind 1]", "*", "Latest subject", "/tmp/other-worktree"
    ] {
        branchData.append(Data(value.utf8))
        branchData.append(0)
    }
    let branches = GitOutputParser.branches(branchData)
    #expect(branches.count == 1)
    #expect(branches[0].isCurrent)
    #expect(branches[0].ahead == 2)
    #expect(branches[0].behind == 1)
    #expect(branches[0].worktreePath == "/tmp/other-worktree")
}

@Test func gitInspectorSelectionRoundTripsInWorkspaceArchive() throws {
    let workspace = Workspace(name: "Git", activeInspector: .git)
    let archive = WorkspaceArchive(workspaces: [workspace])
    let decoded = try JSONDecoder().decode(
        WorkspaceArchive.self,
        from: JSONEncoder().encode(archive)
    )

    #expect(decoded.workspaces.first?.activeInspector == .git)
}

@MainActor
@Test func remoteGitMonitorUsesOneNonTTYOpenSSHProcessAndQuotedWorkingDirectory() throws {
    let host = HostProfile(
        name: "remote",
        host: "example.com",
        username: "ops"
    )
    let repository = GitRepository(
        sessionID: UUID(),
        root: "/tmp/repo'; touch /tmp/should-not-run; '",
        gitDirectory: "/tmp/repo/.git",
        transport: .remote(host: host, jumpHosts: [])
    )
    let service = GitCommandService()

    let specification = try service.remoteMonitorSpecification(for: repository)
    let remoteCommand = try #require(specification.arguments.last)

    #expect(specification.executableURL.path == "/usr/bin/ssh")
    #expect(specification.arguments.contains("-T"))
    #expect(remoteCommand.contains("while :; do"))
    #expect(remoteCommand.contains("status --porcelain=v2 -z --branch"))
    #expect(remoteCommand.contains("for-each-ref"))
    #expect(remoteCommand.contains("remote >"))
    #expect(remoteCommand.contains("delay=10"))
    #expect(remoteCommand.contains("umask 077"))
    #expect(remoteCommand.contains("cd -- "))
    #expect(remoteCommand.contains("\\'"))
}

@MainActor
@Test func gitProcessRunnerEnforcesTimeoutAndOutputLimit() async throws {
    let root = FileManager.default.temporaryDirectory
    let repository = GitRepository(
        sessionID: UUID(),
        root: root.path,
        gitDirectory: root.path,
        transport: .local
    )
    let service = GitCommandService()

    do {
        _ = try await service.runUtility(
            executable: "/bin/sh",
            arguments: ["-c", "sleep 5"],
            in: repository,
            timeout: 0.1
        )
        Issue.record("Expected timeout")
    } catch let error as GitRuntimeError {
        #expect(error == .timedOut(seconds: 1))
    }

    do {
        _ = try await service.runUtility(
            executable: "/bin/sh",
            arguments: ["-c", "yes x | head -c 5000000"],
            in: repository
        )
        Issue.record("Expected bounded output failure")
    } catch let error as GitRuntimeError {
        #expect(error == .outputTooLarge(limit: GitCommandService.maximumOutputBytes))
    }
}

@MainActor
@Test func batchedSnapshotScriptFramesAndParsesEveryRequestedSection() async throws {
    let root = FileManager.default.temporaryDirectory
        .appending(path: "sunshell-git-snapshot-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    try runGit(["init", "--quiet"], at: root)
    try runGit(["config", "user.name", "SunShell Tests"], at: root)
    try runGit(["config", "user.email", "tests@example.com"], at: root)
    try Data("before\n".utf8).write(to: root.appending(path: "snapshot.txt"))
    try runGit(["add", "--", "snapshot.txt"], at: root)
    try runGit(["commit", "--quiet", "-m", "snapshot base"], at: root)
    try Data("after\n".utf8).write(to: root.appending(path: "snapshot.txt"))

    let repository = GitRepository(
        sessionID: UUID(),
        root: root.path,
        gitDirectory: root.appending(path: ".git").path,
        commonGitDirectory: root.appending(path: ".git").path,
        transport: .local
    )
    let selection = GitChangeSelection(
        file: GitFileStatus(
            path: "snapshot.txt",
            indexCode: ".",
            workTreeCode: "M",
            kind: .modified,
            isUntracked: false,
            isConflicted: false
        ),
        area: .workingTree
    )
    let request = GitSnapshotRequest(
        scopes: [.status, .references, .remotes, .history, .selectedDiff],
        selectedChange: selection
    )
    let service = GitCommandService()
    let output = try await service.runUtility(
        executable: "/bin/sh",
        arguments: [
            "-c", GitCommandService.snapshotScript, "sunshell-git-snapshot",
            "status,references,remotes,history,diff",
            "0",
            "working",
            selection.file.path,
            "",
            String(request.diffMaximumBytes)
        ],
        in: repository,
        timeout: 30,
        outputPolicy: .complete(
            maximumBytes: GitCommandService.maximumSnapshotOutputBytes
        )
    )
    let raw = try GitSnapshotEnvelope.parse(output.stdout)
    let parsed = try await GitDataWorker().parse(raw, request: request)

    #expect(parsed.status?.workingTree.map(\.path) == ["snapshot.txt"])
    #expect(
        parsed.branches?.contains {
            $0.shortName == "master" || $0.shortName == "main"
        } == true
    )
    #expect(parsed.commits?.first?.subject == "snapshot base")
    #expect(parsed.selectedDiff?.patch.contains("-before") == true)
    #expect(parsed.selectedDiff?.patch.contains("+after") == true)
}

@MainActor
@Test func streamedGitOutputEnforcesItsHardByteCap() async throws {
    let root = FileManager.default.temporaryDirectory
        .appending(path: "sunshell-git-stream-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    try runGit(["init", "--quiet"], at: root)
    try runGit(["config", "user.name", "SunShell Tests"], at: root)
    try runGit(["config", "user.email", "tests@example.com"], at: root)
    try Data(repeating: 0x61, count: 8_192).write(to: root.appending(path: "large.txt"))
    try runGit(["add", "--", "large.txt"], at: root)
    try runGit(["commit", "--quiet", "-m", "large"], at: root)
    let repository = GitRepository(
        sessionID: UUID(),
        root: root.path,
        gitDirectory: root.appending(path: ".git").path,
        commonGitDirectory: root.appending(path: ".git").path,
        transport: .local
    )
    let stream = try await GitCommandService().streamGit(
        arguments: ["--no-pager", "show", "HEAD:large.txt"],
        in: repository,
        timeout: 30,
        maximumOutputBytes: 1_024,
        allowedExitCodes: [0]
    )
    do {
        for try await _ in stream.chunks {}
        Issue.record("Expected the streaming output limit")
    } catch let error as GitRuntimeError {
        #expect(error == .outputTooLarge(limit: 1_024))
    }
}

@MainActor
@Test func gitManagerLoadsVisibleSectionsLazilyAndScopesFileRefresh() async throws {
    let runner = TestGitCommandRunner()
    let manager = GitManager(commands: runner)
    let context = GitTerminalContext(
        sessionID: UUID(),
        directory: "/tmp/lazy-git",
        transport: .local
    )

    manager.follow(context, panelVisible: false, applicationActive: true)
    for _ in 0..<100 where manager.repository == nil {
        try? await Task.sleep(for: .milliseconds(10))
    }
    #expect(runner.calls.count == 1)
    #expect(runner.calls.first?.arguments.first == "rev-parse")

    manager.setPanelVisible(true, applicationActive: true)
    for _ in 0..<100 where manager.isRefreshing || runner.calls.count < 3 {
        try? await Task.sleep(for: .milliseconds(10))
    }
    #expect(runner.calls.contains { $0.arguments.contains("status") })
    #expect(runner.calls.contains { $0.arguments.contains("remote") })
    #expect(!runner.calls.contains { $0.arguments.contains("log") })
    #expect(!runner.calls.contains { $0.arguments.contains("for-each-ref") })

    runner.resetCalls()
    let file = GitFileStatus(
        path: "demo.txt",
        indexCode: "?",
        workTreeCode: "?",
        kind: .untracked,
        isUntracked: true,
        isConflicted: false
    )
    await manager.stage(file)
    #expect(runner.calls.first?.arguments.first == "add")
    #expect(runner.calls.contains { $0.arguments.contains("status") })

    runner.resetCalls()
    manager.selectSection(.history)
    for _ in 0..<100 where manager.isRefreshing || runner.calls.isEmpty {
        try? await Task.sleep(for: .milliseconds(10))
    }
    #expect(runner.calls.count == 1)
    #expect(runner.calls.first?.arguments.contains("log") == true)
    manager.shutdown()
}

@MainActor
@Test func gitDirectoryPinCanResumeAndDraftSurvivesSameRepositoryDirectoryChanges() async throws {
    let root = FileManager.default.temporaryDirectory
        .appending(path: "sunshell-git-draft-\(UUID().uuidString)")
    let child = root.appending(path: "Sources", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: child, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    try runGit(["init", "--quiet"], at: root)

    let sessionID = UUID()
    let manager = GitManager()
    manager.setDirectoryOverride(root.path, for: sessionID)
    #expect(manager.isDirectoryPinned(for: sessionID))
    manager.resumeFollowingDirectory(for: sessionID)
    #expect(!manager.isDirectoryPinned(for: sessionID))

    manager.follow(
        GitTerminalContext(
            sessionID: sessionID,
            directory: root.path,
            transport: .local
        ),
        panelVisible: false,
        applicationActive: true
    )
    for _ in 0..<100 where manager.isDiscovering {
        try? await Task.sleep(for: .milliseconds(10))
    }
    #expect(canonicalPath(manager.repository?.root) == canonicalPath(root.path))
    manager.commitMessage = "draft for this repository"

    manager.follow(
        GitTerminalContext(
            sessionID: sessionID,
            directory: child.path,
            transport: .local
        ),
        panelVisible: false,
        applicationActive: true
    )
    for _ in 0..<100 where manager.isDiscovering {
        try? await Task.sleep(for: .milliseconds(10))
    }
    #expect(canonicalPath(manager.repository?.root) == canonicalPath(root.path))
    #expect(manager.commitMessage == "draft for this repository")
    manager.shutdown()
}

@MainActor
@Test func linkedWorktreeDiscoveryCapturesPrivateAndCommonGitDirectories() async throws {
    let container = FileManager.default.temporaryDirectory
        .appending(path: "sunshell-git-worktree-\(UUID().uuidString)")
    let main = container.appending(path: "main", directoryHint: .isDirectory)
    let linked = container.appending(path: "linked", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: main, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: container) }
    try runGit(["init", "--quiet"], at: main)
    try runGit(["config", "user.name", "SunShell Tests"], at: main)
    try runGit(["config", "user.email", "tests@example.com"], at: main)
    try runGit(["commit", "--quiet", "--allow-empty", "-m", "initial"], at: main)
    try runGit(["worktree", "add", "--quiet", "-b", "linked", linked.path], at: main)

    let manager = GitManager()
    manager.follow(
        GitTerminalContext(
            sessionID: UUID(),
            directory: linked.path,
            transport: .local
        ),
        panelVisible: false,
        applicationActive: true
    )
    for _ in 0..<100 where manager.isDiscovering {
        try? await Task.sleep(for: .milliseconds(10))
    }
    let repository = try #require(manager.repository)
    #expect(canonicalPath(repository.root) == canonicalPath(linked.path))
    #expect(repository.gitDirectory != repository.commonGitDirectory)
    #expect(repository.gitDirectory.contains("/.git/worktrees/"))
    #expect(
        canonicalPath(repository.commonGitDirectory)
            == canonicalPath(main.appending(path: ".git").path)
    )
    manager.shutdown()
}

@MainActor
@Test func queuedGitMutationsFinishAgainstTheirOriginalRepository() async throws {
    let runner = TestGitCommandRunner()
    runner.blocksAdd = true
    let manager = GitManager(commands: runner)
    let firstContext = GitTerminalContext(
        sessionID: UUID(),
        directory: "/tmp/repository-a",
        transport: .local
    )
    manager.follow(firstContext, panelVisible: false, applicationActive: true)
    for _ in 0..<100 where manager.repository == nil {
        try? await Task.sleep(for: .milliseconds(10))
    }
    let file = GitFileStatus(
        path: "queued.txt",
        indexCode: "?",
        workTreeCode: "?",
        kind: .untracked,
        isUntracked: true,
        isConflicted: false
    )

    let first = Task { await manager.stage(file) }
    for _ in 0..<100 where !runner.addStarted {
        try? await Task.sleep(for: .milliseconds(10))
    }
    let queued = Task { await manager.stage(file) }
    await Task.yield()

    manager.follow(
        GitTerminalContext(
            sessionID: UUID(),
            directory: "/tmp/repository-b",
            transport: .local
        ),
        panelVisible: false,
        applicationActive: true
    )
    await first.value
    await queued.value

    let addCalls = runner.calls.filter { $0.arguments.first == "add" }
    #expect(addCalls.count == 2)
    #expect(addCalls.allSatisfy { $0.workingDirectory == "/tmp/repository-a" })
    #expect(!runner.addWasCancelled)
    #expect(!manager.isMutating)
    manager.shutdown()
}

@MainActor
@Test func differentRepositoriesDoNotShareAMutationGate() async throws {
    let runner = TestGitCommandRunner()
    runner.blocksAdd = true
    let manager = GitManager(commands: runner)
    let firstDirectory = "/tmp/parallel-repository-a"
    let secondDirectory = "/tmp/parallel-repository-b"
    let firstContext = GitTerminalContext(
        sessionID: UUID(),
        directory: firstDirectory,
        transport: .local
    )
    manager.follow(firstContext, panelVisible: false, applicationActive: true)
    for _ in 0..<100 where manager.isDiscovering {
        try? await Task.sleep(for: .milliseconds(10))
    }
    let file = GitFileStatus(
        path: "parallel.txt",
        indexCode: "?",
        workTreeCode: "?",
        kind: .untracked,
        isUntracked: true,
        isConflicted: false
    )
    let first = Task { await manager.stage(file) }
    for _ in 0..<100 where runner.addWorkingDirectories.isEmpty {
        try? await Task.sleep(for: .milliseconds(5))
    }

    manager.follow(
        GitTerminalContext(
            sessionID: UUID(),
            directory: secondDirectory,
            transport: .local
        ),
        panelVisible: false,
        applicationActive: true
    )
    for _ in 0..<100 where manager.isDiscovering {
        try? await Task.sleep(for: .milliseconds(5))
    }
    let second = Task { await manager.stage(file) }
    for _ in 0..<30 where runner.addWorkingDirectories.count < 2 {
        try? await Task.sleep(for: .milliseconds(5))
    }

    #expect(
        Set(runner.addWorkingDirectories)
            == Set([firstDirectory, secondDirectory])
    )
    await first.value
    await second.value
    manager.shutdown()
}

@MainActor
@Test func localGitManagerDiscoversStagesUnstagesAndCommitsUnusualPath() async throws {
    let root = FileManager.default.temporaryDirectory
        .appending(path: "sunshell-git-\(UUID().uuidString)", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    try runGit(["init", "--quiet"], at: root)
    try runGit(["config", "user.name", "SunShell Tests"], at: root)
    try runGit(["config", "user.email", "tests@example.com"], at: root)
    let unusualName = "- spaced 雪\nname.txt"
    let originalLines = (1...24).map { "line \($0)" }
    try Data((originalLines.joined(separator: "\n") + "\n").utf8)
        .write(to: root.appending(path: unusualName))

    let manager = GitManager()
    let context = GitTerminalContext(
        sessionID: UUID(),
        directory: root.path,
        transport: .local
    )
    manager.follow(context, panelVisible: true, applicationActive: true)

    for _ in 0..<100 where manager.repository == nil || manager.isRefreshing {
        try? await Task.sleep(for: .milliseconds(25))
    }
    let untracked = try #require(manager.status.untracked.first {
        $0.path == unusualName
    })

    await manager.stage(untracked)
    #expect(manager.status.staged.contains { $0.path == unusualName })

    await manager.unstageAll()
    #expect(manager.status.untracked.contains { $0.path == unusualName })

    let stagedForFileTest = try #require(manager.status.untracked.first {
        $0.path == unusualName
    })
    await manager.stage(stagedForFileTest)
    let staged = try #require(manager.status.staged.first { $0.path == unusualName })
    await manager.unstage(staged)
    #expect(manager.status.untracked.contains { $0.path == unusualName })

    let restaged = try #require(manager.status.untracked.first { $0.path == unusualName })
    await manager.stage(restaged)
    manager.commitMessage = "test: preserve unusual path"
    await manager.commit()

    #expect(manager.status.files.isEmpty)
    #expect(manager.commits.first?.subject == "test: preserve unusual path")
    let baseBranchName = try #require(manager.status.branch.name)
    await manager.createBranch(named: "-unsafe-option")
    #expect(manager.status.branch.name == baseBranchName)
    #expect(manager.lastError != nil)
    await manager.createBranch(named: "feature/git-inspector")
    #expect(manager.status.branch.name == "feature/git-inspector")
    let baseBranch = try #require(manager.branches.first {
        $0.shortName == baseBranchName
    })
    await manager.switchBranch(baseBranch)
    let featureBranch = try #require(manager.branches.first {
        $0.shortName == "feature/git-inspector"
    })
    await manager.deleteBranch(featureBranch)
    #expect(!manager.branches.contains { $0.shortName == "feature/git-inspector" })

    manager.follow(context, panelVisible: true, applicationActive: true)
    var changedLines = originalLines
    changedLines[1] = "line 2 changed"
    changedLines[20] = "line 21 changed"
    try Data((changedLines.joined(separator: "\n") + "\n").utf8)
        .write(to: root.appending(path: unusualName))
    for _ in 0..<120 where manager.status.workingTree.isEmpty {
        try? await Task.sleep(for: .milliseconds(25))
    }
    #expect(manager.status.workingTree.contains { $0.path == unusualName })

    let working = try #require(manager.status.workingTree.first { $0.path == unusualName })
    manager.selectChange(GitChangeSelection(file: working, area: .workingTree))
    for _ in 0..<100 where manager.isLoadingDiff {
        try? await Task.sleep(for: .milliseconds(20))
    }
    #expect(manager.diff.hunks.count == 2)
    let firstHunk = try #require(manager.diff.hunks.first)
    await manager.stageHunk(firstHunk)
    #expect(manager.status.staged.contains { $0.path == unusualName })
    #expect(manager.status.workingTree.contains { $0.path == unusualName })

    let stagedAgain = try #require(manager.status.staged.first { $0.path == unusualName })
    manager.selectChange(GitChangeSelection(file: stagedAgain, area: .staged))
    for _ in 0..<100 where manager.isLoadingDiff {
        try? await Task.sleep(for: .milliseconds(20))
    }
    let stagedHunk = try #require(manager.diff.hunks.first)
    await manager.unstageHunk(stagedHunk)
    #expect(manager.status.staged.isEmpty)
    #expect(manager.status.workingTree.contains { $0.path == unusualName })

    try runGit(["add", "--", unusualName], at: root)
    try runGit(["commit", "--quiet", "-m", "external commit"], at: root)
    manager.selectSection(.history)
    for _ in 0..<140 where manager.commits.first?.subject != "external commit"
        || !manager.status.files.isEmpty {
        try? await Task.sleep(for: .milliseconds(25))
    }
    #expect(manager.status.files.isEmpty)
    #expect(manager.commits.first?.subject == "external commit")
    manager.shutdown()
}

@MainActor
@Test func stagedRenameDiffUsesTheOriginalAndDestinationPaths() async throws {
    let root = FileManager.default.temporaryDirectory
        .appending(path: "sunshell-git-rename-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    try runGit(["init", "--quiet"], at: root)
    try runGit(["config", "user.name", "SunShell Tests"], at: root)
    try runGit(["config", "user.email", "tests@example.com"], at: root)
    try Data("one\ntwo\n".utf8).write(to: root.appending(path: "old name.txt"))
    try runGit(["add", "--", "old name.txt"], at: root)
    try runGit(["commit", "--quiet", "-m", "initial"], at: root)
    try runGit(["mv", "--", "old name.txt", "new name.txt"], at: root)

    let manager = GitManager()
    manager.follow(
        GitTerminalContext(
            sessionID: UUID(),
            directory: root.path,
            transport: .local
        ),
        panelVisible: true,
        applicationActive: true
    )
    for _ in 0..<120 where !manager.status.staged.contains(where: {
        $0.path == "new name.txt"
    }) {
        try? await Task.sleep(for: .milliseconds(20))
    }
    let rename = try #require(manager.status.staged.first {
        $0.path == "new name.txt" && $0.originalPath == "old name.txt"
    })
    manager.selectChange(GitChangeSelection(file: rename, area: .staged))
    for _ in 0..<100 where manager.isLoadingDiff {
        try? await Task.sleep(for: .milliseconds(10))
    }

    #expect(manager.diff.patch.contains("rename from old name.txt"))
    #expect(manager.diff.patch.contains("rename to new name.txt"))
    #expect(!manager.diff.supportsHunkOperations)
    #expect(manager.diff.hunks.isEmpty)
    manager.shutdown()
}

@MainActor
@Test func enteringRepositoryAutoOpensGitOnceAndRespectsManualInspectorChoice() async throws {
    let root = FileManager.default.temporaryDirectory
        .appending(path: "sunshell-git-follow-\(UUID().uuidString)", directoryHint: .isDirectory)
    let secondRoot = FileManager.default.temporaryDirectory
        .appending(
            path: "sunshell-git-follow-\(UUID().uuidString)",
            directoryHint: .isDirectory
        )
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: secondRoot, withIntermediateDirectories: true)
    defer {
        try? FileManager.default.removeItem(at: root)
        try? FileManager.default.removeItem(at: secondRoot)
    }
    try runGit(["init", "--quiet"], at: root)
    try runGit(["init", "--quiet"], at: secondRoot)

    let session = TerminalSession(
        title: "repository",
        directoryIntent: root.path
    )
    let workspace = Workspace(
        name: "Git follow",
        paneTree: .terminal(session),
        activePaneID: session.id,
        activeInspector: .files
    )
    let defaults = UserDefaults(suiteName: "GitFeatureTests-\(UUID().uuidString)")
        ?? .standard
    let model = AppModel(
        terminalDefaults: defaults,
        store: GitMemoryStore()
    )
    model.archive = WorkspaceArchive(workspaces: [workspace])
    model.selectedWorkspaceID = workspace.id
    model.destination = .workspace(workspace.id)
    model.synchronizeGitContext()

    for _ in 0..<100 where model.selectedWorkspace?.activeInspector != .git {
        try? await Task.sleep(for: .milliseconds(25))
    }
    #expect(model.selectedWorkspace?.activeInspector == .git)

    model.selectInspector(.files)
    model.synchronizeGitContext()
    model.git.refresh()
    try? await Task.sleep(for: .milliseconds(150))
    #expect(model.selectedWorkspace?.activeInspector == .files)

    var movedWorkspace = try #require(model.selectedWorkspace)
    movedWorkspace.tabs[0].paneTree = movedWorkspace.tabs[0].paneTree.replacingSession(
        id: session.id
    ) { value in
        var copy = value
        copy.directoryIntent = secondRoot.path
        return copy
    }
    model.selectedWorkspace = movedWorkspace
    model.synchronizeGitContext()
    for _ in 0..<120 where model.selectedWorkspace?.activeInspector != .git
        || canonicalPath(model.git.repository?.root) != canonicalPath(secondRoot.path) {
        try? await Task.sleep(for: .milliseconds(20))
    }
    #expect(model.selectedWorkspace?.activeInspector == .git)
    #expect(canonicalPath(model.git.repository?.root) == canonicalPath(secondRoot.path))
    model.git.shutdown()
}

private func runGit(_ arguments: [String], at directory: URL) throws {
    let process = Process()
    let output = Pipe()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
    process.arguments = arguments
    process.currentDirectoryURL = directory
    process.standardOutput = output
    process.standardError = output
    try process.run()
    process.waitUntilExit()
    let message = String(
        decoding: output.fileHandleForReading.readDataToEndOfFile(),
        as: UTF8.self
    )
    guard process.terminationStatus == 0 else {
        throw GitRuntimeError.commandFailed(
            status: process.terminationStatus,
            message: message
        )
    }
}

private func canonicalPath(_ value: String?) -> String? {
    guard let value else { return nil }
    return value.withCString { pointer in
        guard let resolved = realpath(pointer, nil) else { return value }
        defer { free(resolved) }
        return String(cString: resolved)
    }
}

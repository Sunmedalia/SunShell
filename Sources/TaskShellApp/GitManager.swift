import Foundation
import Observation
import TaskShellCore

private actor GitMutationGate {
    private struct Waiter {
        var id: UUID
        var continuation: CheckedContinuation<Void, Error>
    }

    private var isLocked = false
    private var waiters: [Waiter] = []

    func acquire() async throws {
        try Task.checkCancellation()
        if !isLocked {
            isLocked = true
            return
        }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation {
                (continuation: CheckedContinuation<Void, Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                } else {
                    waiters.append(Waiter(id: id, continuation: continuation))
                }
            }
        } onCancel: {
            Task { await self.cancel(id) }
        }
    }

    func release() {
        if waiters.isEmpty {
            isLocked = false
        } else {
            waiters.removeFirst().continuation.resume()
        }
    }

    private func cancel(_ id: UUID) {
        if let index = waiters.firstIndex(where: { $0.id == id }) {
            waiters.remove(at: index).continuation.resume(throwing: CancellationError())
        }
    }
}

private struct GitRepositoryMemory {
    var status = GitStatusSnapshot()
    var commits: [GitCommit] = []
    var branches: [GitBranch] = []
    var remotes: [String] = []
    var commitMessage = ""
    var hasMoreHistory = true
    var lastError: String?
    var lastOperationMessage: String?
    var statusIsLoaded = false
    var referencesAreLoaded = false
    var remotesAreLoaded = false
    var historyIsLoaded = false
    var statusRevision: UInt64 = 0
}

@MainActor @Observable
final class GitManager {
    private(set) var context: GitTerminalContext?
    private(set) var repository: GitRepository?
    private(set) var status = GitStatusSnapshot()
    private(set) var commits: [GitCommit] = []
    private(set) var branches: [GitBranch] = []
    private(set) var remotes: [String] = []
    private(set) var selectedChange: GitChangeSelection?
    private(set) var diff = GitDiffDocument.empty
    private(set) var selectedCommitID: String?
    private(set) var commitDetail = ""
    private(set) var commitDetailIsTruncated = false
    private(set) var largeDiff = GitDiffDocument.empty
    private(set) var isDiscovering = false
    private(set) var isRefreshing = false
    private(set) var isLoadingDiff = false
    private(set) var isLoadingLargeDiff = false
    private(set) var isLoadingHistory = false
    private(set) var isMutating = false
    private(set) var hasMoreHistory = true
    private(set) var lastError: String?
    private(set) var lastOperationMessage: String?
    private(set) var section: GitInspectorSection = .changes
    private(set) var filteredStatus = GitStatusSnapshot()
    private(set) var filteredBranches = GitBranchCollection()
    var commitMessage = "" {
        didSet {
            guard !isRestoringRepositoryMemory, let repository else { return }
            repositoryMemories[repository.id, default: GitRepositoryMemory()]
                .commitMessage = commitMessage
            repositoryDrafts[repository.id] = commitMessage
        }
    }

    @ObservationIgnored var onRepositoryEntered: ((GitRepository) -> Void)?

    @ObservationIgnored private let commands: any GitCommandRunning
    @ObservationIgnored private let dataWorker = GitDataWorker()
    @ObservationIgnored private var discoveryTask: Task<Void, Never>?
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    @ObservationIgnored private var diffTask: Task<Void, Never>?
    @ObservationIgnored private var largeDiffTask: Task<Void, Never>?
    @ObservationIgnored private var historyTask: Task<Void, Never>?
    @ObservationIgnored private var commitDetailTask: Task<Void, Never>?
    @ObservationIgnored private var changeFilterTask: Task<Void, Never>?
    @ObservationIgnored private var branchFilterTask: Task<Void, Never>?
    @ObservationIgnored private var activeMutationTasks: [UUID: Task<Void, Error>] = [:]
    @ObservationIgnored private var operationMessageTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var mutationGates: [String: GitMutationGate] = [:]
    @ObservationIgnored private var mutationCounts: [String: Int] = [:]
    @ObservationIgnored private var repositoryMemories: [String: GitRepositoryMemory] = [:]
    @ObservationIgnored private var repositoryDrafts: [String: String] = [:]
    @ObservationIgnored private var repositoryMemoryOrder: [String] = []
    @ObservationIgnored private var watcher: GitFileSystemWatcher?
    @ObservationIgnored private var watcherRepositoryID: String?
    @ObservationIgnored private var localPollTask: Task<Void, Never>?
    @ObservationIgnored private var refreshDebounceTask: Task<Void, Never>?
    @ObservationIgnored private var remoteMonitor: RemoteAgentProcessSupervisor?
    @ObservationIgnored private var remoteMonitorTask: Task<Void, Never>?
    @ObservationIgnored private var remoteMonitorRepositoryID: String?
    @ObservationIgnored private var remoteMonitorFingerprint:
        GitRemoteMonitorRecord.Fingerprint?
    @ObservationIgnored private var pendingRefreshScopes: GitRefreshScope = []
    @ObservationIgnored private var pendingObservedRefreshScopes: GitRefreshScope = []
    @ObservationIgnored private var refreshLoopID = UUID()
    @ObservationIgnored private var statusIsLoaded = false
    @ObservationIgnored private var referencesAreLoaded = false
    @ObservationIgnored private var remotesAreLoaded = false
    @ObservationIgnored private var historyIsLoaded = false
    @ObservationIgnored private var statusRevision: UInt64 = 0
    @ObservationIgnored private var contextGeneration = UUID()
    @ObservationIgnored private var diffGeneration = UUID()
    @ObservationIgnored private var panelIsVisible = false
    @ObservationIgnored private var applicationIsActive = true
    @ObservationIgnored private var directoryOverrides: [UUID: String] = [:]
    @ObservationIgnored private var changeQuery = ""
    @ObservationIgnored private var branchQuery = ""
    @ObservationIgnored private var isRestoringRepositoryMemory = false
    @ObservationIgnored private var lifecycleGeneration = UUID()

    init(commands: any GitCommandRunning = GitCommandService()) {
        self.commands = commands
    }

    func configureOpenSSHAskPass(
        credentialProvider: any SSHCredentialProviding,
        hostKeyApprovalHandler: any HostKeyApprovalHandling
    ) {
        commands.configureOpenSSHAskPass(
            credentialProvider: credentialProvider,
            hostKeyApprovalHandler: hostKeyApprovalHandler
        )
    }

    func directoryOverride(for sessionID: UUID) -> String? {
        directoryOverrides[sessionID]
    }

    func isDirectoryPinned(for sessionID: UUID) -> Bool {
        directoryOverrides[sessionID] != nil
    }

    func setDirectoryOverride(_ path: String, for sessionID: UUID) {
        let value = path.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.isEmpty {
            directoryOverrides.removeValue(forKey: sessionID)
        } else {
            directoryOverrides[sessionID] = value
        }
    }

    func resumeFollowingDirectory(for sessionID: UUID) {
        directoryOverrides.removeValue(forKey: sessionID)
    }

    func filterChanges(matching query: String) {
        changeQuery = query
        scheduleChangeFilter()
    }

    func filterBranches(matching query: String) {
        branchQuery = query
        scheduleBranchFilter()
    }

    func follow(
        _ newContext: GitTerminalContext?,
        panelVisible: Bool,
        applicationActive: Bool
    ) {
        panelIsVisible = panelVisible
        applicationIsActive = applicationActive
        guard newContext != context else {
            updateMonitoring()
            ensureVisibleData()
            return
        }

        persistActiveRepositoryMemory()
        let previousRepositoryID = repository?.id
        let previousSessionID = repository?.sessionID
        context = newContext
        contextGeneration = UUID()
        diffGeneration = UUID()
        let generation = contextGeneration
        cancelTransientReads()
        refreshLoopID = UUID()
        pendingRefreshScopes = []
        pendingObservedRefreshScopes = []
        stopMonitoring()

        guard let newContext else {
            repository = nil
            clearActiveRepositoryState()
            isDiscovering = false
            return
        }

        isDiscovering = true
        discoveryTask = Task { [weak self] in
            guard let self else { return }
            do {
                let discovered = try await self.discoverRepository(in: newContext)
                guard !Task.isCancelled, self.contextGeneration == generation,
                      self.context == newContext else {
                    return
                }
                self.isDiscovering = false
                guard let discovered else {
                    self.repository = nil
                    self.clearActiveRepositoryState()
                    return
                }
                self.repository = discovered
                if previousRepositoryID != discovered.id {
                    self.changeQuery = ""
                    self.branchQuery = ""
                    self.restoreRepositoryMemory(for: discovered)
                    self.resetTransientSelection()
                } else {
                    self.isMutating = (self.mutationCounts[discovered.id] ?? 0) > 0
                    self.scheduleChangeFilter()
                    self.scheduleBranchFilter()
                }
                self.updateMonitoring()
                if previousRepositoryID != discovered.id
                    || previousSessionID != discovered.sessionID {
                    self.onRepositoryEntered?(discovered)
                }
                self.ensureVisibleData()
            } catch is CancellationError {
                return
            } catch {
                guard self.contextGeneration == generation else { return }
                self.isDiscovering = false
                self.repository = nil
                self.clearActiveRepositoryState()
                self.lastError = error.localizedDescription
            }
        }
    }

    func setPanelVisible(_ visible: Bool, applicationActive: Bool) {
        panelIsVisible = visible
        applicationIsActive = applicationActive
        updateMonitoring()
        ensureVisibleData()
    }

    func setApplicationActive(_ active: Bool) {
        applicationIsActive = active
        updateMonitoring()
    }

    func refresh() {
        requestRefresh(scopesForVisibleSection(forceStatus: true))
    }

    func selectSection(_ value: GitInspectorSection) {
        guard section != value else {
            ensureVisibleData()
            return
        }
        section = value
        ensureVisibleData()
    }

    func selectChange(_ selection: GitChangeSelection) {
        selectedChange = selection
        diffGeneration = UUID()
        let generation = diffGeneration
        diffTask?.cancel()
        largeDiffTask?.cancel()
        diff = .empty
        largeDiff = .empty
        isLoadingLargeDiff = false
        isLoadingDiff = true
        diffTask = Task { [weak self] in
            guard let self, let repository = self.repository else { return }
            let sourceRevision = self.statusRevision
            do {
                let document = try await self.loadDiff(
                    selection,
                    repository: repository,
                    maximumBytes: 2 * 1_024 * 1_024,
                    maximumLineCount: 5_000,
                    includeHunks: true,
                    sourceRevision: sourceRevision
                )
                guard !Task.isCancelled, self.diffGeneration == generation,
                      self.repository?.id == repository.id,
                      self.selectedChange == selection else {
                    return
                }
                self.diff = document
                self.isLoadingDiff = false
            } catch is CancellationError {
                return
            } catch {
                guard self.diffGeneration == generation else { return }
                self.diff = .empty
                self.isLoadingDiff = false
                self.lastError = error.localizedDescription
            }
        }
    }

    func loadLargeDiff() {
        guard let selection = selectedChange, let repository else {
            largeDiff = .empty
            return
        }
        let generation = diffGeneration
        largeDiffTask?.cancel()
        largeDiff = .empty
        isLoadingLargeDiff = true
        largeDiffTask = Task { [weak self] in
            guard let self else { return }
            let sourceRevision = self.statusRevision
            do {
                let document = try await self.loadDiff(
                    selection,
                    repository: repository,
                    maximumBytes: 16 * 1_024 * 1_024,
                    maximumLineCount: 50_000,
                    includeHunks: false,
                    sourceRevision: sourceRevision
                )
                guard !Task.isCancelled, self.diffGeneration == generation,
                      self.repository?.id == repository.id,
                      self.selectedChange == selection else {
                    return
                }
                self.largeDiff = document
                self.isLoadingLargeDiff = false
            } catch is CancellationError {
                return
            } catch {
                guard self.diffGeneration == generation else { return }
                self.largeDiff = .empty
                self.isLoadingLargeDiff = false
                self.lastError = error.localizedDescription
            }
        }
    }

    func cancelLargeDiff() {
        largeDiffTask?.cancel()
        largeDiffTask = nil
        largeDiff = .empty
        isLoadingLargeDiff = false
    }

    func streamSelectedDiff() async throws -> GitByteStream {
        guard let selection = selectedChange, let repository else {
            throw GitRuntimeError.repositoryUnavailable
        }
        return try await commands.streamGit(
            arguments: GitDiffCommandBuilder.arguments(for: selection),
            in: repository,
            timeout: 120,
            maximumOutputBytes: 64 * 1_024 * 1_024,
            allowedExitCodes: selection.file.isUntracked ? [0, 1] : [0]
        )
    }

    func selectCommit(_ commit: GitCommit) {
        selectedCommitID = commit.hash
        commitDetail = ""
        commitDetailIsTruncated = false
        let requestedHash = commit.hash
        let generation = contextGeneration
        commitDetailTask?.cancel()
        commitDetailTask = Task { [weak self] in
            guard let self, let repository = self.repository else { return }
            do {
                let output = try await self.commands.runGit(
                    arguments: [
                        "--no-optional-locks", "--no-pager", "show",
                        "--no-color", "--no-ext-diff", "--no-textconv",
                        "--find-renames",
                        "--stat", "--format=fuller", requestedHash
                    ],
                    in: repository,
                    input: nil,
                    timeout: 30,
                    allowedExitCodes: [0],
                    outputPolicy: .truncate(maximumBytes: 8 * 1_024 * 1_024)
                )
                guard self.contextGeneration == generation,
                      self.repository?.id == repository.id,
                      self.selectedCommitID == requestedHash else {
                    return
                }
                let bounded = await self.dataWorker.boundedText(
                    output.stdout,
                    maximumLineCount: 20_000
                )
                self.commitDetail = bounded.value
                self.commitDetailIsTruncated = output.wasTruncated || bounded.wasTruncated
            } catch is CancellationError {
                return
            } catch {
                guard self.contextGeneration == generation,
                      self.repository?.id == repository.id,
                      self.selectedCommitID == requestedHash else {
                    return
                }
                self.lastError = error.localizedDescription
            }
        }
    }

    func loadMoreHistory() {
        guard hasMoreHistory, !isLoadingHistory else { return }
        historyTask?.cancel()
        historyTask = Task { [weak self] in
            await self?.loadHistory(reset: false)
        }
    }

    func stage(_ file: GitFileStatus) async {
        await mutate(
            success: String(localized: "Staged \(file.path)"),
            refresh: [.status, .selectedDiff]
        ) { repository in
            let paths = [file.path, file.originalPath].compactMap { $0 }
            _ = try await self.commands.runGit(
                arguments: ["add", "--"] + paths,
                in: repository
            )
        }
    }

    func unstage(_ file: GitFileStatus) async {
        let unbornBranch = status.branch.oid == nil
        await mutate(
            success: String(localized: "Unstaged \(file.path)"),
            refresh: [.status, .selectedDiff]
        ) { repository in
            let paths = [file.path, file.originalPath].compactMap { $0 }
            let arguments = unbornBranch
                ? ["rm", "--cached", "--ignore-unmatch", "--"] + paths
                : ["restore", "--staged", "--"] + paths
            _ = try await self.commands.runGit(
                arguments: arguments,
                in: repository
            )
        }
    }

    func stageAll() async {
        await mutate(
            success: String(localized: "Staged all changes"),
            refresh: [.status, .selectedDiff]
        ) { repository in
            _ = try await self.commands.runGit(arguments: ["add", "--all"], in: repository)
        }
    }

    func unstageAll() async {
        let unbornBranch = status.branch.oid == nil
        await mutate(
            success: String(localized: "Unstaged all changes"),
            refresh: [.status, .selectedDiff]
        ) { repository in
            let arguments = unbornBranch
                ? ["rm", "--cached", "-r", "--ignore-unmatch", "--", "."]
                : ["reset", "--quiet"]
            _ = try await self.commands.runGit(
                arguments: arguments,
                in: repository
            )
        }
    }

    func stageHunk(_ hunk: GitDiffHunk) async {
        guard selectedChange?.area == .workingTree,
              diff.supportsHunkOperations,
              hunk.sourceRevision == statusRevision,
              diff.hunks.contains(hunk) else {
            rejectStaleHunk()
            return
        }
        await applyHunk(hunk, cached: true, reverse: false)
    }

    func unstageHunk(_ hunk: GitDiffHunk) async {
        guard selectedChange?.area == .staged,
              diff.supportsHunkOperations,
              hunk.sourceRevision == statusRevision,
              diff.hunks.contains(hunk) else {
            rejectStaleHunk()
            return
        }
        await applyHunk(hunk, cached: true, reverse: true)
    }

    func discardWorkingChanges(_ file: GitFileStatus) async {
        await mutate(
            success: String(localized: "Discarded changes in \(file.path)"),
            refresh: [.status, .selectedDiff]
        ) { repository in
            _ = try await self.commands.runGit(
                arguments: ["restore", "--worktree", "--", file.path],
                in: repository
            )
        }
    }

    func deleteUntrackedFile(_ file: GitFileStatus) async {
        guard file.isUntracked else { return }
        await mutate(
            success: String(localized: "Deleted \(file.path)"),
            refresh: [.status, .selectedDiff]
        ) { repository in
            _ = try await self.commands.runUtility(
                executable: "/bin/rm",
                arguments: ["-f", "--", file.path],
                in: repository
            )
        }
    }

    func commit() async {
        let message = commitMessage.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !message.isEmpty else {
            lastError = String(localized: "Enter a commit message first.")
            return
        }
        let success = String(localized: "Commit created")
        let repositoryID = repository?.id
        let succeeded = await mutate(
            success: success,
            refresh: [.status, .references, .history]
        ) { repository in
            _ = try await self.commands.runGit(
                arguments: ["commit", "--file=-"],
                in: repository,
                input: Data(message.utf8),
                timeout: 90
            )
        }
        if succeeded, let repositoryID {
            repositoryMemories[repositoryID, default: GitRepositoryMemory()]
                .commitMessage = ""
            repositoryDrafts[repositoryID] = ""
            if repository?.id == repositoryID {
                commitMessage = ""
            }
        }
    }

    func fetchAll() async {
        await mutate(
            success: String(localized: "Fetch completed"),
            refresh: [.status, .references, .remotes]
        ) { repository in
            _ = try await self.commands.runGit(
                arguments: ["fetch", "--all", "--prune"],
                in: repository,
                timeout: 120
            )
        }
    }

    func pullFastForwardOnly() async {
        await mutate(
            success: String(localized: "Pull completed"),
            refresh: [.status, .references, .history]
        ) { repository in
            _ = try await self.commands.runGit(
                arguments: ["pull", "--ff-only"],
                in: repository,
                timeout: 120
            )
        }
    }

    func push(remote requestedRemote: String? = nil) async {
        let branchSummary = status.branch
        let availableRemotes = remotes
        await mutate(
            success: String(localized: "Push completed"),
            refresh: [.status, .references]
        ) { repository in
            if branchSummary.upstream != nil {
                _ = try await self.commands.runGit(
                    arguments: ["push"],
                    in: repository,
                    timeout: 120
                )
            } else {
                guard let branch = branchSummary.name else {
                    throw GitRuntimeError.commandFailed(
                        status: -1,
                        message: String(localized: "Create or switch to a branch before pushing.")
                    )
                }
                let remote = requestedRemote
                    ?? (availableRemotes.contains("origin")
                        ? "origin" : availableRemotes.first)
                guard let remote else {
                    throw GitRuntimeError.commandFailed(
                        status: -1,
                        message: String(localized: "This repository has no remotes.")
                    )
                }
                _ = try await self.commands.runGit(
                    arguments: ["push", "--set-upstream", "--", remote, branch],
                    in: repository,
                    timeout: 120
                )
            }
        }
    }

    func createBranch(named requestedName: String) async {
        let name = requestedName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        await mutate(
            success: String(localized: "Switched to \(name)"),
            refresh: [.status, .references, .history]
        ) { repository in
            _ = try await self.commands.runGit(
                arguments: ["check-ref-format", "--branch", name],
                in: repository
            )
            _ = try await self.commands.runGit(
                arguments: ["switch", "--create", name],
                in: repository
            )
        }
    }

    func switchBranch(_ branch: GitBranch) async {
        guard !branch.isCurrent else { return }
        if let worktreePath = branch.worktreePath,
           worktreePath != repository?.root {
            lastError = String(
                localized: "\(branch.shortName) is checked out in \(worktreePath)."
            )
            return
        }
        await mutate(
            success: String(localized: "Switched to \(branch.shortName)"),
            refresh: [.status, .references, .history]
        ) { repository in
            let arguments = branch.isRemote
                ? ["switch", "--track", "--", branch.shortName]
                : ["switch", "--", branch.shortName]
            _ = try await self.commands.runGit(arguments: arguments, in: repository)
        }
    }

    func deleteBranch(_ branch: GitBranch) async {
        guard !branch.isRemote, !branch.isCurrent else { return }
        await mutate(
            success: String(localized: "Deleted branch \(branch.shortName)"),
            refresh: [.status, .references]
        ) { repository in
            _ = try await self.commands.runGit(
                arguments: ["branch", "-d", "--", branch.shortName],
                in: repository
            )
        }
    }

    func shutdown() {
        persistActiveRepositoryMemory()
        lifecycleGeneration = UUID()
        contextGeneration = UUID()
        cancelTransientReads()
        for task in activeMutationTasks.values {
            task.cancel()
        }
        activeMutationTasks = [:]
        for task in operationMessageTasks.values {
            task.cancel()
        }
        operationMessageTasks = [:]
        refreshDebounceTask?.cancel()
        pendingRefreshScopes = []
        pendingObservedRefreshScopes = []
        stopMonitoring()
    }

    private func discoverRepository(in context: GitTerminalContext) async throws -> GitRepository? {
        var output = try await commands.runGit(
            arguments: [
                "rev-parse",
                "--path-format=absolute",
                "--show-toplevel",
                "--absolute-git-dir",
                "--git-common-dir"
            ],
            in: context,
            allowedExitCodes: [0, 128, 129]
        )
        if output.status == 129 {
            output = try await commands.runGit(
                arguments: [
                    "rev-parse",
                    "--show-toplevel",
                    "--absolute-git-dir",
                    "--git-common-dir"
                ],
                in: context,
                allowedExitCodes: [0, 128]
            )
        }
        guard output.status == 0 else { return nil }
        let lines = output.stdoutString.split(
            separator: "\n",
            omittingEmptySubsequences: true
        ).map(String.init)
        guard lines.count >= 2 else { throw GitParsingError.malformedRepositoryProbe }
        let root = lines[0]
        let gitDirectory = Self.resolveRepositoryPath(
            lines[1],
            relativeTo: context.directory
        )
        let commonGitDirectory = Self.resolveRepositoryPath(
            lines.count >= 3 ? lines[2] : lines[1],
            relativeTo: context.directory
        )
        return GitRepository(
            sessionID: context.sessionID,
            root: root,
            gitDirectory: gitDirectory,
            commonGitDirectory: commonGitDirectory,
            transport: context.transport
        )
    }

    private static func resolveRepositoryPath(
        _ value: String,
        relativeTo directory: String
    ) -> String {
        guard !value.hasPrefix("/") else {
            return URL(fileURLWithPath: value).standardizedFileURL.path
        }
        return URL(fileURLWithPath: directory)
            .appending(path: value)
            .standardizedFileURL.path
    }

    private func ensureVisibleData() {
        guard panelIsVisible, applicationIsActive, repository != nil else { return }
        var scopes = scopesForVisibleSection(forceStatus: !statusIsLoaded)
        switch section {
        case .changes:
            if remotesAreLoaded { scopes.remove(.remotes) }
        case .history:
            if historyIsLoaded { scopes.remove(.history) }
        case .branches:
            if referencesAreLoaded { scopes.remove(.references) }
            if remotesAreLoaded { scopes.remove(.remotes) }
        }
        if statusIsLoaded { scopes.remove(.status) }
        requestRefresh(scopes)
    }

    private func scopesForVisibleSection(forceStatus: Bool) -> GitRefreshScope {
        var scopes: GitRefreshScope = forceStatus ? [.status] : []
        switch section {
        case .changes:
            scopes.insert(.remotes)
            if forceStatus, selectedChange != nil {
                scopes.insert(.selectedDiff)
            }
        case .history:
            scopes.insert(.history)
        case .branches:
            scopes.formUnion([.references, .remotes])
        }
        return scopes
    }

    private func requestRefresh(_ scopes: GitRefreshScope) {
        guard !scopes.isEmpty, repository != nil else { return }
        pendingRefreshScopes.formUnion(scopes)
        guard !isMutating, refreshTask == nil else { return }
        let loopID = UUID()
        refreshLoopID = loopID
        refreshTask = Task { [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                let requested = self.pendingRefreshScopes
                self.pendingRefreshScopes = []
                guard !requested.isEmpty else { break }
                await self.performRefresh(requested)
            }
            guard self.refreshLoopID == loopID else { return }
            self.refreshTask = nil
        }
    }

    private func performRefresh(_ requestedScopes: GitRefreshScope) async {
        guard let repository else { return }
        var scopes = requestedScopes
        if selectedChange == nil {
            scopes.remove(.selectedDiff)
        }
        guard !scopes.isEmpty else { return }
        let generation = contextGeneration
        let startingStatusRevision = statusRevision
        let requestedSelection = scopes.contains(.selectedDiff) ? selectedChange : nil
        isRefreshing = true
        if scopes.contains(.history) {
            historyTask?.cancel()
            historyTask = nil
            isLoadingHistory = true
        }
        lastError = nil
        defer {
            if contextGeneration == generation {
                isRefreshing = false
                if scopes.contains(.history) { isLoadingHistory = false }
            }
        }

        do {
            let request = GitSnapshotRequest(
                scopes: scopes,
                selectedChange: requestedSelection,
                historyOffset: 0,
                sourceRevision: startingStatusRevision
            )
            let raw = try await commands.loadSnapshot(request, in: repository)
            let parsed = try await dataWorker.parse(raw, request: request)

            guard contextGeneration == generation,
                  self.repository?.id == repository.id,
                  !Task.isCancelled else {
                return
            }
            guard parsed.hasConsistentHead(for: request) else {
                scheduleObservedRefresh(scopes)
                return
            }
            if parsed.status != nil, statusRevision != startingStatusRevision {
                requestRefresh(scopes)
                return
            }
            if let loadedStatus = parsed.status {
                let headChanged = applyStatusSnapshot(
                    loadedStatus,
                    reloadSelectedDiff: false
                )
                statusIsLoaded = true
                if headChanged {
                    historyIsLoaded = parsed.commits != nil
                    referencesAreLoaded = parsed.branches != nil
                    if parsed.commits == nil { commits = [] }
                    if parsed.branches == nil {
                        branches = []
                        scheduleBranchFilter()
                    }
                    if section == .history, parsed.commits == nil {
                        scopes.insert(.history)
                    }
                    if section == .branches, parsed.branches == nil {
                        scopes.insert(.references)
                    }
                }
            }
            if let loadedBranches = parsed.branches {
                branches = loadedBranches
                referencesAreLoaded = true
                scheduleBranchFilter()
            }
            if let loadedRemotes = parsed.remotes {
                remotes = loadedRemotes
                remotesAreLoaded = true
            }
            if let loadedCommits = parsed.commits {
                commits = loadedCommits
                hasMoreHistory = loadedCommits.count == 100
                historyIsLoaded = true
            }
            if let loadedDiff = parsed.selectedDiff,
               selectedChange == requestedSelection {
                diff = rebased(loadedDiff, to: statusRevision)
                isLoadingDiff = false
            } else if scopes.contains(.selectedDiff),
                      let selectedChange {
                selectChange(selectedChange)
            }
            persistActiveRepositoryMemory()
            let followUp = scopes.subtracting(requestedScopes)
            if !followUp.isEmpty {
                requestRefresh(followUp)
            }
        } catch is CancellationError {
            return
        } catch {
            guard contextGeneration == generation,
                  self.repository?.id == repository.id else { return }
            lastError = error.localizedDescription
            persistActiveRepositoryMemory()
        }
    }

    private func loadHistory(reset: Bool) async {
        guard let repository else { return }
        let generation = contextGeneration
        let offset = reset ? 0 : commits.count
        isLoadingHistory = true
        do {
            let loaded = try await fetchHistory(repository: repository, offset: offset)
            guard contextGeneration == generation, self.repository?.id == repository.id else {
                return
            }
            commits = reset ? loaded : commits + loaded
            hasMoreHistory = loaded.count == 100
            historyIsLoaded = true
            persistActiveRepositoryMemory()
        } catch {
            guard contextGeneration == generation else { return }
            lastError = error.localizedDescription
        }
        guard contextGeneration == generation else { return }
        isLoadingHistory = false
    }

    private func fetchHistory(
        repository: GitRepository,
        offset: Int
    ) async throws -> [GitCommit] {
        let request = GitSnapshotRequest(
            scopes: .history,
            historyOffset: offset
        )
        let raw = try await commands.loadSnapshot(request, in: repository)
        return try await dataWorker.parse(raw, request: request).commits ?? []
    }

    private func loadDiff(
        _ selection: GitChangeSelection,
        repository: GitRepository,
        maximumBytes: Int,
        maximumLineCount: Int,
        includeHunks: Bool,
        sourceRevision: UInt64
    ) async throws -> GitDiffDocument {
        let request = GitSnapshotRequest(
            scopes: .selectedDiff,
            selectedChange: selection,
            diffMaximumBytes: maximumBytes,
            diffMaximumLineCount: maximumLineCount,
            sourceRevision: sourceRevision
        )
        let raw = try await commands.loadSnapshot(request, in: repository)
        guard let output = raw.selectedDiff else {
            throw GitParsingError.malformedSnapshot
        }
        return try await dataWorker.parseDiff(
            output,
            selection: selection,
            maximumLineCount: maximumLineCount,
            includeHunks: includeHunks,
            sourceRevision: sourceRevision
        )
    }

    private func applyHunk(_ hunk: GitDiffHunk, cached: Bool, reverse: Bool) async {
        await mutate(
            success: reverse
                ? String(localized: "Hunk unstaged")
                : String(localized: "Hunk staged"),
            refresh: [.status, .selectedDiff]
        ) { repository in
            var arguments = ["apply"]
            if cached { arguments.append("--cached") }
            if reverse { arguments.append("--reverse") }
            arguments += ["--whitespace=nowarn", "-"]
            _ = try await self.commands.runGit(
                arguments: arguments,
                in: repository,
                input: Data(hunk.patch.utf8)
            )
        }
    }

    @discardableResult
    private func mutate(
        success: String,
        refresh refreshScopes: GitRefreshScope,
        operation: @escaping (GitRepository) async throws -> Void
    ) async -> Bool {
        guard let repository else {
            lastError = GitRuntimeError.repositoryUnavailable.localizedDescription
            return false
        }
        let repositoryID = repository.id
        let lifecycle = lifecycleGeneration
        let gate = mutationGates[repositoryID] ?? GitMutationGate()
        mutationGates[repositoryID] = gate
        mutationCounts[repositoryID, default: 0] += 1
        updateActiveMutationIndicator()
        do {
            try await gate.acquire()
        } catch {
            finishMutationRequest(in: repositoryID)
            return false
        }
        guard !Task.isCancelled, lifecycleGeneration == lifecycle else {
            await gate.release()
            finishMutationRequest(in: repositoryID)
            return false
        }
        if self.repository?.id == repositoryID {
            refreshTask?.cancel()
            refreshTask = nil
            refreshLoopID = UUID()
        }
        setRepositoryError(nil, repositoryID: repositoryID)
        setRepositoryOperationMessage(nil, repositoryID: repositoryID)
        var operationSucceeded = false
        var operationStarted = false
        let operationID = UUID()
        do {
            let task = Task {
                try Task.checkCancellation()
                try await operation(repository)
            }
            activeMutationTasks[operationID] = task
            operationStarted = true
            try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                task.cancel()
            }
            operationSucceeded = true
            showOperationMessage(success, repositoryID: repositoryID)
        } catch is CancellationError {
            // Cancellation is silent, but a launched command is still reconciled below.
        } catch {
            setRepositoryError(error.localizedDescription, repositoryID: repositoryID)
        }
        activeMutationTasks.removeValue(forKey: operationID)
        if operationStarted, lifecycleGeneration == lifecycle {
            var scopes = refreshScopes
            if self.repository?.id == repositoryID {
                scopes.formUnion(pendingRefreshScopes)
                pendingRefreshScopes = []
            } else {
                scopes.remove(.selectedDiff)
            }
            await reconcile(repository, scopes: scopes)
        }
        await gate.release()
        finishMutationRequest(in: repositoryID)
        if self.repository?.id == repositoryID, !pendingRefreshScopes.isEmpty {
            let pending = pendingRefreshScopes
            pendingRefreshScopes = []
            requestRefresh(pending)
        }
        return operationSucceeded
    }

    private func finishMutationRequest(in repositoryID: String) {
        let remaining = max(0, (mutationCounts[repositoryID] ?? 1) - 1)
        if remaining == 0 {
            mutationCounts.removeValue(forKey: repositoryID)
            mutationGates.removeValue(forKey: repositoryID)
        } else {
            mutationCounts[repositoryID] = remaining
        }
        updateActiveMutationIndicator()
    }

    private func updateActiveMutationIndicator() {
        guard let repository else {
            isMutating = false
            return
        }
        isMutating = (mutationCounts[repository.id] ?? 0) > 0
    }

    private func reconcile(
        _ repository: GitRepository,
        scopes requestedScopes: GitRefreshScope
    ) async {
        var scopes = requestedScopes
        let isActiveRepository = self.repository?.id == repository.id
        let selection = isActiveRepository && scopes.contains(.selectedDiff)
            ? selectedChange : nil
        if selection == nil {
            scopes.remove(.selectedDiff)
        }
        guard !scopes.isEmpty else { return }
        let sourceRevision = isActiveRepository
            ? statusRevision
            : repositoryMemories[repository.id]?.statusRevision ?? 0
        let request = GitSnapshotRequest(
            scopes: scopes,
            selectedChange: selection,
            sourceRevision: sourceRevision
        )
        do {
            let raw = try await commands.loadSnapshot(request, in: repository)
            let parsed = try await dataWorker.parse(raw, request: request)
            guard parsed.hasConsistentHead(for: request) else {
                if self.repository?.id == repository.id {
                    scheduleObservedRefresh(scopes)
                } else {
                    invalidateRepositoryMemory(
                        repository.id,
                        for: scopes
                    )
                }
                return
            }
            if self.repository?.id == repository.id {
                apply(parsed, request: request)
                persistActiveRepositoryMemory()
            } else {
                apply(parsed, toMemoryFor: repository.id)
            }
        } catch is CancellationError {
            return
        } catch {
            if repositoryMemories[repository.id]?.lastError == nil {
                setRepositoryError(
                    error.localizedDescription,
                    repositoryID: repository.id
                )
            }
        }
    }

    private func apply(
        _ parsed: GitParsedSnapshot,
        request: GitSnapshotRequest
    ) {
        if let value = parsed.status {
            _ = applyStatusSnapshot(value, reloadSelectedDiff: false)
            statusIsLoaded = true
        }
        if let value = parsed.branches {
            branches = value
            referencesAreLoaded = true
            scheduleBranchFilter()
        }
        if let value = parsed.remotes {
            remotes = value
            remotesAreLoaded = true
        }
        if let value = parsed.commits {
            commits = value
            hasMoreHistory = value.count == 100
            historyIsLoaded = true
        }
        if let value = parsed.selectedDiff,
           selectedChange == request.selectedChange {
            diff = rebased(value, to: statusRevision)
            isLoadingDiff = false
        } else if request.scopes.contains(.selectedDiff),
                  let selectedChange {
            selectChange(selectedChange)
        }
    }

    private func apply(
        _ parsed: GitParsedSnapshot,
        toMemoryFor repositoryID: String
    ) {
        var memory = repositoryMemories[repositoryID] ?? GitRepositoryMemory()
        if let value = parsed.status {
            if memory.status != value { memory.statusRevision &+= 1 }
            memory.status = value
            memory.statusIsLoaded = true
        }
        if let value = parsed.branches {
            memory.branches = value
            memory.referencesAreLoaded = true
        }
        if let value = parsed.remotes {
            memory.remotes = value
            memory.remotesAreLoaded = true
        }
        if let value = parsed.commits {
            memory.commits = value
            memory.hasMoreHistory = value.count == 100
            memory.historyIsLoaded = true
        }
        repositoryMemories[repositoryID] = memory
        touchRepositoryMemory(repositoryID)
    }

    private func invalidateRepositoryMemory(
        _ repositoryID: String,
        for scopes: GitRefreshScope
    ) {
        var memory = repositoryMemories[repositoryID] ?? GitRepositoryMemory()
        if scopes.contains(.status) {
            memory.statusIsLoaded = false
        }
        if scopes.contains(.references) {
            memory.referencesAreLoaded = false
        }
        if scopes.contains(.remotes) {
            memory.remotesAreLoaded = false
        }
        if scopes.contains(.history) {
            memory.historyIsLoaded = false
        }
        repositoryMemories[repositoryID] = memory
        touchRepositoryMemory(repositoryID)
    }

    private func setRepositoryError(
        _ message: String?,
        repositoryID: String
    ) {
        repositoryMemories[repositoryID, default: GitRepositoryMemory()]
            .lastError = message
        touchRepositoryMemory(repositoryID)
        if repository?.id == repositoryID {
            lastError = message
        }
    }

    private func setRepositoryOperationMessage(
        _ message: String?,
        repositoryID: String
    ) {
        repositoryMemories[repositoryID, default: GitRepositoryMemory()]
            .lastOperationMessage = message
        touchRepositoryMemory(repositoryID)
        if repository?.id == repositoryID {
            lastOperationMessage = message
        }
    }

    private func showOperationMessage(
        _ message: String,
        repositoryID: String
    ) {
        setRepositoryOperationMessage(message, repositoryID: repositoryID)
        operationMessageTasks[repositoryID]?.cancel()
        operationMessageTasks[repositoryID] = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2.5))
            guard !Task.isCancelled, let self,
                  self.repositoryMemories[repositoryID]?.lastOperationMessage == message else {
                return
            }
            self.setRepositoryOperationMessage(nil, repositoryID: repositoryID)
            self.operationMessageTasks.removeValue(forKey: repositoryID)
        }
    }

    private func persistActiveRepositoryMemory() {
        guard let repository else { return }
        repositoryMemories[repository.id] = GitRepositoryMemory(
            status: status,
            commits: commits,
            branches: branches,
            remotes: remotes,
            commitMessage: commitMessage,
            hasMoreHistory: hasMoreHistory,
            lastError: lastError,
            lastOperationMessage: lastOperationMessage,
            statusIsLoaded: statusIsLoaded,
            referencesAreLoaded: referencesAreLoaded,
            remotesAreLoaded: remotesAreLoaded,
            historyIsLoaded: historyIsLoaded,
            statusRevision: statusRevision
        )
        repositoryDrafts[repository.id] = commitMessage
        touchRepositoryMemory(repository.id)
    }

    private func restoreRepositoryMemory(for repository: GitRepository) {
        var memory = repositoryMemories[repository.id] ?? GitRepositoryMemory()
        if memory.commitMessage.isEmpty {
            memory.commitMessage = repositoryDrafts[repository.id] ?? ""
        }
        isRestoringRepositoryMemory = true
        status = memory.status
        commits = memory.commits
        branches = memory.branches
        remotes = memory.remotes
        commitMessage = memory.commitMessage
        hasMoreHistory = memory.hasMoreHistory
        lastError = memory.lastError
        lastOperationMessage = memory.lastOperationMessage
        statusIsLoaded = memory.statusIsLoaded
        referencesAreLoaded = memory.referencesAreLoaded
        remotesAreLoaded = memory.remotesAreLoaded
        historyIsLoaded = memory.historyIsLoaded
        statusRevision = memory.statusRevision
        isRestoringRepositoryMemory = false
        updateActiveMutationIndicator()
        scheduleChangeFilter()
        filteredBranches = GitBranchCollection()
        scheduleBranchFilter()
        touchRepositoryMemory(repository.id)
    }

    private func touchRepositoryMemory(_ repositoryID: String) {
        repositoryMemoryOrder.removeAll { $0 == repositoryID }
        repositoryMemoryOrder.append(repositoryID)
        while repositoryMemoryOrder.count > 8 {
            guard let index = repositoryMemoryOrder.firstIndex(where: {
                $0 != repository?.id && (mutationCounts[$0] ?? 0) == 0
            }) else {
                break
            }
            let evicted = repositoryMemoryOrder.remove(at: index)
            repositoryMemories.removeValue(forKey: evicted)
            operationMessageTasks[evicted]?.cancel()
            operationMessageTasks.removeValue(forKey: evicted)
        }
    }

    private func clearActiveRepositoryState() {
        isRestoringRepositoryMemory = true
        status = GitStatusSnapshot()
        commits = []
        branches = []
        remotes = []
        commitMessage = ""
        hasMoreHistory = true
        lastError = nil
        lastOperationMessage = nil
        statusIsLoaded = false
        referencesAreLoaded = false
        remotesAreLoaded = false
        historyIsLoaded = false
        statusRevision = 0
        isRestoringRepositoryMemory = false
        isMutating = false
        filteredStatus = status
        filteredBranches = GitBranchCollection()
        resetTransientSelection()
    }

    private func resetTransientSelection() {
        selectedChange = nil
        diff = .empty
        largeDiff = .empty
        selectedCommitID = nil
        commitDetail = ""
        commitDetailIsTruncated = false
        isLoadingDiff = false
        isLoadingLargeDiff = false
        isLoadingHistory = false
    }

    private func cancelTransientReads() {
        discoveryTask?.cancel()
        discoveryTask = nil
        refreshTask?.cancel()
        refreshTask = nil
        diffTask?.cancel()
        diffTask = nil
        largeDiffTask?.cancel()
        largeDiffTask = nil
        historyTask?.cancel()
        historyTask = nil
        commitDetailTask?.cancel()
        commitDetailTask = nil
        changeFilterTask?.cancel()
        changeFilterTask = nil
        branchFilterTask?.cancel()
        branchFilterTask = nil
        refreshDebounceTask?.cancel()
        refreshDebounceTask = nil
        isRefreshing = false
        isLoadingDiff = false
        isLoadingLargeDiff = false
        isLoadingHistory = false
    }

    private func scheduleChangeFilter() {
        changeFilterTask?.cancel()
        let query = changeQuery
        let source = status
        guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            filteredStatus = source
            return
        }
        let repositoryID = repository?.id
        changeFilterTask = Task { [weak self] in
            guard let self else { return }
            try? await Task.sleep(for: .milliseconds(100))
            guard !Task.isCancelled else { return }
            let filtered = await self.dataWorker.filterStatus(source, query: query)
            guard !Task.isCancelled, self.repository?.id == repositoryID,
                  self.status == source, self.changeQuery == query else {
                return
            }
            self.filteredStatus = filtered
        }
    }

    private func scheduleBranchFilter() {
        branchFilterTask?.cancel()
        let query = branchQuery
        let source = branches
        let repositoryID = repository?.id
        branchFilterTask = Task { [weak self] in
            guard let self else { return }
            if !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                try? await Task.sleep(for: .milliseconds(100))
            }
            guard !Task.isCancelled else { return }
            let values = await self.dataWorker.filterBranchCollection(
                source,
                query: query
            )
            guard !Task.isCancelled, self.repository?.id == repositoryID,
                  self.branches == source, self.branchQuery == query else {
                return
            }
            self.filteredBranches = values
        }
    }

    private func rebased(
        _ document: GitDiffDocument,
        to revision: UInt64
    ) -> GitDiffDocument {
        var value = document
        value.hunks = value.hunks.map {
            var hunk = $0
            hunk.sourceRevision = revision
            return hunk
        }
        return value
    }

    private func rejectStaleHunk() {
        lastError = String(localized: "The diff changed. Review it again before applying a hunk.")
        if let selectedChange {
            selectChange(selectedChange)
        }
    }

    private func reconcileSelection() {
        guard let selection = selectedChange else { return }
        guard let updated = status.files.first(where: { $0.path == selection.file.path }) else {
            selectedChange = nil
            diff = .empty
            largeDiff = .empty
            isLoadingDiff = false
            isLoadingLargeDiff = false
            return
        }
        let remainsAvailable = selection.area == .staged
            ? updated.hasStagedChanges
            : updated.hasWorkingTreeChanges
        guard remainsAvailable else {
            selectedChange = nil
            diff = .empty
            largeDiff = .empty
            isLoadingDiff = false
            isLoadingLargeDiff = false
            return
        }
        selectedChange = GitChangeSelection(file: updated, area: selection.area)
    }

    @discardableResult
    private func applyStatusSnapshot(
        _ newStatus: GitStatusSnapshot,
        reloadSelectedDiff: Bool
    ) -> Bool {
        let statusChanged = status != newStatus
        let headChanged = status.branch.oid != newStatus.branch.oid
            || status.branch.name != newStatus.branch.name
        if statusChanged { statusRevision &+= 1 }
        status = newStatus
        scheduleChangeFilter()
        reconcileSelection()
        if statusChanged, reloadSelectedDiff, let selectedChange {
            selectChange(selectedChange)
        }
        return headChanged
    }

    private func handleObservedStatus(_ newStatus: GitStatusSnapshot) {
        let headChanged = applyStatusSnapshot(
            newStatus,
            reloadSelectedDiff: true
        )
        statusIsLoaded = true
        persistActiveRepositoryMemory()
        guard headChanged else { return }
        historyIsLoaded = false
        referencesAreLoaded = false
        commits = []
        branches = []
        scheduleBranchFilter()
        switch section {
        case .changes:
            break
        case .history:
            requestRefresh(.history)
        case .branches:
            requestRefresh(.references)
        }
        persistActiveRepositoryMemory()
    }

    private func scheduleObservedRefresh(
        _ scopes: GitRefreshScope = [.status, .selectedDiff]
    ) {
        pendingObservedRefreshScopes.formUnion(scopes)
        refreshDebounceTask?.cancel()
        refreshDebounceTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled, let self else { return }
            let scopes = self.pendingObservedRefreshScopes
            self.pendingObservedRefreshScopes = []
            self.requestRefresh(scopes)
        }
    }

    private func prepareObservedScopes(
        _ observedScopes: GitRefreshScope
    ) -> GitRefreshScope {
        var scopes = observedScopes
        if scopes.contains(.references) {
            referencesAreLoaded = false
            if section != .branches {
                scopes.remove(.references)
            }
        }
        if scopes.contains(.history) {
            historyIsLoaded = false
            if section != .history {
                scopes.remove(.history)
            }
        }
        if scopes.contains(.remotes) {
            remotesAreLoaded = false
            if section == .history {
                scopes.remove(.remotes)
            }
        }
        if section != .changes {
            scopes.remove(.selectedDiff)
        }
        return scopes
    }

    private func updateMonitoring() {
        guard panelIsVisible, applicationIsActive, let repository else {
            stopMonitoring()
            return
        }
        switch repository.transport {
        case .local:
            stopRemoteMonitor()
            guard watcherRepositoryID != repository.id else {
                ensureLocalFallbackPoll(repository)
                return
            }
            watcher = nil
            watcherRepositoryID = repository.id
            let watchedPaths = [
                repository.root,
                repository.gitDirectory,
                repository.commonGitDirectory
            ].filter { !$0.isEmpty }
            watcher = GitFileSystemWatcher(
                paths: Array(Set(watchedPaths))
            ) { [weak self] events in
                Task { @MainActor [weak self] in
                    guard let self, self.repository?.id == repository.id else {
                        return
                    }
                    let scopes = GitFileSystemEventClassifier.scopes(
                        for: events,
                        repository: repository
                    )
                    let visibleScopes = self.prepareObservedScopes(scopes)
                    guard !visibleScopes.isEmpty else { return }
                    self.scheduleObservedRefresh(visibleScopes)
                }
            }
            ensureLocalFallbackPoll(repository)
        case .remote:
            watcher = nil
            watcherRepositoryID = nil
            localPollTask?.cancel()
            localPollTask = nil
            guard remoteMonitorRepositoryID != repository.id else { return }
            startRemoteMonitor(repository)
        }
    }

    /// FSEvents is the primary local signal. A low-frequency fallback covers
    /// volumes whose event stream is temporarily unavailable or coalesced while
    /// the app is waking, without changing the 300 ms event-driven path.
    private func ensureLocalFallbackPoll(_ repository: GitRepository) {
        guard localPollTask == nil else { return }
        localPollTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                let interval = self.watcher?.isRunning == true ? 30 : 5
                try? await Task.sleep(for: .seconds(interval))
                guard !Task.isCancelled,
                      self.panelIsVisible,
                      self.applicationIsActive,
                      self.repository?.id == repository.id else {
                    return
                }
                self.requestRefresh(self.scopesForVisibleSection(forceStatus: true))
            }
        }
    }

    private func startRemoteMonitor(_ repository: GitRepository) {
        stopRemoteMonitor()
        remoteMonitorRepositoryID = repository.id
        remoteMonitorFingerprint = nil
        let supervisor = RemoteAgentProcessSupervisor(
            outputFormat: .lines,
            maximumLineBytes: 44 * 1_024 * 1_024
        )
        remoteMonitor = supervisor
        remoteMonitorTask = Task { [weak self] in
            guard let self else { return }
            do {
                let specification = try self.commands.remoteMonitorSpecification(for: repository)
                try await supervisor.start(specification)
                for try await event in supervisor.events {
                    guard !Task.isCancelled,
                          self.remoteMonitor === supervisor,
                          self.remoteMonitorRepositoryID == repository.id else {
                        return
                    }
                    switch event {
                    case .stdoutLine(let line):
                        let record = try await self.dataWorker.parseMonitorRecord(line)
                        switch record {
                        case .unchanged(let fingerprint):
                            self.remoteMonitorFingerprint = fingerprint
                        case .changed(let fingerprint, let snapshot):
                            let previous = self.remoteMonitorFingerprint
                            guard fingerprint != previous else { continue }
                            self.remoteMonitorFingerprint = fingerprint
                            var observedScopes: GitRefreshScope = [
                                .status, .selectedDiff
                            ]
                            if previous?.references != fingerprint.references {
                                observedScopes.insert(.references)
                            }
                            if previous?.remotes != fingerprint.remotes {
                                observedScopes.insert(.remotes)
                            }
                            let visibleScopes = self.prepareObservedScopes(
                                observedScopes
                            )
                            if (self.mutationCounts[repository.id] ?? 0) > 0 {
                                self.pendingRefreshScopes.formUnion(visibleScopes)
                                continue
                            }
                            self.handleObservedStatus(snapshot)
                            self.requestRefresh(
                                visibleScopes.subtracting([.status, .selectedDiff])
                            )
                        }
                    case .stderrLine(let message):
                        if !message.isEmpty { self.lastError = message }
                    case .terminated:
                        return
                    case .json:
                        break
                    }
                }
            } catch is CancellationError {
                return
            } catch {
                guard self.remoteMonitorRepositoryID == repository.id else { return }
                self.lastError = error.localizedDescription
            }
            guard !Task.isCancelled,
                  self.panelIsVisible,
                  self.applicationIsActive,
                  self.repository?.id == repository.id,
                  self.remoteMonitor === supervisor else {
                return
            }
            self.remoteMonitor = nil
            self.remoteMonitorTask = nil
            self.remoteMonitorRepositoryID = nil
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled,
                  self.panelIsVisible,
                  self.applicationIsActive,
                  self.repository?.id == repository.id else {
                return
            }
            self.startRemoteMonitor(repository)
        }
    }

    private func stopMonitoring() {
        watcher = nil
        watcherRepositoryID = nil
        localPollTask?.cancel()
        localPollTask = nil
        stopRemoteMonitor()
    }

    private func stopRemoteMonitor() {
        remoteMonitorTask?.cancel()
        remoteMonitorTask = nil
        let supervisor = remoteMonitor
        remoteMonitor = nil
        remoteMonitorRepositoryID = nil
        remoteMonitorFingerprint = nil
        if let supervisor {
            Task { await supervisor.stop(gracePeriod: .zero) }
        }
    }
}

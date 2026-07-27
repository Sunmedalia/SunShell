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
    var commitMessage = ""

    @ObservationIgnored var onRepositoryEntered: ((GitRepository) -> Void)?

    @ObservationIgnored private let commands: any GitCommandRunning
    @ObservationIgnored private let mutationGate = GitMutationGate()
    @ObservationIgnored private var discoveryTask: Task<Void, Never>?
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    @ObservationIgnored private var diffTask: Task<Void, Never>?
    @ObservationIgnored private var largeDiffTask: Task<Void, Never>?
    @ObservationIgnored private var historyTask: Task<Void, Never>?
    @ObservationIgnored private var commitDetailTask: Task<Void, Never>?
    @ObservationIgnored private var activeMutationTask: Task<Void, Error>?
    @ObservationIgnored private var operationMessageTask: Task<Void, Never>?
    @ObservationIgnored private var watcher: GitFileSystemWatcher?
    @ObservationIgnored private var watcherRepositoryID: String?
    @ObservationIgnored private var localPollTask: Task<Void, Never>?
    @ObservationIgnored private var refreshDebounceTask: Task<Void, Never>?
    @ObservationIgnored private var remoteMonitor: RemoteAgentProcessSupervisor?
    @ObservationIgnored private var remoteMonitorTask: Task<Void, Never>?
    @ObservationIgnored private var remoteMonitorRepositoryID: String?
    @ObservationIgnored private var remoteMonitorHash: String?
    @ObservationIgnored private var pendingRefreshScopes: GitRefreshScope = []
    @ObservationIgnored private var refreshLoopID = UUID()
    @ObservationIgnored private var pendingMutationCount = 0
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

    func setDirectoryOverride(_ path: String, for sessionID: UUID) {
        let value = path.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.isEmpty {
            directoryOverrides.removeValue(forKey: sessionID)
        } else {
            directoryOverrides[sessionID] = value
        }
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

        context = newContext
        contextGeneration = UUID()
        diffGeneration = UUID()
        let generation = contextGeneration
        discoveryTask?.cancel()
        refreshTask?.cancel()
        refreshTask = nil
        diffTask?.cancel()
        largeDiffTask?.cancel()
        historyTask?.cancel()
        commitDetailTask?.cancel()
        activeMutationTask?.cancel()
        operationMessageTask?.cancel()
        refreshLoopID = UUID()
        pendingRefreshScopes = []
        lastOperationMessage = nil
        selectedChange = nil
        diff = .empty
        largeDiff = .empty
        selectedCommitID = nil
        commitDetail = ""
        commitDetailIsTruncated = false
        lastError = nil
        isRefreshing = false
        isLoadingDiff = false
        isLoadingLargeDiff = false
        isLoadingHistory = false
        statusIsLoaded = false
        referencesAreLoaded = false
        remotesAreLoaded = false
        historyIsLoaded = false
        statusRevision = 0
        stopMonitoring()

        guard let newContext else {
            repository = nil
            status = GitStatusSnapshot()
            commits = []
            branches = []
            remotes = []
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
                    self.status = GitStatusSnapshot()
                    self.commits = []
                    self.branches = []
                    self.remotes = []
                    return
                }
                let previousID = self.repository?.id
                self.repository = discovered
                self.updateMonitoring()
                if previousID != discovered.id {
                    self.onRepositoryEntered?(discovered)
                }
                self.ensureVisibleData()
            } catch is CancellationError {
                return
            } catch {
                guard self.contextGeneration == generation else { return }
                self.isDiscovering = false
                self.repository = nil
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
        isLoadingDiff = true
        diffTask = Task { [weak self] in
            guard let self, let repository = self.repository else { return }
            do {
                let document = try await self.loadDiff(
                    selection,
                    repository: repository,
                    maximumBytes: 2 * 1_024 * 1_024,
                    maximumLineCount: 5_000
                )
                guard !Task.isCancelled, self.diffGeneration == generation,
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
            do {
                let document = try await self.loadDiff(
                    selection,
                    repository: repository,
                    maximumBytes: 16 * 1_024 * 1_024,
                    maximumLineCount: 50_000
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
                        "--no-pager", "show",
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
                let bounded = Self.boundedText(
                    output.stdoutString,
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
        guard selectedChange?.area == .workingTree else { return }
        await applyHunk(hunk, cached: true, reverse: false)
    }

    func unstageHunk(_ hunk: GitDiffHunk) async {
        guard selectedChange?.area == .staged else { return }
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
        await mutate(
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
        if lastOperationMessage == success { commitMessage = "" }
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
        await mutate(
            success: String(localized: "Push completed"),
            refresh: [.status, .references]
        ) { repository in
            if self.status.branch.upstream != nil {
                _ = try await self.commands.runGit(
                    arguments: ["push"],
                    in: repository,
                    timeout: 120
                )
            } else {
                guard let branch = self.status.branch.name else {
                    throw GitRuntimeError.commandFailed(
                        status: -1,
                        message: String(localized: "Create or switch to a branch before pushing.")
                    )
                }
                let remote = requestedRemote
                    ?? (self.remotes.contains("origin") ? "origin" : self.remotes.first)
                guard let remote else {
                    throw GitRuntimeError.commandFailed(
                        status: -1,
                        message: String(localized: "This repository has no remotes.")
                    )
                }
                _ = try await self.commands.runGit(
                    arguments: ["push", "--set-upstream", remote, branch],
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
                arguments: ["switch", "-c", name],
                in: repository
            )
        }
    }

    func switchBranch(_ branch: GitBranch) async {
        guard !branch.isCurrent else { return }
        await mutate(
            success: String(localized: "Switched to \(branch.shortName)"),
            refresh: [.status, .references, .history]
        ) { repository in
            let arguments = branch.isRemote
                ? ["switch", "--track", branch.shortName]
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
        contextGeneration = UUID()
        discoveryTask?.cancel()
        refreshTask?.cancel()
        diffTask?.cancel()
        largeDiffTask?.cancel()
        historyTask?.cancel()
        commitDetailTask?.cancel()
        activeMutationTask?.cancel()
        operationMessageTask?.cancel()
        refreshDebounceTask?.cancel()
        pendingRefreshScopes = []
        stopMonitoring()
    }

    private func discoverRepository(in context: GitTerminalContext) async throws -> GitRepository? {
        var output = try await commands.runGit(
            arguments: [
                "rev-parse",
                "--path-format=absolute",
                "--show-toplevel",
                "--absolute-git-dir"
            ],
            in: context,
            allowedExitCodes: [0, 128, 129]
        )
        if output.status == 129 {
            output = try await commands.runGit(
                arguments: [
                    "rev-parse",
                    "--show-toplevel",
                    "--absolute-git-dir"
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
        return GitRepository(
            sessionID: context.sessionID,
            root: lines[0],
            gitDirectory: lines[1],
            transport: context.transport
        )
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
        let generation = contextGeneration
        let startingStatusRevision = statusRevision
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
            var loadedStatus: GitStatusSnapshot?
            var loadedBranches: [GitBranch]?
            var loadedRemotes: [String]?
            var loadedCommits: [GitCommit]?

            if scopes.contains(.status) {
                let output = try await commands.runGit(
                    arguments: [
                        "status", "--porcelain=v2", "-z", "--branch",
                        "--untracked-files=all"
                    ],
                    in: repository,
                    outputPolicy: .complete(
                        maximumBytes: GitCommandService.maximumMetadataOutputBytes
                    )
                )
                loadedStatus = try GitOutputParser.status(output.stdout)
            }
            if scopes.contains(.references) {
                let output = try await commands.runGit(
                    arguments: [
                        "for-each-ref",
                        "--format=%(refname)%00%(refname:short)%00%(objectname)%00"
                            + "%(upstream:short)%00%(upstream:track)%00%(HEAD)%00"
                            + "%(subject)%00%(objecttype)%00",
                        "refs/heads", "refs/remotes"
                    ],
                    in: repository,
                    outputPolicy: .complete(
                        maximumBytes: GitCommandService.maximumMetadataOutputBytes
                    )
                )
                loadedBranches = GitOutputParser.branches(output.stdout)
            }
            if scopes.contains(.remotes) {
                let output = try await commands.runGit(
                    arguments: ["remote"],
                    in: repository,
                    outputPolicy: .complete(
                        maximumBytes: GitCommandService.maximumMetadataOutputBytes
                    )
                )
                loadedRemotes = output.stdoutString
                    .split(whereSeparator: \.isNewline)
                    .map(String.init)
            }
            if scopes.contains(.history) {
                loadedCommits = try await fetchHistory(
                    repository: repository,
                    offset: 0
                )
            }

            guard contextGeneration == generation,
                  self.repository?.id == repository.id,
                  !Task.isCancelled else {
                return
            }
            var retryScopes: GitRefreshScope = []
            if loadedStatus != nil, statusRevision != startingStatusRevision {
                loadedStatus = nil
                if scopes.contains(.references) {
                    loadedBranches = nil
                    retryScopes.insert(.references)
                }
                if scopes.contains(.history) {
                    loadedCommits = nil
                    retryScopes.insert(.history)
                }
            }
            if let loadedStatus {
                let headChanged = status.branch.oid != loadedStatus.branch.oid
                applyStatusSnapshot(
                    loadedStatus,
                    reloadSelectedDiff: scopes.contains(.selectedDiff)
                )
                statusIsLoaded = true
                if headChanged {
                    historyIsLoaded = loadedCommits != nil
                    referencesAreLoaded = loadedBranches != nil
                    if loadedCommits == nil { commits = [] }
                    if loadedBranches == nil { branches = [] }
                    if section == .history, loadedCommits == nil {
                        scopes.insert(.history)
                    }
                    if section == .branches, loadedBranches == nil {
                        scopes.insert(.references)
                    }
                }
            }
            if let loadedBranches {
                branches = loadedBranches
                referencesAreLoaded = true
            }
            if let loadedRemotes {
                remotes = loadedRemotes
                remotesAreLoaded = true
            }
            if let loadedCommits {
                commits = loadedCommits
                hasMoreHistory = loadedCommits.count == 100
                historyIsLoaded = true
            }
            let followUp = scopes.subtracting(requestedScopes)
            if !followUp.isEmpty {
                requestRefresh(followUp)
            }
            requestRefresh(retryScopes)
        } catch is CancellationError {
            return
        } catch {
            guard contextGeneration == generation else { return }
            lastError = error.localizedDescription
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
        let format = "%H%x00%P%x00%an%x00%ae%x00%aI%x00%D%x00%s%x00%b%x00"
        let output = try await commands.runGit(
            arguments: [
                "--no-pager", "log",
                "--max-count=100",
                "--skip=\(offset)",
                "--date=iso-strict",
                "--pretty=format:\(format)"
            ],
            in: repository,
            allowedExitCodes: [0, 128],
            outputPolicy: .complete(
                maximumBytes: GitCommandService.maximumMetadataOutputBytes
            )
        )
        return output.status == 0 ? GitOutputParser.log(output.stdout) : []
    }

    private func loadDiff(
        _ selection: GitChangeSelection,
        repository: GitRepository,
        maximumBytes: Int,
        maximumLineCount: Int
    ) async throws -> GitDiffDocument {
        let common = [
            "--no-color", "--no-ext-diff", "--no-textconv", "--find-renames"
        ]
        let arguments: [String]
        if selection.file.isUntracked {
            arguments = [
                "diff", "--no-index"
            ] + common + ["--", "/dev/null", selection.file.path]
        } else {
            arguments = ["diff"]
                + (selection.area == .staged ? ["--cached"] : [])
                + common
                + ["--", selection.file.path]
        }
        let output = try await commands.runGit(
            arguments: arguments,
            in: repository,
            allowedExitCodes: selection.file.isUntracked ? [0, 1] : [0],
            outputPolicy: .truncate(maximumBytes: maximumBytes)
        )
        return GitOutputParser.diff(
            output.stdoutString,
            truncated: output.wasTruncated,
            maximumLineCount: maximumLineCount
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

    private func mutate(
        success: String,
        refresh refreshScopes: GitRefreshScope,
        operation: @escaping (GitRepository) async throws -> Void
    ) async {
        guard let repository else {
            lastError = GitRuntimeError.repositoryUnavailable.localizedDescription
            return
        }
        let generation = contextGeneration
        pendingMutationCount += 1
        isMutating = true
        do {
            try await mutationGate.acquire()
        } catch {
            finishMutationRequest()
            return
        }
        guard contextGeneration == generation, self.repository?.id == repository.id,
              !Task.isCancelled else {
            await mutationGate.release()
            finishMutationRequest()
            return
        }
        lastError = nil
        lastOperationMessage = nil
        var operationSucceeded = false
        do {
            let task = Task {
                try Task.checkCancellation()
                try await operation(repository)
            }
            activeMutationTask = task
            try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                task.cancel()
            }
            activeMutationTask = nil
            if contextGeneration == generation, self.repository?.id == repository.id {
                operationSucceeded = true
                lastOperationMessage = success
                operationMessageTask?.cancel()
                operationMessageTask = Task { [weak self] in
                    try? await Task.sleep(for: .seconds(2.5))
                    guard !Task.isCancelled, self?.lastOperationMessage == success else {
                        return
                    }
                    self?.lastOperationMessage = nil
                }
            }
        } catch is CancellationError {
            activeMutationTask = nil
        } catch {
            activeMutationTask = nil
            if contextGeneration == generation, self.repository?.id == repository.id {
                lastError = error.localizedDescription
            }
        }
        if operationSucceeded,
           contextGeneration == generation,
           self.repository?.id == repository.id {
            refreshTask?.cancel()
            refreshTask = nil
            refreshLoopID = UUID()
            var scopes = refreshScopes
            scopes.formUnion(pendingRefreshScopes)
            pendingRefreshScopes = []
            await performRefresh(scopes)
        }
        await mutationGate.release()
        finishMutationRequest()
        if !pendingRefreshScopes.isEmpty {
            let pending = pendingRefreshScopes
            pendingRefreshScopes = []
            requestRefresh(pending)
        }
    }

    private func finishMutationRequest() {
        pendingMutationCount = max(0, pendingMutationCount - 1)
        isMutating = pendingMutationCount > 0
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
        guard headChanged else { return }
        historyIsLoaded = false
        referencesAreLoaded = false
        commits = []
        branches = []
        switch section {
        case .changes:
            break
        case .history:
            requestRefresh(.history)
        case .branches:
            requestRefresh(.references)
        }
    }

    private static func boundedText(
        _ value: String,
        maximumLineCount: Int
    ) -> (value: String, wasTruncated: Bool) {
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

    private func scheduleObservedRefresh() {
        refreshDebounceTask?.cancel()
        refreshDebounceTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled, let self else { return }
            self.requestRefresh([.status, .selectedDiff])
        }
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
            watcher = GitFileSystemWatcher(
                paths: [repository.root, repository.gitDirectory]
            ) { [weak self] in
                Task { @MainActor [weak self] in
                    self?.scheduleObservedRefresh()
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
                self.requestRefresh([.status, .selectedDiff])
            }
        }
    }

    private func startRemoteMonitor(_ repository: GitRepository) {
        stopRemoteMonitor()
        remoteMonitorRepositoryID = repository.id
        remoteMonitorHash = nil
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
                        let record = try GitRemoteMonitorRecord.parse(line)
                        switch record {
                        case .unchanged(let hash):
                            self.remoteMonitorHash = hash
                        case .changed(let hash, let snapshot):
                            guard hash != self.remoteMonitorHash else { continue }
                            self.remoteMonitorHash = hash
                            self.handleObservedStatus(snapshot)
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
        remoteMonitorHash = nil
        if let supervisor {
            Task { await supervisor.stop(gracePeriod: .zero) }
        }
    }
}

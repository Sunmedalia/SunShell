import Foundation
import Observation
import TaskShellCore

private actor GitMutationGate {
    private var isLocked = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func acquire() async {
        if !isLocked {
            isLocked = true
            return
        }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    func release() {
        if waiters.isEmpty {
            isLocked = false
        } else {
            waiters.removeFirst().resume()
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
    private(set) var isDiscovering = false
    private(set) var isRefreshing = false
    private(set) var isLoadingDiff = false
    private(set) var isLoadingHistory = false
    private(set) var isMutating = false
    private(set) var hasMoreHistory = true
    private(set) var lastError: String?
    private(set) var lastOperationMessage: String?
    var section: GitInspectorSection = .changes
    var commitMessage = ""

    @ObservationIgnored var onRepositoryEntered: ((GitRepository) -> Void)?

    @ObservationIgnored private let commands = GitCommandService()
    @ObservationIgnored private let mutationGate = GitMutationGate()
    @ObservationIgnored private var discoveryTask: Task<Void, Never>?
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    @ObservationIgnored private var diffTask: Task<Void, Never>?
    @ObservationIgnored private var historyTask: Task<Void, Never>?
    @ObservationIgnored private var operationMessageTask: Task<Void, Never>?
    @ObservationIgnored private var watcher: GitFileSystemWatcher?
    @ObservationIgnored private var watcherRepositoryID: String?
    @ObservationIgnored private var localPollTask: Task<Void, Never>?
    @ObservationIgnored private var refreshDebounceTask: Task<Void, Never>?
    @ObservationIgnored private var remoteMonitor: RemoteAgentProcessSupervisor?
    @ObservationIgnored private var remoteMonitorTask: Task<Void, Never>?
    @ObservationIgnored private var remoteMonitorRepositoryID: String?
    @ObservationIgnored private var remoteMonitorHash: String?
    @ObservationIgnored private var contextGeneration = UUID()
    @ObservationIgnored private var diffGeneration = UUID()
    @ObservationIgnored private var panelIsVisible = false
    @ObservationIgnored private var applicationIsActive = true
    @ObservationIgnored private var directoryOverrides: [UUID: String] = [:]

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
            return
        }

        context = newContext
        contextGeneration = UUID()
        let generation = contextGeneration
        discoveryTask?.cancel()
        refreshTask?.cancel()
        diffTask?.cancel()
        historyTask?.cancel()
        operationMessageTask?.cancel()
        lastOperationMessage = nil
        selectedChange = nil
        diff = .empty
        selectedCommitID = nil
        commitDetail = ""
        lastError = nil
        isRefreshing = false
        isLoadingDiff = false
        isLoadingHistory = false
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
                await self.refreshNow(includeHistory: true)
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
    }

    func setApplicationActive(_ active: Bool) {
        applicationIsActive = active
        updateMonitoring()
    }

    func refresh() {
        refreshTask?.cancel()
        refreshTask = Task { [weak self] in
            await self?.refreshNow(includeHistory: true)
        }
    }

    func selectChange(_ selection: GitChangeSelection) {
        selectedChange = selection
        diffGeneration = UUID()
        let generation = diffGeneration
        diffTask?.cancel()
        diff = .empty
        isLoadingDiff = true
        diffTask = Task { [weak self] in
            guard let self, let repository = self.repository else { return }
            do {
                let document = try await self.loadDiff(selection, repository: repository)
                guard !Task.isCancelled, self.diffGeneration == generation,
                      self.selectedChange == selection else {
                    return
                }
                self.diff = document
                self.isLoadingDiff = false
            } catch {
                guard self.diffGeneration == generation else { return }
                self.diff = .empty
                self.isLoadingDiff = false
                self.lastError = error.localizedDescription
            }
        }
    }

    func selectCommit(_ commit: GitCommit) {
        selectedCommitID = commit.hash
        commitDetail = ""
        let requestedHash = commit.hash
        let generation = contextGeneration
        Task { [weak self] in
            guard let self, let repository = self.repository else { return }
            do {
                let output = try await self.commands.runGit(
                    arguments: [
                        "--no-pager", "show",
                        "--no-color", "--no-ext-diff", "--no-textconv",
                        "--find-renames", "--binary",
                        "--stat", "--format=fuller", requestedHash
                    ],
                    in: repository
                )
                guard self.contextGeneration == generation,
                      self.repository?.id == repository.id,
                      self.selectedCommitID == requestedHash else {
                    return
                }
                self.commitDetail = output.stdoutString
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
        await mutate(success: String(localized: "Staged \(file.path)")) { repository in
            let paths = [file.path, file.originalPath].compactMap { $0 }
            _ = try await self.commands.runGit(
                arguments: ["add", "--"] + paths,
                in: repository
            )
        }
    }

    func unstage(_ file: GitFileStatus) async {
        let unbornBranch = status.branch.oid == nil
        await mutate(success: String(localized: "Unstaged \(file.path)")) { repository in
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
        await mutate(success: String(localized: "Staged all changes")) { repository in
            _ = try await self.commands.runGit(arguments: ["add", "--all"], in: repository)
        }
    }

    func unstageAll() async {
        let unbornBranch = status.branch.oid == nil
        await mutate(success: String(localized: "Unstaged all changes")) { repository in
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
        await mutate(success: String(localized: "Discarded changes in \(file.path)")) { repository in
            _ = try await self.commands.runGit(
                arguments: ["restore", "--worktree", "--", file.path],
                in: repository
            )
        }
    }

    func deleteUntrackedFile(_ file: GitFileStatus) async {
        guard file.isUntracked else { return }
        await mutate(success: String(localized: "Deleted \(file.path)")) { repository in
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
        await mutate(success: success) { repository in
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
        await mutate(success: String(localized: "Fetch completed")) { repository in
            _ = try await self.commands.runGit(
                arguments: ["fetch", "--all", "--prune"],
                in: repository,
                timeout: 120
            )
        }
    }

    func pullFastForwardOnly() async {
        await mutate(success: String(localized: "Pull completed")) { repository in
            _ = try await self.commands.runGit(
                arguments: ["pull", "--ff-only"],
                in: repository,
                timeout: 120
            )
        }
    }

    func push(remote requestedRemote: String? = nil) async {
        await mutate(success: String(localized: "Push completed")) { repository in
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
        await mutate(success: String(localized: "Switched to \(name)")) { repository in
            _ = try await self.commands.runGit(
                arguments: ["switch", "-c", name],
                in: repository
            )
        }
    }

    func switchBranch(_ branch: GitBranch) async {
        guard !branch.isCurrent else { return }
        await mutate(success: String(localized: "Switched to \(branch.shortName)")) { repository in
            let arguments = branch.isRemote
                ? ["switch", "--track", branch.shortName]
                : ["switch", "--", branch.shortName]
            _ = try await self.commands.runGit(arguments: arguments, in: repository)
        }
    }

    func deleteBranch(_ branch: GitBranch) async {
        guard !branch.isRemote, !branch.isCurrent else { return }
        await mutate(success: String(localized: "Deleted branch \(branch.shortName)")) { repository in
            _ = try await self.commands.runGit(
                arguments: ["branch", "-d", "--", branch.shortName],
                in: repository
            )
        }
    }

    func shutdown() {
        discoveryTask?.cancel()
        refreshTask?.cancel()
        diffTask?.cancel()
        historyTask?.cancel()
        operationMessageTask?.cancel()
        refreshDebounceTask?.cancel()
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

    private func refreshNow(includeHistory: Bool) async {
        guard let repository else { return }
        let generation = contextGeneration
        isRefreshing = true
        lastError = nil
        do {
            let statusOutput = try await commands.runGit(
                arguments: [
                    "status", "--porcelain=v2", "-z", "--branch",
                    "--untracked-files=all"
                ],
                in: repository
            )
            let newStatus = try GitOutputParser.status(statusOutput.stdout)
            let branchOutput = try await commands.runGit(
                arguments: [
                    "for-each-ref",
                    "--format=%(refname)%00%(refname:short)%00%(objectname)%00"
                        + "%(upstream:short)%00%(upstream:track)%00%(HEAD)%00"
                        + "%(subject)%00%(objecttype)%00",
                    "refs/heads", "refs/remotes"
                ],
                in: repository
            )
            let remoteOutput = try await commands.runGit(
                arguments: ["remote"],
                in: repository
            )
            guard contextGeneration == generation, self.repository?.id == repository.id else {
                return
            }
            let statusChanged = status != newStatus
            status = newStatus
            branches = GitOutputParser.branches(branchOutput.stdout)
            remotes = remoteOutput.stdoutString.split(whereSeparator: \.isNewline).map(String.init)
            reconcileSelection()
            if statusChanged, let selectedChange {
                selectChange(selectedChange)
            }
            if includeHistory {
                await loadHistory(reset: true)
            }
        } catch is CancellationError {
            return
        } catch {
            guard contextGeneration == generation else { return }
            lastError = error.localizedDescription
        }
        guard contextGeneration == generation else { return }
        isRefreshing = false
    }

    private func refreshStatusOnly() async {
        guard let repository else { return }
        let generation = contextGeneration
        do {
            let output = try await commands.runGit(
                arguments: [
                    "status", "--porcelain=v2", "-z", "--branch",
                    "--untracked-files=all"
                ],
                in: repository
            )
            let newStatus = try GitOutputParser.status(output.stdout)
            guard contextGeneration == generation, self.repository?.id == repository.id else {
                return
            }
            let statusChanged = status != newStatus
            let branchChanged = status.branch != newStatus.branch
            let historyIsStale = newStatus.branch.oid != commits.first?.hash
            status = newStatus
            reconcileSelection()
            if branchChanged || historyIsStale {
                await refreshNow(includeHistory: true)
            }
            if statusChanged, let selectedChange {
                selectChange(selectedChange)
            }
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
                allowedExitCodes: [0, 128]
            )
            let loaded = output.status == 0 ? GitOutputParser.log(output.stdout) : []
            guard contextGeneration == generation, self.repository?.id == repository.id else {
                return
            }
            commits = reset ? loaded : commits + loaded
            hasMoreHistory = loaded.count == 100
        } catch {
            guard contextGeneration == generation else { return }
            lastError = error.localizedDescription
        }
        guard contextGeneration == generation else { return }
        isLoadingHistory = false
    }

    private func loadDiff(
        _ selection: GitChangeSelection,
        repository: GitRepository
    ) async throws -> GitDiffDocument {
        let common = [
            "--no-color", "--no-ext-diff", "--no-textconv", "--find-renames", "--binary"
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
            allowedExitCodes: selection.file.isUntracked ? [0, 1] : [0]
        )
        return GitOutputParser.diff(output.stdoutString)
    }

    private func applyHunk(_ hunk: GitDiffHunk, cached: Bool, reverse: Bool) async {
        await mutate(success: reverse
                     ? String(localized: "Hunk unstaged")
                     : String(localized: "Hunk staged")) { repository in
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
        operation: @escaping (GitRepository) async throws -> Void
    ) async {
        guard let repository else {
            lastError = GitRuntimeError.repositoryUnavailable.localizedDescription
            return
        }
        let generation = contextGeneration
        await mutationGate.acquire()
        isMutating = true
        lastError = nil
        lastOperationMessage = nil
        do {
            try await operation(repository)
            if contextGeneration == generation, self.repository?.id == repository.id {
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
        } catch {
            if contextGeneration == generation, self.repository?.id == repository.id {
                lastError = error.localizedDescription
            }
        }
        isMutating = false
        await mutationGate.release()
        guard contextGeneration == generation, self.repository?.id == repository.id else {
            return
        }
        await refreshNow(includeHistory: true)
    }

    private func reconcileSelection() {
        guard let selection = selectedChange else { return }
        guard let updated = status.files.first(where: { $0.path == selection.file.path }) else {
            selectedChange = nil
            diff = .empty
            return
        }
        let remainsAvailable = selection.area == .staged
            ? updated.hasStagedChanges
            : updated.hasWorkingTreeChanges
        guard remainsAvailable else {
            selectedChange = nil
            diff = .empty
            return
        }
        selectedChange = GitChangeSelection(file: updated, area: selection.area)
    }

    private func scheduleObservedRefresh() {
        refreshDebounceTask?.cancel()
        refreshDebounceTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled, let self else { return }
            await self.refreshStatusOnly()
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
                try? await Task.sleep(for: .seconds(2))
                guard !Task.isCancelled, let self,
                      self.panelIsVisible,
                      self.applicationIsActive,
                      self.repository?.id == repository.id else {
                    return
                }
                await self.refreshStatusOnly()
            }
        }
    }

    private func startRemoteMonitor(_ repository: GitRepository) {
        stopRemoteMonitor()
        remoteMonitorRepositoryID = repository.id
        remoteMonitorHash = nil
        let supervisor = RemoteAgentProcessSupervisor(
            outputFormat: .lines,
            maximumLineBytes: 64 * 1_024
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
                    case .stdoutLine(let hash):
                        guard hash != self.remoteMonitorHash else { continue }
                        self.remoteMonitorHash = hash
                        self.scheduleObservedRefresh()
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

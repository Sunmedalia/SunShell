import AppKit
import Foundation
import Observation
import TaskShellCitadel
import TaskShellCore

enum ConsoleSection: String, CaseIterable, Identifiable, Sendable {
    case overview
    case connections
    case workspaces
    case sshKeys
    case aiAgents

    var id: String { rawValue }
}

enum AppDestination: Equatable, Sendable {
    case console(ConsoleSection)
    case workspace(UUID)
}

/// Menu-command requests routed into the console view, which owns the sheet
/// and focus state those commands act on.
enum ConsoleCommandRequest: Equatable, Sendable {
    case focusSearch
    case createResource
}

/// A non-web link reported by a terminal, awaiting explicit confirmation.
struct PendingTerminalLinkOpen: Identifiable, Equatable {
    let id = UUID()
    let sessionID: UUID
    let url: URL
}

enum ConnectionGroupFilter: Hashable, Sendable {
    case all
    case favorites
    case ungrouped
    case group(UUID)
}

enum PendingForwardClose: Equatable {
    case pane(UUID)
    case tab(UUID)
}

struct PendingRemoteAgentClose: Equatable {
    enum Target: Equatable {
        case pane(UUID)
        case tab(UUID)
    }

    var workspaceID: UUID
    var target: Target
    var sessionIDs: Set<UUID>

    static func pane(_ id: UUID, workspaceID: UUID) -> Self {
        .init(workspaceID: workspaceID, target: .pane(id), sessionIDs: [id])
    }

    static func tab(_ id: UUID, workspaceID: UUID, sessionIDs: Set<UUID>) -> Self {
        .init(workspaceID: workspaceID, target: .tab(id), sessionIDs: sessionIDs)
    }
}

struct FileEditorWindowSession: Identifiable, Equatable {
    let session: TerminalSession
    let host: HostProfile?
    let jumpHosts: [HostProfile]
    let path: String

    var id: UUID { session.id }
    var title: String {
        let name = URL(fileURLWithPath: path).lastPathComponent
        return name.isEmpty ? String(localized: "File Editor") : name
    }
}

/// Pure dock resolution for the current drag. Never mutates workspace state.
struct DockDropResolution: Equatable {
    var previewPaneID: UUID
    var targetTabID: UUID
    var targetPaneID: UUID
}

@MainActor @Observable
final class AppModel {
    var archive = WorkspaceArchive(workspaces: []) {
        didSet { archiveGeneration &+= 1 }
    }
    /// Monotonic archive version. Memoized derived collections read this
    /// observable property, so views depending on them are still invalidated
    /// by every archive mutation — they just skip the recompute when nothing
    /// changed between body passes.
    private(set) var archiveGeneration: UInt64 = 0
    @ObservationIgnored private var memoStore: [String: (generation: UInt64, inputs: AnyHashable, value: Any)] = [:]

    /// Generation-keyed memo for collections derived from `archive`. Values
    /// are recomputed at most once per archive mutation per distinct input.
    private func memoized<Input: Hashable, Value>(
        _ key: String, inputs: Input, _ compute: () -> Value
    ) -> Value {
        let generation = archiveGeneration
        if let entry = memoStore[key], entry.generation == generation,
           entry.inputs == AnyHashable(inputs), let value = entry.value as? Value {
            return value
        }
        let value = compute()
        memoStore[key] = (generation, AnyHashable(inputs), value)
        return value
    }

    /// Wrapper for memoized optionals. `memoStore` erases values to `Any`, and
    /// round-tripping a bare `Optional` through that erasure is subtle enough
    /// that a silent permanent memo miss would go unnoticed.
    private struct Memoized<Value> { var value: Value }

    /// Everything `selectedWorkspace` derives from: the workspace itself
    /// (covered by `archiveGeneration`) plus the transient selection overrides.
    private struct SelectedWorkspaceKey: Hashable {
        var workspaceID: UUID?
        var selectionGeneration: UInt64
    }

    private struct WorkspaceActivityIndexKey: Hashable {
        var runtimeGeneration: UInt64
        var forwardGeneration: UInt64
        var recordingGeneration: UInt64
        var agentGeneration: UInt64
    }

    /// Number of times `selectedWorkspace` actually rebuilt the workspace
    /// value. Only the memo-miss path bumps it, so tests can assert that a
    /// drag or a repeated read does not re-derive.
    @ObservationIgnored private(set) var selectedWorkspaceDeriveCount: UInt64 = 0
    @ObservationIgnored private(set) var workspaceActivityIndexDeriveCount: UInt64 = 0

    private var selectedWorkspaceKey: SelectedWorkspaceKey {
        .init(workspaceID: selectedWorkspaceID, selectionGeneration: interaction.selectionGeneration)
    }
    var selectedWorkspaceID: UUID?
    var destination: AppDestination = .console(.overview)
    var focusMode = false
    var sidebarVisible = UserDefaults.standard.object(forKey: "window.leftSidebarVisible") == nil
        ? true : UserDefaults.standard.bool(forKey: "window.leftSidebarVisible") {
        didSet { UserDefaults.standard.set(sidebarVisible, forKey: "window.leftSidebarVisible") }
    }
    var searchText = ""
    var notice: AppNotice?
    var banner: String? {
        get { notice?.message }
        set { notice = newValue.map { AppNotice($0, level: .error) } }
    }
    var isLoaded = false
    var hostEditorDraft: HostProfile?
    var showHostEditor = false
    var showSSHImport = false
    var importCandidates: [HostProfile] = []
    var pendingForwardRestoreIDs: Set<UUID> = []
    var pendingWorkspaceRestoreID: UUID?
    var pendingForwardClose: PendingForwardClose?
    private var pendingForwardCloseWorkspaceID: UUID?
    var pendingRemoteAgentClose: PendingRemoteAgentClose?
    var pendingRemoteAgentRestoreIDs: Set<UUID> = []
    var showSaveTemplate = false
    var templateNameDraft = ""
    var templateToRename: Workspace?
    var templateToDelete: Workspace?
    var templateToOverwrite: Workspace?
    var showCommandPalette = false
    var consoleCommandRequest: ConsoleCommandRequest?
    var zoomedPaneID: UUID?
    /// Terminal-experience prompts and indicators.
    var pendingLinkOpen: PendingTerminalLinkOpen?
    var pendingPaste: PendingTerminalPaste?
    var tabBellBadges: Set<UUID> = []
    var connectionTestStates: [UUID: ConnectionTestState] = [:]
    private(set) var fileEditorWindows: [UUID: FileEditorWindowSession] = [:]
    let runtimes = TerminalRuntimeRegistry()
    let interaction = WorkspaceInteractionState()
    let titles = SessionTitleCache()
    let sftp = SFTPManager()
    let localFiles = LocalFileBrowserManager()
    let forwards = ForwardManager()
    let recordings = RecordingCoordinator()
    let privateKeyInspections = SSHPrivateKeyInspectionService()
    let ai = AIManager()
    let agents = AgentManager()
    let git = GitManager()
    let agentAPIProfiles = AgentAPIProfileManager()
    let credentialPrompts: CredentialPromptCoordinator
    let hostKeyPrompts: HostKeyApprovalCoordinator
    private let store: any WorkspaceStoring
    private let appearance: AppearanceController
    private let terminalDefaults: UserDefaults
    private let persistenceRetryPolicy: PersistenceRetryPolicy
    private let hostKeyStore: HostKeyStore
    private let sshPool: CitadelConnectionPool
    private var preparedWorkspaceRestoreIDs: Set<UUID> = []
    private var connectionTestTasks: [UUID: Task<Void, Never>] = [:]
    private var tabDragToken = UUID()
    private var tabHoverTask: Task<Void, Never>?
    private var dragOriginalActiveTabID: UUID?
    @ObservationIgnored private var dockPreviewResizeToken:
        TerminalInteractiveResizeCoordinator.Token?
    private var activeTabPersistenceTasks: [UUID: Task<Void, Never>] = [:]
    private var pendingRemoteAgentInitialPrompts: [UUID: String] = [:]
    private var applicationIsActive = true
    private var gitAutoOpenSuppressions: [UUID: String] = [:]

    init(
        appearance: AppearanceController = AppearanceController(),
        terminalDefaults: UserDefaults = .standard,
        store: any WorkspaceStoring = WorkspaceStore(),
        persistenceRetryPolicy: PersistenceRetryPolicy = .standard
    ) {
        self.appearance = appearance
        self.terminalDefaults = terminalDefaults
        self.store = store
        self.persistenceRetryPolicy = persistenceRetryPolicy
        let hostKeys = HostKeyStore()
        hostKeyStore = hostKeys
        credentialPrompts = CredentialPromptCoordinator()
        hostKeyPrompts = HostKeyApprovalCoordinator(hostKeyStore: hostKeys)
        let pool = CitadelConnectionPool(
            credentialProvider: credentialPrompts,
            hostKeyStore: hostKeys,
            approvalHandler: hostKeyPrompts
        )
        sshPool = pool
        runtimes.configureManagedSSH(pool: pool,
                                     credentialProvider: credentialPrompts,
                                     hostKeyStore: hostKeys,
                                     approvalHandler: hostKeyPrompts)
        agents.configureOpenSSHAskPass(
            credentialProvider: credentialPrompts,
            hostKeyApprovalHandler: hostKeyPrompts
        )
        sftp.configureOpenSSHAskPass(
            credentialProvider: credentialPrompts,
            hostKeyApprovalHandler: hostKeyPrompts
        )
        sftp.configureCitadelPool(pool)
        forwards.configureOpenSSHAskPass(
            credentialProvider: credentialPrompts,
            hostKeyApprovalHandler: hostKeyPrompts
        )
        forwards.configureCitadelPool(pool)
        git.configureOpenSSHAskPass(
            credentialProvider: credentialPrompts,
            hostKeyApprovalHandler: hostKeyPrompts
        )
        git.onRepositoryEntered = { [weak self] repository in
            guard let self, self.activeSession?.id == repository.sessionID else { return }
            if let suppressedRepository = self.gitAutoOpenSuppressions[repository.sessionID] {
                if suppressedRepository == "*" || suppressedRepository == repository.id {
                    self.gitAutoOpenSuppressions[repository.sessionID] = repository.id
                    return
                }
                self.gitAutoOpenSuppressions.removeValue(forKey: repository.sessionID)
            }
            if self.selectedWorkspace?.activeInspector != .git {
                self.activateInspector(.git, userInitiated: false)
            }
        }
        credentialPrompts.onSecretStored = { [weak self] owner, secretID, storage in
            guard let self else { return }
            switch owner {
            case .host(let hostID):
                guard let index = self.archive.hosts.firstIndex(where: { $0.id == hostID }) else {
                    return
                }
                self.archive.hosts[index].authentication.secretID = secretID
                self.archive.hosts[index].authentication.secretStorage = storage
            case .privateKey(let privateKeyID):
                guard let index = self.archive.sshPrivateKeys.firstIndex(where: {
                    $0.id == privateKeyID
                }) else {
                    return
                }
                self.archive.sshPrivateKeys[index].secretID = secretID
                self.archive.sshPrivateKeys[index].secretStorage = storage
                self.archive.sshPrivateKeys[index].updatedAt = .now
            }
            self.scheduleSave()
        }
        credentialPrompts.onRequest = { [weak self] hostID, _ in
            self?.runtimes.setManagedState(forHostID: hostID, .awaitingCredential)
        }
        credentialPrompts.onResolved = { [weak self] hostID in
            self?.runtimes.setManagedState(forHostID: hostID, .connecting(stage: String(localized: "authenticating")))
        }
        hostKeyPrompts.onRequest = { [weak self] request in
            guard let self, let host = self.archive.hosts.first(where: {
                $0.host.caseInsensitiveCompare(request.host) == .orderedSame && $0.port == request.port
            }) else { return }
            self.runtimes.setManagedState(forHostID: host.id, .awaitingHostTrust)
        }
        hostKeyPrompts.onResolved = { [weak self] request in
            guard let self, let host = self.archive.hosts.first(where: {
                $0.host.caseInsensitiveCompare(request.host) == .orderedSame && $0.port == request.port
            }) else { return }
            self.runtimes.setManagedState(forHostID: host.id, .connecting(stage: String(localized: "validating host key")))
        }
        hostKeyPrompts.onError = { [weak self] in self?.banner = $0 }
        agents.onEvent = { [weak self] event in
            let isSidebarAgent = self?.agents.sessions.first {
                $0.id == event.sessionID
            }?.backend == .sunShellNative
            switch event.kind {
            case .approvalRequested:
                AgentNotifications.post(
                    sessionID: event.sessionID,
                    title: isSidebarAgent
                        ? String(localized: "AI Agent needs approval")
                        : String(localized: "Remote Agent needs approval"),
                    body: isSidebarAgent
                        ? String(localized: "Review the operation in Sidebar AI before continuing.")
                        : String(localized: "Review the frozen operation in SunShell before continuing.")
                )
            case .turnCompleted:
                AgentNotifications.post(
                    sessionID: event.sessionID,
                    title: isSidebarAgent
                        ? String(localized: "AI Agent completed")
                        : String(localized: "Remote Agent completed"),
                    body: isSidebarAgent
                        ? String(localized: "The Sidebar AI task finished.")
                        : String(localized: "The remote task finished.")
                )
                Task { await self?.refreshAgentGitStatus(event.sessionID) }
            default:
                break
            }
        }
        agents.onSessionStateChanged = { [weak self] sessionID, state in
            switch state {
            case .completed:
                guard self?.agents.sessions.first(where: { $0.id == sessionID })?.experience == .terminal else {
                    return
                }
                AgentNotifications.post(sessionID: sessionID,
                                        title: String(localized: "Remote Agent completed"),
                                        body: String(localized: "The remote task finished."))
            case .failed:
                let isSidebarAgent = self?.agents.sessions.first {
                    $0.id == sessionID
                }?.backend == .sunShellNative
                AgentNotifications.post(sessionID: sessionID,
                                        title: isSidebarAgent
                                            ? String(localized: "AI Agent failed")
                                            : String(localized: "Remote Agent failed"),
                                        body: isSidebarAgent
                                            ? String(localized: "Open Sidebar AI for details.")
                                            : String(localized: "Open the Agent inspector for details."))
            default:
                break
            }
        }
        sftp.onJobsChanged = { [weak self] jobs in
            guard let self else { return }
            self.archive.transferJobs = jobs; self.scheduleSave()
        }
        sftp.onDirectoryChanged = { [weak self] sessionID, path in
            self?.updateSessionAnywhere(sessionID) { value in var copy = value; copy.sftpDirectory = path; return copy }
        }
        sftp.appHostResolver = { [weak self] in self?.resolvedHost($0) }
        sftp.appJumpResolver = { [weak self] in
            guard let self else { return [] }
            return self.resolvedJumpHosts(for: $0)
        }
        forwards.onRestoreIntentChanged = { [weak self] id, requested in
            guard let self, let index = self.archive.portForwards.firstIndex(where: { $0.id == id }) else { return }
            self.archive.portForwards[index].restoreRequested = requested; self.scheduleSave()
        }
        runtimes.onOutput = { [weak self] sessionID, data in
            self?.recordings.enqueueOutput(sessionID: sessionID, data: data)
        }
        runtimes.shouldCaptureOutput = { [weak self] sessionID in
            // Runs for every PTY chunk, so it must not touch observed state.
            self?.recordings.isRecording(sessionID) ?? false
        }
        runtimes.onResize = { [weak self] sessionID, columns, rows in
            self?.recordings.enqueueResize(sessionID: sessionID, columns: columns, rows: rows)
        }
        runtimes.onWillStop = { [weak self] sessionID in
            self?.recordings.stopIfNeeded(sessionID)
            self?.pendingRemoteAgentInitialPrompts[sessionID] = nil
        }
        // OSC title/directory reports arrive per shell command; they settle in
        // the title cache and reach the archive only on its debounced flush.
        runtimes.onTitleChanged = { [weak self] sessionID, title in
            guard let self, !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
            self.titles.setTitle(title, for: sessionID)
        }
        runtimes.onDirectoryChanged = { [weak self] snapshot in
            guard let self,
                  !snapshot.directory.isEmpty,
                  self.runtimes.directoryState(for: snapshot.identity.sessionID)?.identity
                    == snapshot.identity else { return }
            self.titles.setDirectory(snapshot)
            if self.activeSession?.id == snapshot.identity.sessionID {
                self.synchronizeGitContext()
            }
        }
        titles.onFlush = { [weak self] sessionID, title, directory in
            self?.updateSessionAndTab(sessionID, title: title, directory: directory)
        }
        runtimes.onBell = { [weak self] sessionID in
            guard let self else { return }
            let defaults = UserDefaults.standard
            if defaults.object(forKey: "terminalAudibleBell") == nil
                || defaults.bool(forKey: "terminalAudibleBell") {
                NSSound.beep()
            }
            guard isWorkspaceOpen, let workspace = selectedWorkspace,
                  let tab = workspace.tabs.first(where: {
                      $0.paneTree.terminalIDs.contains(sessionID)
                  }), tab.id != workspace.activeTabID else { return }
            tabBellBadges.insert(tab.id)
        }
        runtimes.onLinkOpenRequested = { [weak self] sessionID, link in
            guard let self else { return }
            switch TerminalLinkPolicy.decision(for: link) {
            case .open(let url):
                NSWorkspace.shared.open(url)
            case .confirm(let url):
                pendingLinkOpen = PendingTerminalLinkOpen(sessionID: sessionID, url: url)
            case .reject:
                showNotice(
                    String(localized: "The terminal reported a link that could not be parsed."),
                    level: .warning
                )
            }
        }
        runtimes.onPasteConfirmationNeeded = { [weak self] pending in
            self?.pendingPaste = pending
        }
        runtimes.onRemoteAgentReady = { [weak self] sessionID in
            guard let self else { return }
            if case .remoteAgent(let launch) = self.session(sessionID)?.launchIntent,
               let agentSessionID = launch.agentSessionID {
                Task { await self.agents.markTerminalSession(agentSessionID, state: .running) }
            }
            guard let prompt = self.pendingRemoteAgentInitialPrompts.removeValue(forKey: sessionID) else { return }
            let safe = Self.sanitizeTerminalAgentPrompt(prompt)
            guard !safe.isEmpty else { return }
            _ = self.runtimes.send("\u{1B}[200~\(safe)\u{1B}[201~\r", to: sessionID)
        }
        runtimes.onStateChanged = { [weak self] sessionID, state in
            guard let self else { return }
            if case .exited = state {
                self.recordings.stopIfNeeded(sessionID)
                self.forwards.stopAll(sessionID: sessionID, forwards: self.archive.portForwards,
                                      clearRestoreIntent: false)
            } else if case .failed = state {
                self.recordings.stopIfNeeded(sessionID)
                self.forwards.stopAll(sessionID: sessionID, forwards: self.archive.portForwards,
                                      clearRestoreIntent: false)
            } else if case .blocked = state {
                self.recordings.stopIfNeeded(sessionID)
                self.forwards.stopAll(sessionID: sessionID, forwards: self.archive.portForwards,
                                      clearRestoreIntent: false)
            }
            if self.activeSession?.id == sessionID {
                self.synchronizeGitContext()
            }
            guard case .remoteAgent(let launch) = self.session(sessionID)?.launchIntent,
                  let agentSessionID = launch.agentSessionID else { return }
            let agentState: AgentSessionState?
            switch (state, launch.persistence) {
            case (.exited, .direct): agentState = .completed
            case (.failed, .direct), (.blocked, _): agentState = .failed
            case (.exited, .tmux), (.failed, .tmux): agentState = .idle
            default: agentState = nil
            }
            if let agentState {
                Task { await self.agents.markTerminalSession(agentSessionID, state: agentState) }
            }
        }
        appearance.onAppearanceChanged = { [weak self] in
            self?.refreshTerminalAppearanceProfile()
        }
        refreshTerminalAppearanceProfile()
    }

    var selectedWorkspace: Workspace? {
        get {
            // Read the key unconditionally so the dependency is registered even
            // when no workspace is selected. Deriving this eagerly used to copy
            // the whole tab/pane tree several times per body pass.
            let key = selectedWorkspaceKey
            return memoized("selectedWorkspace", inputs: key) {
                PerformanceSignposts.event("SelectedWorkspaceDerive")
                selectedWorkspaceDeriveCount &+= 1
                guard var workspace = archive.workspaces.first(where: { $0.id == key.workspaceID }) else {
                    return Memoized<Workspace?>(value: nil)
                }
                workspace.activeTabID = interaction.activeTabID(in: workspace)
                for index in workspace.tabs.indices {
                    workspace.tabs[index].activePaneID = interaction.activePaneID(in: workspace.tabs[index])
                }
                return Memoized(value: workspace)
            }.value
        }
        set {
            guard let newValue, let index = archive.workspaces.firstIndex(where: { $0.id == newValue.id }) else { return }
            activeTabPersistenceTasks[newValue.id]?.cancel()
            activeTabPersistenceTasks[newValue.id] = nil
            interaction.setActiveTabID(newValue.activeTabID, in: newValue)
            for tab in newValue.tabs {
                activePanePersistenceTasks[tab.id]?.cancel()
                activePanePersistenceTasks[tab.id] = nil
                interaction.setActivePaneID(tab.activePaneID, in: tab)
            }
            archive.workspaces[index] = newValue
            scheduleSave()
            Task { @MainActor [weak self] in self?.synchronizeGitContext() }
        }
    }
    var isWorkspaceOpen: Bool {
        if case .workspace = destination { return true }
        return false
    }
    var selectedConsoleSection: ConsoleSection {
        get {
            if case .console(let section) = destination { return section }
            return .overview
        }
        set {
            destination = .console(newValue)
        }
    }
    var activeTab: WorkspaceTab? { selectedWorkspace?.activeTab }
    var activeSession: TerminalSession? {
        let key = selectedWorkspaceKey
        return memoized("activeSession", inputs: key) {
            guard let tab = self.selectedWorkspace?.activeTab else {
                return Memoized<TerminalSession?>(value: nil)
            }
            return Memoized(value: tab.paneTree.session(id: tab.activePaneID))
        }.value
    }
    var activeLocalDirectory: String? {
        activeLocalDirectoryCandidates.first
    }
    var activeLocalDirectoryCandidates: [String] {
        guard let session = activeSession, session.kind == .local else { return [] }
        var values: [String] = []
        // Read the debounced mirror rather than the runtime registry: this
        // feeds an inspector, and observing `runtimes` would tie it to the
        // dictionary every terminal mutates.
        for path in [
            titles.directory(for: session),
            FileManager.default.homeDirectoryForCurrentUser.path
        ].compactMap({ $0 }) where !path.isEmpty && !values.contains(path) {
            values.append(path)
        }
        return values
    }
    /// Stored, not computed: the old computed property read UserDefaults and
    /// rebuilt both terminal themes on every access — three times per pane
    /// per body pass. `applyTerminalAppearance` (invoked by every appearance
    /// trigger) and the font mutation paths refresh it.
    private(set) var terminalAppearanceProfile = TerminalAppearanceProfile.default

    func refreshTerminalAppearanceProfile() {
        var profile = TerminalAppearanceProfile.default
        profile.fontFamily = TerminalAppearance.normalizedFontName(
            terminalDefaults.string(forKey: LegacyTerminalSettingsMigration.fontNameKey)
        )
        let size = terminalDefaults.double(forKey: LegacyTerminalSettingsMigration.fontSizeKey)
        if size > 0 { profile.fontSize = min(96, max(6, size)) }
        profile.fontThicken = terminalDefaults.bool(forKey: "terminalFontThicken")
        profile.lightTheme = appearance.theme.terminalTheme(for: .light)
        profile.darkTheme = appearance.theme.terminalTheme(for: .dark)
        profile.backgroundOpacity = appearance.backgroundOpacity
        if profile != terminalAppearanceProfile { terminalAppearanceProfile = profile }
    }
    var availableTerminalSessions: [TerminalSession] {
        selectedWorkspace?.tabs.flatMap { $0.paneTree.terminalSessions } ?? []
    }
    /// A workspace left running in the background while the console is
    /// shown. `showConsole()` never clears `selectedWorkspaceID` or stops
    /// runtimes, so returning is just a destination switch — no restore
    /// prep needed, unlike opening a workspace fresh via `openWorkspace(_:)`.
    var backgroundWorkspace: Workspace? {
        guard !isWorkspaceOpen, let id = selectedWorkspaceID else { return nil }
        return regularWorkspaces.first { $0.id == id }
    }
    func returnToBackgroundWorkspace() {
        guard let workspace = backgroundWorkspace else { return }
        destination = .workspace(workspace.id)
    }
    var regularWorkspaces: [Workspace] {
        memoized("regularWorkspaces", inputs: 0) {
            archive.workspaces.filter { !$0.isTemplate }
        }
    }
    /// Console recency ordering, memoized so list bodies and their onChange
    /// keys do not re-sort per access.
    var regularWorkspacesByRecency: [Workspace] {
        memoized("regularWorkspacesByRecency", inputs: 0) {
            regularWorkspaces.sorted { $0.updatedAt > $1.updatedAt }
        }
    }
    var workspaceTemplates: [Workspace] {
        memoized("workspaceTemplates", inputs: 0) {
            archive.workspaces.filter(\.isTemplate).sorted {
                $0.name.localizedStandardCompare($1.name) == .orderedAscending
            }
        }
    }
    var connectionGroups: [ConnectionGroup] {
        memoized("connectionGroups", inputs: 0) {
            archive.connectionGroups.sorted {
                $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
            }
        }
    }
    var sshPrivateKeys: [SSHPrivateKeyReference] {
        memoized("sshPrivateKeys", inputs: 0) {
            archive.sshPrivateKeys.sorted {
                $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
            }
        }
    }
    var connectionTags: [String] {
        memoized("connectionTags", inputs: 0) {
            Array(Set(archive.hosts.flatMap(\.tags))).sorted {
                $0.localizedCaseInsensitiveCompare($1) == .orderedAscending
            }
        }
    }
    var availableNetworkHosts: [HostProfile] {
        archive.hosts.compactMap { try? materializedHost($0) }
    }
    var filteredHosts: [HostProfile] {
        memoized("filteredHosts", inputs: searchText) {
            let sorted = archive.hosts.sorted {
                if $0.isFavorite != $1.isFavorite { return $0.isFavorite }
                return $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
            }
            guard !searchText.isEmpty else { return sorted }
            return sorted.filter {
                $0.name.localizedCaseInsensitiveContains(searchText)
                    || $0.host.localizedCaseInsensitiveContains(searchText)
                    || connectionGroupName(for: $0)?.localizedCaseInsensitiveContains(searchText) == true
                    || $0.tags.contains { $0.localizedCaseInsensitiveContains(searchText) }
            }
        }
    }

    private struct ConnectionFilterKey: Hashable {
        var query: String
        var group: ConnectionGroupFilter
        var tags: Set<String>
    }

    func filteredConnections(
        query: String,
        group: ConnectionGroupFilter,
        tags: Set<String>
    ) -> [HostProfile] {
        memoized(
            "filteredConnections",
            inputs: ConnectionFilterKey(query: query, group: group, tags: tags)
        ) {
            computeFilteredConnections(query: query, group: group, tags: tags)
        }
    }

    private func computeFilteredConnections(
        query: String,
        group: ConnectionGroupFilter,
        tags: Set<String>
    ) -> [HostProfile] {
        let matches = archive.hosts.filter { host in
            let groupMatches: Bool = switch group {
            case .all:
                true
            case .favorites:
                host.isFavorite
            case .ungrouped:
                host.groupID == nil
            case .group(let id):
                host.groupID == id
            }
            guard groupMatches, tags.allSatisfy({ selectedTag in
                host.tags.contains {
                    $0.caseInsensitiveCompare(selectedTag) == .orderedSame
                }
            }) else {
                return false
            }
            let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return true }
            return host.name.localizedCaseInsensitiveContains(trimmed)
                || host.host.localizedCaseInsensitiveContains(trimmed)
                || host.username.localizedCaseInsensitiveContains(trimmed)
                || connectionGroupName(for: host)?
                    .localizedCaseInsensitiveContains(trimmed) == true
                || host.tags.contains { $0.localizedCaseInsensitiveContains(trimmed) }
        }
        let uniqueMatches = group == .all
            ? deduplicatedConnections(matches)
            : matches
        return uniqueMatches.sorted {
            if $0.isFavorite != $1.isFavorite { return $0.isFavorite }
            return $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
    }

    /// The All Connections scope represents machines, not group membership
    /// records. Preserve the first archived profile for each terminal endpoint
    /// so legacy copies cannot produce duplicate rows or counts.
    var deduplicatedConnections: [HostProfile] {
        memoized("deduplicatedConnections", inputs: 0) {
            deduplicatedConnections(archive.hosts)
        }
    }

    private func deduplicatedConnections(_ hosts: [HostProfile]) -> [HostProfile] {
        var identities: Set<String> = []
        return hosts.filter { host in
            identities.insert(connectionIdentity(for: host)).inserted
        }
    }

    private func connectionIdentity(for host: HostProfile) -> String {
        [
            host.username.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
            host.host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
            String(host.port)
        ].joined(separator: "\u{1F}")
    }

    func connectionGroupName(for host: HostProfile) -> String? {
        guard let id = host.groupID else { return nil }
        return archive.connectionGroups.first(where: { $0.id == id })?.name
    }

    func privateKey(for host: HostProfile) -> SSHPrivateKeyReference? {
        guard let id = host.authentication.privateKeyID else { return nil }
        return archive.sshPrivateKeys.first(where: { $0.id == id })
    }

    @discardableResult
    func createConnectionGroup(name: String) throws -> ConnectionGroup {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw TaskShellError.processFailed(String(localized: "A group needs a name."))
        }
        guard !archive.connectionGroups.contains(where: {
            $0.name.caseInsensitiveCompare(trimmed) == .orderedSame
        }) else {
            throw TaskShellError.processFailed(String(localized: "A group with this name already exists."))
        }
        let group = ConnectionGroup(name: trimmed)
        archive.connectionGroups.append(group)
        scheduleSave()
        return group
    }

    func renameConnectionGroup(_ groupID: UUID, name: String) throws {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw TaskShellError.processFailed(String(localized: "A group needs a name."))
        }
        guard !archive.connectionGroups.contains(where: {
            $0.id != groupID && $0.name.caseInsensitiveCompare(trimmed) == .orderedSame
        }) else {
            throw TaskShellError.processFailed(String(localized: "A group with this name already exists."))
        }
        guard let index = archive.connectionGroups.firstIndex(where: { $0.id == groupID }) else {
            return
        }
        archive.connectionGroups[index].name = trimmed
        scheduleSave()
    }

    func deleteConnectionGroup(_ groupID: UUID) {
        archive.connectionGroups.removeAll { $0.id == groupID }
        for index in archive.hosts.indices where archive.hosts[index].groupID == groupID {
            archive.hosts[index].groupID = nil
            archive.hosts[index].group = nil
        }
        scheduleSave()
    }

    func moveHost(_ hostID: UUID, to groupID: UUID?) {
        moveHosts([hostID], to: groupID)
    }

    func moveHosts(_ hostIDs: Set<UUID>, to groupID: UUID?) {
        guard groupID == nil || archive.connectionGroups.contains(where: { $0.id == groupID }),
              !hostIDs.isEmpty else {
            return
        }
        for index in archive.hosts.indices where hostIDs.contains(archive.hosts[index].id) {
            archive.hosts[index].groupID = groupID
            archive.hosts[index].group = nil
        }
        scheduleSave()
    }

    @discardableResult
    func copyHosts(_ hostIDs: Set<UUID>, to groupID: UUID?) -> [HostProfile] {
        guard groupID == nil || archive.connectionGroups.contains(where: { $0.id == groupID }),
              !hostIDs.isEmpty else {
            return []
        }
        let sources = archive.hosts.filter { hostIDs.contains($0.id) }
        var names = archive.hosts.map(\.name)
        let copies = sources.map { source -> HostProfile in
            var copy = source
            copy.id = UUID()
            copy.name = WorkspaceTemplateService.availableName(
                source.name + String(localized: " Copy"),
                existingNames: names
            )
            names.append(copy.name)
            copy.groupID = groupID
            copy.group = nil
            copy.authentication.secretID = nil
            return copy
        }
        archive.hosts.append(contentsOf: copies)
        scheduleSave()
        return copies
    }

    func toggleHostFavorite(_ hostID: UUID) {
        guard let index = archive.hosts.firstIndex(where: { $0.id == hostID }) else { return }
        archive.hosts[index].isFavorite.toggle()
        scheduleSave()
    }

    func setHostsFavorite(_ hostIDs: Set<UUID>, isFavorite: Bool) {
        guard !hostIDs.isEmpty else { return }
        for index in archive.hosts.indices where hostIDs.contains(archive.hosts[index].id) {
            archive.hosts[index].isFavorite = isFavorite
        }
        scheduleSave()
    }

    func connectionReferences(for hostIDs: Set<UUID>) -> [Workspace] {
        guard !hostIDs.isEmpty else { return [] }
        return regularWorkspaces.filter { workspace in
            workspace.tabs.flatMap(\.paneTree.terminalSessions).contains { session in
                if case .ssh(let hostID) = session.kind {
                    return hostIDs.contains(hostID)
                }
                return false
            }
        }
    }

    func privateKeyReferences(_ keyID: UUID) -> [HostProfile] {
        archive.hosts.filter {
            $0.authentication.privateKeyID == keyID
        }.sorted {
            $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
    }

    func saveSSHPrivateKey(
        _ source: SSHPrivateKeyReference,
        secret: String?,
        rememberCredential: Bool,
        saveInKeychain: Bool
    ) throws {
        let existing = archive.sshPrivateKeys.first(where: { $0.id == source.id })
        var saved = source.normalized()
        guard !saved.name.isEmpty, !saved.filePath.isEmpty else {
            throw TaskShellError.processFailed(String(localized: "A key name and file are required."))
        }
        guard !archive.sshPrivateKeys.contains(where: {
            $0.id != saved.id && $0.name.caseInsensitiveCompare(saved.name) == .orderedSame
        }) else {
            throw TaskShellError.processFailed(String(localized: "An SSH key with this name already exists."))
        }
        guard !archive.sshPrivateKeys.contains(where: {
            $0.id != saved.id && $0.normalized().filePath == saved.filePath
        }) else {
            throw TaskShellError.processFailed(String(localized: "This private key file is already managed."))
        }
        let inspection = SSHPrivateKeyInspector.inspect(filePath: saved.filePath)
        guard inspection.health.isUsable else {
            throw TaskShellError.processFailed(privateKeyHealthMessage(inspection.health))
        }
        saved.algorithm = inspection.algorithm
        saved.fingerprint = inspection.fingerprint
        saved.updatedAt = .now
        saved = try PrivateKeyCredentialPersistence.applying(
            to: saved,
            existing: existing,
            secret: secret,
            rememberCredential: rememberCredential,
            targetStorage: saveInKeychain ? .keychain : .sunShell
        )
        if let index = archive.sshPrivateKeys.firstIndex(where: { $0.id == saved.id }) {
            archive.sshPrivateKeys[index] = saved
        } else {
            archive.sshPrivateKeys.append(saved)
        }
        for host in privateKeyReferences(saved.id) {
            sftp.invalidateHost(host.id)
            Task { await sshPool.invalidate(hostID: host.id) }
        }
        scheduleSave()
        showNotice(String(localized: "SSH private key saved."), level: .success)
    }

    @discardableResult
    func deleteSSHPrivateKey(_ key: SSHPrivateKeyReference) -> Bool {
        let references = privateKeyReferences(key.id)
        guard references.isEmpty else {
            let names = references.prefix(3).map(\.name).joined(separator: ", ")
            showNotice(
                String(localized: "This SSH key is still used by \(references.count) connections: \(names)"),
                level: .warning
            )
            return false
        }
        do {
            try SSHManagedPrivateKeyStore.removeManagedKey(key)
        } catch {
            showNotice(
                String(
                    localized: "SunShell could not remove its managed private key file: \(error.localizedDescription)"
                ),
                level: .error
            )
            return false
        }
        archive.sshPrivateKeys.removeAll { $0.id == key.id }
        if let id = key.secretID {
            try? credentialStore(for: .sunShell).delete(id: id)
            try? credentialStore(for: .keychain).delete(id: id)
        }
        scheduleSave()
        return true
    }

    func showNotice(_ message: String, level: AppNoticeLevel = .info,
                    actionTitle: String? = nil, action: (() -> Void)? = nil) {
        notice = AppNotice(message, level: level, actionTitle: actionTitle, action: action)
    }

    func dismissNotice() { notice = nil }

    func queueRemoteAgentInitialPrompt(_ prompt: String, for sessionID: UUID) {
        let safe = Self.sanitizeTerminalAgentPrompt(prompt)
        guard !safe.isEmpty else { return }
        pendingRemoteAgentInitialPrompts[sessionID] = safe
    }

    func load() async {
        guard !isLoaded else { return }
        let signpost = PerformanceSignposts.begin("AppModelLoad")
        defer { PerformanceSignposts.end("AppModelLoad", signpost) }
        do { archive = try await store.load() } catch { banner = error.localizedDescription }
        let normalizedHosts = archive.hosts.map { $0.normalizedForConnection() }
        let repairedHostInput = normalizedHosts != archive.hosts
        archive.hosts = normalizedHosts
        applyTerminalAppearance()
        sftp.restoreJobs(archive.transferJobs)
        await recordings.load()
        await ai.load()
        await agents.load()
        refreshRecentOutputCapture()
        selectedWorkspaceID = nil
        destination = .console(.overview)
        pendingForwardRestoreIDs = []
        isLoaded = true
        if repairedHostInput { scheduleSave() }
        if recordings.recoveredCount > 0 {
            showNotice(String(localized: "Recovered interrupted terminal recordings."), level: .warning)
        }
    }

    /// The recent-output ring exists solely for on-demand AI attachments;
    /// with no provider configured the per-chunk capture is skipped entirely.
    func refreshRecentOutputCapture() {
        runtimes.recentOutputCaptureEnabled = !ai.profiles.isEmpty
    }

    func createWorkspace() {
        _ = createWorkspace(named: String(localized: "Untitled workspace"))
    }

    @discardableResult
    func createWorkspace(named requestedName: String) -> Workspace {
        let trimmed = requestedName.trimmingCharacters(in: .whitespacesAndNewlines)
        let baseName = trimmed.isEmpty ? String(localized: "Untitled workspace") : trimmed
        let name = WorkspaceTemplateService.availableName(
            baseName,
            existingNames: regularWorkspaces.map(\.name)
        )
        let workspace = Workspace(name: name, restorePolicy: defaultRestorePolicy)
        archive.workspaces.insert(workspace, at: 0)
        scheduleSave()
        return workspace
    }

    func selectWorkspace(_ id: UUID) {
        openWorkspace(id)
    }

    func openWorkspace(_ id: UUID) {
        guard let index = archive.workspaces.firstIndex(where: {
            $0.id == id && !$0.isTemplate
        }) else {
            return
        }
        archive.workspaces[index].updatedAt = .now
        selectedWorkspaceID = id
        destination = .workspace(id)
        prepareWorkspaceRestore(id)
        prepareForwardRestore(for: id)
        scheduleSave()
        if let workspace = selectedWorkspace, workspace.restorePolicy == .always { startWorkspaceRuntimes(workspace) }
        synchronizeGitContext()
    }

    func showConsole(_ section: ConsoleSection = .overview) {
        if let selectedWorkspaceID,
           pendingWorkspaceRestoreID == selectedWorkspaceID
                || !pendingRemoteAgentRestoreIDs.isEmpty {
            preparedWorkspaceRestoreIDs.remove(selectedWorkspaceID)
        }
        pendingWorkspaceRestoreID = nil
        pendingRemoteAgentRestoreIDs = []
        pendingForwardRestoreIDs = []
        destination = .console(section)
        focusMode = false
        git.follow(nil, panelVisible: false, applicationActive: applicationIsActive)
    }

    func renameWorkspace(_ workspaceID: UUID, name: String) throws {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw TaskShellError.processFailed(String(localized: "A workspace needs a name."))
        }
        guard !regularWorkspaces.contains(where: {
            $0.id != workspaceID
                && $0.name.caseInsensitiveCompare(trimmed) == .orderedSame
        }) else {
            throw TaskShellError.processFailed(String(localized: "A workspace with this name already exists."))
        }
        guard let index = archive.workspaces.firstIndex(where: {
            $0.id == workspaceID && !$0.isTemplate
        }) else {
            return
        }
        archive.workspaces[index].name = trimmed
        archive.workspaces[index].updatedAt = .now
        scheduleSave()
    }

    @discardableResult
    func duplicateWorkspace(_ workspace: Workspace) -> Workspace? {
        guard !workspace.isTemplate else { return nil }
        let requested = workspace.name + String(localized: " Copy")
        let name = WorkspaceTemplateService.availableName(
            requested,
            existingNames: regularWorkspaces.map(\.name)
        )
        let result = WorkspaceTemplateService.duplicate(
            workspace: workspaceWithRuntimeContext(workspace),
            portForwards: archive.portForwards,
            name: name
        )
        archive.workspaces.insert(result.workspace, at: 0)
        archive.portForwards.append(contentsOf: result.portForwards)
        scheduleSave()
        return result.workspace
    }

    func deleteWorkspace(_ workspace: Workspace) {
        _ = deleteWorkspaces([workspace.id])
    }

    @discardableResult
    func deleteWorkspaces(_ workspaceIDs: Set<UUID>) -> ConsoleDeletionImpact {
        let impact = workspaceDeletionImpact(workspaceIDs)
        let existingWorkspaceIDs = regularWorkspaces.map(\.id)
        let deletedOpenWorkspaceID: UUID? = if case .workspace(let workspaceID) = destination,
                                              workspaceIDs.contains(workspaceID) {
            workspaceID
        } else {
            nil
        }
        let replacementWorkspaceID = deletedOpenWorkspaceID.flatMap {
            Self.workspaceNeighbor(
                afterRemoving: workspaceIDs,
                selectedID: $0,
                from: existingWorkspaceIDs
            )
        }
        let selected = regularWorkspaces.filter { workspaceIDs.contains($0.id) }
        for workspace in selected {
            let sessions = workspace.tabs.flatMap(\.paneTree.terminalSessions)
            let sessionIDs = Set(sessions.map(\.id))
            for session in sessions {
                recordings.stopIfNeeded(session.id)
                runtimes.forget(session.id)
                titles.forget(session.id)
            }
            markRemoteAgentsDetached(sessions)
            removeForwards(sessionIDs: sessionIDs)
            preparedWorkspaceRestoreIDs.remove(workspace.id)
            activeTabPersistenceTasks[workspace.id]?.cancel()
            activeTabPersistenceTasks[workspace.id] = nil
            interaction.clearActiveTabID(for: workspace.id)
        }
        archive.workspaces.removeAll {
            workspaceIDs.contains($0.id) && !$0.isTemplate
        }
        if deletedOpenWorkspaceID != nil {
            self.selectedWorkspaceID = nil
            if let replacementWorkspaceID {
                openWorkspace(replacementWorkspaceID)
            } else {
                let workspace = createWorkspace(
                    named: String(localized: "Untitled workspace")
                )
                openWorkspace(workspace.id)
            }
        } else if let selectedWorkspaceID, workspaceIDs.contains(selectedWorkspaceID) {
            self.selectedWorkspaceID = nil
        }
        scheduleSave()
        return impact
    }

    private static func workspaceNeighbor(
        afterRemoving removedIDs: Set<UUID>,
        selectedID: UUID,
        from orderedIDs: [UUID]
    ) -> UUID? {
        guard let selectedIndex = orderedIDs.firstIndex(of: selectedID) else {
            return orderedIDs.first { !removedIDs.contains($0) }
        }
        if let next = orderedIDs[(selectedIndex + 1)...].first(where: {
            !removedIDs.contains($0)
        }) {
            return next
        }
        return orderedIDs[..<selectedIndex].last(where: {
            !removedIDs.contains($0)
        })
    }

    /// Stops every runtime owned by a workspace without deleting its saved layout.
    ///
    /// Durable remote Agent processes are explicitly terminated before their
    /// local PTYs are detached. Forward restore intent is cleared so opening the
    /// workspace later does not silently undo the user's stop action.
    func stopWorkspace(_ workspaceID: UUID) async {
        guard let workspace = regularWorkspaces.first(where: { $0.id == workspaceID }) else {
            return
        }
        let sessions = workspace.tabs.flatMap(\.paneTree.terminalSessions)
        for session in sessions { titles.flush(session.id) }
        var failures: [String] = []

        for session in sessions {
            recordings.stopIfNeeded(session.id)
            forwards.stopAll(
                sessionID: session.id,
                forwards: archive.portForwards,
                clearRestoreIntent: true
            )

            if case .remoteAgent(let launch) = session.launchIntent {
                do {
                    if case .tmux = launch.persistence {
                        guard let host = hostForSession(session) else {
                            throw TaskShellError.processFailed(
                                String(localized: "The remote Agent connection no longer exists.")
                            )
                        }
                        let jumpHosts = try JumpHostResolver.resolve(
                            for: host,
                            hosts: archive.hosts
                        ).map(usableMaterializedHost)
                        try await runtimes.stopRemoteAgent(
                            session: session,
                            host: host,
                            jumpHosts: jumpHosts
                        )
                    }
                    if let agentSessionID = launch.agentSessionID {
                        await agents.markTerminalSession(agentSessionID, state: .cancelled)
                    }
                } catch {
                    failures.append(error.localizedDescription)
                }
            }

            runtimes.stop(session.id)
            updateSessionAnywhere(session.id) { value in
                var copy = value
                copy.state = .disconnected
                return copy
            }
        }

        ai.stop(workspaceID: workspaceID)
        scheduleSave()
        if failures.isEmpty {
            showNotice(
                String(localized: "Stopped workspace \(workspace.name)."),
                level: .success
            )
        } else {
            showNotice(
                String(
                    localized: "Workspace stopped locally, but \(failures.count) remote Agent operations failed."
                ),
                level: .warning
            )
        }
    }

    /// Where a console-initiated connection should land. The default keeps
    /// the historical one-workspace-per-connect behavior; `.workspace` opens
    /// an existing workspace (an explicit open, so the restore invariant
    /// holds) and adds the connection as a new tab there.
    enum ConsoleConnectDestination: Equatable {
        case newWorkspace
        case workspace(UUID)
    }

    func connectFromConsole(_ host: HostProfile, into target: ConsoleConnectDestination) {
        switch target {
        case .newWorkspace:
            connectFromConsole(host)
        case .workspace(let workspaceID):
            guard regularWorkspaces.contains(where: { $0.id == workspaceID }) else {
                connectFromConsole(host)
                return
            }
            do {
                _ = try usableMaterializedHost(host)
            } catch {
                showNotice(error.localizedDescription, level: .error)
                return
            }
            openWorkspace(workspaceID)
            openHostInNewTab(host)
        }
    }

    func connectFromConsole(_ host: HostProfile, startRuntime: Bool = true) {
        do {
            _ = try usableMaterializedHost(host)
        } catch {
            showNotice(error.localizedDescription, level: .error)
            return
        }
        let name = WorkspaceTemplateService.availableName(
            host.name,
            existingNames: regularWorkspaces.map(\.name)
        )
        let session = TerminalSession(
            kind: .ssh(hostID: host.id),
            title: host.name,
            colorMark: "mint",
            state: .connecting
        )
        let workspace = Workspace(
            name: name,
            paneTree: .terminal(session),
            activePaneID: session.id,
            restorePolicy: defaultRestorePolicy
        )
        archive.workspaces.insert(workspace, at: 0)
        selectedWorkspaceID = workspace.id
        destination = .workspace(workspace.id)
        preparedWorkspaceRestoreIDs.insert(workspace.id)
        scheduleSave()
        if startRuntime { startWorkspaceRuntimes(workspace) }
    }

    func beginSaveCurrentAsTemplate() {
        guard let workspace = selectedWorkspace else { return }
        templateNameDraft = workspace.name; showSaveTemplate = true
    }

    func saveCurrentAsTemplate(name: String) throws {
        guard let workspace = selectedWorkspace else { return }
        try saveWorkspaceAsTemplate(workspace, name: name)
        showSaveTemplate = false
        templateNameDraft = ""
    }

    @discardableResult
    func saveWorkspaceAsTemplate(_ workspace: Workspace, name: String) throws -> Workspace {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw TaskShellError.processFailed(String(localized: "A template needs a name.")) }
        let result = WorkspaceTemplateService.capture(
            workspace: workspaceWithRuntimeContext(workspace), portForwards: archive.portForwards,
            name: WorkspaceTemplateService.availableName(trimmed, existingNames: workspaceTemplates.map(\.name))
        )
        archive.workspaces.append(result.workspace); archive.portForwards.append(contentsOf: result.portForwards)
        scheduleSave()
        showNotice(String(localized: "Template saved."), level: .success)
        return result.workspace
    }

    @discardableResult
    func instantiateTemplate(_ template: Workspace, open: Bool = true) -> Workspace? {
        guard template.isTemplate else { return nil }
        let name = WorkspaceTemplateService.availableName(template.name, existingNames: regularWorkspaces.map(\.name))
        let result = WorkspaceTemplateService.instantiate(template: template,
                                                          portForwards: archive.portForwards,
                                                          name: name)
        archive.workspaces.insert(result.workspace, at: 0)
        archive.portForwards.append(contentsOf: result.portForwards)
        scheduleSave()
        if open {
            openWorkspace(result.workspace.id)
        }
        let missing = result.workspace.tabs.flatMap(\.paneTree.terminalSessions).filter {
            if case .ssh(let hostID) = $0.kind { return host(hostID) == nil }
            return false
        }
        if !missing.isEmpty {
            showNotice(String(localized: "Some template connections no longer exist. Their panes were kept disconnected."), level: .warning)
        }
        return result.workspace
    }

    func renameTemplate(_ id: UUID, name: String) throws {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw TaskShellError.processFailed(String(localized: "A template needs a name.")) }
        guard let index = archive.workspaces.firstIndex(where: { $0.id == id && $0.isTemplate }) else { return }
        let others = workspaceTemplates.filter { $0.id != id }.map(\.name)
        archive.workspaces[index].name = WorkspaceTemplateService.availableName(trimmed, existingNames: others)
        archive.workspaces[index].updatedAt = .now; templateToRename = nil; scheduleSave()
    }

    func beginRenameTemplate(_ template: Workspace) {
        templateNameDraft = template.name; templateToRename = template
    }

    @discardableResult
    func duplicateTemplate(_ template: Workspace) -> Workspace? {
        guard template.isTemplate else { return nil }
        let result = WorkspaceTemplateService.capture(
            workspace: template, portForwards: archive.portForwards,
            name: WorkspaceTemplateService.availableName(template.name, existingNames: workspaceTemplates.map(\.name))
        )
        archive.workspaces.append(result.workspace); archive.portForwards.append(contentsOf: result.portForwards)
        scheduleSave()
        return result.workspace
    }

    func overwriteTemplate(_ template: Workspace) {
        guard template.isTemplate, let source = selectedWorkspace,
              let index = archive.workspaces.firstIndex(where: { $0.id == template.id }) else { return }
        let oldSessionIDs = Set(template.allTerminalIDs)
        let result = WorkspaceTemplateService.capture(workspace: workspaceWithRuntimeContext(source),
                                                      portForwards: archive.portForwards,
                                                      name: template.name)
        var replacement = result.workspace; replacement.id = template.id
        archive.workspaces[index] = replacement
        archive.portForwards.removeAll { oldSessionIDs.contains($0.sessionID) }
        archive.portForwards.append(contentsOf: result.portForwards)
        templateToOverwrite = nil; scheduleSave()
    }

    func deleteTemplate(_ template: Workspace) {
        guard template.isTemplate else { return }
        let sessionIDs = Set(template.allTerminalIDs)
        archive.workspaces.removeAll { $0.id == template.id }
        archive.portForwards.removeAll { sessionIDs.contains($0.sessionID) }
        templateToDelete = nil; scheduleSave()
    }

    func selectTab(_ id: UUID) {
        guard let workspace = selectedWorkspace,
              let tab = workspace.tabs.first(where: { $0.id == id }) else { return }
        guard workspace.activeTabID != id else {
            runtimes.focus(tab.activePaneID)
            return
        }
        PerformanceSignposts.event("TabSwitch")
        tabBellBadges.remove(id)
        interaction.setActiveTabID(id, in: workspace)
        scheduleActiveTabPersistence(workspaceID: workspace.id, tabID: id)
        DispatchQueue.main.async { self.runtimes.focus(tab.activePaneID) }
        synchronizeGitContext()
    }

    func cycleTab(_ offset: Int) {
        guard let workspace = selectedWorkspace, let index = workspace.tabs.firstIndex(where: { $0.id == workspace.activeTabID }) else { return }
        let target = (index + offset + workspace.tabs.count) % workspace.tabs.count
        selectTab(workspace.tabs[target].id)
    }

    func selectTab(number: Int) {
        guard let tabs = selectedWorkspace?.tabs, !tabs.isEmpty else { return }
        let index = number == 9 ? tabs.count - 1 : number - 1
        guard tabs.indices.contains(index) else { return }; selectTab(tabs[index].id)
    }

    /// Single owner for the ⌘1–⌘9 equivalents: console sections while the
    /// console is visible, workspace tabs otherwise.
    func goToNumbered(_ number: Int) {
        if isWorkspaceOpen {
            selectTab(number: number)
        } else if (1...ConsoleSection.allCases.count).contains(number) {
            showConsole(ConsoleSection.allCases[number - 1])
        }
    }

    func newLocalTab() {
        guard var workspace = selectedWorkspace else { return }
        let session = TerminalSession(title: String(localized: "Local shell"),
                                      directoryIntent: FileManager.default.homeDirectoryForCurrentUser.path)
        let tab = WorkspaceTab(title: String(localized: "Local shell"),
                               paneTree: .terminal(session), activePaneID: session.id)
        workspace.tabs.append(tab); workspace.activeTabID = tab.id; workspace.updatedAt = .now
        selectedWorkspace = workspace
        DispatchQueue.main.async { self.runtimes.focus(session.id) }
    }

    /// The tab-bar plus button follows the active terminal context. An SSH tab
    /// therefore opens another independent session to the same host instead of
    /// unexpectedly dropping the user into a local shell.
    func newTabMatchingActive() {
        guard let session = activeSession else { newLocalTab(); return }
        switch session.kind {
        case .local:
            newLocalTab()
        case .ssh(let hostID):
            guard let host = host(hostID) else { newLocalTab(); return }
            openHostInNewTab(host)
        }
    }

    func previewDraggedTabPosition(over targetID: UUID, placeAfter: Bool) {
        guard let workspace = selectedWorkspace,
              interaction.previewTabPosition(over: targetID, placeAfter: placeAfter, in: workspace) else { return }
        PerformanceSignposts.event("TabReorderPreview")
    }

    func previewDraggedItemInsertion(at index: Int) {
        guard let workspace = selectedWorkspace else { return }
        if interaction.previewTabInsertion(at: index, in: workspace) {
            PerformanceSignposts.event("TabReorderPreview")
        }
    }

    func beginTabDrag(_ id: UUID) {
        guard let workspace = selectedWorkspace,
              let tab = workspace.tabs.first(where: { $0.id == id }) else { return }
        dragOriginalActiveTabID = workspace.activeTabID
        interaction.beginTabReorder(id, in: workspace)
        interaction.tabDropTarget = nil; interaction.tabDropPaneID = nil
        interaction.draggedSourceTabSnapshot = id == workspace.activeTabID ? nil : tab
        interaction.draggedItemTitleSnapshot = titles.title(forTab: tab)
        scheduleDragTimeout()
    }

    func finishTabDrag() {
        let workspaceID = interaction.previewWorkspaceID
        let finalOrder = interaction.previewTabOrder
        clearDragState()
        guard let workspaceID, let finalOrder,
              let index = archive.workspaces.firstIndex(where: { $0.id == workspaceID }) else { return }
        let currentOrder = archive.workspaces[index].tabs.map(\.id)
        guard currentOrder != finalOrder else { return }
        guard Set(currentOrder) == Set(finalOrder), currentOrder.count == finalOrder.count else {
            // Tabs changed mid-drag (close/exit); dropping the reorder is
            // correct, but doing it silently reads as a broken gesture.
            showNotice(
                String(localized: "Tab order changed during the drag; the reorder was cancelled."),
                level: .info
            )
            return
        }
        let tabs = Dictionary(uniqueKeysWithValues: archive.workspaces[index].tabs.map { ($0.id, $0) })
        archive.workspaces[index].tabs = finalOrder.compactMap { tabs[$0] }
        archive.workspaces[index].updatedAt = .now
        scheduleSave()
    }

    func cancelDrag() {
        let originalTabID = dragOriginalActiveTabID
        clearDragState()
        if let originalTabID, let workspace = selectedWorkspace,
           workspace.tabs.contains(where: { $0.id == originalTabID }),
           workspace.activeTabID != originalTabID {
            selectTab(originalTabID)
        }
    }

    private func clearDragState() {
        tabHoverTask?.cancel(); tabHoverTask = nil
        tabDragToken = UUID()
        interaction.clearDragState()
        dragOriginalActiveTabID = nil
        finishDockPreviewResize()
    }

    func beginPaneDrag(_ paneID: UUID) {
        guard let workspace = selectedWorkspace,
              let tab = workspace.tabs.first(where: { $0.paneTree.terminalIDs.contains(paneID) }) else {
            return
        }
        // A lone pane already represents its whole tab. Dragging its header
        // therefore behaves exactly like dragging the corresponding tab.
        if tab.paneTree.terminalIDs.count == 1 {
            beginTabDrag(tab.id)
            return
        }
        let tabID = tab.id
        dragOriginalActiveTabID = tabID
        zoomedPaneID = nil
        interaction.draggedTabID = nil
        interaction.draggedPaneID = paneID
        interaction.draggedPaneSourceTabID = tabID
        interaction.draggedConnectionID = nil
        interaction.tabDropTarget = nil; interaction.tabDropPaneID = nil
        interaction.draggedSourceTabSnapshot = nil
        if let session = workspace.tabs.lazy.compactMap({ $0.paneTree.session(id: paneID) }).first {
            interaction.draggedItemTitleSnapshot = titles.title(for: session)
        }
        interaction.tabInsertionIndex = nil
        scheduleDragTimeout()
    }

    func beginConnectionDrag(_ hostID: UUID) {
        guard let host = archive.hosts.first(where: { $0.id == hostID }), isWorkspaceOpen else { return }
        dragOriginalActiveTabID = selectedWorkspace?.activeTabID
        interaction.draggedTabID = nil
        interaction.draggedPaneID = nil
        interaction.draggedPaneSourceTabID = nil
        interaction.draggedConnectionID = hostID
        interaction.tabDropTarget = nil
        interaction.tabDropPaneID = nil
        interaction.tabInsertionIndex = nil
        interaction.draggedSourceTabSnapshot = nil
        interaction.draggedItemTitleSnapshot = host.name
        scheduleDragTimeout()
    }

    func dragPayloadForPane(_ paneID: UUID) -> WorkspaceDragPayload? {
        if let tabID = interaction.draggedTabID {
            return WorkspaceDragPayload(kind: .tab, id: tabID, sourceTabID: nil)
        }
        guard interaction.draggedPaneID == paneID else { return nil }
        return WorkspaceDragPayload(
            kind: .pane,
            id: paneID,
            sourceTabID: interaction.draggedPaneSourceTabID
        )
    }

    /// Resolves where the current drag would dock without mutating the workspace.
    /// Safe to call from high-frequency `dropUpdated` callbacks.
    func resolveDockDrop(hoveredPaneID: UUID) -> DockDropResolution? {
        guard let workspace = selectedWorkspace else { return nil }

        if let sourceTabID = interaction.draggedTabID {
            guard let activeTab = workspace.activeTab, activeTab.id != sourceTabID else { return nil }
            let paneID = activeTab.paneTree.terminalIDs.contains(hoveredPaneID)
                ? hoveredPaneID : activeTab.activePaneID
            return DockDropResolution(
                previewPaneID: paneID,
                targetTabID: activeTab.id,
                targetPaneID: paneID
            )
        }

        if interaction.draggedConnectionID != nil {
            guard let activeTab = workspace.activeTab else { return nil }
            let paneID = activeTab.paneTree.terminalIDs.contains(hoveredPaneID)
                ? hoveredPaneID : activeTab.activePaneID
            return DockDropResolution(
                previewPaneID: paneID,
                targetTabID: activeTab.id,
                targetPaneID: paneID
            )
        }

        if let sourcePaneID = interaction.draggedPaneID {
            guard let activeTab = workspace.activeTab else { return nil }
            let paneID = activeTab.paneTree.terminalIDs.contains(hoveredPaneID)
                ? hoveredPaneID : activeTab.activePaneID
            guard paneID != sourcePaneID else { return nil }
            return DockDropResolution(
                previewPaneID: paneID,
                targetTabID: activeTab.id,
                targetPaneID: paneID
            )
        }
        return nil
    }

    /// Back-compat helper for callers that only need the logical leaf id.
    func resolveDockTargetPaneID(_ hoveredPaneID: UUID) -> UUID? {
        resolveDockDrop(hoveredPaneID: hoveredPaneID)?.targetPaneID
    }

    func updateDockPreview(paneID: UUID, edge: TabDockEdge?) {
        guard interaction.isWorkspaceItemDragging else { return }
        if let edge {
            if dockPreviewResizeToken == nil {
                dockPreviewResizeToken = runtimes.interactiveResizeCoordinator.begin()
            }
            // The pointer moved onto the canvas: the tab-bar ghost no longer
            // reflects where the drop would land.
            interaction.tabInsertionIndex = nil
            guard interaction.tabDropPaneID != paneID || interaction.tabDropTarget != edge else { return }
            interaction.tabDropPaneID = paneID
            interaction.tabDropTarget = edge
        } else if interaction.tabDropPaneID == paneID {
            interaction.tabDropPaneID = nil
            interaction.tabDropTarget = nil
        }
    }

    private func finishDockPreviewResize() {
        guard let dockPreviewResizeToken else { return }
        self.dockPreviewResizeToken = nil
        // Let SwiftUI restore or commit the docked layout before the frozen
        // terminal grid is released. Ending synchronously would first commit
        // the half-size preview and then resize again to the dropped layout.
        DispatchQueue.main.async { [weak self] in
            self?.runtimes.interactiveResizeCoordinator.end(dockPreviewResizeToken)
        }
    }

    func hoverTabDuringDrag(_ id: UUID, hovering: Bool) {
        tabHoverTask?.cancel(); tabHoverTask = nil
        let tabID = interaction.draggedTabID
        let paneID = interaction.draggedPaneID
        let connectionID = interaction.draggedConnectionID
        guard hovering,
              tabID == nil,
              interaction.draggedPaneSourceTabID != id,
              // Never switch while an edge preview is engaged — the user is
              // committing to a dock position, not seeking another tab.
              interaction.tabDropTarget == nil else { return }
        tabHoverTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(450))
            guard !Task.isCancelled, let self,
                  self.interaction.draggedTabID == nil,
                  self.interaction.draggedPaneID == paneID,
                  self.interaction.draggedConnectionID == connectionID,
                  self.interaction.tabDropTarget == nil else { return }
            self.selectTab(id)
        }
    }

    private func scheduleDragTimeout() {
        let token = UUID(); tabDragToken = token
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(15))
            guard let self, self.tabDragToken == token else { return }
            self.cancelDrag()
        }
    }

    @discardableResult
    func dockDraggedItem(_ edge: TabDockEdge, onto targetTabID: UUID, adjacentTo paneID: UUID) -> Bool {
        if let sourceID = interaction.draggedTabID {
            guard var workspace = selectedWorkspace else { cancelDrag(); return false }
            guard workspace.dockTab(sourceID, onto: targetTabID, adjacentTo: paneID, edge: edge) else {
                cancelDrag(); return false
            }
            zoomedPaneID = nil
            selectedWorkspace = workspace
            finishTabDrag()
            if let focusID = workspace.activeTab?.activePaneID {
                DispatchQueue.main.async { self.runtimes.focus(focusID) }
            }
            return true
        }
        if let hostID = interaction.draggedConnectionID {
            guard let host = archive.hosts.first(where: { $0.id == hostID }) else {
                cancelDrag()
                return false
            }
            do {
                _ = try usableMaterializedHost(host)
            } catch {
                cancelDrag()
                showNotice(error.localizedDescription, level: .error)
                return false
            }
            guard var workspace = selectedWorkspace,
                  let targetIndex = workspace.tabs.firstIndex(where: { $0.id == targetTabID }),
                  workspace.tabs[targetIndex].paneTree.terminalIDs.contains(paneID) else {
                cancelDrag()
                return false
            }
            let session = TerminalSession(
                kind: .ssh(hostID: host.id),
                title: host.name,
                colorMark: "mint"
            )
            var target = workspace.tabs[targetIndex]
            target.paneTree = target.paneTree.inserting(
                .terminal(session),
                adjacentTo: paneID,
                edge: edge
            )
            target.activePaneID = session.id
            target.updatedAt = .now
            workspace.tabs[targetIndex] = target
            workspace.activeTabID = target.id
            workspace.updatedAt = .now
            zoomedPaneID = nil
            selectedWorkspace = workspace
            clearDragState()
            DispatchQueue.main.async { self.runtimes.focus(session.id) }
            return true
        }
        guard let sourcePaneID = interaction.draggedPaneID,
              let sourceTabID = interaction.draggedPaneSourceTabID,
              var workspace = selectedWorkspace else { cancelDrag(); return false }
        guard workspace.dockPane(sourcePaneID, from: sourceTabID, onto: targetTabID,
                                 adjacentTo: paneID, edge: edge) else {
            cancelDrag(); return false
        }
        zoomedPaneID = nil
        selectedWorkspace = workspace
        finishTabDrag()
        DispatchQueue.main.async { self.runtimes.focus(sourcePaneID) }
        return true
    }

    /// Context-menu / keyboard path: dock `sourceID` onto the active tab.
    @discardableResult func dockTab(_ sourceID: UUID, edge: TabDockEdge, adjacentTo paneID: UUID? = nil) -> Bool {
        guard var workspace = selectedWorkspace, sourceID != workspace.activeTabID else { return false }
        let targetID = workspace.activeTabID
        guard workspace.dockTab(sourceID, onto: targetID, adjacentTo: paneID, edge: edge) else { return false }
        let focusPaneID = workspace.activeTab?.activePaneID
        zoomedPaneID = nil
        selectedWorkspace = workspace
        if let focusPaneID { DispatchQueue.main.async { self.runtimes.focus(focusPaneID) } }
        return true
    }

    /// Moves the dragged tab or pane into another workspace. Runtimes are
    /// keyed by session UUID and independent of workspace structure, so the
    /// PTY, SwiftTerm view, scrollback, and any recording stream stay
    /// attached across the move — this is purely an archive-tree operation.
    @discardableResult
    func moveDraggedItem(toWorkspace targetID: UUID) -> Bool {
        guard targetID != selectedWorkspaceID,
              archive.workspaces.contains(where: { $0.id == targetID && !$0.isTemplate }) else {
            return false
        }
        if let tabID = interaction.draggedTabID {
            return moveTab(tabID, toWorkspace: targetID)
        }
        if let paneID = interaction.draggedPaneID {
            return movePane(paneID, toWorkspace: targetID)
        }
        return false
    }

    private func moveTab(_ tabID: UUID, toWorkspace targetID: UUID) -> Bool {
        guard var source = selectedWorkspace,
              let tabIndex = source.tabs.firstIndex(where: { $0.id == tabID }) else {
            cancelDrag(); return false
        }
        let tab = source.tabs.remove(at: tabIndex)
        repairSourceAfterRemoval(&source, removedIndex: tabIndex)
        selectedWorkspace = source
        appendMovedTab(tab, toWorkspace: targetID)
        clearDragState()
        return true
    }

    private func movePane(_ paneID: UUID, toWorkspace targetID: UUID) -> Bool {
        guard var source = selectedWorkspace,
              let sourceTabID = interaction.draggedPaneSourceTabID,
              let tabIndex = source.tabs.firstIndex(where: { $0.id == sourceTabID }),
              let session = source.tabs[tabIndex].paneTree.session(id: paneID) else {
            cancelDrag(); return false
        }
        if source.tabs[tabIndex].paneTree.terminalIDs.count > 1 {
            guard let remainder = source.tabs[tabIndex].paneTree.removing(terminalID: paneID) else {
                cancelDrag(); return false
            }
            source.tabs[tabIndex].paneTree = remainder
            if source.tabs[tabIndex].activePaneID == paneID {
                source.tabs[tabIndex].activePaneID = remainder.firstTerminalID
            }
            source.tabs[tabIndex].updatedAt = .now
        } else {
            // A single-pane tab moves wholesale.
            source.tabs.remove(at: tabIndex)
            repairSourceAfterRemoval(&source, removedIndex: tabIndex)
        }
        selectedWorkspace = source
        let movedTab = WorkspaceTab(
            title: titles.title(for: session),
            paneTree: .terminal(session),
            activePaneID: paneID
        )
        appendMovedTab(movedTab, toWorkspace: targetID)
        clearDragState()
        return true
    }

    /// A workspace must always own at least one tab and a valid activeTabID.
    private func repairSourceAfterRemoval(_ workspace: inout Workspace, removedIndex: Int) {
        if workspace.tabs.isEmpty {
            workspace.tabs = [WorkspaceTab(title: workspace.name)]
        }
        if !workspace.tabs.contains(where: { $0.id == workspace.activeTabID }) {
            workspace.activeTabID = workspace.tabs[max(0, min(removedIndex, workspace.tabs.count - 1))].id
        }
        workspace.updatedAt = .now
    }

    private func appendMovedTab(_ tab: WorkspaceTab, toWorkspace targetID: UUID) {
        guard let index = archive.workspaces.firstIndex(where: { $0.id == targetID }) else { return }
        archive.workspaces[index].tabs.append(tab)
        archive.workspaces[index].activeTabID = tab.id
        archive.workspaces[index].updatedAt = .now
        // A stale transient selection would otherwise shadow the moved tab
        // the next time the target workspace opens.
        interaction.clearActiveTabID(for: targetID)
        scheduleSave()
        showNotice(
            String(localized: "Moved to \(archive.workspaces[index].name). The terminal keeps running."),
            level: .success
        )
    }

    /// `insertionIndex` is the position in the pre-drop tab order where the
    /// pane should land as a tab (Chrome-style drop-at-pointer). Nil keeps
    /// the currently previewed slot or the historical source-adjacent slot.
    @discardableResult func restoreDraggedPaneAsTab(at insertionIndex: Int? = nil) -> Bool {
        guard let paneID = interaction.draggedPaneID, let sourceTabID = interaction.draggedPaneSourceTabID,
              var workspace = selectedWorkspace,
              workspace.restorePaneAsTab(
                paneID,
                from: sourceTabID,
                at: insertionIndex ?? interaction.tabInsertionIndex
              ) else {
            cancelDrag()
            return false
        }
        selectedWorkspace = workspace
        finishTabDrag()
        DispatchQueue.main.async { self.runtimes.focus(paneID) }
        return true
    }

    @discardableResult
    func openDraggedConnectionAsTab(at insertionIndex: Int? = nil) -> Bool {
        guard let hostID = interaction.draggedConnectionID,
              let host = archive.hosts.first(where: { $0.id == hostID }) else {
            cancelDrag()
            return false
        }
        do {
            _ = try usableMaterializedHost(host)
        } catch {
            cancelDrag()
            showNotice(error.localizedDescription, level: .error)
            return false
        }
        guard var workspace = selectedWorkspace else {
            cancelDrag()
            return false
        }
        let session = TerminalSession(
            kind: .ssh(hostID: host.id),
            title: host.name,
            colorMark: "mint"
        )
        let tab = WorkspaceTab(
            title: host.name,
            paneTree: .terminal(session),
            activePaneID: session.id
        )
        let requested = insertionIndex ?? interaction.tabInsertionIndex ?? workspace.tabs.count
        let index = min(max(0, requested), workspace.tabs.count)
        workspace.tabs.insert(tab, at: index)
        workspace.activeTabID = tab.id
        workspace.updatedAt = .now
        selectedWorkspace = workspace
        clearDragState()
        DispatchQueue.main.async { self.runtimes.focus(session.id) }
        return true
    }

    @discardableResult
    func completeTabBarDrop(at insertionIndex: Int? = nil) -> Bool {
        if interaction.draggedPaneID != nil {
            return restoreDraggedPaneAsTab(at: insertionIndex)
        }
        if interaction.draggedConnectionID != nil {
            return openDraggedConnectionAsTab(at: insertionIndex)
        }
        guard interaction.draggedTabID != nil else { return false }
        if let insertionIndex {
            previewDraggedItemInsertion(at: insertionIndex)
        }
        finishTabDrag()
        return true
    }

    func closeActiveTab() {
        guard let id = selectedWorkspace?.activeTabID else { return }
        closeTab(id)
    }

    func closeTab(_ id: UUID) {
        guard let workspace = selectedWorkspace,
              let tab = workspace.tabs.first(where: { $0.id == id }) else { return }
        let terminalIDs = Set(tab.paneTree.terminalIDs)
        let remoteTarget = PendingRemoteAgentClose.tab(
            id, workspaceID: workspace.id, sessionIDs: terminalIDs
        )
        if containsRemoteAgent(sessionIDs: terminalIDs),
           pendingRemoteAgentClose != remoteTarget {
            pendingRemoteAgentClose = remoteTarget
            return
        }
        if hasRunningForwards(sessionIDs: Set(tab.paneTree.terminalIDs)), pendingForwardClose != .tab(id) {
            pendingForwardClose = .tab(id); pendingForwardCloseWorkspaceID = workspace.id; return
        }
        closeTabNow(id, workspaceID: workspace.id)
    }

    private func closeTabNow(_ id: UUID, workspaceID: UUID? = nil) {
        guard let workspaceID = workspaceID ?? selectedWorkspaceID,
              let workspaceIndex = archive.workspaces.firstIndex(where: { $0.id == workspaceID }) else { return }
        var workspace = archive.workspaces[workspaceIndex]
        guard let index = workspace.tabs.firstIndex(where: { $0.id == id }) else { return }
        if workspace.tabs.count == 1 {
            _ = deleteWorkspaces([workspaceID])
            return
        }
        workspace.activeTabID = interaction.activeTabID(in: workspace)
        let removedSessions = workspace.tabs[index].paneTree.terminalSessions
        let removedIDs = workspace.tabs[index].paneTree.terminalIDs
        workspace.tabs.remove(at: index)
        if workspace.activeTabID == id { workspace.activeTabID = workspace.tabs[min(index, workspace.tabs.count - 1)].id }
        interaction.setActiveTabID(workspace.activeTabID, in: workspace)
        archive.workspaces[workspaceIndex] = workspace
        scheduleSave()
        markRemoteAgentsDetached(removedSessions)
        removeForwards(sessionIDs: Set(removedIDs))
        for sessionID in removedIDs where !workspace.allTerminalIDs.contains(sessionID) {
            runtimes.forget(sessionID)
            titles.forget(sessionID)
        }
    }

    func splitActive(_ axis: SplitAxis, session: TerminalSession? = nil) {
        guard var workspace = selectedWorkspace,
              let tabIndex = workspace.tabs.firstIndex(where: { $0.id == workspace.activeTabID }) else { return }
        var tab = workspace.tabs[tabIndex]
        let newSession = session
            ?? tab.paneTree.session(id: tab.activePaneID).map {
                splitSession(matching: $0, axis: axis)
            }
            ?? TerminalSession(
                title: String(localized: "Local shell"),
                colorMark: axis == .horizontal ? "mint" : "violet"
            )
        tab.paneTree = tab.paneTree.splitting(terminalID: tab.activePaneID, axis: axis, newSession: newSession)
        tab.activePaneID = newSession.id; tab.updatedAt = .now
        workspace.tabs[tabIndex] = tab; workspace.updatedAt = .now; selectedWorkspace = workspace
    }

    /// Toolbar, menu, and keyboard splits follow the pane the user last
    /// clicked. They open a fresh shell for that pane's target rather than
    /// silently falling back to a local terminal.
    private func splitSession(matching source: TerminalSession, axis: SplitAxis) -> TerminalSession {
        let restoredDirectory = runtimes.currentDirectory(for: source.id)
            ?? titles.directory(for: source)
            ?? source.directoryIntent
        let colorMark = axis == .horizontal ? "mint" : "violet"
        switch source.kind {
        case .local:
            return TerminalSession(
                title: String(localized: "Local shell"),
                directoryIntent: restoredDirectory ?? FileManager.default.homeDirectoryForCurrentUser.path,
                colorMark: colorMark
            )
        case .ssh(let hostID):
            return TerminalSession(
                kind: .ssh(hostID: hostID),
                title: host(hostID)?.name ?? source.title,
                directoryIntent: restoredDirectory,
                colorMark: colorMark,
                sftpDirectory: source.sftpDirectory
            )
        }
    }

    func focusPane(_ direction: PaneDirection) {
        guard let tab = activeTab, let target = tab.paneTree.neighbor(of: tab.activePaneID, direction: direction) else { return }
        activate(target); runtimes.focus(target)
    }

    func updateSplitRatio(_ id: UUID, ratio: Double) {
        guard var workspace = selectedWorkspace,
              let index = workspace.tabs.firstIndex(where: { $0.id == workspace.activeTabID }) else { return }
        workspace.tabs[index].paneTree = workspace.tabs[index].paneTree.updatingSplit(id: id, ratio: ratio)
        workspace.tabs[index].updatedAt = .now; selectedWorkspace = workspace
    }

    func equalizeSplits() {
        guard var workspace = selectedWorkspace,
              let index = workspace.tabs.firstIndex(where: { $0.id == workspace.activeTabID }) else { return }
        workspace.tabs[index].paneTree = workspace.tabs[index].paneTree.equalizingSplits()
        selectedWorkspace = workspace
    }

    func resizeActiveSplit(_ direction: PaneDirection) {
        guard var workspace = selectedWorkspace,
              let index = workspace.tabs.firstIndex(where: { $0.id == workspace.activeTabID }) else { return }
        let tab = workspace.tabs[index]
        workspace.tabs[index].paneTree = adjustNearestSplit(tab.paneTree, containing: tab.activePaneID,
                                                            direction: direction, delta: 0.05).node
        selectedWorkspace = workspace
    }

    func togglePaneZoom() { zoomedPaneID = zoomedPaneID == activeTab?.activePaneID ? nil : activeTab?.activePaneID }

    func applyTerminalAppearance(isDark: Bool? = nil) {
        refreshTerminalAppearanceProfile()
        runtimes.applyAppearance(terminalAppearanceProfile, isDark: isDark)
    }

    func changeFontSize(by delta: Double) { runtimes.changeFontSize(by: delta) }
    func resetFontSize() { runtimes.resetFontSize() }

    func closeActivePane() {
        guard let tab = activeTab, tab.paneTree.terminalIDs.count > 1 else { return }
        let id = tab.activePaneID
        guard let workspaceID = selectedWorkspaceID else { return }
        let remoteTarget = PendingRemoteAgentClose.pane(id, workspaceID: workspaceID)
        if containsRemoteAgent(sessionIDs: [id]), pendingRemoteAgentClose != remoteTarget {
            pendingRemoteAgentClose = remoteTarget
            return
        }
        if hasRunningForwards(sessionIDs: [id]), pendingForwardClose != .pane(id) {
            pendingForwardClose = .pane(id); pendingForwardCloseWorkspaceID = workspaceID; return
        }
        closePaneNow(id, workspaceID: workspaceID)
    }

    private func closePaneNow(_ paneID: UUID, workspaceID: UUID? = nil) {
        guard let workspaceID = workspaceID ?? selectedWorkspaceID,
              let workspaceIndex = archive.workspaces.firstIndex(where: { $0.id == workspaceID }) else { return }
        var workspace = archive.workspaces[workspaceIndex]
        guard
              let tabIndex = workspace.tabs.firstIndex(where: { $0.paneTree.terminalIDs.contains(paneID) }) else { return }
        var tab = workspace.tabs[tabIndex]
        guard tab.paneTree.terminalIDs.count > 1,
              let removedSession = tab.paneTree.session(id: paneID),
              let tree = tab.paneTree.removing(terminalID: paneID) else { return }
        tab.paneTree = tree
        if tab.activePaneID == paneID { tab.activePaneID = tree.firstTerminalID }
        tab.updatedAt = .now
        workspace.tabs[tabIndex] = tab
        workspace.updatedAt = .now
        archive.workspaces[workspaceIndex] = workspace
        scheduleSave()
        markRemoteAgentsDetached([removedSession])
        removeForwards(sessionIDs: [paneID])
        runtimes.forget(paneID)
        titles.forget(paneID)
    }

    func confirmForwardBoundClose() {
        let pending = pendingForwardClose
        let workspaceID = pendingForwardCloseWorkspaceID
        pendingForwardClose = nil
        pendingForwardCloseWorkspaceID = nil
        switch pending {
        case .pane(let id): closePaneNow(id, workspaceID: workspaceID)
        case .tab(let id): closeTabNow(id, workspaceID: workspaceID)
        case nil: break
        }
    }

    func cancelForwardBoundClose() {
        pendingForwardClose = nil
        pendingForwardCloseWorkspaceID = nil
    }

    var pendingRemoteAgentCloseCanDetach: Bool {
        let sessions = remoteAgentSessions(for: pendingRemoteAgentClose)
        return !sessions.isEmpty && sessions.allSatisfy {
            guard case .remoteAgent(let launch) = $0.launchIntent,
                  case .tmux = launch.persistence else { return false }
            return true
        }
    }

    var pendingRemoteAgentCloseCount: Int {
        remoteAgentSessions(for: pendingRemoteAgentClose).count
    }

    var pendingRemoteAgentCloseHasRunningForwards: Bool {
        guard let pendingRemoteAgentClose else { return false }
        return hasRunningForwards(sessionIDs: pendingRemoteAgentClose.sessionIDs)
    }

    /// Detach tears down only the local OpenSSH PTY. This option is exposed
    /// only when every affected Agent is durable in tmux.
    func detachPendingRemoteAgentClose() {
        guard let pending = pendingRemoteAgentClose,
              pendingRemoteAgentCloseCanDetach else { return }
        pendingRemoteAgentClose = nil
        continueClose(afterAgentDecision: pending, forwardsAuthorized: false)
    }

    func stopPendingRemoteAgentAndClose() {
        guard let pending = pendingRemoteAgentClose else { return }
        let sessions = remoteAgentSessions(for: pending)
        let agentSessionIDs = sessions.compactMap { session -> UUID? in
            guard case .remoteAgent(let launch) = session.launchIntent else { return nil }
            return launch.agentSessionID
        }
        let requests: [(TerminalSession, HostProfile, [HostProfile])]
        do {
            requests = try sessions.compactMap { session in
                guard case .remoteAgent(let launch) = session.launchIntent,
                      case .tmux = launch.persistence else { return nil }
                guard let host = hostForSession(session) else {
                    throw TaskShellError.processFailed(
                        String(localized: "The remote Agent connection no longer exists.")
                    )
                }
                let jumpHosts = try JumpHostResolver.resolve(for: host, hosts: archive.hosts)
                    .map(usableMaterializedHost)
                return (session, host, jumpHosts)
            }
        } catch {
            showNotice(error.localizedDescription, level: .error)
            return
        }
        pendingRemoteAgentClose = nil
        Task {
            do {
                for (session, host, jumpHosts) in requests {
                    try await runtimes.stopRemoteAgent(
                        session: session, host: host, jumpHosts: jumpHosts
                    )
                }
                for id in agentSessionIDs {
                    await agents.markTerminalSession(id, state: .cancelled)
                }
                continueClose(afterAgentDecision: pending, forwardsAuthorized: true)
            } catch {
                showNotice(error.localizedDescription, level: .error)
            }
        }
    }

    func cancelRemoteAgentClose() { pendingRemoteAgentClose = nil }

    private func continueClose(afterAgentDecision pending: PendingRemoteAgentClose,
                               forwardsAuthorized: Bool) {
        switch pending.target {
        case .pane(let id):
            if hasRunningForwards(sessionIDs: [id]), !forwardsAuthorized {
                pendingForwardClose = .pane(id)
                pendingForwardCloseWorkspaceID = pending.workspaceID
            } else {
                closePaneNow(id, workspaceID: pending.workspaceID)
            }
        case .tab(let id):
            guard let currentTab = archive.workspaces.first(where: { $0.id == pending.workspaceID })?
                .tabs.first(where: { $0.id == id }) else { return }
            guard Set(currentTab.paneTree.terminalIDs) == pending.sessionIDs else {
                showNotice(
                    String(localized: "The tab changed while the remote Agent was stopping, so SunShell left it open."),
                    level: .warning
                )
                return
            }
            if hasRunningForwards(sessionIDs: pending.sessionIDs), !forwardsAuthorized {
                pendingForwardClose = .tab(id)
                pendingForwardCloseWorkspaceID = pending.workspaceID
            } else {
                closeTabNow(id, workspaceID: pending.workspaceID)
            }
        }
    }

    func activate(_ id: UUID) {
        guard let workspace = selectedWorkspace,
              let tab = workspace.tabs.first(where: { $0.id == workspace.activeTabID }),
              tab.paneTree.terminalIDs.contains(id) else { return }
        guard interaction.activePaneID(in: tab) != id else { return }
        interaction.setActivePaneID(id, in: tab)
        scheduleActivePanePersistence(workspaceID: workspace.id, tabID: tab.id, paneID: id)
        DispatchQueue.main.async { self.runtimes.focus(id) }
        synchronizeGitContext()
    }

    func restartActive() {
        guard let session = activeSession else { return }
        runtimes.restart(session: session, host: hostForSession(session), jumpHosts: jumpHostsForSession(session))
    }

    func clearActiveTerminal() {
        guard let id = activeTab?.activePaneID else { return }
        runtimes.clearTerminal(id, dropScrollback: true, repaintPrompt: true)
    }

    func clearActiveTerminalScrollback() {
        guard let id = activeTab?.activePaneID else { return }
        runtimes.clearTerminal(id, dropScrollback: true, repaintPrompt: false)
    }

    func toggleActiveRecording() {
        guard let session = activeSession else { return }
        switch recordings.state(for: session.id) {
        case .inactive, .failed:
            guard runtimes.state(for: session.id) == .running else {
                showNotice(String(localized: "The selected terminal is not running."), level: .warning); return
            }
        case .recording, .finishing: break
        }
        let dimensions = runtimes.terminalDimensions(for: session.id)
        let shell: String
        switch session.kind {
        case .local:
            shell = UserDefaults.standard.string(forKey: "defaultShell").flatMap { $0.isEmpty ? nil : $0 }
                ?? ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"
        case .ssh:
            shell = "/usr/bin/ssh"
        }
        Task {
            do {
                try await recordings.toggle(session: session, columns: dimensions.columns,
                                            rows: dimensions.rows, shell: shell)
            } catch { showNotice(error.localizedDescription, level: .error) }
        }
    }

    func chooseRecordingDirectory() {
        let panel = NSOpenPanel(); panel.canChooseFiles = false; panel.canChooseDirectories = true
        panel.canCreateDirectories = true; panel.allowsMultipleSelection = false; panel.directoryURL = recordings.directory
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task {
            do { try await recordings.changeDirectory(url) }
            catch { showNotice(error.localizedDescription, level: .error) }
        }
    }

    func shutdown() async {
        titles.flushAll()
        connectionTestTasks.values.forEach { $0.cancel() }
        connectionTestTasks.removeAll()
        ai.stopAll()
        await ai.flushPersistence()
        git.shutdown()
        await agents.shutdown()
        recordings.prepareForShutdown()
        forwards.stopEverything()
        await sftp.closeAllSessions()
        runtimes.stopAll()
        await sshPool.disconnectAll()
        await recordings.shutdown()
        saveTask?.cancel()
        saveTask = nil
        workspaceSaveGeneration &+= 1
        let generation = workspaceSaveGeneration
        hasUnsavedWorkspaceChanges = true
        var snapshot = archive
        snapshot.schemaVersion = WorkspaceArchive.currentSchemaVersion
        await persistWorkspace(snapshot, generation: generation)
    }

    func openAIInspector(attachSelection: Bool = false) {
        selectInspector(.assistant)
        if attachSelection { attachActiveTerminalSelectionToAI() }
    }

    func attachActiveTerminalSelectionToAI() {
        guard let workspaceID = selectedWorkspaceID,
              let session = activeSession,
              let selected = runtimes.selectedText(for: session.id),
              !selected.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            showNotice(String(localized: "Select terminal text before asking AI."), level: .warning); return
        }
        do {
            try ai.addAttachment(
                AIContextSanitizer.attachment(source: .terminalSelection, title: session.title, text: selected),
                workspaceID: workspaceID
            )
            selectInspector(.assistant)
        } catch { showNotice(error.localizedDescription, level: .error) }
    }

    @discardableResult
    func attachActiveTerminalSnapshotToAI(showNoticeOnFailure: Bool = true) -> Bool {
        guard let workspaceID = selectedWorkspaceID, let session = activeSession else {
            if showNoticeOnFailure {
                showNotice(String(localized: "Select a terminal before using AI."), level: .warning)
            }
            return false
        }
        let directory = runtimes.currentDirectory(for: session.id) ?? session.directoryIntent ?? "~"
        let state = terminalAIStateDescription(runtimes.state(for: session.id))
        let target: String
        switch session.kind {
        case .local:
            target = String(localized: "Local terminal")
        case .ssh(let hostID):
            if let host = host(hostID) { target = "\(host.username)@\(host.host):\(host.port)" }
            else { target = String(localized: "SSH terminal") }
        }
        let output = runtimes.recentOutput(for: session.id) ?? String(localized: "No terminal output is available yet.")
        let snapshot = """
        Terminal: \(session.title)
        Target: \(target)
        Directory: \(directory)
        Runtime state: \(state)

        Recent terminal output:
        ```text
        \(output)
        ```
        """
        do {
            let attachment = try AIContextSanitizer.attachment(
                source: .terminalSnapshot,
                title: String(localized: "Live terminal · \(session.title)"),
                text: snapshot
            )
            try ai.upsertTerminalSnapshot(attachment, workspaceID: workspaceID)
            return true
        } catch {
            if showNoticeOnFailure { showNotice(error.localizedDescription, level: .error) }
            return false
        }
    }

    func sendTerminalAI(_ prompt: String, workspaceID: UUID, includeTerminalContext: Bool) {
        if includeTerminalContext { _ = attachActiveTerminalSnapshotToAI(showNoticeOnFailure: false) }
        ai.send(prompt, workspaceID: workspaceID)
    }

    func attachLocalFileToAI(_ url: URL) {
        guard let workspaceID = selectedWorkspaceID else { return }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        do {
            let values = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
            guard values.isRegularFile == true else { throw AIError.binaryFile }
            guard (values.fileSize ?? 0) <= AIContextSanitizer.attachmentLimit else { throw AIError.attachmentTooLarge }
            let text = try AIContextSanitizer.decodeText(Data(contentsOf: url))
            try ai.addAttachment(
                AIContextSanitizer.attachment(source: .localFile, title: url.lastPathComponent, text: text),
                workspaceID: workspaceID
            )
            selectInspector(.assistant)
        } catch { showNotice(error.localizedDescription, level: .error) }
    }

    func attachRemoteFileToAI(_ entry: RemoteFileEntry, session: TerminalSession, host: HostProfile) async {
        guard let workspaceID = selectedWorkspaceID else { return }
        do {
            let text = try await sftp.readTextFile(entry, host: host, jumpHosts: jumpHostsForSession(session),
                                                   maximumBytes: AIContextSanitizer.attachmentLimit)
            try ai.addAttachment(
                AIContextSanitizer.attachment(source: .remoteFile, title: entry.path, text: text),
                workspaceID: workspaceID
            )
            selectInspector(.assistant)
        } catch { showNotice(error.localizedDescription, level: .error) }
    }

    func insertAICommand(_ command: String, targetID: UUID) {
        let safeCommand = command.dropTrailingNewlines()
        guard !safeCommand.isEmpty, runtimes.send(safeCommand, to: targetID) else {
            showNotice(String(localized: "The selected terminal is no longer connected."), level: .error); return
        }
        runtimes.focus(targetID)
    }

    func runAICommand(_ command: String, targetID: UUID) {
        let safeCommand = command.dropTrailingNewlines()
        guard !safeCommand.isEmpty, runtimes.send(safeCommand + "\n", to: targetID) else {
            showNotice(String(localized: "The selected terminal is no longer connected."), level: .error); return
        }
        runtimes.focus(targetID)
        showNotice(String(localized: "AI command sent to terminal."), level: .success)
    }

    func makeFileEditorWindow(path: String, sourceSession: TerminalSession) -> UUID? {
        let host = hostForSession(sourceSession)
        if case .ssh = sourceSession.kind, host == nil {
            showNotice(String(localized: "The editor connection is no longer available."), level: .error)
            return nil
        }
        let editorSession = TerminalSession(
            kind: sourceSession.kind,
            title: URL(fileURLWithPath: path).lastPathComponent,
            directoryIntent: sourceSession.kind == .local
                ? URL(fileURLWithPath: path).deletingLastPathComponent().path
                : nil,
            colorMark: sourceSession.colorMark,
            launchIntent: .textEditor(path: path)
        )
        let editor = FileEditorWindowSession(
            session: editorSession,
            host: host,
            jumpHosts: host.map(resolvedJumpHosts) ?? [],
            path: path
        )
        fileEditorWindows[editor.id] = editor
        return editor.id
    }

    func closeFileEditorWindow(_ id: UUID) {
        runtimes.forget(id)
        fileEditorWindows[id] = nil
    }

    private func terminalAIStateDescription(_ state: TerminalRuntimeState) -> String {
        switch state {
        case .idle: String(localized: "Idle")
        case .awaitingCredential: String(localized: "Waiting for credential")
        case .awaitingHostTrust: String(localized: "Waiting for host-key approval")
        case .connecting(let stage): String(localized: "Connecting · \(stage)")
        case .reconnecting(let attempt, _): String(localized: "Reconnecting · attempt \(attempt)")
        case .running: String(localized: "Running")
        case .stalled(let message), .blocked(let message), .failed(let message): message
        case .exited(let code): code.map { String(localized: "Exited with code \(Int($0))") }
            ?? String(localized: "Exited")
        }
    }

    func disconnectActive() {
        guard let session = activeSession, case .ssh = session.kind else { return }
        forwards.stopAll(sessionID: session.id, forwards: archive.portForwards, clearRestoreIntent: true)
        updateSession(session.id) { value in var copy = value; copy.state = .disconnected; return copy }
        runtimes.stop(session.id)
    }

    func reconnectActive() {
        guard let session = activeSession, case .ssh = session.kind else { return }
        updateSession(session.id) { value in var copy = value; copy.state = .connecting; return copy }
    }

    func openHostInNewTab(_ host: HostProfile) {
        guard isWorkspaceOpen else {
            connectFromConsole(host)
            return
        }
        do {
            _ = try usableMaterializedHost(host)
        } catch {
            showNotice(error.localizedDescription, level: .error)
            return
        }
        guard var workspace = selectedWorkspace else { return }
        let session = TerminalSession(kind: .ssh(hostID: host.id), title: host.name, colorMark: "mint")
        let tab = WorkspaceTab(title: host.name, paneTree: .terminal(session), activePaneID: session.id)
        workspace.tabs.append(tab); workspace.activeTabID = tab.id; workspace.updatedAt = .now
        selectedWorkspace = workspace
    }

    func replaceActivePane(with host: HostProfile) {
        do {
            _ = try usableMaterializedHost(host)
        } catch {
            showNotice(error.localizedDescription, level: .error)
            return
        }
        guard var workspace = selectedWorkspace,
              let tabIndex = workspace.tabs.firstIndex(where: { $0.id == workspace.activeTabID }) else { return }
        var tab = workspace.tabs[tabIndex]
        let oldID = tab.activePaneID
        let replacement = TerminalSession(id: oldID, kind: .ssh(hostID: host.id), title: host.name, colorMark: "mint")
        runtimes.forget(oldID)
        titles.forget(oldID)
        tab.paneTree = tab.paneTree.replacingSession(id: oldID) { _ in replacement }
        tab.title = host.name; tab.updatedAt = .now
        workspace.tabs[tabIndex] = tab; selectedWorkspace = workspace
    }

    func splitRight(with host: HostProfile) {
        do {
            _ = try usableMaterializedHost(host)
        } catch {
            showNotice(error.localizedDescription, level: .error)
            return
        }
        splitActive(.horizontal, session: TerminalSession(kind: .ssh(hostID: host.id), title: host.name, colorMark: "mint"))
    }

    func beginNewHost() {
        hostEditorDraft = HostProfile(name: "", host: "", username: "root")
        showHostEditor = true
    }
    func beginEditHost(_ host: HostProfile) { hostEditorDraft = host; showHostEditor = true }

    func testConnection(_ source: HostProfile) {
        let profile: HostProfile
        do {
            profile = try usableMaterializedHost(source)
        } catch {
            showNotice(error.localizedDescription, level: .error)
            return
        }
        if case .testing = connectionTestStates[profile.id] {
            connectionTestTasks[profile.id]?.cancel()
            connectionTestTasks[profile.id] = nil
            connectionTestStates[profile.id] = nil
            showNotice(String(localized: "Connection test cancelled."), level: .info)
            return
        }
        connectionTestStates[profile.id] = .testing(.now)
        let jumpHosts: [HostProfile]
        do {
            jumpHosts = try JumpHostResolver.resolve(for: profile, hosts: archive.hosts)
                .map(usableMaterializedHost)
        }
        catch {
            let report = ConnectionDiagnosticReport(profileID: profile.id, startedAt: .now, duration: 0,
                engine: .openSSH, route: String(localized: "Jump chain"), succeeded: false,
                failureKind: .configuration, summary: error.localizedDescription)
            connectionTestStates[profile.id] = .completed(report)
            showNotice(error.localizedDescription, level: .error); return
        }
        let credentialProvider = credentialPrompts
        let approvalHandler = hostKeyPrompts
        let testHostKeyStore = hostKeyStore
        let task = Task { [weak self] in
            let report = await SSHConnectionTester.test(
                profile: profile,
                jumpHosts: jumpHosts,
                credentialProvider: credentialProvider,
                hostKeyStore: testHostKeyStore,
                hostKeyApprovalHandler: approvalHandler
            )
            guard let self, !Task.isCancelled else { return }
            self.connectionTestStates[profile.id] = .completed(report)
            self.connectionTestTasks[profile.id] = nil
            if report.succeeded {
                showNotice(String(localized: "Connection test succeeded."), level: .success)
            } else if report.failureKind != .cancelled {
                showNotice(report.summary, level: .error)
            }
        }
        connectionTestTasks[profile.id] = task
    }
    func saveHost(_ host: HostProfile, secret: String?, saveInKeychain: Bool,
                  rememberCredential: Bool = true) async throws {
        let existing = archive.hosts.first { $0.id == host.id }
        var saved = host.normalizedForConnection()
        saved.group = nil
        if let groupID = saved.groupID,
           !archive.connectionGroups.contains(where: { $0.id == groupID }) {
            saved.groupID = nil
        }
        if case .manual = saved.openSSHSource,
           saved.authentication.kind == .privateKey {
            guard let privateKeyID = saved.authentication.privateKeyID,
                  let key = archive.sshPrivateKeys.first(where: { $0.id == privateKeyID }) else {
                throw TaskShellError.processFailed(
                    String(localized: "Select a managed SSH private key.")
                )
            }
            let inspection = SSHPrivateKeyInspector.inspect(filePath: key.filePath)
            guard inspection.health.isUsable else {
                throw TaskShellError.processFailed(privateKeyHealthMessage(inspection.health))
            }
            saved.authentication.privateKeyPath = nil
            saved.authentication.secretID = nil
            saved.authentication.secretStorage = .sunShell
            if let existing,
               case .some(.host) = existing.credentialOwner,
               let staleID = existing.authentication.secretID {
                try? credentialStore(for: .sunShell).delete(id: staleID)
                try? credentialStore(for: .keychain).delete(id: staleID)
            }
        } else if saved.authentication.kind != .privateKey {
            saved.authentication.privateKeyID = nil
            saved.authentication.privateKeyPath = nil
        }
        var prospectiveHosts = archive.hosts.filter { $0.id != saved.id }
        prospectiveHosts.append(saved)
        _ = try JumpHostResolver.resolve(for: saved, hosts: prospectiveHosts)
        let targetStorage: SecretStorage = saveInKeychain ? .keychain : .sunShell
        saved = try HostCredentialPersistence.applying(
            to: saved,
            existing: existing,
            secret: secret,
            rememberCredential: rememberCredential,
            targetStorage: targetStorage
        )
        if let index = archive.hosts.firstIndex(where: { $0.id == saved.id }) { archive.hosts[index] = saved }
        else { archive.hosts.append(saved) }
        sftp.invalidateHost(saved.id)
        Task { await sshPool.invalidate(hostID: saved.id) }
        showHostEditor = false; hostEditorDraft = nil; scheduleSave()
        showNotice(String(localized: "Connection saved."), level: .success)
    }
    @discardableResult
    func duplicateHost(_ host: HostProfile) -> HostProfile {
        copyHosts([host.id], to: host.groupID).first ?? host
    }
    func deleteHost(_ host: HostProfile) {
        _ = deleteHosts([host.id])
    }

    @discardableResult
    func deleteHosts(_ hostIDs: Set<UUID>) -> ConsoleDeletionImpact {
        let impact = connectionDeletionImpact(hostIDs)
        let selected = archive.hosts.filter { hostIDs.contains($0.id) }
        for host in selected {
            connectionTestTasks[host.id]?.cancel()
            connectionTestTasks[host.id] = nil
            connectionTestStates[host.id] = nil
            if host.authentication.privateKeyID == nil,
               let id = host.authentication.secretID {
                try? credentialStore(for: .sunShell).delete(id: id)
                try? credentialStore(for: .keychain).delete(id: id)
            }
        }
        archive.hosts.removeAll { hostIDs.contains($0.id) }
        for hostID in hostIDs {
            sftp.invalidateHost(hostID)
            Task { await sshPool.invalidate(hostID: hostID) }
        }
        scheduleSave()
        return impact
    }

    func prepareSSHConfigImport() {
        do {
            importCandidates = try OpenSSHConfigImporter.load().filter { candidate in
                !archive.hosts.contains { existing in
                    if case .configAlias(let a) = existing.openSSHSource,
                       case .configAlias(let b) = candidate.openSSHSource { return a == b }
                    return false
                }
            }
            showSSHImport = true
        } catch { banner = String(localized: "Could not read ~/.ssh/config: \(error.localizedDescription)") }
    }
    func importHosts(_ ids: Set<UUID>) {
        let count = ids.count
        archive.hosts.append(contentsOf: importCandidates.filter { ids.contains($0.id) })
        showSSHImport = false; importCandidates = []; scheduleSave()
        showNotice(String(localized: "Imported \(count) connections."), level: .success)
    }

    func toggleInspector() {
        if focusMode {
            focusMode = false
            guard var workspace = selectedWorkspace else { return }
            workspace.inspectorVisible = true
            selectedWorkspace = workspace
            return
        }
        guard var workspace = selectedWorkspace else { return }
        workspace.inspectorVisible.toggle()
        selectedWorkspace = workspace
        if !workspace.inspectorVisible { focusActiveTerminalSoon() }
    }
    func toggleSidebar() {
        if focusMode {
            focusMode = false
            sidebarVisible = true
        } else {
            sidebarVisible.toggle()
            if !sidebarVisible { focusActiveTerminalSoon() }
        }
    }
    func toggleFocusMode() {
        focusMode.toggle()
        if focusMode { focusActiveTerminalSoon() }
        synchronizeGitContext()
    }
    func selectInspector(_ panel: InspectorPanel) {
        activateInspector(panel, userInitiated: true)
    }

    private func activateInspector(
        _ panel: InspectorPanel,
        userInitiated: Bool
    ) {
        guard var workspace = selectedWorkspace else { return }
        if userInitiated, let sessionID = activeSession?.id {
            if panel == .git {
                gitAutoOpenSuppressions.removeValue(forKey: sessionID)
            } else {
                gitAutoOpenSuppressions[sessionID] = git.repository?.id ?? "*"
            }
        }
        focusMode = false
        workspace.activeInspector = panel
        workspace.inspectorVisible = true
        selectedWorkspace = workspace
        synchronizeGitContext()
    }

    func setApplicationActive(_ active: Bool) {
        applicationIsActive = active
        git.setApplicationActive(active)
        synchronizeGitContext()
    }

    func setGitDirectoryOverride(_ path: String) {
        guard let sessionID = activeSession?.id else { return }
        git.setDirectoryOverride(path, for: sessionID)
        synchronizeGitContext()
    }

    func resumeGitDirectoryFollowing() {
        guard let sessionID = activeSession?.id else { return }
        git.resumeFollowingDirectory(for: sessionID)
        synchronizeGitContext()
    }

    func synchronizeGitContext() {
        guard isWorkspaceOpen, let workspace = selectedWorkspace,
              let session = activeSession else {
            git.follow(nil, panelVisible: false, applicationActive: applicationIsActive)
            return
        }
        let runtimeDirectory = runtimes.currentDirectory(for: session.id)
        let override = git.directoryOverride(for: session.id)
        let fallback: String
        switch session.kind {
        case .local:
            fallback = FileManager.default.homeDirectoryForCurrentUser.path
        case .ssh:
            fallback = "~"
        }
        let directory = override
            ?? runtimeDirectory
            ?? session.directoryIntent
            ?? fallback
        let context: GitTerminalContext
        switch session.kind {
        case .local:
            context = GitTerminalContext(
                sessionID: session.id,
                directory: directory,
                transport: .local
            )
        case .ssh:
            let runtimeState = runtimes.state(for: session.id)
            let runtimeUnavailable: Bool
            switch runtimeState {
            case .failed, .blocked, .exited:
                runtimeUnavailable = true
            default:
                runtimeUnavailable = false
            }
            guard session.state != .disconnected, !runtimeUnavailable,
                  let host = hostForSession(session) else {
                git.follow(nil, panelVisible: false, applicationActive: applicationIsActive)
                return
            }
            context = GitTerminalContext(
                sessionID: session.id,
                directory: directory,
                transport: .remote(host: host, jumpHosts: jumpHostsForSession(session))
            )
        }
        let panelVisible = !focusMode
            && workspace.inspectorVisible
            && workspace.activeInspector == .git
        git.follow(
            context,
            panelVisible: panelVisible,
            applicationActive: applicationIsActive
        )
    }
    func host(_ id: UUID) -> HostProfile? { archive.hosts.first { $0.id == id } }
    func resolvedHost(_ id: UUID) -> HostProfile? {
        guard let value = host(id) else { return nil }
        return try? materializedHost(value)
    }
    func materializedHost(_ host: HostProfile) throws -> HostProfile {
        try host.resolvingPrivateKey(in: archive.sshPrivateKeys)
    }
    func usableMaterializedHost(_ host: HostProfile) throws -> HostProfile {
        let resolved = try materializedHost(host)
        guard resolved.authentication.kind == .privateKey,
              resolved.authentication.privateKeyID != nil,
              case .manual = resolved.openSSHSource else {
            return resolved
        }
        guard let reference = privateKey(for: resolved) else {
            throw TaskShellError.processFailed(
                String(localized: "The selected SSH private key no longer exists.")
            )
        }
        let inspection = SSHPrivateKeyInspector.inspect(filePath: reference.filePath)
        guard inspection.health.isUsable else {
            throw TaskShellError.processFailed(privateKeyHealthMessage(inspection.health))
        }
        return resolved
    }
    func resolvedJumpHosts(for host: HostProfile) -> [HostProfile] {
        guard let values = try? JumpHostResolver.resolve(for: host, hosts: archive.hosts) else {
            return []
        }
        return values.compactMap { try? materializedHost($0) }
    }
    func privateKeyReferenceCount(_ keyID: UUID) -> Int {
        archive.hosts.count { $0.authentication.privateKeyID == keyID }
    }

    /// Archive-derived inputs of the activity index, memoized per archive
    /// generation.
    private var terminalSessionsByWorkspaceID: [UUID: [TerminalSession]] {
        memoized("terminalSessionsByWorkspaceID", inputs: 0) {
            Dictionary(uniqueKeysWithValues: archive.workspaces.map {
                ($0.id, $0.tabs.flatMap(\.paneTree.terminalSessions))
            })
        }
    }

    private var portForwardsBySessionID: [UUID: [PortForward]] {
        memoized("portForwardsBySessionID", inputs: 0) {
            Dictionary(grouping: archive.portForwards, by: \.sessionID)
        }
    }

    var workspaceActivityIndex: WorkspaceActivityIndex {
        let key = WorkspaceActivityIndexKey(
            runtimeGeneration: runtimes.activityGeneration,
            forwardGeneration: forwards.activityGeneration,
            recordingGeneration: recordings.activityGeneration,
            agentGeneration: agents.activityGeneration
        )
        return memoized("workspaceActivityIndex", inputs: key) {
            PerformanceSignposts.event("WorkspaceActivityIndexDerive")
            workspaceActivityIndexDeriveCount &+= 1
            return WorkspaceActivityIndexBuilder.build(
                archive: archive,
                regularWorkspaceIDs: Set(regularWorkspaces.map(\.id)),
                sessionsByWorkspaceID: terminalSessionsByWorkspaceID,
                forwardsBySessionID: portForwardsBySessionID,
                runtimes: runtimes,
                forwards: forwards,
                recordings: recordings,
                agents: agents
            )
        }
    }

    func workspaceActivity(_ workspace: Workspace) -> WorkspaceActivitySummary {
        workspaceActivityIndex.summary(for: workspace)
    }

    var workspaceActivities: [WorkspaceActivitySummary] {
        let signpost = PerformanceSignposts.begin("ConsoleBodyDerive")
        defer { PerformanceSignposts.end("ConsoleBodyDerive", signpost) }
        return workspaceActivityIndex.regularSummaries
    }

    var consoleActivityTotals: ConsoleActivityTotals {
        workspaceActivityIndex.totals
    }

    func connectionDeletionImpact(_ hostIDs: Set<UUID>) -> ConsoleDeletionImpact {
        let affected = connectionReferences(for: hostIDs)
        let activities = affected.map(workspaceActivity)
        return ConsoleDeletionImpact(
            resourceCount: hostIDs.count,
            affectedWorkspaceIDs: Set(affected.map(\.id)),
            activeWorkspaceIDs: Set(activities.filter(\.isActive).map(\.workspaceID)),
            terminalCount: 0,
            runningTerminalCount: 0,
            runningAgentCount: 0,
            runningForwardCount: 0,
            recordingCount: 0
        )
    }

    func workspaceDeletionImpact(_ workspaceIDs: Set<UUID>) -> ConsoleDeletionImpact {
        let selected = regularWorkspaces.filter { workspaceIDs.contains($0.id) }
        let activities = selected.map(workspaceActivity)
        return ConsoleDeletionImpact(
            resourceCount: selected.count,
            affectedWorkspaceIDs: Set(selected.map(\.id)),
            activeWorkspaceIDs: Set(activities.filter(\.isActive).map(\.workspaceID)),
            terminalCount: selected.reduce(0) { $0 + $1.allTerminalIDs.count },
            runningTerminalCount: activities.reduce(0) { $0 + $1.runningTerminalCount },
            runningAgentCount: activities.reduce(0) { $0 + $1.runningAgentCount },
            runningForwardCount: activities.reduce(0) { $0 + $1.runningForwardCount },
            recordingCount: activities.reduce(0) { $0 + $1.recordingCount }
        )
    }

    func hostForSession(_ session: TerminalSession) -> HostProfile? {
        if case .ssh(let id) = session.kind { return resolvedHost(id) }
        return nil
    }
    func jumpHostsForSession(_ session: TerminalSession) -> [HostProfile] {
        guard let profile = hostForSession(session) else { return [] }
        return resolvedJumpHosts(for: profile)
    }

    private func refreshAgentGitStatus(_ sessionID: UUID) async {
        guard let session = agents.sessions.first(where: { $0.id == sessionID }),
              let hostID = session.hostID,
              let host = resolvedHost(hostID) else {
            return
        }
        let jumpHosts = resolvedJumpHosts(for: host)
        _ = try? await agents.refreshGitStatus(
            sessionID: sessionID, host: host, jumpHosts: jumpHosts
        )
    }

    func portForwards(for sessionID: UUID) -> [PortForward] {
        (portForwardsBySessionID[sessionID] ?? []).sorted { $0.createdAt < $1.createdAt }
    }

    func savePortForward(_ value: PortForward) throws {
        try OpenSSHForwardInvocation.validate(value)
        var saved = value
        let wasActive: Bool
        switch forwards.state(for: value.id) {
        case .starting, .running: wasActive = true
        case .stopped, .failed: wasActive = false
        }
        if wasActive {
            forwards.stop(value.id, clearRestoreIntent: false)
            saved.restoreRequested = false
        }
        if let index = archive.portForwards.firstIndex(where: { $0.id == value.id }) {
            archive.portForwards[index] = saved
        } else { archive.portForwards.append(saved) }
        scheduleSave()
    }

    func duplicatePortForward(_ value: PortForward) {
        var copy = value; copy.id = UUID(); copy.name += String(localized: " Copy")
        copy.restoreRequested = false; copy.createdAt = .now
        archive.portForwards.append(copy); scheduleSave()
    }

    func deletePortForward(_ id: UUID) {
        forwards.remove(id); archive.portForwards.removeAll { $0.id == id }
        pendingForwardRestoreIDs.remove(id); scheduleSave()
    }

    func startPortForward(_ id: UUID) {
        guard let value = archive.portForwards.first(where: { $0.id == id }),
              let session = session(value.sessionID), case .ssh = session.kind,
              session.state != .disconnected, let host = hostForSession(session) else {
            let message = String(localized: "The SSH session for this port forward is unavailable.")
            forwards.markFailed(id, message: message); banner = message; return
        }
        let jumps = jumpHostsForSession(session)
        Task { await forwards.start(value, host: host, jumpHosts: jumps) }
    }

    func stopPortForward(_ id: UUID) { forwards.stop(id) }

    func restorePendingForwards() {
        let ids = pendingForwardRestoreIDs; pendingForwardRestoreIDs = []
        Task {
            for id in ids {
                guard archive.portForwards.contains(where: { $0.id == id }) else { continue }
                startPortForward(id)
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
    }

    func deferPendingForwardRestore() { pendingForwardRestoreIDs = [] }

    private func prepareForwardRestore(for workspaceID: UUID) {
        guard let workspace = archive.workspaces.first(where: { $0.id == workspaceID }) else {
            pendingForwardRestoreIDs = []
            return
        }
        let sessionIDs = Set(workspace.allTerminalIDs)
        pendingForwardRestoreIDs = Set(
            archive.portForwards.lazy.filter {
                $0.restoreRequested && sessionIDs.contains($0.sessionID)
            }.map(\.id)
        )
    }

    func restorePendingWorkspace() {
        guard let id = pendingWorkspaceRestoreID,
              let index = archive.workspaces.firstIndex(where: { $0.id == id }) else { return }
        pendingWorkspaceRestoreID = nil
        archive.workspaces[index] = workspaceSettingSSHState(archive.workspaces[index], state: .connecting)
        enqueueRemoteAgentRestoreRequests(in: archive.workspaces[index])
        if selectedWorkspaceID == id { startWorkspaceRuntimes(archive.workspaces[index]) }
        scheduleSave()
    }

    func deferPendingWorkspaceRestore() { pendingWorkspaceRestoreID = nil }

    func restorePendingRemoteAgents() {
        guard !pendingRemoteAgentRestoreIDs.isEmpty,
              let workspaceID = selectedWorkspaceID,
              let workspaceIndex = archive.workspaces.firstIndex(where: { $0.id == workspaceID }) else { return }
        let validIDs = Set(archive.workspaces[workspaceIndex].allTerminalIDs)
        let ids = pendingRemoteAgentRestoreIDs.intersection(validIDs)
        pendingRemoteAgentRestoreIDs = []
        for tabIndex in archive.workspaces[workspaceIndex].tabs.indices {
            archive.workspaces[workspaceIndex].tabs[tabIndex].paneTree =
                archive.workspaces[workspaceIndex].tabs[tabIndex].paneTree.mapSessions { session in
                    guard ids.contains(session.id) else { return session }
                    var copy = session
                    copy.state = .connecting
                    return copy
                }
        }
        if let workspace = selectedWorkspace { startWorkspaceRuntimes(workspace) }
        scheduleSave()
    }

    func deferPendingRemoteAgentRestore() { pendingRemoteAgentRestoreIDs = [] }

    private func prepareWorkspaceRestore(_ id: UUID) {
        guard preparedWorkspaceRestoreIDs.insert(id).inserted,
              let index = archive.workspaces.firstIndex(where: { $0.id == id }) else { return }
        switch archive.workspaces[index].restorePolicy {
        case .always:
            archive.workspaces[index] = workspaceSettingSSHState(archive.workspaces[index], state: .connecting)
            enqueueRemoteAgentRestoreRequests(in: archive.workspaces[index])
        case .ask:
            archive.workspaces[index] = workspaceSettingSSHState(archive.workspaces[index], state: .disconnected)
            pendingWorkspaceRestoreID = id
        case .never:
            archive.workspaces[index] = workspaceSettingSSHState(archive.workspaces[index], state: .disconnected)
        }
    }

    private func workspaceSettingSSHState(_ source: Workspace, state: SessionState) -> Workspace {
        var workspace = source
        for index in workspace.tabs.indices {
            workspace.tabs[index].paneTree = workspace.tabs[index].paneTree.mapSessions { session in
                guard case .ssh = session.kind else { return session }
                var copy = session
                if state == .connecting,
                   case .remoteAgent(let launch) = session.launchIntent,
                   launch.effectiveRestoreBehavior != .reattach {
                    copy.state = .disconnected
                } else {
                    copy.state = state
                }
                return copy
            }
        }
        return workspace
    }

    private func enqueueRemoteAgentRestoreRequests(in workspace: Workspace) {
        guard workspace.id == selectedWorkspaceID else { return }
        let requested = workspace.tabs.flatMap(\.paneTree.terminalSessions).compactMap { session -> UUID? in
            guard case .remoteAgent(let launch) = session.launchIntent,
                  launch.effectiveRestoreBehavior == .ask else { return nil }
            return session.id
        }
        pendingRemoteAgentRestoreIDs = Set(requested)
    }

    private func startWorkspaceRuntimes(_ workspace: Workspace) {
        let signpost = PerformanceSignposts.begin("WorkspaceRuntimeRestore")
        defer { PerformanceSignposts.end("WorkspaceRuntimeRestore", signpost) }
        let foregroundID = workspace.activeTab?.activePaneID
        let activeTabIDs = Set(workspace.activeTab?.paneTree.terminalIDs ?? [])
        let sessions = workspace.tabs.flatMap(\.paneTree.terminalSessions)
            .filter { $0.state != .disconnected }
            .sorted { lhs, rhs in
                let left = runtimeStartPriority(for: lhs.id, foregroundID: foregroundID, activeTabIDs: activeTabIDs)
                let right = runtimeStartPriority(for: rhs.id, foregroundID: foregroundID, activeTabIDs: activeTabIDs)
                return left > right
            }
        for session in sessions {
            let priority = runtimeStartPriority(
                for: session.id, foregroundID: foregroundID, activeTabIDs: activeTabIDs
            )
            _ = runtimes.runtime(for: session, host: hostForSession(session),
                                 jumpHosts: jumpHostsForSession(session), priority: priority)
        }
    }

    private func runtimeStartPriority(for sessionID: UUID, foregroundID: UUID?,
                                      activeTabIDs: Set<UUID>) -> RuntimeStartPriority {
        if sessionID == foregroundID { return .restoreForeground }
        return activeTabIDs.contains(sessionID) ? .restoreForeground : .restoreBackground
    }

    private var defaultRestorePolicy: RestorePolicy {
        guard let raw = UserDefaults.standard.string(forKey: "defaultRestorePolicy") else { return .always }
        return RestorePolicy(rawValue: raw) ?? .always
    }

    private func privateKeyHealthMessage(_ health: SSHPrivateKeyHealth) -> String {
        switch health {
        case .usable:
            return ""
        case .missing:
            return String(localized: "The SSH private key file does not exist.")
        case .unreadable:
            return String(localized: "The SSH private key file is not readable.")
        case .unsafePermissions(let permissions):
            return String(
                localized: "The SSH private key permissions are too open (\(String(permissions, radix: 8))). Restrict access before connecting."
            )
        case .invalid(let detail):
            return String(localized: "The selected file is not a valid SSH private key: \(detail)")
        }
    }

    private func workspaceWithRuntimeContext(_ source: Workspace) -> Workspace {
        var workspace = source
        for index in workspace.tabs.indices {
            workspace.tabs[index].paneTree = workspace.tabs[index].paneTree.mapSessions { session in
                var copy = session
                copy.title = titles.title(for: session)
                if let directory = runtimes.currentDirectory(for: session.id), !directory.isEmpty {
                    copy.directoryIntent = directory
                }
                return copy
            }
            let activePaneID = workspace.tabs[index].activePaneID
            if let cachedTitle = titles.titles[activePaneID] {
                workspace.tabs[index].title = cachedTitle
            }
        }
        return workspace
    }

    private func session(_ id: UUID) -> TerminalSession? {
        archive.workspaces.lazy.compactMap { workspace in
            workspace.tabs.lazy.compactMap { $0.paneTree.session(id: id) }.first
        }.first
    }

    private func hasRunningForwards(sessionIDs: Set<UUID>) -> Bool {
        archive.portForwards.contains { value in
            guard sessionIDs.contains(value.sessionID) else { return false }
            return switch forwards.state(for: value.id) {
            case .starting, .running: true
            case .stopped, .failed: false
            }
        }
    }

    private func containsRemoteAgent(sessionIDs: Set<UUID>) -> Bool {
        !remoteAgentSessions(sessionIDs: sessionIDs).isEmpty
    }

    private func remoteAgentSessions(for pending: PendingRemoteAgentClose?) -> [TerminalSession] {
        guard let pending else { return [] }
        return archive.workspaces.first(where: { $0.id == pending.workspaceID })?
            .tabs.flatMap(\.paneTree.terminalSessions)
            .filter { pending.sessionIDs.contains($0.id) && $0.isRemoteAgent }
            ?? []
    }

    private func remoteAgentSessions(sessionIDs: Set<UUID>) -> [TerminalSession] {
        selectedWorkspace?.tabs
            .flatMap(\.paneTree.terminalSessions)
            .filter { sessionIDs.contains($0.id) && $0.isRemoteAgent }
            ?? []
    }

    private func markRemoteAgentsDetached(_ sessions: [TerminalSession]) {
        let identifiers = sessions.compactMap { session -> UUID? in
            guard case .remoteAgent(let launch) = session.launchIntent,
                  case .tmux = launch.persistence else { return nil }
            return launch.agentSessionID
        }
        guard !identifiers.isEmpty else { return }
        Task {
            for id in identifiers { await agents.markTerminalSession(id, state: .idle) }
        }
    }

    private func removeForwards(sessionIDs: Set<UUID>) {
        let ids = archive.portForwards.filter { sessionIDs.contains($0.sessionID) }.map(\.id)
        for id in ids { forwards.remove(id); pendingForwardRestoreIDs.remove(id) }
        archive.portForwards.removeAll { sessionIDs.contains($0.sessionID) }
        scheduleSave()
    }

    private func updateSession(_ id: UUID, transform: (TerminalSession) -> TerminalSession) {
        guard var workspace = selectedWorkspace,
              let tabIndex = workspace.tabs.firstIndex(where: { $0.id == workspace.activeTabID }) else { return }
        workspace.tabs[tabIndex].paneTree = workspace.tabs[tabIndex].paneTree.replacingSession(id: id, transform: transform)
        workspace.tabs[tabIndex].updatedAt = .now; workspace.updatedAt = .now
        selectedWorkspace = workspace
    }

    private func updateSessionAnywhere(_ id: UUID, transform: (TerminalSession) -> TerminalSession) {
        guard let workspaceIndex = archive.workspaces.firstIndex(where: { $0.allTerminalIDs.contains(id) }) else { return }
        var workspace = archive.workspaces[workspaceIndex]
        guard let tabIndex = workspace.tabs.firstIndex(where: { $0.paneTree.terminalIDs.contains(id) }) else { return }
        workspace.tabs[tabIndex].paneTree = workspace.tabs[tabIndex].paneTree.replacingSession(id: id, transform: transform)
        workspace.tabs[tabIndex].updatedAt = .now; workspace.updatedAt = .now
        archive.workspaces[workspaceIndex] = workspace; scheduleSave()
    }

    private func updateSessionAndTab(_ id: UUID, title: String?, directory: String?) {
        guard let workspaceIndex = archive.workspaces.firstIndex(where: { $0.allTerminalIDs.contains(id) }) else { return }
        var workspace = archive.workspaces[workspaceIndex]
        guard let tabIndex = workspace.tabs.firstIndex(where: { $0.paneTree.terminalIDs.contains(id) }) else { return }
        guard let current = workspace.tabs[tabIndex].paneTree.session(id: id),
              (title != nil && title != current.title)
                || (directory != nil && directory != current.directoryIntent) else { return }
        workspace.tabs[tabIndex].paneTree = workspace.tabs[tabIndex].paneTree.replacingSession(id: id) { session in
            var copy = session
            if let title { copy.title = title }
            if let directory { copy.directoryIntent = directory }
            return copy
        }
        if workspace.tabs[tabIndex].activePaneID == id, let title { workspace.tabs[tabIndex].title = title }
        workspace.tabs[tabIndex].updatedAt = .now; workspace.updatedAt = .now
        archive.workspaces[workspaceIndex] = workspace; scheduleSave()
    }

    private var saveTask: Task<Void, Never>?
    private(set) var hasUnsavedWorkspaceChanges = false
    private(set) var workspacePersistenceError: String?
    @ObservationIgnored private var workspaceSaveGeneration: UInt64 = 0
    @ObservationIgnored private var lastWorkspaceSaveNoticeAt: Date?

    private var activePanePersistenceTasks: [UUID: Task<Void, Never>] = [:]

    private func scheduleActivePanePersistence(workspaceID: UUID, tabID: UUID, paneID: UUID) {
        activePanePersistenceTasks[tabID]?.cancel()
        activePanePersistenceTasks[tabID] = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(700))
            guard !Task.isCancelled, let self,
                  let workspaceIndex = self.archive.workspaces.firstIndex(where: { $0.id == workspaceID }),
                  let tabIndex = self.archive.workspaces[workspaceIndex].tabs
                      .firstIndex(where: { $0.id == tabID }),
                  self.archive.workspaces[workspaceIndex].tabs[tabIndex].paneTree
                      .terminalIDs.contains(paneID) else { return }
            if self.archive.workspaces[workspaceIndex].tabs[tabIndex].activePaneID != paneID {
                self.archive.workspaces[workspaceIndex].tabs[tabIndex].activePaneID = paneID
                self.scheduleSave()
            }
            self.activePanePersistenceTasks[tabID] = nil
        }
    }

    private func scheduleActiveTabPersistence(workspaceID: UUID, tabID: UUID) {
        activeTabPersistenceTasks[workspaceID]?.cancel()
        activeTabPersistenceTasks[workspaceID] = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(700))
            guard !Task.isCancelled, let self,
                  let index = self.archive.workspaces.firstIndex(where: { $0.id == workspaceID }),
                  self.interaction.activeTabID(in: self.archive.workspaces[index]) == tabID else { return }
            if self.archive.workspaces[index].activeTabID != tabID {
                self.archive.workspaces[index].activeTabID = tabID
                self.scheduleSave()
            }
            self.activeTabPersistenceTasks[workspaceID] = nil
        }
    }

    private func adjustNearestSplit(_ node: PaneNode, containing terminalID: UUID,
                                    direction: PaneDirection, delta: Double) -> (node: PaneNode, changed: Bool) {
        guard node.terminalIDs.contains(terminalID) else { return (node, false) }
        guard case .split(let id, let axis, let ratio, let first, let second) = node else { return (node, false) }
        let inFirst = first.terminalIDs.contains(terminalID)
        let child = inFirst ? first : second
        let adjustedChild = adjustNearestSplit(child, containing: terminalID, direction: direction, delta: delta)
        if adjustedChild.changed {
            return (.split(id: id, axis: axis, ratio: ratio,
                           first: inFirst ? adjustedChild.node : first,
                           second: inFirst ? second : adjustedChild.node), true)
        }
        let expected: SplitAxis = direction == .left || direction == .right ? .horizontal : .vertical
        guard axis == expected else { return (node, false) }
        let signed = direction == .left || direction == .up ? -delta : delta
        return (.split(id: id, axis: axis, ratio: min(0.9, max(0.1, ratio + signed)),
                       first: first, second: second), true)
    }

    private func scheduleSave() {
        PerformanceSignposts.event("ScheduleSave")
        workspaceSaveGeneration &+= 1
        let generation = workspaceSaveGeneration
        hasUnsavedWorkspaceChanges = true
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            guard let self else { return }
            try? await Task.sleep(for: self.persistenceRetryPolicy.workspaceSaveDebounce)
            guard !Task.isCancelled else { return }
            // Stamp the snapshot rather than `self.archive`: writing the live
            // archive would invalidate every observer of it after each save,
            // redrawing the inspector and canvas for nothing.
            var snapshot = self.archive
            snapshot.schemaVersion = WorkspaceArchive.currentSchemaVersion
            await self.persistWorkspace(snapshot, generation: generation)
        }
    }

    private func persistWorkspace(
        _ snapshot: WorkspaceArchive,
        generation: UInt64
    ) async {
        do {
            try await saveWithRetry(policy: persistenceRetryPolicy) {
                try await store.save(snapshot)
            }
            guard !Task.isCancelled, generation == workspaceSaveGeneration else {
                return
            }
            hasUnsavedWorkspaceChanges = false
            workspacePersistenceError = nil
        } catch is CancellationError {
            return
        } catch {
            guard generation == workspaceSaveGeneration else { return }
            let detail = error.localizedDescription
            workspacePersistenceError = detail
            hasUnsavedWorkspaceChanges = true
            PersistenceDiagnostics.recordFailure("workspace", error: error)
            presentWorkspaceSaveFailure(detail)
        }
    }

    private func presentWorkspaceSaveFailure(_ detail: String) {
        let now = Date.now
        if let previous = lastWorkspaceSaveNoticeAt,
           now.timeIntervalSince(previous) < persistenceRetryPolicy.failureNoticeCooldown {
            return
        }
        lastWorkspaceSaveNoticeAt = now
        showNotice(
            String(localized: "Workspace changes could not be saved.") + " " + detail,
            level: .error
        )
    }

    private func focusActiveTerminalSoon() {
        guard let sessionID = activeSession?.id else { return }
        Task { @MainActor [weak self] in
            await Task.yield()
            self?.runtimes.focus(sessionID)
        }
    }

    private static func sanitizeTerminalAgentPrompt(_ value: String) -> String {
        String(value.unicodeScalars.filter { scalar in
            scalar.value == 0x0A || scalar.value == 0x09
                || scalar.value >= 0x20 && scalar.value != 0x7F
        }).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

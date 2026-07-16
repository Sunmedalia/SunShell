import AppKit
import Foundation
import Observation
import TaskShellCore

enum PendingForwardClose: Equatable {
    case pane(UUID)
    case tab(UUID)
}

@MainActor @Observable
final class AppModel {
    var archive = WorkspaceArchive(workspaces: [])
    var selectedWorkspaceID: UUID?
    var focusMode = false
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
    var showSaveTemplate = false
    var templateNameDraft = ""
    var templateToRename: Workspace?
    var templateToDelete: Workspace?
    var templateToOverwrite: Workspace?
    var showCommandPalette = false
    var zoomedPaneID: UUID?
    var draggedTabID: UUID?
    var draggedPaneID: UUID?
    var draggedPaneSourceTabID: UUID?
    var tabDropTarget: TabDockEdge?
    var connectionTestStates: [UUID: ConnectionTestState] = [:]
    var ghosttySnapshot = AppearanceSnapshotStore.load()
    var followGhostty = UserDefaults.standard.object(forKey: "followGhostty") == nil
        ? true : UserDefaults.standard.bool(forKey: "followGhostty")

    let runtimes = TerminalRuntimeRegistry()
    let sftp = SFTPManager()
    let forwards = ForwardManager()
    let recordings = RecordingCoordinator()
    let ai = AIManager()
    let credentialPrompts: CredentialPromptCoordinator
    let hostKeyPrompts: HostKeyApprovalCoordinator
    private let store = WorkspaceStore()
    private let hostKeyStore: HostKeyStore
    private var preparedWorkspaceRestoreIDs: Set<UUID> = []
    private var connectionTestTasks: [UUID: Task<Void, Never>] = [:]
    private var tabDragToken = UUID()
    private var tabHoverTask: Task<Void, Never>?

    init() {
        let hostKeys = HostKeyStore()
        hostKeyStore = hostKeys
        credentialPrompts = CredentialPromptCoordinator()
        hostKeyPrompts = HostKeyApprovalCoordinator(hostKeyStore: hostKeys)
        runtimes.configureManagedSSH(credentialProvider: credentialPrompts,
                                     hostKeyStore: hostKeys,
                                     approvalHandler: hostKeyPrompts)
        credentialPrompts.onSecretStored = { [weak self] hostID, secretID, storage in
            guard let self, let index = self.archive.hosts.firstIndex(where: { $0.id == hostID }) else { return }
            self.archive.hosts[index].authentication.secretID = secretID
            self.archive.hosts[index].authentication.secretStorage = storage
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
        sftp.onJobsChanged = { [weak self] jobs in
            guard let self else { return }
            self.archive.transferJobs = jobs; self.scheduleSave()
        }
        sftp.onDirectoryChanged = { [weak self] sessionID, path in
            self?.updateSessionAnywhere(sessionID) { value in var copy = value; copy.sftpDirectory = path; return copy }
        }
        sftp.appHostResolver = { [weak self] in self?.host($0) }
        sftp.appJumpResolver = { [weak self] in
            guard let self else { return [] }
            return (try? JumpHostResolver.resolve(for: $0, hosts: self.archive.hosts)) ?? []
        }
        forwards.onRestoreIntentChanged = { [weak self] id, requested in
            guard let self, let index = self.archive.portForwards.firstIndex(where: { $0.id == id }) else { return }
            self.archive.portForwards[index].restoreRequested = requested; self.scheduleSave()
        }
        runtimes.onOutput = { [weak self] sessionID, data in
            self?.recordings.enqueueOutput(sessionID: sessionID, data: data)
        }
        runtimes.onResize = { [weak self] sessionID, columns, rows in
            self?.recordings.enqueueResize(sessionID: sessionID, columns: columns, rows: rows)
        }
        runtimes.onWillStop = { [weak self] sessionID in self?.recordings.stopIfNeeded(sessionID) }
        runtimes.onTitleChanged = { [weak self] sessionID, title in
            guard let self, !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
            self.updateSessionAndTab(sessionID, title: title, directory: nil)
        }
        runtimes.onDirectoryChanged = { [weak self] sessionID, directory in
            guard let self, let directory, !directory.isEmpty else { return }
            self.updateSessionAndTab(sessionID, title: nil, directory: directory)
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
        }
    }

    var selectedWorkspace: Workspace? {
        get { archive.workspaces.first { $0.id == selectedWorkspaceID } }
        set {
            guard let newValue, let index = archive.workspaces.firstIndex(where: { $0.id == newValue.id }) else { return }
            archive.workspaces[index] = newValue
            scheduleSave()
        }
    }
    var activeTab: WorkspaceTab? { selectedWorkspace?.activeTab }
    var activeSession: TerminalSession? {
        guard let tab = activeTab else { return nil }
        return tab.paneTree.session(id: tab.activePaneID)
    }
    var terminalAppearanceProfile: TerminalAppearanceProfile {
        ghosttySnapshot.map { TerminalAppearanceProfile($0.configuration) } ?? .default
    }
    var availableTerminalSessions: [TerminalSession] {
        selectedWorkspace?.tabs.flatMap { $0.paneTree.terminalSessions } ?? []
    }
    var regularWorkspaces: [Workspace] { archive.workspaces.filter { !$0.isTemplate } }
    var workspaceTemplates: [Workspace] {
        archive.workspaces.filter(\.isTemplate).sorted {
            $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }
    var filteredHosts: [HostProfile] {
        let sorted = archive.hosts.sorted {
            if $0.isFavorite != $1.isFavorite { return $0.isFavorite }
            return $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
        guard !searchText.isEmpty else { return sorted }
        return sorted.filter {
            $0.name.localizedCaseInsensitiveContains(searchText)
                || $0.host.localizedCaseInsensitiveContains(searchText)
                || $0.tags.contains { $0.localizedCaseInsensitiveContains(searchText) }
        }
    }

    func showNotice(_ message: String, level: AppNoticeLevel = .info,
                    actionTitle: String? = nil, action: (() -> Void)? = nil) {
        notice = AppNotice(message, level: level, actionTitle: actionTitle, action: action)
    }

    func dismissNotice() { notice = nil }

    func load() async {
        guard !isLoaded else { return }
        do { archive = try await store.load() } catch { banner = error.localizedDescription }
        let normalizedHosts = archive.hosts.map { $0.normalizedForConnection() }
        let repairedHostInput = normalizedHosts != archive.hosts
        archive.hosts = normalizedHosts
        if followGhostty { await syncGhosttyConfiguration(showFailure: false) }
        else { applyTerminalAppearance() }
        sftp.restoreJobs(archive.transferJobs)
        await recordings.load()
        await ai.load()
        if archive.workspaces.isEmpty { seedDemoContent() }
        if !archive.workspaces.contains(where: { !$0.isTemplate }) {
            archive.workspaces.insert(Workspace(name: String(localized: "Untitled workspace")), at: 0)
        }
        selectedWorkspaceID = archive.workspaces.first(where: { !$0.isTemplate })?.id
        if let selectedWorkspaceID { prepareWorkspaceRestore(selectedWorkspaceID) }
        pendingForwardRestoreIDs = Set(archive.portForwards.filter(\.restoreRequested).map(\.id))
        isLoaded = true
        if repairedHostInput { scheduleSave() }
        if recordings.recoveredCount > 0 {
            showNotice(String(localized: "Recovered interrupted terminal recordings."), level: .warning)
        }
        if let workspace = selectedWorkspace, workspace.restorePolicy == .always { startWorkspaceRuntimes(workspace) }
    }

    func seedDemoContent() {
        let local = TerminalSession(title: "Local shell", directoryIntent: FileManager.default.homeDirectoryForCurrentUser.path, colorMark: "sky")
        let logs = TerminalSession(title: "Service logs", directoryIntent: "/var/log", colorMark: "amber")
        let tree = PaneNode.split(id: UUID(), axis: .horizontal, ratio: 0.62, first: .terminal(local), second: .terminal(logs))
        archive.workspaces = [Workspace(name: "Today · Debug service", paneTree: tree, activePaneID: local.id,
                                        notesMarkdown: "# Debug service\n\n- Check deploy status\n- Compare error rate after restart")]
        archive.snippets = [Snippet(name: "Follow logs", commandTemplate: "tail -f {{path}}",
                                    variables: [.init(name: "path", defaultValue: "/var/log/system.log")], tags: ["logs"]),
                            Snippet(name: "Disk usage", commandTemplate: "df -h", tags: ["diagnostics"])]
    }

    func createWorkspace() {
        let workspace = Workspace(name: String(localized: "Untitled workspace"))
        archive.workspaces.insert(workspace, at: 0)
        selectedWorkspaceID = workspace.id
        scheduleSave()
    }

    func selectWorkspace(_ id: UUID) {
        guard archive.workspaces.contains(where: { $0.id == id && !$0.isTemplate }) else { return }
        selectedWorkspaceID = id
        prepareWorkspaceRestore(id)
        if let workspace = selectedWorkspace, workspace.restorePolicy == .always { startWorkspaceRuntimes(workspace) }
    }

    func beginSaveCurrentAsTemplate() {
        guard let workspace = selectedWorkspace else { return }
        templateNameDraft = workspace.name; showSaveTemplate = true
    }

    func saveCurrentAsTemplate(name: String) throws {
        guard let workspace = selectedWorkspace else { return }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw TaskShellError.processFailed(String(localized: "A template needs a name.")) }
        let result = WorkspaceTemplateService.capture(
            workspace: workspaceWithRuntimeContext(workspace), portForwards: archive.portForwards,
            name: WorkspaceTemplateService.availableName(trimmed, existingNames: workspaceTemplates.map(\.name))
        )
        archive.workspaces.append(result.workspace); archive.portForwards.append(contentsOf: result.portForwards)
        showSaveTemplate = false; templateNameDraft = ""; scheduleSave()
        showNotice(String(localized: "Template saved."), level: .success)
    }

    func instantiateTemplate(_ template: Workspace) {
        guard template.isTemplate else { return }
        let name = WorkspaceTemplateService.availableName(template.name, existingNames: regularWorkspaces.map(\.name))
        let result = WorkspaceTemplateService.instantiate(template: template,
                                                          portForwards: archive.portForwards,
                                                          name: name)
        archive.workspaces.insert(result.workspace, at: 0)
        archive.portForwards.append(contentsOf: result.portForwards)
        selectedWorkspaceID = result.workspace.id; scheduleSave()
        startWorkspaceRuntimes(result.workspace)
        let missing = result.workspace.tabs.flatMap(\.paneTree.terminalSessions).filter {
            if case .ssh(let hostID) = $0.kind { return host(hostID) == nil }
            return false
        }
        if !missing.isEmpty {
            showNotice(String(localized: "Some template connections no longer exist. Their panes were kept disconnected."), level: .warning)
        }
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

    func duplicateTemplate(_ template: Workspace) {
        guard template.isTemplate else { return }
        let result = WorkspaceTemplateService.capture(
            workspace: template, portForwards: archive.portForwards,
            name: WorkspaceTemplateService.availableName(template.name, existingNames: workspaceTemplates.map(\.name))
        )
        archive.workspaces.append(result.workspace); archive.portForwards.append(contentsOf: result.portForwards)
        scheduleSave()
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
        guard var workspace = selectedWorkspace, workspace.tabs.contains(where: { $0.id == id }) else { return }
        workspace.activeTabID = id
        selectedWorkspace = workspace
        if let pane = workspace.activeTab?.activePaneID { DispatchQueue.main.async { self.runtimes.focus(pane) } }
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

    func newLocalTab() {
        guard var workspace = selectedWorkspace else { return }
        let tab = WorkspaceTab(title: String(localized: "Local shell"))
        workspace.tabs.append(tab); workspace.activeTabID = tab.id; workspace.updatedAt = .now
        selectedWorkspace = workspace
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

    func moveTab(_ sourceID: UUID, to targetID: UUID) {
        guard var workspace = selectedWorkspace else { return }
        workspace.moveTab(sourceID, to: targetID)
        selectedWorkspace = workspace; finishTabDrag()
    }

    func beginTabDrag(_ id: UUID) {
        draggedTabID = id; draggedPaneID = nil; draggedPaneSourceTabID = nil; tabDropTarget = nil
        let token = UUID(); tabDragToken = token
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(15))
            guard let self, self.tabDragToken == token else { return }
            self.finishTabDrag()
        }
    }

    func finishTabDrag() {
        tabHoverTask?.cancel(); tabHoverTask = nil
        tabDragToken = UUID(); draggedTabID = nil; draggedPaneID = nil
        draggedPaneSourceTabID = nil; tabDropTarget = nil
    }

    func beginPaneDrag(_ paneID: UUID) {
        guard let tabID = selectedWorkspace?.activeTabID else { return }
        draggedTabID = nil; draggedPaneID = paneID; draggedPaneSourceTabID = tabID; tabDropTarget = nil
    }

    func hoverTabDuringDrag(_ id: UUID, hovering: Bool) {
        tabHoverTask?.cancel(); tabHoverTask = nil
        guard hovering, let sourceID = draggedTabID, sourceID != id else { return }
        tabHoverTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled, let self, self.draggedTabID == sourceID else { return }
            self.selectTab(id)
        }
    }

    @discardableResult func dockDraggedTab(_ edge: TabDockEdge, adjacentTo paneID: UUID) -> Bool {
        guard let sourceID = draggedTabID else { finishTabDrag(); return false }
        let result = dockTab(sourceID, edge: edge, adjacentTo: paneID)
        finishTabDrag()
        return result
    }

    @discardableResult func dockTab(_ sourceID: UUID, edge: TabDockEdge, adjacentTo paneID: UUID? = nil) -> Bool {
        guard var workspace = selectedWorkspace, sourceID != workspace.activeTabID else { return false }
        let targetID = workspace.activeTabID
        guard workspace.dockTab(sourceID, onto: targetID, adjacentTo: paneID, edge: edge) else { return false }
        let paneID = workspace.activeTab?.activePaneID
        zoomedPaneID = nil
        selectedWorkspace = workspace
        if let paneID { DispatchQueue.main.async { self.runtimes.focus(paneID) } }
        return true
    }

    @discardableResult func restoreDraggedPaneAsTab() -> Bool {
        guard let paneID = draggedPaneID, let sourceTabID = draggedPaneSourceTabID,
              var workspace = selectedWorkspace,
              workspace.restorePaneAsTab(paneID, from: sourceTabID) else { finishTabDrag(); return false }
        selectedWorkspace = workspace
        finishTabDrag()
        DispatchQueue.main.async { self.runtimes.focus(paneID) }
        return true
    }

    func closeActiveTab() {
        guard let id = selectedWorkspace?.activeTabID else { return }
        closeTab(id)
    }

    func closeTab(_ id: UUID) {
        guard let workspace = selectedWorkspace, workspace.tabs.count > 1,
              let tab = workspace.tabs.first(where: { $0.id == id }) else { return }
        if hasRunningForwards(sessionIDs: Set(tab.paneTree.terminalIDs)), pendingForwardClose != .tab(id) {
            pendingForwardClose = .tab(id); return
        }
        closeTabNow(id)
    }

    private func closeTabNow(_ id: UUID) {
        guard var workspace = selectedWorkspace, workspace.tabs.count > 1,
              let index = workspace.tabs.firstIndex(where: { $0.id == id }) else { return }
        let removedIDs = workspace.tabs[index].paneTree.terminalIDs
        workspace.tabs.remove(at: index)
        if workspace.activeTabID == id { workspace.activeTabID = workspace.tabs[min(index, workspace.tabs.count - 1)].id }
        selectedWorkspace = workspace
        removeForwards(sessionIDs: Set(removedIDs))
        for sessionID in removedIDs where !workspace.allTerminalIDs.contains(sessionID) { runtimes.forget(sessionID) }
    }

    func splitActive(_ axis: SplitAxis, session: TerminalSession? = nil) {
        guard var workspace = selectedWorkspace,
              let tabIndex = workspace.tabs.firstIndex(where: { $0.id == workspace.activeTabID }) else { return }
        var tab = workspace.tabs[tabIndex]
        let newSession = session ?? TerminalSession(title: String(localized: "Local shell"), colorMark: axis == .horizontal ? "mint" : "violet")
        tab.paneTree = tab.paneTree.splitting(terminalID: tab.activePaneID, axis: axis, newSession: newSession)
        tab.activePaneID = newSession.id; tab.updatedAt = .now
        workspace.tabs[tabIndex] = tab; workspace.updatedAt = .now; selectedWorkspace = workspace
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

    func syncGhosttyConfiguration(showFailure: Bool = true) async {
        do {
            let snapshot = try await GhosttyConfigImporter.load()
            ghosttySnapshot = snapshot; AppearanceSnapshotStore.save(snapshot); applyTerminalAppearance()
            if showFailure { showNotice(String(localized: "Ghostty settings synchronized."), level: .success) }
        } catch {
            applyTerminalAppearance()
            if showFailure { showNotice(error.localizedDescription, level: .warning) }
        }
    }

    func setFollowGhostty(_ enabled: Bool) {
        followGhostty = enabled; UserDefaults.standard.set(enabled, forKey: "followGhostty")
        if enabled { Task { await syncGhosttyConfiguration() } } else { applyTerminalAppearance() }
    }

    func applyTerminalAppearance() {
        runtimes.applyAppearance(terminalAppearanceProfile)
    }

    func changeFontSize(by delta: Double) { runtimes.changeFontSize(by: delta) }
    func resetFontSize() { runtimes.resetFontSize() }

    func closeActivePane() {
        guard let tab = activeTab, tab.paneTree.terminalIDs.count > 1 else { return }
        let id = tab.activePaneID
        if hasRunningForwards(sessionIDs: [id]), pendingForwardClose != .pane(id) {
            pendingForwardClose = .pane(id); return
        }
        closeActivePaneNow()
    }

    private func closeActivePaneNow() {
        guard var workspace = selectedWorkspace,
              let tabIndex = workspace.tabs.firstIndex(where: { $0.id == workspace.activeTabID }) else { return }
        var tab = workspace.tabs[tabIndex]
        guard tab.paneTree.terminalIDs.count > 1,
              let tree = tab.paneTree.removing(terminalID: tab.activePaneID) else { return }
        let removedID = tab.activePaneID
        tab.paneTree = tree; tab.activePaneID = tree.firstTerminalID; tab.updatedAt = .now
        workspace.tabs[tabIndex] = tab; selectedWorkspace = workspace
        removeForwards(sessionIDs: [removedID])
        runtimes.forget(removedID)
    }

    func confirmForwardBoundClose() {
        let pending = pendingForwardClose; pendingForwardClose = nil
        switch pending {
        case .pane: closeActivePaneNow()
        case .tab(let id): closeTabNow(id)
        case nil: break
        }
    }

    func cancelForwardBoundClose() { pendingForwardClose = nil }

    func activate(_ id: UUID) {
        guard var workspace = selectedWorkspace,
              let tabIndex = workspace.tabs.firstIndex(where: { $0.id == workspace.activeTabID }),
              workspace.tabs[tabIndex].paneTree.terminalIDs.contains(id) else { return }
        guard workspace.tabs[tabIndex].activePaneID != id else { return }
        workspace.tabs[tabIndex].activePaneID = id
        selectedWorkspace = workspace
        DispatchQueue.main.async { self.runtimes.focus(id) }
    }

    func restartActive() {
        guard let session = activeSession else { return }
        runtimes.restart(session: session, host: hostForSession(session), jumpHosts: jumpHostsForSession(session))
    }

    func clearActiveTerminal() {
        guard let id = activeTab?.activePaneID else { return }
        runtimes.send("\u{0C}", to: id)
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
        connectionTestTasks.values.forEach { $0.cancel() }
        connectionTestTasks.removeAll()
        ai.stop()
        await recordings.shutdown()
    }

    func openAIInspector(attachSelection: Bool = false) {
        selectInspector(.assistant)
        if attachSelection { attachActiveTerminalSelectionToAI() }
    }

    func attachActiveTerminalSelectionToAI() {
        guard let session = activeSession,
              let selected = runtimes.selectedText(for: session.id),
              !selected.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            showNotice(String(localized: "Select terminal text before asking AI."), level: .warning); return
        }
        do {
            try ai.addAttachment(AIContextSanitizer.attachment(source: .terminalSelection,
                                                               title: session.title, text: selected))
            selectInspector(.assistant)
        } catch { showNotice(error.localizedDescription, level: .error) }
    }

    func attachWorkspaceNotesToAI() {
        guard let workspace = selectedWorkspace,
              !workspace.notesMarkdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            showNotice(String(localized: "Workspace notes are empty."), level: .warning); return
        }
        do {
            try ai.addAttachment(AIContextSanitizer.attachment(source: .workspaceNotes,
                                                               title: workspace.name, text: workspace.notesMarkdown))
            selectInspector(.assistant)
        } catch { showNotice(error.localizedDescription, level: .error) }
    }

    func attachLocalFileToAI(_ url: URL) {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        do {
            let values = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
            guard values.isRegularFile == true else { throw AIError.binaryFile }
            guard (values.fileSize ?? 0) <= AIContextSanitizer.attachmentLimit else { throw AIError.attachmentTooLarge }
            let text = try AIContextSanitizer.decodeText(Data(contentsOf: url))
            try ai.addAttachment(AIContextSanitizer.attachment(source: .localFile,
                                                               title: url.lastPathComponent, text: text))
            selectInspector(.assistant)
        } catch { showNotice(error.localizedDescription, level: .error) }
    }

    func attachRemoteFileToAI(_ entry: RemoteFileEntry, session: TerminalSession, host: HostProfile) async {
        do {
            let text = try await sftp.readTextFile(entry, host: host, jumpHosts: jumpHostsForSession(session),
                                                   maximumBytes: AIContextSanitizer.attachmentLimit)
            try ai.addAttachment(AIContextSanitizer.attachment(source: .remoteFile,
                                                               title: entry.path, text: text))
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

    func saveAICommandAsSnippet(_ command: String, name: String) {
        let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return }
        archive.snippets.append(Snippet(name: title, commandTemplate: command.dropTrailingNewlines(),
                                        tags: ["ai"], danger: .caution))
        scheduleSave(); showNotice(String(localized: "AI command saved as a snippet."), level: .success)
    }

    func appendAITextToNotes(_ text: String) {
        guard var workspace = selectedWorkspace else { return }
        let separator = workspace.notesMarkdown.isEmpty ? "" : "\n\n"
        workspace.notesMarkdown += separator + text
        selectedWorkspace = workspace
        showNotice(String(localized: "AI response appended to workspace notes."), level: .success)
    }

    func insertSnippet(_ snippet: Snippet, values: [String: String], targetID: UUID) throws {
        let command = try snippet.expanded(values: values)
        guard runtimes.send(command, to: targetID) else {
            throw TaskShellError.processFailed(String(localized: "The selected terminal is not connected."))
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
        guard var workspace = selectedWorkspace else { return }
        let session = TerminalSession(kind: .ssh(hostID: host.id), title: host.name, colorMark: "mint")
        let tab = WorkspaceTab(title: host.name, paneTree: .terminal(session), activePaneID: session.id)
        workspace.tabs.append(tab); workspace.activeTabID = tab.id; workspace.updatedAt = .now
        selectedWorkspace = workspace
    }

    func replaceActivePane(with host: HostProfile) {
        guard var workspace = selectedWorkspace,
              let tabIndex = workspace.tabs.firstIndex(where: { $0.id == workspace.activeTabID }) else { return }
        var tab = workspace.tabs[tabIndex]
        let oldID = tab.activePaneID
        let replacement = TerminalSession(id: oldID, kind: .ssh(hostID: host.id), title: host.name, colorMark: "mint")
        runtimes.forget(oldID)
        tab.paneTree = tab.paneTree.replacingSession(id: oldID) { _ in replacement }
        tab.title = host.name; tab.updatedAt = .now
        workspace.tabs[tabIndex] = tab; selectedWorkspace = workspace
    }

    func splitRight(with host: HostProfile) {
        splitActive(.horizontal, session: TerminalSession(kind: .ssh(hostID: host.id), title: host.name, colorMark: "mint"))
    }

    func beginNewHost() {
        hostEditorDraft = HostProfile(name: "", host: "", username: "root")
        showHostEditor = true
    }
    func beginEditHost(_ host: HostProfile) { hostEditorDraft = host; showHostEditor = true }

    func testConnection(_ profile: HostProfile) {
        if case .testing = connectionTestStates[profile.id] {
            connectionTestTasks[profile.id]?.cancel()
            connectionTestTasks[profile.id] = nil
            connectionTestStates[profile.id] = nil
            showNotice(String(localized: "Connection test cancelled."), level: .info)
            return
        }
        connectionTestStates[profile.id] = .testing(.now)
        let jumpHosts: [HostProfile]
        do { jumpHosts = try JumpHostResolver.resolve(for: profile, hosts: archive.hosts) }
        catch {
            let report = ConnectionDiagnosticReport(profileID: profile.id, startedAt: .now, duration: 0,
                engine: .openSSH, route: String(localized: "Jump chain"), succeeded: false,
                failureKind: .configuration, summary: error.localizedDescription)
            connectionTestStates[profile.id] = .completed(report)
            showNotice(error.localizedDescription, level: .error); return
        }
        let task = Task { [weak self] in
            let report = await OpenSSHConnectionTester.test(profile: profile, jumpHosts: jumpHosts)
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
    func saveHost(_ host: HostProfile, secret: String?, saveInKeychain: Bool) async throws {
        var saved = host.normalizedForConnection()
        var prospectiveHosts = archive.hosts.filter { $0.id != saved.id }
        prospectiveHosts.append(saved)
        _ = try JumpHostResolver.resolve(for: saved, hosts: prospectiveHosts)
        let targetStorage: SecretStorage = saveInKeychain ? .keychain : .sunShell
        if saved.authentication.kind == .agent {
            if let id = saved.authentication.secretID {
                try? credentialStore(for: .sunShell).delete(id: id)
                try? credentialStore(for: .keychain).delete(id: id)
            }
            saved.authentication.secretID = nil
            saved.authentication.secretStorage = .sunShell
        } else {
            let secretID = saved.authentication.secretID ?? "host.\(saved.id.uuidString)"
            if let secret, !secret.isEmpty {
                try credentialStore(for: targetStorage).write(Data(secret.utf8), id: secretID)
                try? alternateCredentialStore(for: targetStorage).delete(id: secretID)
                saved.authentication.secretID = secretID
                saved.authentication.secretStorage = targetStorage
            } else if saved.authentication.secretID != nil,
                      saved.authentication.secretStorage != targetStorage {
                guard let data = try credentialStore(for: saved.authentication.secretStorage).read(id: secretID) else {
                    throw TaskShellError.missingSecret
                }
                try credentialStore(for: targetStorage).write(data, id: secretID)
                try? credentialStore(for: saved.authentication.secretStorage).delete(id: secretID)
                saved.authentication.secretStorage = targetStorage
            } else if saved.authentication.secretID == nil {
                saved.authentication.secretStorage = targetStorage
            }
        }
        if let index = archive.hosts.firstIndex(where: { $0.id == saved.id }) { archive.hosts[index] = saved }
        else { archive.hosts.append(saved) }
        showHostEditor = false; hostEditorDraft = nil; scheduleSave()
        showNotice(String(localized: "Connection saved."), level: .success)
    }
    func duplicateHost(_ host: HostProfile) {
        var copy = host; copy.id = UUID(); copy.name += String(localized: " Copy"); copy.authentication.secretID = nil
        archive.hosts.append(copy); scheduleSave()
    }
    func deleteHost(_ host: HostProfile) {
        connectionTestTasks[host.id]?.cancel(); connectionTestTasks[host.id] = nil
        connectionTestStates[host.id] = nil
        archive.hosts.removeAll { $0.id == host.id }
        if let id = host.authentication.secretID {
            try? credentialStore(for: .sunShell).delete(id: id)
            try? credentialStore(for: .keychain).delete(id: id)
        }
        scheduleSave()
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

    func toggleInspector() { guard var workspace = selectedWorkspace else { return }; workspace.inspectorVisible.toggle(); selectedWorkspace = workspace }
    func selectInspector(_ panel: InspectorPanel) { guard var workspace = selectedWorkspace else { return }; workspace.activeInspector = panel; workspace.inspectorVisible = true; selectedWorkspace = workspace }
    func updateNotes(_ text: String) { guard var workspace = selectedWorkspace else { return }; workspace.notesMarkdown = text; selectedWorkspace = workspace }
    func host(_ id: UUID) -> HostProfile? { archive.hosts.first { $0.id == id } }
    func hostForSession(_ session: TerminalSession) -> HostProfile? { if case .ssh(let id) = session.kind { return host(id) }; return nil }
    func jumpHostsForSession(_ session: TerminalSession) -> [HostProfile] {
        guard let profile = hostForSession(session) else { return [] }
        return (try? JumpHostResolver.resolve(for: profile, hosts: archive.hosts)) ?? []
    }

    func portForwards(for sessionID: UUID) -> [PortForward] {
        archive.portForwards.filter { $0.sessionID == sessionID }.sorted { $0.createdAt < $1.createdAt }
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

    func restorePendingWorkspace() {
        guard let id = pendingWorkspaceRestoreID,
              let index = archive.workspaces.firstIndex(where: { $0.id == id }) else { return }
        pendingWorkspaceRestoreID = nil
        archive.workspaces[index] = workspaceSettingSSHState(archive.workspaces[index], state: .connecting)
        if selectedWorkspaceID == id { startWorkspaceRuntimes(archive.workspaces[index]) }
        scheduleSave()
    }

    func deferPendingWorkspaceRestore() { pendingWorkspaceRestoreID = nil }

    private func prepareWorkspaceRestore(_ id: UUID) {
        guard preparedWorkspaceRestoreIDs.insert(id).inserted,
              let index = archive.workspaces.firstIndex(where: { $0.id == id }) else { return }
        switch archive.workspaces[index].restorePolicy {
        case .always:
            archive.workspaces[index] = workspaceSettingSSHState(archive.workspaces[index], state: .connecting)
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
                var copy = session; copy.state = state; return copy
            }
        }
        return workspace
    }

    private func startWorkspaceRuntimes(_ workspace: Workspace) {
        for session in workspace.tabs.flatMap(\.paneTree.terminalSessions) {
            _ = runtimes.runtime(for: session, host: hostForSession(session), jumpHosts: jumpHostsForSession(session))
        }
    }

    private func workspaceWithRuntimeContext(_ source: Workspace) -> Workspace {
        var workspace = source
        for index in workspace.tabs.indices {
            workspace.tabs[index].paneTree = workspace.tabs[index].paneTree.mapSessions { session in
                guard let directory = runtimes.currentDirectory(for: session.id), !directory.isEmpty else { return session }
                var copy = session; copy.directoryIntent = directory; return copy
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
        saveTask?.cancel(); archive.schemaVersion = WorkspaceArchive.currentSchemaVersion; let snapshot = archive
        saveTask = Task { [store] in
            try? await Task.sleep(for: .milliseconds(350)); guard !Task.isCancelled else { return }
            try? await store.save(snapshot); try? await store.snapshot(snapshot)
        }
    }
}

import Foundation
import Observation
import TaskShellCore

@MainActor @Observable
final class AppModel {
    var archive = WorkspaceArchive(workspaces: [])
    var selectedWorkspaceID: UUID?
    var focusMode = false
    var searchText = ""
    var banner: String?
    var isLoaded = false
    var hostEditorDraft: HostProfile?
    var showHostEditor = false
    var showSSHImport = false
    var importCandidates: [HostProfile] = []

    let runtimes = TerminalRuntimeRegistry()
    let sftp = SFTPManager()
    private let store = WorkspaceStore()
    private let secretStore = KeychainSecretStore()

    init() {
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
    var availableTerminalSessions: [TerminalSession] {
        selectedWorkspace?.tabs.flatMap { $0.paneTree.terminalSessions } ?? []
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

    func load() async {
        guard !isLoaded else { return }
        requestExternalVolumeAccess()
        do { archive = try await store.load() } catch { banner = error.localizedDescription }
        sftp.restoreJobs(archive.transferJobs)
        if archive.workspaces.isEmpty { seedDemoContent() }
        selectedWorkspaceID = archive.workspaces.first?.id
        isLoaded = true
    }

    /// A shell may resolve executables from external or network volumes while its
    /// startup files are loading. Touch mounted volume roots from the application
    /// process so macOS can present the privacy prompt described by Info.plist,
    /// instead of leaving the child shell blocked inside `readdir` with no UI.
    private func requestExternalVolumeAccess() {
        let keys: [URLResourceKey] = [.volumeIsRemovableKey, .volumeIsLocalKey]
        let volumes = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: keys,
                                                            options: [.skipHiddenVolumes]) ?? []
        Task.detached(priority: .utility) {
            for volume in volumes where volume.path.hasPrefix("/Volumes/") {
                let children = (try? FileManager.default.contentsOfDirectory(at: volume,
                                                                              includingPropertiesForKeys: [.isDirectoryKey],
                                                                              options: [.skipsHiddenFiles])) ?? []
                // Touch only the first level. This is enough to trigger the system
                // volume grant without recursively scanning user data.
                for child in children where (try? child.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                    _ = try? FileManager.default.contentsOfDirectory(at: child,
                                                                      includingPropertiesForKeys: nil,
                                                                      options: [.skipsHiddenFiles])
                }
            }
        }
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

    func selectWorkspace(_ id: UUID) { selectedWorkspaceID = id }

    func selectTab(_ id: UUID) {
        guard var workspace = selectedWorkspace, workspace.tabs.contains(where: { $0.id == id }) else { return }
        workspace.activeTabID = id
        selectedWorkspace = workspace
        if let pane = workspace.activeTab?.activePaneID { DispatchQueue.main.async { self.runtimes.focus(pane) } }
    }

    func newLocalTab() {
        guard var workspace = selectedWorkspace else { return }
        let tab = WorkspaceTab(title: String(localized: "Local shell"))
        workspace.tabs.append(tab); workspace.activeTabID = tab.id; workspace.updatedAt = .now
        selectedWorkspace = workspace
    }

    func closeTab(_ id: UUID) {
        guard var workspace = selectedWorkspace, workspace.tabs.count > 1,
              let index = workspace.tabs.firstIndex(where: { $0.id == id }) else { return }
        let removedIDs = workspace.tabs[index].paneTree.terminalIDs
        workspace.tabs.remove(at: index)
        if workspace.activeTabID == id { workspace.activeTabID = workspace.tabs[min(index, workspace.tabs.count - 1)].id }
        selectedWorkspace = workspace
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

    func closeActivePane() {
        guard var workspace = selectedWorkspace,
              let tabIndex = workspace.tabs.firstIndex(where: { $0.id == workspace.activeTabID }) else { return }
        var tab = workspace.tabs[tabIndex]
        guard tab.paneTree.terminalIDs.count > 1,
              let tree = tab.paneTree.removing(terminalID: tab.activePaneID) else { return }
        let removedID = tab.activePaneID
        tab.paneTree = tree; tab.activePaneID = tree.firstTerminalID; tab.updatedAt = .now
        workspace.tabs[tabIndex] = tab; selectedWorkspace = workspace
        runtimes.forget(removedID)
    }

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

    func insertSnippet(_ snippet: Snippet, values: [String: String], targetID: UUID) throws {
        let command = try snippet.expanded(values: values)
        guard runtimes.send(command, to: targetID) else {
            throw TaskShellError.processFailed(String(localized: "The selected terminal is not connected."))
        }
    }

    func disconnectActive() {
        guard let session = activeSession, case .ssh = session.kind else { return }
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
        hostEditorDraft = HostProfile(name: "", host: "", username: NSUserName())
        showHostEditor = true
    }
    func beginEditHost(_ host: HostProfile) { hostEditorDraft = host; showHostEditor = true }
    func saveHost(_ host: HostProfile, secret: String?, saveSecret: Bool) async throws {
        var saved = host
        var prospectiveHosts = archive.hosts.filter { $0.id != saved.id }
        prospectiveHosts.append(saved)
        _ = try JumpHostResolver.resolve(for: saved, hosts: prospectiveHosts)
        if saveSecret, let secret, !secret.isEmpty {
            let secretID = saved.authentication.secretID ?? "host.\(saved.id.uuidString)"
            try secretStore.write(Data(secret.utf8), id: secretID)
            saved.authentication.secretID = secretID
        } else if !saveSecret, let id = saved.authentication.secretID {
            try? secretStore.delete(id: id); saved.authentication.secretID = nil
        }
        if let index = archive.hosts.firstIndex(where: { $0.id == saved.id }) { archive.hosts[index] = saved }
        else { archive.hosts.append(saved) }
        showHostEditor = false; hostEditorDraft = nil; scheduleSave()
    }
    func duplicateHost(_ host: HostProfile) {
        var copy = host; copy.id = UUID(); copy.name += String(localized: " Copy"); copy.authentication.secretID = nil
        archive.hosts.append(copy); scheduleSave()
    }
    func deleteHost(_ host: HostProfile) {
        archive.hosts.removeAll { $0.id == host.id }
        if let id = host.authentication.secretID { try? secretStore.delete(id: id) }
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
        archive.hosts.append(contentsOf: importCandidates.filter { ids.contains($0.id) })
        showSSHImport = false; importCandidates = []; scheduleSave()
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

    private var saveTask: Task<Void, Never>?
    private func scheduleSave() {
        saveTask?.cancel(); archive.schemaVersion = WorkspaceArchive.currentSchemaVersion; let snapshot = archive
        saveTask = Task { [store] in
            try? await Task.sleep(for: .milliseconds(350)); guard !Task.isCancelled else { return }
            try? await store.save(snapshot); try? await store.snapshot(snapshot)
        }
    }
}

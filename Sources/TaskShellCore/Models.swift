import Foundation

public enum TransportEngine: String, Codable, CaseIterable, Sendable { case citadel, openSSH }
public enum AuthenticationKind: String, Codable, CaseIterable, Sendable { case password, privateKey, agent }
public enum SecretStorage: String, Codable, CaseIterable, Sendable { case sunShell, keychain }
public enum ProxyKind: String, Codable, CaseIterable, Sendable { case none, http, socks5 }

public enum CredentialOwner: Codable, Hashable, Sendable {
    case host(UUID)
    case privateKey(UUID)
}

public struct ConnectionGroup: Identifiable, Codable, Hashable, Sendable {
    public var id: UUID
    public var name: String

    public init(id: UUID = UUID(), name: String) {
        self.id = id
        self.name = name
    }

    public func normalized() -> ConnectionGroup {
        var copy = self
        copy.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return copy
    }
}

public struct SSHPrivateKeyReference: Identifiable, Codable, Hashable, Sendable {
    public var id: UUID
    public var name: String
    public var filePath: String
    public var algorithm: String?
    public var fingerprint: String?
    public var secretID: String?
    public var secretStorage: SecretStorage
    public var createdAt: Date
    public var updatedAt: Date

    public init(
        id: UUID = UUID(),
        name: String,
        filePath: String,
        algorithm: String? = nil,
        fingerprint: String? = nil,
        secretID: String? = nil,
        secretStorage: SecretStorage = .sunShell,
        createdAt: Date = .now,
        updatedAt: Date = .now
    ) {
        self.id = id
        self.name = name
        self.filePath = filePath
        self.algorithm = algorithm
        self.fingerprint = fingerprint
        self.secretID = secretID
        self.secretStorage = secretStorage
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    public func normalized() -> SSHPrivateKeyReference {
        var copy = self
        copy.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        copy.filePath = NSString(
            string: filePath.trimmingCharacters(in: .whitespacesAndNewlines)
        ).expandingTildeInPath
        copy.algorithm = algorithm?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        copy.fingerprint = fingerprint?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        return copy
    }
}

public struct ProxyConfiguration: Codable, Hashable, Sendable {
    public var kind: ProxyKind
    public var host: String
    public var port: Int

    public init(kind: ProxyKind = .none, host: String = "", port: Int = 1080) {
        self.kind = kind; self.host = host; self.port = port
    }

    public var isEnabled: Bool { kind != .none }
}
public enum OpenSSHProfileSource: Codable, Hashable, Sendable {
    case manual
    case configAlias(String)
}

public struct AuthenticationReference: Codable, Hashable, Sendable {
    public var kind: AuthenticationKind
    public var secretID: String?
    public var privateKeyPath: String?
    public var privateKeyID: UUID?
    public var secretStorage: SecretStorage
    public init(kind: AuthenticationKind = .agent, secretID: String? = nil, privateKeyPath: String? = nil,
                privateKeyID: UUID? = nil,
                secretStorage: SecretStorage = .sunShell) {
        self.kind = kind; self.secretID = secretID; self.privateKeyPath = privateKeyPath
        self.privateKeyID = privateKeyID
        self.secretStorage = secretStorage
    }

    private enum CodingKeys: String, CodingKey {
        case kind, secretID, privateKeyPath, privateKeyID, secretStorage
    }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        kind = try c.decodeIfPresent(AuthenticationKind.self, forKey: .kind) ?? .agent
        secretID = try c.decodeIfPresent(String.self, forKey: .secretID)
        privateKeyPath = try c.decodeIfPresent(String.self, forKey: .privateKeyPath)
        privateKeyID = try c.decodeIfPresent(UUID.self, forKey: .privateKeyID)
        secretStorage = try c.decodeIfPresent(SecretStorage.self, forKey: .secretStorage) ?? .sunShell
    }
}

public struct HostProfile: Identifiable, Codable, Hashable, Sendable {
    public var id: UUID
    public var name: String
    public var host: String
    public var port: Int
    public var username: String
    public var authentication: AuthenticationReference
    public var tags: [String]
    public var group: String?
    public var groupID: UUID?
    public var isFavorite: Bool
    public var jumpHostIDs: [UUID]
    public var keepaliveSeconds: Int
    public var connectionTimeoutSeconds: Int
    public var engine: TransportEngine
    public var openSSHSource: OpenSSHProfileSource
    public var proxy: ProxyConfiguration
    /// Adds OpenSSH's `StrictHostKeyChecking=accept-new` policy. This accepts
    /// only first-use keys; a changed key remains a hard authentication error.
    public var automaticallyTrustNewHostKeys: Bool

    public init(id: UUID = UUID(), name: String, host: String, port: Int = 22, username: String,
                authentication: AuthenticationReference = .init(), tags: [String] = [], group: String? = nil,
                groupID: UUID? = nil,
                isFavorite: Bool = false, jumpHostIDs: [UUID] = [], keepaliveSeconds: Int = 30,
                connectionTimeoutSeconds: Int = 15, engine: TransportEngine = .openSSH,
                openSSHSource: OpenSSHProfileSource = .manual, proxy: ProxyConfiguration = .init(),
                automaticallyTrustNewHostKeys: Bool = false) {
        self.id = id; self.name = name; self.host = host; self.port = port; self.username = username
        self.authentication = authentication; self.tags = tags; self.group = group
        self.groupID = groupID; self.isFavorite = isFavorite
        self.jumpHostIDs = jumpHostIDs; self.keepaliveSeconds = keepaliveSeconds
        self.connectionTimeoutSeconds = connectionTimeoutSeconds; self.engine = engine
        self.openSSHSource = openSSHSource
        self.proxy = proxy
        self.automaticallyTrustNewHostKeys = automaticallyTrustNewHostKeys
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, host, port, username, authentication, tags, group, groupID, isFavorite, jumpHostIDs
        case keepaliveSeconds, connectionTimeoutSeconds, engine, openSSHSource, proxy
        case automaticallyTrustNewHostKeys
    }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        host = try c.decode(String.self, forKey: .host)
        port = try c.decodeIfPresent(Int.self, forKey: .port) ?? 22
        username = try c.decode(String.self, forKey: .username)
        authentication = try c.decodeIfPresent(AuthenticationReference.self, forKey: .authentication) ?? .init()
        tags = try c.decodeIfPresent([String].self, forKey: .tags) ?? []
        group = try c.decodeIfPresent(String.self, forKey: .group)
        groupID = try c.decodeIfPresent(UUID.self, forKey: .groupID)
        isFavorite = try c.decodeIfPresent(Bool.self, forKey: .isFavorite) ?? false
        jumpHostIDs = try c.decodeIfPresent([UUID].self, forKey: .jumpHostIDs) ?? []
        keepaliveSeconds = try c.decodeIfPresent(Int.self, forKey: .keepaliveSeconds) ?? 30
        connectionTimeoutSeconds = try c.decodeIfPresent(Int.self, forKey: .connectionTimeoutSeconds) ?? 15
        engine = try c.decodeIfPresent(TransportEngine.self, forKey: .engine) ?? .openSSH
        openSSHSource = try c.decodeIfPresent(OpenSSHProfileSource.self, forKey: .openSSHSource) ?? .manual
        proxy = try c.decodeIfPresent(ProxyConfiguration.self, forKey: .proxy) ?? .init()
        automaticallyTrustNewHostKeys = try c.decodeIfPresent(
            Bool.self, forKey: .automaticallyTrustNewHostKeys
        ) ?? false
    }

    /// Returns a connection-safe copy without changing identity or secret references.
    /// Form fields commonly contain pasted whitespace, which is significant to DNS
    /// resolution and authentication even though it is invisible in the UI.
    public func normalizedForConnection() -> HostProfile {
        var copy = self
        copy.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        copy.host = host.trimmingCharacters(in: .whitespacesAndNewlines)
        copy.username = username.trimmingCharacters(in: .whitespacesAndNewlines)
        copy.tags = tags.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        copy.group = group?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        copy.authentication.privateKeyPath = authentication.privateKeyPath?
            .trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        copy.proxy.host = proxy.host.trimmingCharacters(in: .whitespacesAndNewlines)
        if case .configAlias(let alias) = openSSHSource {
            copy.openSSHSource = .configAlias(alias.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return copy
    }

    public var credentialOwner: CredentialOwner? {
        switch authentication.kind {
        case .agent:
            return nil
        case .password:
            return .host(id)
        case .privateKey:
            return authentication.privateKeyID.map(CredentialOwner.privateKey) ?? .host(id)
        }
    }

    public func resolvingPrivateKey(in privateKeys: [SSHPrivateKeyReference]) throws -> HostProfile {
        var copy = normalizedForConnection()
        guard copy.authentication.kind == .privateKey,
              let privateKeyID = copy.authentication.privateKeyID else {
            return copy
        }
        guard let reference = privateKeys.first(where: { $0.id == privateKeyID })?.normalized() else {
            throw TaskShellError.processFailed("The selected SSH private key no longer exists.")
        }
        copy.authentication.privateKeyPath = reference.filePath
        copy.authentication.secretID = reference.secretID
        copy.authentication.secretStorage = reference.secretStorage
        return copy
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

public enum SessionKind: Codable, Hashable, Sendable { case local; case ssh(hostID: UUID) }
public enum SessionState: String, Codable, Sendable { case idle, connecting, connected, reconnecting, disconnected, failed }

public struct TerminalSession: Identifiable, Codable, Hashable, Sendable {
    public var id: UUID
    public var kind: SessionKind
    public var title: String
    public var directoryIntent: String?
    public var colorMark: String
    public var linkedSnippetIDs: [UUID]
    public var sftpDirectory: String?
    public var state: SessionState
    public var isRecording: Bool
    public var launchIntent: TerminalLaunchIntent
    public init(id: UUID = UUID(), kind: SessionKind = .local, title: String = "Local shell",
                directoryIntent: String? = nil, colorMark: String = "sky", linkedSnippetIDs: [UUID] = [],
                sftpDirectory: String? = nil, state: SessionState = .idle, isRecording: Bool = false,
                launchIntent: TerminalLaunchIntent = .loginShell) {
        self.id = id; self.kind = kind; self.title = title; self.directoryIntent = directoryIntent
        self.colorMark = colorMark; self.linkedSnippetIDs = linkedSnippetIDs; self.sftpDirectory = sftpDirectory
        self.state = state; self.isRecording = isRecording; self.launchIntent = launchIntent
    }

    private enum CodingKeys: String, CodingKey {
        case id, kind, title, directoryIntent, colorMark, linkedSnippetIDs, sftpDirectory, state, isRecording
        case launchIntent
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        kind = try c.decodeIfPresent(SessionKind.self, forKey: .kind) ?? .local
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? "Local shell"
        directoryIntent = try c.decodeIfPresent(String.self, forKey: .directoryIntent)
        colorMark = try c.decodeIfPresent(String.self, forKey: .colorMark) ?? "sky"
        linkedSnippetIDs = try c.decodeIfPresent([UUID].self, forKey: .linkedSnippetIDs) ?? []
        sftpDirectory = try c.decodeIfPresent(String.self, forKey: .sftpDirectory)
        state = try c.decodeIfPresent(SessionState.self, forKey: .state) ?? .idle
        launchIntent = try c.decodeIfPresent(TerminalLaunchIntent.self, forKey: .launchIntent) ?? .loginShell
        // Recording is a live runtime concern. Decode the legacy value but never restore it.
        _ = try c.decodeIfPresent(Bool.self, forKey: .isRecording)
        isRecording = false
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id); try c.encode(kind, forKey: .kind); try c.encode(title, forKey: .title)
        try c.encodeIfPresent(directoryIntent, forKey: .directoryIntent); try c.encode(colorMark, forKey: .colorMark)
        try c.encode(linkedSnippetIDs, forKey: .linkedSnippetIDs); try c.encodeIfPresent(sftpDirectory, forKey: .sftpDirectory)
        try c.encode(state, forKey: .state); try c.encode(false, forKey: .isRecording)
        try c.encode(launchIntent, forKey: .launchIntent)
    }
}

public enum SplitAxis: String, Codable, Sendable { case horizontal, vertical }
public enum TabDockEdge: String, Codable, CaseIterable, Sendable { case left, right, top, bottom }
public indirect enum PaneNode: Identifiable, Codable, Hashable, Sendable {
    case terminal(TerminalSession)
    case split(id: UUID, axis: SplitAxis, ratio: Double, first: PaneNode, second: PaneNode)
    public var id: UUID { switch self { case .terminal(let session): session.id; case .split(let id, _, _, _, _): id } }
}

public enum InspectorPanel: String, Codable, CaseIterable, Sendable {
    case files, processes, recordings, git, assistant, agent, connection

    public init(from decoder: Decoder) throws {
        let value = try decoder.singleValueContainer().decode(String.self)
        // Snippets and Notes were removed from the inspector. Older archives
        // open on Processes instead of failing to decode the whole workspace.
        if value == "snippets" || value == "notes" {
            self = .processes
        } else if let panel = Self(rawValue: value) {
            self = panel
        } else {
            self = .files
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

public extension String {
    func dropTrailingNewlines() -> String {
        var value = self
        while value.last == "\n" || value.last == "\r" { value.removeLast() }
        return value
    }
}
public enum RestorePolicy: String, Codable, CaseIterable, Sendable { case ask, always, never }

public struct Workspace: Identifiable, Codable, Hashable, Sendable {
    public var id: UUID
    public var name: String
    public var tabs: [WorkspaceTab]
    public var activeTabID: UUID
    public var inspectorVisible: Bool
    public var activeInspector: InspectorPanel
    public var notesMarkdown: String
    public var restorePolicy: RestorePolicy
    public var isTemplate: Bool
    public var updatedAt: Date
    public init(id: UUID = UUID(), name: String, paneTree: PaneNode? = nil, activePaneID: UUID? = nil,
                inspectorVisible: Bool = true, activeInspector: InspectorPanel = .files,
                notesMarkdown: String = "", restorePolicy: RestorePolicy = .always, isTemplate: Bool = false,
                updatedAt: Date = .now) {
        let initial = TerminalSession()
        let tree = paneTree ?? .terminal(initial)
        let tab = WorkspaceTab(title: name, paneTree: tree, activePaneID: activePaneID ?? tree.firstTerminalID)
        self.id = id; self.name = name; self.tabs = [tab]; self.activeTabID = tab.id
        self.inspectorVisible = inspectorVisible; self.activeInspector = activeInspector
        self.notesMarkdown = notesMarkdown; self.restorePolicy = restorePolicy; self.isTemplate = isTemplate
        self.updatedAt = updatedAt
    }
    public init(id: UUID = UUID(), name: String, tabs: [WorkspaceTab], activeTabID: UUID? = nil,
                inspectorVisible: Bool = true, activeInspector: InspectorPanel = .files,
                notesMarkdown: String = "", restorePolicy: RestorePolicy = .always,
                isTemplate: Bool = false, updatedAt: Date = .now) {
        let safeTabs = tabs.isEmpty ? [WorkspaceTab(title: name)] : tabs
        self.id = id; self.name = name; self.tabs = safeTabs
        self.activeTabID = activeTabID.flatMap { id in safeTabs.contains { $0.id == id } ? id : nil } ?? safeTabs[0].id
        self.inspectorVisible = inspectorVisible; self.activeInspector = activeInspector
        self.notesMarkdown = notesMarkdown; self.restorePolicy = restorePolicy
        self.isTemplate = isTemplate; self.updatedAt = updatedAt
    }
    public var activeTab: WorkspaceTab? { tabs.first { $0.id == activeTabID } }
    public var allTerminalIDs: [UUID] { tabs.flatMap { $0.paneTree.terminalIDs } }

    private enum CodingKeys: String, CodingKey {
        case id, name, tabs, activeTabID, paneTree, activePaneID, inspectorVisible, activeInspector
        case notesMarkdown, restorePolicy, isTemplate, updatedAt
    }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        inspectorVisible = try c.decodeIfPresent(Bool.self, forKey: .inspectorVisible) ?? true
        activeInspector = try c.decodeIfPresent(InspectorPanel.self, forKey: .activeInspector) ?? .files
        notesMarkdown = try c.decodeIfPresent(String.self, forKey: .notesMarkdown) ?? ""
        restorePolicy = try c.decodeIfPresent(RestorePolicy.self, forKey: .restorePolicy) ?? .always
        isTemplate = try c.decodeIfPresent(Bool.self, forKey: .isTemplate) ?? false
        updatedAt = try c.decodeIfPresent(Date.self, forKey: .updatedAt) ?? .now
        if let decodedTabs = try c.decodeIfPresent([WorkspaceTab].self, forKey: .tabs), !decodedTabs.isEmpty {
            tabs = decodedTabs
            let requested = try c.decodeIfPresent(UUID.self, forKey: .activeTabID)
            activeTabID = requested.flatMap { value in decodedTabs.contains { $0.id == value } ? value : nil } ?? decodedTabs[0].id
        } else {
            let tree = try c.decode(PaneNode.self, forKey: .paneTree)
            let paneID = try c.decodeIfPresent(UUID.self, forKey: .activePaneID) ?? tree.firstTerminalID
            let tab = WorkspaceTab(title: name, paneTree: tree, activePaneID: paneID)
            tabs = [tab]; activeTabID = tab.id
        }
    }
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id); try c.encode(name, forKey: .name)
        try c.encode(tabs, forKey: .tabs); try c.encode(activeTabID, forKey: .activeTabID)
        try c.encode(inspectorVisible, forKey: .inspectorVisible); try c.encode(activeInspector, forKey: .activeInspector)
        try c.encode(notesMarkdown, forKey: .notesMarkdown); try c.encode(restorePolicy, forKey: .restorePolicy)
        try c.encode(isTemplate, forKey: .isTemplate); try c.encode(updatedAt, forKey: .updatedAt)
    }
}

public struct WorkspaceTab: Identifiable, Codable, Hashable, Sendable {
    public var id: UUID
    public var title: String
    public var paneTree: PaneNode
    public var activePaneID: UUID
    public var updatedAt: Date
    public init(id: UUID = UUID(), title: String, paneTree: PaneNode? = nil,
                activePaneID: UUID? = nil, updatedAt: Date = .now) {
        let initial = TerminalSession()
        let tree = paneTree ?? .terminal(initial)
        self.id = id; self.title = title; self.paneTree = tree
        self.activePaneID = activePaneID ?? tree.firstTerminalID; self.updatedAt = updatedAt
    }
}

public extension Workspace {
    mutating func moveTab(_ sourceID: UUID, to targetID: UUID) {
        guard sourceID != targetID,
              let source = tabs.firstIndex(where: { $0.id == sourceID }),
              let target = tabs.firstIndex(where: { $0.id == targetID }) else { return }
        let tab = tabs.remove(at: source)
        tabs.insert(tab, at: min(target, tabs.count))
        updatedAt = .now
    }

    /// Moves an entire tab tree into another tab as one side of a new split.
    /// Terminal session identities are preserved so their PTYs and scrollback
    /// remain owned by the existing runtime registry entries.
    @discardableResult
    mutating func dockTab(_ sourceID: UUID, onto targetID: UUID,
                          adjacentTo targetPaneID: UUID? = nil, edge: TabDockEdge) -> Bool {
        guard sourceID != targetID,
              let sourceIndex = tabs.firstIndex(where: { $0.id == sourceID }),
              tabs.contains(where: { $0.id == targetID }) else { return false }
        let source = tabs.remove(at: sourceIndex)
        guard let targetIndex = tabs.firstIndex(where: { $0.id == targetID }) else {
            tabs.insert(source, at: min(sourceIndex, tabs.count)); return false
        }
        var target = tabs[targetIndex]
        let axis: SplitAxis = edge == .left || edge == .right ? .horizontal : .vertical
        let sourceNode = source.paneTree
        if let targetPaneID {
            guard target.paneTree.terminalIDs.contains(targetPaneID) else {
                tabs.insert(source, at: min(sourceIndex, tabs.count)); return false
            }
            target.paneTree = target.paneTree.inserting(sourceNode, adjacentTo: targetPaneID, edge: edge)
        } else {
            let targetNode = target.paneTree
            let sourceFirst = edge == .left || edge == .top
            target.paneTree = .split(id: UUID(), axis: axis, ratio: 0.5,
                                     first: sourceFirst ? sourceNode : targetNode,
                                     second: sourceFirst ? targetNode : sourceNode)
        }
        target.activePaneID = source.activePaneID
        target.updatedAt = .now
        tabs[targetIndex] = target
        activeTabID = target.id
        updatedAt = .now
        return true
    }

    /// Moves one terminal leaf directly beside another terminal without first
    /// turning it into a tab. Both session identities remain unchanged.
    @discardableResult
    mutating func dockPane(_ paneID: UUID, from sourceTabID: UUID,
                           onto targetTabID: UUID, adjacentTo targetPaneID: UUID,
                           edge: TabDockEdge) -> Bool {
        guard paneID != targetPaneID,
              let sourceIndex = tabs.firstIndex(where: { $0.id == sourceTabID }),
              let targetIndex = tabs.firstIndex(where: { $0.id == targetTabID }),
              tabs[sourceIndex].paneTree.terminalIDs.count > 1,
              let session = tabs[sourceIndex].paneTree.session(id: paneID),
              tabs[targetIndex].paneTree.terminalIDs.contains(targetPaneID),
              let remainder = tabs[sourceIndex].paneTree.removing(terminalID: paneID),
              remainder.terminalIDs.contains(targetPaneID) || sourceTabID != targetTabID else { return false }

        if sourceTabID == targetTabID {
            var tab = tabs[sourceIndex]
            tab.paneTree = remainder.inserting(.terminal(session), adjacentTo: targetPaneID, edge: edge)
            tab.activePaneID = paneID
            tab.updatedAt = .now
            tabs[sourceIndex] = tab
        } else {
            var source = tabs[sourceIndex]
            source.paneTree = remainder
            if source.activePaneID == paneID { source.activePaneID = remainder.firstTerminalID }
            source.updatedAt = .now

            var target = tabs[targetIndex]
            target.paneTree = target.paneTree.inserting(.terminal(session), adjacentTo: targetPaneID, edge: edge)
            target.activePaneID = paneID
            target.updatedAt = .now
            tabs[sourceIndex] = source
            tabs[targetIndex] = target
        }
        activeTabID = targetTabID
        updatedAt = .now
        return true
    }

    /// Pulls one terminal out of a split layout and restores it as a normal tab.
    /// Its runtime identity is retained, so moving it does not reconnect the PTY.
    @discardableResult
    mutating func restorePaneAsTab(_ paneID: UUID, from sourceTabID: UUID,
                                   at requestedIndex: Int? = nil) -> Bool {
        guard let sourceIndex = tabs.firstIndex(where: { $0.id == sourceTabID }),
              tabs[sourceIndex].paneTree.terminalIDs.count > 1,
              let session = tabs[sourceIndex].paneTree.session(id: paneID),
              let remainder = tabs[sourceIndex].paneTree.removing(terminalID: paneID) else { return false }
        tabs[sourceIndex].paneTree = remainder
        if tabs[sourceIndex].activePaneID == paneID {
            tabs[sourceIndex].activePaneID = remainder.firstTerminalID
        }
        tabs[sourceIndex].updatedAt = .now
        let restored = WorkspaceTab(title: session.title, paneTree: .terminal(session), activePaneID: paneID)
        let insertionIndex = min(max(0, requestedIndex ?? sourceIndex + 1), tabs.count)
        tabs.insert(restored, at: insertionIndex)
        activeTabID = restored.id
        updatedAt = .now
        return true
    }
}

public extension PaneNode {
    var firstTerminalID: UUID { switch self { case .terminal(let s): s.id; case .split(_, _, _, let first, _): first.firstTerminalID } }
    var terminalIDs: [UUID] { switch self { case .terminal(let s): [s.id]; case .split(_, _, _, let a, let b): a.terminalIDs + b.terminalIDs } }
    var terminalSessions: [TerminalSession] { switch self { case .terminal(let s): [s]; case .split(_, _, _, let a, let b): a.terminalSessions + b.terminalSessions } }
    func session(id: UUID) -> TerminalSession? {
        switch self { case .terminal(let s): s.id == id ? s : nil
        case .split(_, _, _, let a, let b): a.session(id: id) ?? b.session(id: id) }
    }
    func replacingSession(id: UUID, transform: (TerminalSession) -> TerminalSession) -> PaneNode {
        switch self { case .terminal(let s): return s.id == id ? .terminal(transform(s)) : self
        case .split(let splitID, let axis, let ratio, let a, let b):
            return .split(id: splitID, axis: axis, ratio: ratio,
                          first: a.replacingSession(id: id, transform: transform),
                          second: b.replacingSession(id: id, transform: transform)) }
    }
    func mapSessions(_ transform: (TerminalSession) -> TerminalSession) -> PaneNode {
        switch self {
        case .terminal(let session): return .terminal(transform(session))
        case .split(let id, let axis, let ratio, let first, let second):
            return .split(id: id, axis: axis, ratio: ratio,
                          first: first.mapSessions(transform), second: second.mapSessions(transform))
        }
    }
    func splitting(terminalID: UUID, axis: SplitAxis, newSession: TerminalSession = .init()) -> PaneNode {
        switch self { case .terminal(let s):
            guard s.id == terminalID else { return self }
            return .split(id: UUID(), axis: axis, ratio: 0.5, first: self, second: .terminal(newSession))
        case .split(let id, let currentAxis, let ratio, let a, let b):
            return .split(id: id, axis: currentAxis, ratio: ratio,
                          first: a.splitting(terminalID: terminalID, axis: axis, newSession: newSession),
                          second: b.splitting(terminalID: terminalID, axis: axis, newSession: newSession)) }
    }
    func inserting(_ node: PaneNode, adjacentTo terminalID: UUID, edge: TabDockEdge) -> PaneNode {
        switch self {
        case .terminal(let session):
            guard session.id == terminalID else { return self }
            let axis: SplitAxis = edge == .left || edge == .right ? .horizontal : .vertical
            let insertedFirst = edge == .left || edge == .top
            return .split(id: UUID(), axis: axis, ratio: 0.5,
                          first: insertedFirst ? node : self,
                          second: insertedFirst ? self : node)
        case .split(let id, let axis, let ratio, let first, let second):
            return .split(id: id, axis: axis, ratio: ratio,
                          first: first.inserting(node, adjacentTo: terminalID, edge: edge),
                          second: second.inserting(node, adjacentTo: terminalID, edge: edge))
        }
    }
    func removing(terminalID: UUID) -> PaneNode? {
        switch self { case .terminal(let s): return s.id == terminalID ? nil : self
        case .split(let id, let axis, let ratio, let a, let b):
            let left = a.removing(terminalID: terminalID), right = b.removing(terminalID: terminalID)
            switch (left, right) { case (nil, nil): return nil; case (let n?, nil), (nil, let n?): return n
            case (let l?, let r?): return .split(id: id, axis: axis, ratio: ratio, first: l, second: r) }
        }
    }
}

public enum SnippetDanger: String, Codable, CaseIterable, Sendable { case safe, caution, destructive }
public struct SnippetVariable: Codable, Hashable, Sendable {
    public var name: String
    public var defaultValue: String?
    public init(name: String, defaultValue: String? = nil) { self.name = name; self.defaultValue = defaultValue }
}
public struct Snippet: Identifiable, Codable, Hashable, Sendable {
    public var id = UUID(); public var name: String; public var commandTemplate: String
    public var variables: [SnippetVariable]; public var tags: [String]; public var danger: SnippetDanger
    public init(name: String, commandTemplate: String, variables: [SnippetVariable] = [], tags: [String] = [], danger: SnippetDanger = .safe) {
        self.name = name; self.commandTemplate = commandTemplate; self.variables = variables; self.tags = tags; self.danger = danger
    }

    public func expanded(values: [String: String]) throws -> String {
        var command = commandTemplate
        for variable in variables {
            guard let value = values[variable.name] ?? variable.defaultValue else {
                throw SnippetExpansionError.missingValue(variable.name)
            }
            command = command.replacingOccurrences(of: "{{\(variable.name)}}", with: value)
        }
        if let range = command.range(of: #"\{\{[^{}]+\}\}"#, options: .regularExpression) {
            throw SnippetExpansionError.unknownPlaceholder(String(command[range]))
        }
        return command
    }
}

public enum SnippetExpansionError: LocalizedError, Equatable, Sendable {
    case missingValue(String)
    case unknownPlaceholder(String)
    public var errorDescription: String? {
        switch self {
        case .missingValue(let name): "A value is required for \(name)."
        case .unknownPlaceholder(let placeholder): "Unknown placeholder: \(placeholder)"
        }
    }
}

public enum ForwardKind: String, Codable, Sendable { case local, remote, dynamic }
public struct PortForward: Identifiable, Codable, Hashable, Sendable {
    public var id: UUID
    public var name: String
    public var sessionID: UUID
    public var kind: ForwardKind
    public var bindAddress: String
    public var bindPort: Int
    public var targetHost: String?
    public var targetPort: Int?
    public var restoreRequested: Bool
    public var createdAt: Date

    public init(id: UUID = UUID(), name: String, sessionID: UUID, kind: ForwardKind,
                bindAddress: String = "127.0.0.1", bindPort: Int,
                targetHost: String? = nil, targetPort: Int? = nil,
                restoreRequested: Bool = false, createdAt: Date = .now) {
        self.id = id; self.name = name; self.sessionID = sessionID; self.kind = kind
        self.bindAddress = bindAddress; self.bindPort = bindPort
        self.targetHost = targetHost; self.targetPort = targetPort
        self.restoreRequested = restoreRequested; self.createdAt = createdAt
    }
}

public enum TransferDirection: String, Codable, Sendable { case upload, download }
public enum TransferState: String, Codable, Sendable { case queued, running, completed, failed, cancelled }
public struct TransferJob: Identifiable, Codable, Hashable, Sendable {
    public var id: UUID
    public var hostID: UUID
    public var sessionID: UUID
    public var direction: TransferDirection
    public var source: String
    public var destination: String
    public var isDirectory: Bool
    public var completedBytes: Int64
    public var totalBytes: Int64?
    public var retryCount: Int
    public var state: TransferState
    public var error: String?
    public var createdAt: Date

    public init(id: UUID = UUID(), hostID: UUID, sessionID: UUID, direction: TransferDirection,
                source: String, destination: String, isDirectory: Bool = false,
                completedBytes: Int64 = 0, totalBytes: Int64? = nil, retryCount: Int = 0,
                state: TransferState = .queued, error: String? = nil, createdAt: Date = .now) {
        self.id = id; self.hostID = hostID; self.sessionID = sessionID; self.direction = direction
        self.source = source; self.destination = destination; self.isDirectory = isDirectory
        self.completedBytes = completedBytes; self.totalBytes = totalBytes; self.retryCount = retryCount
        self.state = state; self.error = error; self.createdAt = createdAt
    }
}

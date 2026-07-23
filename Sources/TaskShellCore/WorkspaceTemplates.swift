import Foundation

public struct WorkspaceCloneResult: Sendable {
    public var workspace: Workspace
    public var portForwards: [PortForward]
    public var sessionIDMap: [UUID: UUID]

    public init(workspace: Workspace, portForwards: [PortForward], sessionIDMap: [UUID: UUID]) {
        self.workspace = workspace; self.portForwards = portForwards; self.sessionIDMap = sessionIDMap
    }
}

public enum WorkspaceTemplateService {
    public static func availableName(_ requested: String, existingNames: [String]) -> String {
        let existing = Set(existingNames.map { $0.lowercased() })
        guard existing.contains(requested.lowercased()) else { return requested }
        var suffix = 2
        while existing.contains("\(requested) \(suffix)".lowercased()) { suffix += 1 }
        return "\(requested) \(suffix)"
    }

    public static func capture(workspace: Workspace, portForwards: [PortForward], name: String) -> WorkspaceCloneResult {
        clone(
            workspace: workspace,
            portForwards: portForwards,
            name: name,
            isTemplate: true,
            sshState: .idle
        )
    }

    public static func instantiate(template: Workspace, portForwards: [PortForward], name: String) -> WorkspaceCloneResult {
        clone(
            workspace: template,
            portForwards: portForwards,
            name: name,
            isTemplate: false,
            sshState: .connecting
        )
    }

    public static func duplicate(
        workspace: Workspace,
        portForwards: [PortForward],
        name: String
    ) -> WorkspaceCloneResult {
        clone(
            workspace: workspace,
            portForwards: portForwards,
            name: name,
            isTemplate: false,
            sshState: .disconnected
        )
    }

    private static func clone(workspace source: Workspace, portForwards: [PortForward],
                              name: String, isTemplate: Bool,
                              sshState: SessionState) -> WorkspaceCloneResult {
        var sessionMap: [UUID: UUID] = [:]
        var tabMap: [UUID: UUID] = [:]
        let tabs = source.tabs.map { tab -> WorkspaceTab in
            let tabID = UUID(); tabMap[tab.id] = tabID
            let tree = clone(
                node: tab.paneTree,
                isTemplate: isTemplate,
                sshState: sshState,
                sessionMap: &sessionMap
            )
            return WorkspaceTab(id: tabID, title: tab.title, paneTree: tree,
                                activePaneID: sessionMap[tab.activePaneID] ?? tree.firstTerminalID,
                                updatedAt: .now)
        }
        let workspace = Workspace(id: UUID(), name: name, tabs: tabs,
                                  activeTabID: tabMap[source.activeTabID],
                                  inspectorVisible: source.inspectorVisible,
                                  activeInspector: source.activeInspector,
                                  notesMarkdown: source.notesMarkdown,
                                  restorePolicy: source.restorePolicy,
                                  isTemplate: isTemplate, updatedAt: .now)
        let sourceSessionIDs = Set(source.allTerminalIDs)
        let forwards = portForwards.compactMap { value -> PortForward? in
            guard sourceSessionIDs.contains(value.sessionID), let sessionID = sessionMap[value.sessionID] else { return nil }
            return PortForward(name: value.name, sessionID: sessionID, kind: value.kind,
                               bindAddress: value.bindAddress, bindPort: value.bindPort,
                               targetHost: value.targetHost, targetPort: value.targetPort,
                               restoreRequested: false, createdAt: .now)
        }
        return .init(workspace: workspace, portForwards: forwards, sessionIDMap: sessionMap)
    }

    private static func clone(node: PaneNode, isTemplate: Bool,
                              sshState: SessionState,
                              sessionMap: inout [UUID: UUID]) -> PaneNode {
        switch node {
        case .terminal(let source):
            let id = UUID(); sessionMap[source.id] = id
            let state: SessionState = switch source.kind {
            case .local: .idle
            case .ssh: sshState
            }
            return .terminal(TerminalSession(id: id, kind: source.kind, title: source.title,
                                             directoryIntent: source.directoryIntent,
                                             colorMark: source.colorMark,
                                             linkedSnippetIDs: source.linkedSnippetIDs,
                                             sftpDirectory: source.sftpDirectory,
                                             state: state, isRecording: false,
                                             launchIntent: source.launchIntent.remappingTmuxIdentity()))
        case .split(_, let axis, let ratio, let first, let second):
            return .split(id: UUID(), axis: axis, ratio: ratio,
                          first: clone(
                              node: first,
                              isTemplate: isTemplate,
                              sshState: sshState,
                              sessionMap: &sessionMap
                          ),
                          second: clone(
                              node: second,
                              isTemplate: isTemplate,
                              sshState: sshState,
                              sessionMap: &sessionMap
                          ))
        }
    }
}

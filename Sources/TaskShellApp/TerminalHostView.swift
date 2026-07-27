import SwiftUI
import TaskShellCore

struct TerminalDividerEdges: OptionSet, Equatable {
    let rawValue: Int

    static let trailing = TerminalDividerEdges(rawValue: 1 << 0)
    static let bottom = TerminalDividerEdges(rawValue: 1 << 1)
}

struct TerminalHostView: NSViewRepresentable {
    let session: TerminalSession
    let host: HostProfile?
    let jumpHosts: [HostProfile]
    let registry: TerminalRuntimeRegistry
    let isVisible: Bool
    let dividerEdges: TerminalDividerEdges
    let dividerFillColor: NSColor
    let dividerLineColor: NSColor
    let onActivate: (UUID) -> Void

    func makeNSView(context: Context) -> RuntimeContainerView {
        let container = RuntimeContainerView(frame: .zero)
        container.setContentVisible(isVisible)
        configureDivider(in: container)
        attach(to: container)
        container.setResizeCoordinator(registry.interactiveResizeCoordinator)
        return container
    }
    func updateNSView(_ nsView: RuntimeContainerView, context: Context) {
        nsView.setContentVisible(isVisible)
        nsView.setResizeCoordinator(registry.interactiveResizeCoordinator)
        configureDivider(in: nsView)
        // Parent SwiftUI bodies re-evaluate during dock preview; avoid re-walking
        // the runtime registry and AppKit hierarchy when the leaf is unchanged.
        if nsView.sessionID == session.id, nsView.terminalView != nil {
            if let runtime = registry.existingRuntime(for: session.id) {
                runtime.onActivate = onActivate
            }
            return
        }
        attach(to: nsView)
    }
    static func dismantleNSView(_ nsView: RuntimeContainerView, coordinator: Void) {
        nsView.setResizeCoordinator(nil)
        nsView.detach()
    }
    private func attach(to container: RuntimeContainerView) {
        // A hidden preload mount must not jump the restore queue: default
        // .interactive priority here silently overrode the ordering set by
        // startWorkspaceRuntimes for background tabs.
        let runtime = registry.runtime(
            for: session, host: host, jumpHosts: jumpHosts,
            priority: isVisible ? .interactive : .restoreBackground
        )
        runtime.onActivate = onActivate
        container.attach(runtime.terminalView, sessionID: session.id)
    }

    private func configureDivider(in container: RuntimeContainerView) {
        container.configureDivider(edges: dividerEdges, fillColor: dividerFillColor, lineColor: dividerLineColor)
    }
}

import SwiftUI
import TaskShellCore

struct TerminalHostView: NSViewRepresentable {
    let session: TerminalSession
    let host: HostProfile?
    let jumpHosts: [HostProfile]
    let registry: TerminalRuntimeRegistry
    let isVisible: Bool
    let onActivate: (UUID) -> Void

    func makeNSView(context: Context) -> RuntimeContainerView {
        let container = RuntimeContainerView(frame: .zero)
        container.setContentVisible(isVisible)
        attach(to: container)
        return container
    }
    func updateNSView(_ nsView: RuntimeContainerView, context: Context) {
        nsView.setContentVisible(isVisible)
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
        nsView.detach()
    }
    private func attach(to container: RuntimeContainerView) {
        let runtime = registry.runtime(for: session, host: host, jumpHosts: jumpHosts)
        runtime.onActivate = onActivate
        container.attach(runtime.terminalView, sessionID: session.id)
    }
}

import SwiftUI
import TaskShellCore

struct TerminalHostView: NSViewRepresentable {
    let session: TerminalSession
    let host: HostProfile?
    let jumpHosts: [HostProfile]
    let registry: TerminalRuntimeRegistry
    let onActivate: (UUID) -> Void

    func makeNSView(context: Context) -> RuntimeContainerView {
        let container = RuntimeContainerView(frame: .zero)
        attach(to: container)
        return container
    }
    func updateNSView(_ nsView: RuntimeContainerView, context: Context) { attach(to: nsView) }
    static func dismantleNSView(_ nsView: RuntimeContainerView, coordinator: Void) {
        if let terminal = nsView.terminalView, terminal.superview === nsView { terminal.removeFromSuperview() }
    }
    private func attach(to container: RuntimeContainerView) {
        let runtime = registry.runtime(for: session, host: host, jumpHosts: jumpHosts)
        runtime.onActivate = onActivate
        container.attach(runtime.terminalView)
    }
}

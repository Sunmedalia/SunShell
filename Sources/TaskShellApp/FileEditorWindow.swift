import AppKit
import SwiftUI

struct FileEditorWindow: View {
    static let sceneID = "file-editor"

    @Environment(AppModel.self) private var model
    @Environment(\.sunShellTheme) private var theme
    @Environment(\.colorScheme) private var colorScheme
    let editorID: UUID

    var body: some View {
        Group {
            if let editor = model.fileEditorWindows[editorID] {
                editorContent(editor)
                    .navigationTitle(editor.title)
            } else {
                ContentUnavailableView(
                    "Editor closed",
                    systemImage: "rectangle.slash",
                    description: Text("This editor session is no longer available.")
                )
            }
        }
        .frame(minWidth: 560, minHeight: 360)
        .background(EditorWindowCloser(shouldClose: runtimeHasExited))
        .onDisappear { model.closeFileEditorWindow(editorID) }
    }

    private func editorContent(_ editor: FileEditorWindowSession) -> some View {
        TerminalHostView(
            session: editor.session,
            host: editor.host,
            jumpHosts: editor.jumpHosts,
            registry: model.runtimes,
            isVisible: true,
            dividerEdges: [],
            dividerFillColor: NSColor(terminalBackground),
            dividerLineColor: NSColor(theme.separator(for: colorScheme))
        ) { id in
            model.runtimes.focus(id)
        }
        .id(editor.id)
        .background(terminalBackground)
        .overlay { runtimeOverlay }
    }

    private var runtimeState: TerminalRuntimeState {
        model.runtimes.state(for: editorID)
    }

    private var runtimeHasExited: Bool {
        if case .exited = runtimeState { return true }
        return false
    }

    private var terminalBackground: Color {
        let profile = model.terminalAppearanceProfile
        let terminalTheme = colorScheme == .dark ? profile.darkTheme : profile.lightTheme
        return Color(nsColor: NSColor(terminalHex: terminalTheme.background) ?? .black)
            .opacity(TerminalAppearance.effectiveBackgroundOpacity(profile.backgroundOpacity))
    }

    @ViewBuilder private var runtimeOverlay: some View {
        switch runtimeState {
        case .idle:
            progressOverlay("Starting editor…")
        case .awaitingCredential:
            progressOverlay("Waiting for credential")
        case .awaitingHostTrust:
            progressOverlay("Waiting for host-key approval")
        case .connecting(let stage):
            progressOverlay("Connecting · \(stage)")
        case .reconnecting(let attempt, _):
            progressOverlay("Reconnecting · attempt \(attempt)")
        case .blocked(let message), .failed(let message), .stalled(let message):
            failureOverlay(message)
        case .running, .exited:
            EmptyView()
        }
    }

    private func progressOverlay(_ message: String) -> some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text(message).font(.caption).foregroundStyle(.secondary)
        }
        .padding(.horizontal, 12)
        .frame(height: 32)
        .background(theme.sidebarBackground(for: colorScheme), in: Capsule())
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
        .padding(12)
    }

    private func failureOverlay(_ message: String) -> some View {
        VStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            Text(message).multilineTextAlignment(.center)
            Button("Close") { closeCurrentWindow() }
        }
        .frame(maxWidth: 360)
        .padding(20)
        .sunShellSurface(.raised, radius: 10)
    }

    private func closeCurrentWindow() {
        model.closeFileEditorWindow(editorID)
        NSApp.keyWindow?.performClose(nil)
    }
}

private struct EditorWindowCloser: NSViewRepresentable {
    let shouldClose: Bool

    func makeNSView(context: Context) -> NSView { NSView(frame: .zero) }

    func updateNSView(_ nsView: NSView, context: Context) {
        guard shouldClose else { return }
        DispatchQueue.main.async { nsView.window?.performClose(nil) }
    }
}

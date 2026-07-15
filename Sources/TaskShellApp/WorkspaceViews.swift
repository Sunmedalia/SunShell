import SwiftUI
import TaskShellCore

struct WorkspaceCanvasView: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        if let workspace = model.selectedWorkspace, let tab = workspace.activeTab {
            VStack(spacing: 0) {
                WorkspaceTabBar(workspace: workspace)
                PaneTreeView(node: tab.paneTree, activeID: tab.activePaneID)
                    .padding(7)
                    .background(Color(red: 0.035, green: 0.041, blue: 0.052))
            }
        } else {
            ContentUnavailableView("No workspace", systemImage: "rectangle.3.group",
                                   description: Text("Create a workspace to begin."))
        }
    }
}

private struct WorkspaceTabBar: View {
    @Environment(AppModel.self) private var model
    let workspace: Workspace
    var body: some View {
        HStack(spacing: 3) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 3) {
                    ForEach(workspace.tabs) { tab in
                        HStack(spacing: 7) {
                            Circle().fill(tab.id == workspace.activeTabID ? .green : .gray).frame(width: 6, height: 6)
                            Text(tab.title).lineLimit(1)
                            if workspace.tabs.count > 1 {
                                Button { model.closeTab(tab.id) } label: { Image(systemName: "xmark").font(.system(size: 8, weight: .bold)) }
                                    .buttonStyle(.plain).foregroundStyle(.secondary)
                            }
                        }
                        .font(.system(size: 11, weight: .medium))
                        .padding(.horizontal, 10).frame(height: 28)
                        .background(tab.id == workspace.activeTabID ? .white.opacity(0.09) : .clear,
                                    in: RoundedRectangle(cornerRadius: 6))
                        .contentShape(Rectangle()).onTapGesture { model.selectTab(tab.id) }
                    }
                }
            }
            Button { model.newLocalTab() } label: { Image(systemName: "plus").frame(width: 24, height: 24) }
                .buttonStyle(.plain).help("New local tab")
            Spacer(minLength: 8)
            Text("Saved locally").font(.caption2).foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 9).frame(height: 36).background(Color.black.opacity(0.16))
    }
}

private struct PaneTreeView: View {
    let node: PaneNode
    let activeID: UUID
    var body: some View {
        switch node {
        case .terminal(let session):
            TerminalPaneView(session: session, isActive: session.id == activeID)
        case .split(_, let axis, _, let first, let second):
            if axis == .horizontal {
                HSplitView { PaneTreeView(node: first, activeID: activeID); PaneTreeView(node: second, activeID: activeID) }
            } else {
                VSplitView { PaneTreeView(node: first, activeID: activeID); PaneTreeView(node: second, activeID: activeID) }
            }
        }
    }
}

private struct TerminalPaneView: View {
    @Environment(AppModel.self) private var model
    let session: TerminalSession
    let isActive: Bool
    var body: some View {
        VStack(spacing: 0) {
            header
            ZStack {
                if session.state == .disconnected, case .ssh = session.kind {
                    disconnectedOverlay
                } else {
                    TerminalHostView(session: session, host: host, jumpHosts: jumpHosts, registry: model.runtimes) { id in
                        model.activate(id)
                    }
                }
                if case .stalled(let message) = runtimeState { stalledOverlay(message: message) }
                if case .exited(let code) = runtimeState { exitedOverlay(code: code) }
                if case .failed(let message) = runtimeState { failedOverlay(message: message) }
            }
            .background(Color(red: 0.025, green: 0.029, blue: 0.036))
        }
        .overlay(RoundedRectangle(cornerRadius: 6).stroke(isActive ? Color.cyan.opacity(0.7) : Color.white.opacity(0.08), lineWidth: isActive ? 1.4 : 0.7))
        .clipShape(RoundedRectangle(cornerRadius: 6)).padding(3)
    }

    private var header: some View {
        HStack(spacing: 7) {
            Circle().fill(markColor).frame(width: 7, height: 7)
            Text(session.title).font(.system(size: 11, weight: .semibold))
            Text(session.directoryIntent ?? "~").font(.system(size: 10, design: .monospaced)).foregroundStyle(.secondary).lineLimit(1)
            Spacer()
            statusCapsule
            Menu {
                Button("Split right") { model.activate(session.id); model.splitActive(.horizontal) }
                Button("Split down") { model.activate(session.id); model.splitActive(.vertical) }
                Button("Restart terminal") {
                    model.activate(session.id)
                    if session.state == .disconnected { model.reconnectActive() }
                    else { model.runtimes.restart(session: session, host: host, jumpHosts: jumpHosts) }
                }
                if case .ssh = session.kind {
                    if session.state == .disconnected { Button("Reconnect") { model.activate(session.id); model.reconnectActive() } }
                    else { Button("Disconnect") { model.activate(session.id); model.disconnectActive() } }
                }
                Divider()
                Button("Close pane", role: .destructive) { model.activate(session.id); model.closeActivePane() }
            } label: { Image(systemName: "ellipsis").foregroundStyle(.secondary) }
            .menuStyle(.borderlessButton).frame(width: 20)
        }
        .padding(.horizontal, 10).frame(height: 34)
        .background(isActive ? Color.cyan.opacity(0.075) : Color.white.opacity(0.025))
        .contentShape(Rectangle()).onTapGesture { model.activate(session.id); model.runtimes.focus(session.id) }
    }

    @ViewBuilder private func exitedOverlay(code: Int32?) -> some View {
        VStack(spacing: 10) {
            Image(systemName: "terminal.fill").font(.title2)
            Text(code.map { "Terminal exited with code \($0)" } ?? "Terminal exited")
            Button("Restart") { model.runtimes.restart(session: session, host: host, jumpHosts: jumpHosts) }.buttonStyle(.borderedProminent)
        }.padding(18).background(.black.opacity(0.82), in: RoundedRectangle(cornerRadius: 10))
    }
    @ViewBuilder private func failedOverlay(message: String) -> some View {
        VStack(spacing: 10) { Text(message); Button("Retry") { model.runtimes.restart(session: session, host: host, jumpHosts: jumpHosts) } }
            .padding(18).background(.black.opacity(0.82), in: RoundedRectangle(cornerRadius: 10))
    }
    @ViewBuilder private func stalledOverlay(message: String) -> some View {
        VStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle").font(.title2).foregroundStyle(.orange)
            Text("Shell startup is taking too long").font(.headline)
            Text(message).font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
            Button("Restart without startup files") {
                model.runtimes.restartWithoutStartupFiles(session: session, host: host, jumpHosts: jumpHosts)
            }.buttonStyle(.borderedProminent)
        }.frame(maxWidth: 320).padding(18).background(.black.opacity(0.88), in: RoundedRectangle(cornerRadius: 10))
    }
    private var disconnectedOverlay: some View {
        VStack(spacing: 10) {
            Image(systemName: "network.slash").font(.title2).foregroundStyle(.secondary)
            Text("SSH session disconnected").font(.headline)
            Button("Reconnect") { model.reconnectActive() }.buttonStyle(.borderedProminent)
        }
    }

    private var host: HostProfile? { model.hostForSession(session) }
    private var jumpHosts: [HostProfile] { model.jumpHostsForSession(session) }
    private var runtimeState: TerminalRuntimeState { model.runtimes.state(for: session.id) }
    private var markColor: Color { switch session.colorMark { case "amber": .orange; case "mint": .mint; case "violet": .purple; default: .cyan } }
    private var statusCapsule: some View {
        HStack(spacing: 4) {
            Circle().fill(statusColor).frame(width: 5, height: 5)
            Text(statusText)
        }
        .font(.system(size: 9, weight: .bold, design: .monospaced)).foregroundStyle(.secondary)
        .padding(.horizontal, 7).padding(.vertical, 4).background(.white.opacity(0.05), in: Capsule())
    }
    private var statusColor: Color { switch runtimeState { case .running: .green; case .stalled, .exited: .orange; case .failed: .red; case .idle: .gray } }
    private var statusText: String {
        if session.state == .disconnected { return "DISCONNECTED" }
        return switch runtimeState { case .running: session.kind == .local ? "LOCAL" : "SSH"; case .stalled: "STALLED"; case .exited: "EXITED"; case .failed: "FAILED"; case .idle: "IDLE" }
    }
}

struct InspectorView: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        if let workspace = model.selectedWorkspace {
            VStack(spacing: 0) {
                HStack(spacing: 3) {
                    ForEach(InspectorPanel.allCases, id: \.self) { panel in
                        Button { model.selectInspector(panel) } label: {
                            Image(systemName: icon(panel)).frame(maxWidth: .infinity).padding(.vertical, 9)
                                .background(workspace.activeInspector == panel ? .white.opacity(0.075) : .clear,
                                            in: RoundedRectangle(cornerRadius: 6))
                        }.buttonStyle(.plain).help(panel.rawValue.capitalized)
                    }
                }.padding(8)
                Divider().opacity(0.3)
                switch workspace.activeInspector {
                case .files: FilesInspector()
                case .snippets: SnippetsInspector()
                case .notes: NotesInspector(text: workspace.notesMarkdown)
                case .connection: ConnectionInspector()
                }
            }.background(Color(red: 0.065, green: 0.074, blue: 0.09))
        }
    }
    private func icon(_ p: InspectorPanel) -> String { switch p { case .files: "folder"; case .snippets: "chevron.left.forwardslash.chevron.right"; case .notes: "note.text"; case .connection: "wave.3.right" } }
}

private struct FilesInspector: View {
    var body: some View { VStack(alignment: .leading, spacing: 12) { Label("Remote files", systemImage: "folder").font(.headline); ContentUnavailableView("No SFTP session", systemImage: "externaldrive.badge.xmark", description: Text("SFTP is planned for a later version.")) }.padding(14) }
}
private struct SnippetsInspector: View {
    @Environment(AppModel.self) private var model
    @State private var pendingSnippet: Snippet?
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                Text("Command snippets").font(.headline)
                ForEach(model.archive.snippets) { snippet in
                    VStack(alignment: .leading, spacing: 7) {
                        HStack {
                            Text(snippet.name).font(.subheadline.weight(.medium))
                            Spacer()
                            Text(dangerLabel(snippet.danger)).font(.system(size: 8, weight: .bold))
                                .foregroundStyle(dangerColor(snippet.danger))
                        }
                        Text(snippet.commandTemplate).font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary)
                        Button("Insert into terminal") { insert(snippet) }
                            .buttonStyle(.bordered).controlSize(.small)
                    }
                    .padding(10).frame(maxWidth: .infinity, alignment: .leading)
                    .background(.white.opacity(0.045), in: RoundedRectangle(cornerRadius: 7))
                }
            }.padding(14)
        }
        .sheet(item: $pendingSnippet) { SnippetInsertSheet(snippet: $0) }
    }

    private func insert(_ snippet: Snippet) {
        guard snippet.variables.isEmpty, let target = model.activeTab?.activePaneID else {
            pendingSnippet = snippet; return
        }
        do { try model.insertSnippet(snippet, values: [:], targetID: target) }
        catch { model.banner = error.localizedDescription }
    }
    private func dangerLabel(_ danger: SnippetDanger) -> String {
        switch danger { case .safe: String(localized: "SAFE"); case .caution: String(localized: "CAUTION"); case .destructive: String(localized: "DESTRUCTIVE") }
    }
    private func dangerColor(_ danger: SnippetDanger) -> Color {
        switch danger { case .safe: .green; case .caution: .orange; case .destructive: .red }
    }
}

private struct SnippetInsertSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let snippet: Snippet
    @State private var values: [String: String]
    @State private var targetID: UUID

    init(snippet: Snippet) {
        self.snippet = snippet
        _values = State(initialValue: Dictionary(uniqueKeysWithValues: snippet.variables.map { ($0.name, $0.defaultValue ?? "") }))
        _targetID = State(initialValue: UUID())
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Insert command snippet").font(.title3.weight(.semibold))
            Text(snippet.commandTemplate).font(.system(size: 12, design: .monospaced))
                .padding(10).frame(maxWidth: .infinity, alignment: .leading)
                .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 7))
            Form {
                ForEach(snippet.variables, id: \.name) { variable in
                    TextField(variable.name, text: binding(for: variable.name))
                }
                Picker("Target terminal", selection: $targetID) {
                    ForEach(model.availableTerminalSessions) { session in
                        Text(session.title).tag(session.id)
                    }
                }
            }.formStyle(.grouped)
            Text("The command is inserted only. TaskShell never executes a snippet automatically.")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                Button("Insert") { submit() }.buttonStyle(.borderedProminent)
                    .disabled(!model.availableTerminalSessions.contains { $0.id == targetID })
            }
        }
        .padding(20).frame(width: 480)
        .onAppear { if !model.availableTerminalSessions.contains(where: { $0.id == targetID }) { targetID = model.activeTab?.activePaneID ?? model.availableTerminalSessions.first?.id ?? targetID } }
    }

    private func binding(for name: String) -> Binding<String> {
        Binding(get: { values[name, default: ""] }, set: { values[name] = $0 })
    }
    private func submit() {
        do { try model.insertSnippet(snippet, values: values, targetID: targetID); dismiss() }
        catch { model.banner = error.localizedDescription }
    }
}
private struct NotesInspector: View {
    @Environment(AppModel.self) private var model
    @State var text: String
    var body: some View { VStack(alignment: .leading, spacing: 8) { Text("Workspace notes").font(.headline).padding(.horizontal, 14).padding(.top, 14); TextEditor(text: $text).font(.system(size: 13, design: .monospaced)).scrollContentBackground(.hidden).padding(8).onChange(of: text) { _, value in model.updateNotes(value) } }.frame(maxHeight: .infinity) }
}
private struct ConnectionInspector: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        Form {
            Section("Session") {
                LabeledContent("State", value: stateText)
                LabeledContent("Transport", value: model.activeSession?.kind == .local ? "Local PTY" : "OpenSSH")
            }
            Section("Context") {
                LabeledContent("Directory", value: model.activeSession?.directoryIntent ?? "~")
                LabeledContent("Restore", value: "On reopen")
            }
            if let kind = model.activeSession?.kind, case .ssh = kind {
                Section {
                    if model.activeSession?.state == .disconnected {
                        Button("Reconnect") { model.reconnectActive() }
                    } else {
                        Button("Disconnect", role: .destructive) { model.disconnectActive() }
                    }
                }
            }
        }.formStyle(.grouped)
    }
    private var stateText: String {
        guard let id = model.activeTab?.activePaneID else { return "Idle" }
        return switch model.runtimes.state(for: id) {
        case .running: "Connected"
        case .stalled: "Startup stalled"
        case .exited: "Exited"
        case .failed: "Failed"
        case .idle: "Idle"
        }
    }
}

struct SettingsView: View {
    @AppStorage("terminalFontName") private var fontName = "SF Mono"
    @AppStorage("terminalFontSize") private var fontSize = 13.0
    @AppStorage("useMetal") private var useMetal = true
    @AppStorage("defaultShell") private var defaultShell = ""
    @AppStorage("defaultRestorePolicy") private var restorePolicy = RestorePolicy.always.rawValue
    @AppStorage("interfaceLanguage") private var interfaceLanguage = "system"
    var body: some View {
        Form {
            Section("Terminal") {
                TextField("Font", text: $fontName)
                Slider(value: $fontSize, in: 9...24, step: 1) { Text("Font size") }
                Toggle("Use Metal rendering", isOn: $useMetal).disabled(!MetalRuntimeSupport.isAvailable)
                if !MetalRuntimeSupport.isAvailable {
                    Text("Metal shader library is unavailable; using CoreGraphics rendering.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                TextField("Default shell", text: $defaultShell, prompt: Text(ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"))
            }
            Section("Workspace") {
                Picker("Restore sessions", selection: $restorePolicy) {
                    Text("Always").tag(RestorePolicy.always.rawValue)
                    Text("Ask").tag(RestorePolicy.ask.rawValue)
                    Text("Never").tag(RestorePolicy.never.rawValue)
                }
            }
            Section("Language") {
                Picker("Interface language", selection: $interfaceLanguage) {
                    Text("Follow system").tag("system")
                    Text("English").tag("en")
                    Text("Simplified Chinese").tag("zh-Hans")
                }
            }
            Section("Privacy") { Text("Terminal contents are not saved. Credentials are stored in Keychain only.").font(.caption).foregroundStyle(.secondary) }
        }.padding().frame(width: 540, height: 450)
    }
}

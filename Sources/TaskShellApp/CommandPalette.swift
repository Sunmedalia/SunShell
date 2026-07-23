import SwiftUI
import TaskShellCore

enum CommandPaletteAction: String, CaseIterable, Sendable {
    case newTab, newLocalTab, splitRight, splitDown, closePane, previousTab, nextTab
    case focusLeft, focusRight, focusUp, focusDown
    case resizeLeft, resizeRight, resizeUp, resizeDown
    case equalize, zoom, toggleSidebar, toggleInspector, focusMode, record, restart, disconnect, askAI, openAI
    case openOverview, openConnections, openWorkspaces, openSSHKeys, newConnection, newWorkspace
}

private struct PaletteCommand: Identifiable {
    let id: String
    let title: String
    let category: String
    let detail: String?
    let action: () -> Void
}

struct CommandPaletteView: View {
    @Environment(\.sunShellTheme) private var theme
    @Environment(AppModel.self) private var model
    @Environment(\.colorScheme) private var colorScheme
    @State private var query = ""
    @State private var selectedID: String?
    @FocusState private var focused: Bool

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 9) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search commands and connections", text: $query).textFieldStyle(.plain).focused($focused)
                Text("ESC").font(.system(size: 9, weight: .medium, design: .monospaced)).foregroundStyle(.tertiary)
                    .padding(.horizontal, 6).frame(height: 19).sunShellSurface(.raised, radius: 4)
            }.padding(.horizontal, 14).frame(height: 46)
            Rectangle().fill(theme.separator(for: colorScheme)).frame(height: 0.5)
            ScrollView {
                LazyVStack(spacing: 2) {
                    ForEach(filtered) { item in
                        Button {
                            execute(item)
                        } label: {
                            HStack(spacing: 10) {
                                Text(item.category.uppercased())
                                    .font(.system(size: 8, weight: .bold, design: .monospaced))
                                    .foregroundStyle(.tertiary).frame(width: 72, alignment: .leading)
                                Text(item.title).foregroundStyle(.primary).lineLimit(1)
                                Spacer()
                                if let detail = item.detail {
                                    Text(detail).font(.system(size: 10, design: .monospaced)).foregroundStyle(.secondary)
                                        .padding(.horizontal, 6).frame(height: 20)
                                        .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 4))
                                }
                            }
                            .padding(.horizontal, 11).frame(height: 36).contentShape(Rectangle())
                            .background(selectedID == item.id ? theme.selectionFill(for: colorScheme) : .clear,
                                        in: RoundedRectangle(cornerRadius: 6))
                        }
                        .buttonStyle(.plain).onHover { if $0 { selectedID = item.id } }
                    }
                }.padding(6)
            }.frame(maxHeight: 390)
        }
        .frame(width: 560)
        .background(theme.sidebarBackground(for: colorScheme), in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(theme.separator(for: colorScheme), lineWidth: 0.5))
        .onAppear { focused = true; selectedID = filtered.first?.id }
        .onChange(of: query) { _, _ in selectedID = filtered.first?.id }
        .onKeyPress(.downArrow) { moveSelection(1); return .handled }
        .onKeyPress(.upArrow) { moveSelection(-1); return .handled }
        .onKeyPress(.return) {
            if let item = filtered.first(where: { $0.id == selectedID }) { execute(item) }
            return .handled
        }
        .onExitCommand { model.showCommandPalette = false }
    }

    private var filtered: [PaletteCommand] {
        let hosts = model.archive.hosts.sorted {
            if $0.isFavorite != $1.isFavorite { return $0.isFavorite }
            return $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
        let all = commands + hosts.map { host in
            PaletteCommand(id: "host-\(host.id)", title: "Connect: \(host.name)", category: "Connection",
                           detail: "\(host.username)@\(host.host)") { model.openHostInNewTab(host) }
        }
        guard !query.isEmpty else { return all }
        return all.filter { $0.title.localizedCaseInsensitiveContains(query) || $0.detail?.localizedCaseInsensitiveContains(query) == true }
    }

    private var commands: [PaletteCommand] {
        var values = [
            command(.openOverview, "Open Management Console", nil) { model.showConsole(.overview) },
            command(.openConnections, "Manage connections", nil) { model.showConsole(.connections) },
            command(.openWorkspaces, "Manage workspaces", nil) { model.showConsole(.workspaces) },
            command(.openSSHKeys, "Manage SSH keys", nil) { model.showConsole(.sshKeys) },
            command(.newConnection, "New connection", nil) {
                model.showConsole(.connections)
                model.beginNewHost()
            },
            command(.newWorkspace, "New workspace", nil) {
                model.showConsole(.workspaces)
                model.createWorkspace()
            }
        ]
        guard model.isWorkspaceOpen else { return values }
        values += [
            command(.newTab, "New tab like active terminal", "⌘T") { model.newTabMatchingActive() },
            command(.newLocalTab, "New local shell", "⌥⌘T") { model.newLocalTab() },
            command(.splitRight, "Split right", "⌘D") { model.splitActive(.horizontal) },
            command(.splitDown, "Split down", "⇧⌘D") { model.splitActive(.vertical) },
            command(.closePane, "Close pane", "⇧⌘W") { model.closeActivePane() },
            command(.previousTab, "Previous tab", "⌃⇧Tab") { model.cycleTab(-1) },
            command(.nextTab, "Next tab", "⌃Tab") { model.cycleTab(1) },
            command(.focusLeft, "Focus pane left", "⌥⌘←") { model.focusPane(.left) },
            command(.focusRight, "Focus pane right", "⌥⌘→") { model.focusPane(.right) },
            command(.focusUp, "Focus pane up", "⌥⌘↑") { model.focusPane(.up) },
            command(.focusDown, "Focus pane down", "⌥⌘↓") { model.focusPane(.down) },
            command(.equalize, "Equalize splits", "⌃⌘=") { model.equalizeSplits() },
            command(.zoom, "Toggle pane zoom", "⇧⌘↩") { model.togglePaneZoom() },
            command(.toggleSidebar, "Toggle left sidebar", "⌃⌘S") { model.toggleSidebar() },
            command(.toggleInspector, "Toggle inspector", "⌥⌘I") { model.toggleInspector() },
            command(.focusMode, "Toggle focus mode", "⇧⌘F") { model.toggleFocusMode() },
            command(.record, "Start or stop recording", "⌥⌘R") { model.toggleActiveRecording() },
            command(.restart, "Restart terminal", nil) { model.restartActive() },
            command(.disconnect, "Disconnect active SSH", nil) { model.disconnectActive() },
            command(.askAI, "Ask AI about terminal selection", "⌥⌘A") { model.openAIInspector(attachSelection: true) },
            command(.openAI, "Open AI assistant", nil) { model.openAIInspector() }
        ]
        return values
    }

    private func command(_ id: CommandPaletteAction, _ title: String, _ detail: String?, action: @escaping () -> Void) -> PaletteCommand {
        PaletteCommand(id: id.rawValue, title: title, category: category(id), detail: detail, action: action)
    }

    private func category(_ id: CommandPaletteAction) -> String {
        switch id {
        case .newTab, .newLocalTab, .previousTab, .nextTab: "Tabs"
        case .splitRight, .splitDown, .closePane, .focusLeft, .focusRight, .focusUp, .focusDown,
             .resizeLeft, .resizeRight, .resizeUp, .resizeDown, .equalize, .zoom: "Layout"
        case .toggleSidebar, .toggleInspector, .focusMode: "View"
        case .askAI, .openAI: "AI"
        case .record: "Recording"
        case .restart, .disconnect: "Session"
        case .openOverview, .openConnections, .openWorkspaces, .openSSHKeys: "Console"
        case .newConnection, .newWorkspace: "Create"
        }
    }

    private func moveSelection(_ offset: Int) {
        let values = filtered
        guard !values.isEmpty else { selectedID = nil; return }
        let index = values.firstIndex(where: { $0.id == selectedID }) ?? 0
        selectedID = values[(index + offset + values.count) % values.count].id
    }

    private func execute(_ item: PaletteCommand) {
        model.showCommandPalette = false; item.action()
    }
}

import SwiftUI
import TaskShellCore

enum CommandPaletteAction: String, CaseIterable, Sendable {
    case newTab, splitRight, splitDown, closePane, previousTab, nextTab
    case focusLeft, focusRight, focusUp, focusDown
    case resizeLeft, resizeRight, resizeUp, resizeDown
    case equalize, zoom, toggleInspector, focusMode, record, restart, disconnect, syncGhostty
}

private struct PaletteCommand: Identifiable {
    let id: String
    let title: String
    let detail: String?
    let action: () -> Void
}

struct CommandPaletteView: View {
    @Environment(AppModel.self) private var model
    @State private var query = ""
    @FocusState private var focused: Bool

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 9) {
                Image(systemName: "command").foregroundStyle(.secondary)
                TextField("Search commands and connections", text: $query).textFieldStyle(.plain).focused($focused)
                Text("esc").font(.caption2.monospaced()).foregroundStyle(.tertiary)
            }.padding(.horizontal, 14).frame(height: 44)
            Divider()
            ScrollView {
                LazyVStack(spacing: 3) {
                    ForEach(filtered) { item in
                        Button {
                            model.showCommandPalette = false; item.action()
                        } label: {
                            HStack {
                                Text(item.title).foregroundStyle(.primary)
                                Spacer()
                                if let detail = item.detail { Text(detail).font(.caption).foregroundStyle(.secondary) }
                            }.padding(.horizontal, 12).frame(height: 36).contentShape(Rectangle())
                        }.buttonStyle(.plain)
                    }
                }.padding(6)
            }.frame(maxHeight: 390)
        }
        .frame(width: 560)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.primary.opacity(0.12)))
        .shadow(color: .black.opacity(0.25), radius: 25, y: 12)
        .onAppear { focused = true }
        .onExitCommand { model.showCommandPalette = false }
    }

    private var filtered: [PaletteCommand] {
        let all = commands + model.filteredHosts.map { host in
            PaletteCommand(id: "host-\(host.id)", title: "Connect: \(host.name)",
                           detail: "\(host.username)@\(host.host)") { model.openHostInNewTab(host) }
        }
        guard !query.isEmpty else { return all }
        return all.filter { $0.title.localizedCaseInsensitiveContains(query) || $0.detail?.localizedCaseInsensitiveContains(query) == true }
    }

    private var commands: [PaletteCommand] {
        [
            command(.newTab, "New tab like active terminal", "⌘T") { model.newTabMatchingActive() },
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
            command(.toggleInspector, "Toggle inspector", "⌥⌘I") { model.toggleInspector() },
            command(.focusMode, "Toggle focus mode", "⇧⌘F") { model.focusMode.toggle() },
            command(.record, "Start or stop recording", "⌥⌘R") { model.toggleActiveRecording() },
            command(.restart, "Restart terminal", nil) { model.restartActive() },
            command(.disconnect, "Disconnect active SSH", nil) { model.disconnectActive() },
            command(.syncGhostty, "Synchronize Ghostty settings", nil) { Task { await model.syncGhosttyConfiguration() } }
        ]
    }

    private func command(_ id: CommandPaletteAction, _ title: String, _ detail: String?, action: @escaping () -> Void) -> PaletteCommand {
        PaletteCommand(id: id.rawValue, title: title, detail: detail, action: action)
    }
}

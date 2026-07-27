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
    let categoryPriority: Int
    let detail: String?
    let action: () -> Void

    init(id: String, title: String, category: String, categoryPriority: Int = 0,
         detail: String?, action: @escaping () -> Void) {
        self.id = id; self.title = title; self.category = category
        self.categoryPriority = categoryPriority
        self.detail = detail; self.action = action
    }
}

private struct PaletteResult: Identifiable {
    let command: PaletteCommand
    let rank: Int
    let titleRanges: [Range<Int>]
    var id: String { command.id }
}

/// Persisted use counts so frequently used items surface first. Bounded and
/// pruned; stores only palette item identifiers, never content.
@MainActor
struct CommandPaletteRecency {
    private struct Entry: Codable {
        var count: Int
        var lastUsedAt: Date
    }

    private static let key = "commandPalette.recency"
    private static let capacity = 200

    static func record(_ id: String) {
        var entries = load()
        var entry = entries[id] ?? Entry(count: 0, lastUsedAt: .now)
        entry.count += 1
        entry.lastUsedAt = .now
        entries[id] = entry
        if entries.count > capacity {
            let sorted = entries.sorted { $0.value.lastUsedAt > $1.value.lastUsedAt }
            entries = Dictionary(uniqueKeysWithValues: sorted.prefix(capacity).map { ($0.key, $0.value) })
        }
        if let data = try? JSONEncoder().encode(entries) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }

    static func usage(_ id: String) -> (count: Int, lastUsedAt: Date)? {
        guard let entry = load()[id] else { return nil }
        return (entry.count, entry.lastUsedAt)
    }

    private static func load() -> [String: Entry] {
        guard let data = UserDefaults.standard.data(forKey: key),
              let decoded = try? JSONDecoder().decode([String: Entry].self, from: data) else {
            return [:]
        }
        return decoded
    }
}

struct CommandPaletteView: View {
    @Environment(\.sunShellTheme) private var theme
    @Environment(AppModel.self) private var model
    @Environment(\.colorScheme) private var colorScheme
    @State private var query = ""
    @State private var results: [PaletteResult] = []
    @State private var selectedID: String?
    @State private var keyboardNavigating = false
    @FocusState private var focused: Bool

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: SunShellSpacing.regular) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search commands, connections, workspaces…", text: $query)
                    .textFieldStyle(.plain).focused($focused)
                Text("ESC")
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .foregroundStyle(.tertiary)
                    .padding(.horizontal, SunShellSpacing.small)
                    .frame(height: 20)
                    .sunShellSurface(.field, radius: 5)
            }
            .padding(.horizontal, SunShellSpacing.large)
            .frame(height: LayoutMetrics.filterBarHeight)
            Rectangle().fill(theme.separator(for: colorScheme)).frame(height: 0.5)
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 2) {
                        ForEach(results) { result in
                            row(result)
                                .id(result.id)
                        }
                    }.padding(6)
                }
                .frame(maxHeight: 390)
                .onChange(of: selectedID) { _, newValue in
                    guard keyboardNavigating, let newValue else { return }
                    proxy.scrollTo(newValue, anchor: nil)
                }
            }
        }
        .frame(width: 560)
        .background(
            theme.sidebarBackground(for: colorScheme),
            in: RoundedRectangle(cornerRadius: LayoutMetrics.prominentCornerRadius)
        )
        .overlay {
            RoundedRectangle(cornerRadius: LayoutMetrics.prominentCornerRadius)
                .stroke(theme.separator(for: colorScheme), lineWidth: 0.5)
        }
        .onAppear { focused = true; refreshResults() }
        // Debounced off-body computation: typing must not rebuild the whole
        // provider union twice per keystroke inside `body`.
        .task(id: query) {
            try? await Task.sleep(for: .milliseconds(30))
            guard !Task.isCancelled else { return }
            refreshResults()
        }
        .onKeyPress(.downArrow) { moveSelection(1); return .handled }
        .onKeyPress(.upArrow) { moveSelection(-1); return .handled }
        .onKeyPress(.return) {
            if let result = results.first(where: { $0.id == selectedID }) { execute(result.command) }
            return .handled
        }
        .onExitCommand { model.showCommandPalette = false }
    }

    private func row(_ result: PaletteResult) -> some View {
        Button {
            execute(result.command)
        } label: {
            HStack(spacing: 10) {
                Text(result.command.category.uppercased())
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .foregroundStyle(.tertiary).frame(width: 72, alignment: .leading)
                Text(highlightedTitle(result)).foregroundStyle(.primary).lineLimit(1)
                Spacer()
                if let detail = result.command.detail {
                    Text(detail).font(.system(size: 10.5, design: .monospaced)).foregroundStyle(.secondary)
                        .padding(.horizontal, 6).frame(height: 20)
                        .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 4))
                }
            }
            .padding(.horizontal, SunShellSpacing.medium)
            .frame(height: 40)
            .contentShape(Rectangle())
            .background(selectedID == result.id ? theme.selectionFill(for: colorScheme) : .clear,
                        in: RoundedRectangle(cornerRadius: 6))
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            // Pointer only wins while the user is actually mousing; keyboard
            // scrolling under a stationary cursor must not steal selection.
            guard hovering, !keyboardNavigating else { return }
            selectedID = result.id
        }
    }

    private func highlightedTitle(_ result: PaletteResult) -> AttributedString {
        var attributed = AttributedString(result.command.title)
        let characters = Array(result.command.title)
        for range in result.titleRanges {
            guard range.lowerBound < characters.count else { continue }
            let upper = min(range.upperBound, characters.count)
            let start = attributed.index(attributed.startIndex, offsetByCharacters: range.lowerBound)
            let end = attributed.index(attributed.startIndex, offsetByCharacters: upper)
            attributed[start..<end].font = .body.bold()
        }
        return attributed
    }

    private func refreshResults() {
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        var ranked: [PaletteResult] = []
        for command in allCommands() {
            let match: FuzzyMatch?
            if trimmed.isEmpty {
                match = FuzzyMatch(score: 0, ranges: [])
            } else {
                match = FuzzyMatcher.match(query: trimmed, candidate: command.title)
                    ?? command.detail.flatMap {
                        FuzzyMatcher.match(query: trimmed, candidate: $0)
                            .map { FuzzyMatch(score: $0.score - 5, ranges: []) }
                    }
            }
            guard let match else { continue }
            let usage = CommandPaletteRecency.usage(command.id)
            let rank = PaletteRanker.rank(
                score: match.score,
                lastUsed: usage?.lastUsedAt,
                useCount: usage?.count ?? 0,
                categoryPriority: command.categoryPriority
            )
            ranked.append(PaletteResult(command: command, rank: rank, titleRanges: match.ranges))
        }
        ranked.sort {
            if $0.rank != $1.rank { return $0.rank > $1.rank }
            return $0.command.title.localizedCaseInsensitiveCompare($1.command.title) == .orderedAscending
        }
        results = ranked
        keyboardNavigating = false
        if results.first(where: { $0.id == selectedID }) == nil {
            selectedID = results.first?.id
        }
    }

    private func allCommands() -> [PaletteCommand] {
        var values = commands

        let hosts = model.filteredHosts
        values += hosts.map { host in
            PaletteCommand(id: "host-\(host.id)", title: "Connect: \(host.name)", category: "Connection",
                           categoryPriority: 4,
                           detail: "\(host.username)@\(host.host)") { model.openHostInNewTab(host) }
        }

        values += model.regularWorkspacesByRecency.map { workspace in
            PaletteCommand(id: "workspace-\(workspace.id)",
                           title: String(localized: "Open workspace: \(workspace.name)"),
                           category: String(localized: "Workspace"), categoryPriority: 5,
                           detail: nil) { model.openWorkspace(workspace.id) }
        }

        values += model.workspaceTemplates.map { template in
            PaletteCommand(id: "template-\(template.id)",
                           title: String(localized: "New workspace from template: \(template.name)"),
                           category: String(localized: "Template"), categoryPriority: 2,
                           detail: nil) { _ = model.instantiateTemplate(template) }
        }

        if let workspace = model.selectedWorkspace, model.isWorkspaceOpen {
            values += workspace.tabs.map { tab in
                PaletteCommand(id: "tab-\(tab.id)",
                               title: String(localized: "Go to tab: \(model.titles.title(forTab: tab))"),
                               category: String(localized: "Tab"), categoryPriority: 6,
                               detail: nil) { model.selectTab(tab.id) }
            }
            // Snippets insert into the active terminal, never appending Return.
            // Variable-bearing snippets open the Snippets inspector, whose
            // sheet resolves variables before insertion.
            values += model.archive.snippets.map { snippet in
                PaletteCommand(id: "snippet-\(snippet.id)",
                               title: String(localized: "Insert snippet: \(snippet.name)"),
                               category: String(localized: "Snippet"), categoryPriority: 3,
                               detail: snippet.variables.isEmpty ? nil : "…") {
                    if snippet.variables.isEmpty {
                        if let target = model.activeSession?.id {
                            try? model.insertSnippet(snippet, values: [:], targetID: target)
                        }
                    } else {
                        model.selectInspector(.snippets)
                    }
                }
            }
        }
        return values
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
        PaletteCommand(id: id.rawValue, title: title, category: category(id), categoryPriority: 1,
                       detail: detail, action: action)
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
        guard !results.isEmpty else { selectedID = nil; return }
        keyboardNavigating = true
        let index = results.firstIndex(where: { $0.id == selectedID }) ?? 0
        selectedID = results[(index + offset + results.count) % results.count].id
    }

    private func execute(_ item: PaletteCommand) {
        CommandPaletteRecency.record(item.id)
        model.showCommandPalette = false
        item.action()
    }
}

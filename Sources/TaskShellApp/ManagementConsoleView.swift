import SwiftUI
import TaskShellCore
import UniformTypeIdentifiers

struct ManagementConsoleView: View {
    @Environment(\.sunShellTheme) private var theme
    @Environment(AppModel.self) private var model
    @Environment(\.colorScheme) private var colorScheme
    @State private var connectionQuery = ""
    @State private var workspaceQuery = ""
    @State private var keyQuery = ""
    @State private var selectedGroup: ConnectionGroupFilter = .all
    @State private var selectedTags: Set<String> = []
    @State private var prompt: ConsoleTextPrompt?
    @State private var keyEditorDraft: SSHPrivateKeyReference?
    @State private var hostToDelete: HostProfile?
    @State private var groupToDelete: ConnectionGroup?
    @State private var workspaceToDelete: Workspace?
    @State private var keyToDelete: SSHPrivateKeyReference?

    var body: some View {
        HStack(spacing: 0) {
            navigation
                .frame(width: 220)
            Rectangle()
                .fill(theme.separator(for: colorScheme))
                .frame(width: 1)
            page
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(theme.canvasBackground(for: colorScheme))
        .sheet(item: $prompt) { prompt in
            ConsoleTextPromptView(prompt: prompt) { value in
                var submitted = prompt
                submitted.value = value
                submit(submitted)
            }
        }
        .sheet(item: $keyEditorDraft) { draft in
            SSHPrivateKeyEditorView(key: draft)
                .environment(model)
        }
        .confirmationDialog(
            "Delete connection?",
            isPresented: binding(for: $hostToDelete),
            titleVisibility: .visible
        ) {
            Button("Delete", role: .destructive) {
                if let hostToDelete { model.deleteHost(hostToDelete) }
                hostToDelete = nil
            }
            Button("Cancel", role: .cancel) { hostToDelete = nil }
        } message: {
            Text("Saved workspaces keep their panes, but this connection will no longer be available.")
        }
        .confirmationDialog(
            "Delete group?",
            isPresented: binding(for: $groupToDelete),
            titleVisibility: .visible
        ) {
            Button("Delete group", role: .destructive) {
                if let groupToDelete {
                    model.deleteConnectionGroup(groupToDelete.id)
                    if selectedGroup == .group(groupToDelete.id) { selectedGroup = .all }
                }
                groupToDelete = nil
            }
            Button("Cancel", role: .cancel) { groupToDelete = nil }
        } message: {
            Text("Connections in this group will move to Ungrouped.")
        }
        .confirmationDialog(
            "Delete workspace?",
            isPresented: binding(for: $workspaceToDelete),
            titleVisibility: .visible
        ) {
            Button("Delete workspace", role: .destructive) {
                if let workspaceToDelete { model.deleteWorkspace(workspaceToDelete) }
                workspaceToDelete = nil
            }
            Button("Cancel", role: .cancel) { workspaceToDelete = nil }
        } message: {
            Text("Running terminals, SSH sessions, remote Agents and bound port forwards will stop.")
        }
        .confirmationDialog(
            "Remove SSH key reference?",
            isPresented: binding(for: $keyToDelete),
            titleVisibility: .visible
        ) {
            Button("Remove reference", role: .destructive) {
                if let keyToDelete { _ = model.deleteSSHPrivateKey(keyToDelete) }
                self.keyToDelete = nil
            }
            Button("Cancel", role: .cancel) { keyToDelete = nil }
        } message: {
            Text("SunShell will not delete the private key file itself.")
        }
    }

    private var navigation: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "terminal.fill")
                    .font(.title3)
                    .foregroundStyle(theme.accent(for: colorScheme))
                VStack(alignment: .leading, spacing: 1) {
                    Text("SunShell")
                        .font(.headline)
                    Text("Management Console")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
            .padding(.horizontal, 16)
            .frame(height: 58)

            VStack(spacing: 4) {
                navigationButton(.overview, title: "Overview", symbol: "square.grid.2x2")
                navigationButton(.connections, title: "Connections", symbol: "network")
                navigationButton(.workspaces, title: "Workspaces", symbol: "rectangle.3.group")
                navigationButton(.sshKeys, title: "SSH Keys", symbol: "key.horizontal")
            }
            .padding(.horizontal, 9)

            Spacer()

            VStack(spacing: 8) {
                Divider()
                HStack {
                    Label("Local management", systemImage: "lock.shield")
                    Spacer()
                    SettingsLink {
                        Image(systemName: "gearshape")
                    }
                    .buttonStyle(.plain)
                    .help("Settings")
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 14)
                .padding(.bottom, 12)
            }
        }
        .background(theme.sidebarBackground(for: colorScheme))
    }

    private func navigationButton(
        _ section: ConsoleSection,
        title: LocalizedStringKey,
        symbol: String
    ) -> some View {
        Button {
            model.selectedConsoleSection = section
        } label: {
            HStack(spacing: 10) {
                Image(systemName: symbol)
                    .frame(width: 18)
                Text(title)
                Spacer()
                if let count = count(for: section) {
                    Text("\(count)")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 10)
            .frame(height: 34)
            .contentShape(Rectangle())
            .background(
                model.selectedConsoleSection == section
                    ? theme.selectionFill(for: colorScheme) : .clear,
                in: RoundedRectangle(cornerRadius: 7)
            )
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder private var page: some View {
        switch model.selectedConsoleSection {
        case .overview:
            overviewPage
        case .connections:
            connectionsPage
        case .workspaces:
            workspacesPage
        case .sshKeys:
            sshKeysPage
        }
    }

    private var overviewPage: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                pageTitle(
                    "Overview",
                    subtitle: "Manage task workspaces, SSH connections and reusable private keys."
                ) {
                    Menu {
                        Button("New workspace", systemImage: "rectangle.3.group.badge.plus") {
                            prompt = .createWorkspace()
                        }
                        Button("New connection", systemImage: "network.badge.shield.half.filled") {
                            model.beginNewHost()
                        }
                        Button("Import ~/.ssh/config", systemImage: "square.and.arrow.down") {
                            model.prepareSSHConfigImport()
                        }
                    } label: {
                        Label("Create", systemImage: "plus")
                    }
                    .buttonStyle(.borderedProminent)
                }

                HStack(spacing: 12) {
                    metricCard(
                        title: "Workspaces",
                        value: model.regularWorkspaces.count,
                        symbol: "rectangle.3.group",
                        section: .workspaces
                    )
                    metricCard(
                        title: "Connections",
                        value: model.archive.hosts.count,
                        symbol: "network",
                        section: .connections
                    )
                    metricCard(
                        title: "Groups",
                        value: model.connectionGroups.count,
                        symbol: "folder",
                        section: .connections
                    )
                    metricCard(
                        title: "SSH Keys",
                        value: model.archive.sshPrivateKeys.count,
                        symbol: "key.horizontal",
                        section: .sshKeys
                    )
                }

                if model.regularWorkspaces.isEmpty && model.archive.hosts.isEmpty {
                    emptyOverview
                } else {
                    HStack(alignment: .top, spacing: 16) {
                        overviewSection(
                            title: "Recent workspaces",
                            symbol: "clock",
                            emptyText: "No workspaces yet",
                            isEmpty: recentWorkspaces.isEmpty
                        ) {
                            ForEach(recentWorkspaces) { workspace in
                                Button {
                                    model.openWorkspace(workspace.id)
                                } label: {
                                    WorkspaceConsoleRow(workspace: workspace, compact: true)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        overviewSection(
                            title: "Favorite connections",
                            symbol: "star",
                            emptyText: "Favorite connections appear here",
                            isEmpty: favoriteConnections.isEmpty
                        ) {
                            ForEach(favoriteConnections) { host in
                                Button {
                                    model.connectFromConsole(host)
                                } label: {
                                    ConnectionConsoleRow(host: host, compact: true)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }
            }
            .padding(28)
        }
    }

    private var emptyOverview: some View {
        VStack(spacing: 15) {
            Image(systemName: "square.grid.2x2")
                .font(.system(size: 42, weight: .light))
                .foregroundStyle(theme.accent(for: colorScheme))
            Text("Set up SunShell")
                .font(.title2.weight(.semibold))
            Text("Create a workspace, add a connection, or import your existing SSH config.")
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            HStack(spacing: 10) {
                Button("New workspace") { prompt = .createWorkspace() }
                    .buttonStyle(.borderedProminent)
                Button("New connection") { model.beginNewHost() }
                Button("Import SSH config") { model.prepareSSHConfigImport() }
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 54)
        .sunShellSurface(.raised, radius: 12)
    }

    private var connectionsPage: some View {
        VStack(spacing: 0) {
            pageTitle(
                "Connections",
                subtitle: "Organize reusable SSH destinations with groups and tags."
            ) {
                Button {
                    model.beginNewHost()
                } label: {
                    Label("New connection", systemImage: "plus")
                }
                .buttonStyle(.borderedProminent)
                Menu {
                    Button("New group", systemImage: "folder.badge.plus") {
                        prompt = .createGroup()
                    }
                    Button("Import ~/.ssh/config", systemImage: "square.and.arrow.down") {
                        model.prepareSSHConfigImport()
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .menuStyle(.borderlessButton)
                .frame(width: 28)
            }
            .padding(24)

            Rectangle()
                .fill(theme.separator(for: colorScheme))
                .frame(height: 1)

            HStack(spacing: 0) {
                connectionGroupsPane
                    .frame(width: 190)
                Rectangle()
                    .fill(theme.separator(for: colorScheme))
                    .frame(width: 1)
                VStack(spacing: 0) {
                    connectionFilterBar
                    connectionList
                }
            }
        }
    }

    private var connectionGroupsPane: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("GROUPS")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    prompt = .createGroup()
                } label: {
                    Image(systemName: "plus")
                }
                .buttonStyle(.plain)
                .help("New group")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)

            groupFilterButton(
                .all,
                title: String(localized: "All connections"),
                symbol: "tray.full"
            )
            groupFilterButton(
                .ungrouped,
                title: String(localized: "Ungrouped"),
                symbol: "tray"
            )
                .dropDestination(for: String.self) { values, _ in
                    for value in values {
                        if let id = UUID(uuidString: value) {
                            model.moveHost(id, to: nil)
                        }
                    }
                    return !values.isEmpty
                }

            ForEach(model.connectionGroups) { group in
                groupFilterButton(.group(group.id), title: group.name, symbol: "folder")
                    .contextMenu {
                        Button("Rename") { prompt = .renameGroup(group) }
                        Button("Delete", role: .destructive) { groupToDelete = group }
                    }
                    .dropDestination(for: String.self) { values, _ in
                        for value in values {
                            if let id = UUID(uuidString: value) {
                                model.moveHost(id, to: group.id)
                            }
                        }
                        return !values.isEmpty
                    }
            }
            Spacer()
        }
        .padding(8)
        .background(theme.sidebarBackground(for: colorScheme))
    }

    private func groupFilterButton(
        _ filter: ConnectionGroupFilter,
        title: String,
        symbol: String
    ) -> some View {
        Button {
            selectedGroup = filter
        } label: {
            HStack(spacing: 8) {
                Image(systemName: symbol)
                    .frame(width: 16)
                Text(title)
                    .lineLimit(1)
                Spacer()
                Text("\(connectionCount(for: filter))")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 9)
            .frame(height: 31)
            .contentShape(Rectangle())
            .background(
                selectedGroup == filter ? theme.selectionFill(for: colorScheme) : .clear,
                in: RoundedRectangle(cornerRadius: 6)
            )
        }
        .buttonStyle(.plain)
    }

    private var connectionFilterBar: some View {
        HStack(spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                TextField("Search connections", text: $connectionQuery)
                    .textFieldStyle(.plain)
                if !connectionQuery.isEmpty {
                    Button {
                        connectionQuery = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.tertiary)
                }
            }
            .padding(.horizontal, 10)
            .frame(width: 300, height: 30)
            .sunShellSurface(.field, radius: 6)

            Menu {
                if model.connectionTags.isEmpty {
                    Text("No tags")
                } else {
                    ForEach(model.connectionTags, id: \.self) { tag in
                        Button {
                            if !selectedTags.insert(tag).inserted { selectedTags.remove(tag) }
                        } label: {
                            Label(tag, systemImage: selectedTags.contains(tag) ? "checkmark" : "circle")
                        }
                    }
                    Divider()
                    Button("Clear tag filters") { selectedTags = [] }
                        .disabled(selectedTags.isEmpty)
                }
            } label: {
                Label(
                    selectedTags.isEmpty ? "Tags" : "\(selectedTags.count) tags",
                    systemImage: "tag"
                )
            }
            .menuStyle(.borderlessButton)

            Spacer()
            Text("\(visibleConnections.count) connections")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 14)
        .frame(height: 48)
        .background(theme.sidebarBackground(for: colorScheme))
        .overlay(alignment: .bottom) {
            Rectangle().fill(theme.separator(for: colorScheme)).frame(height: 1)
        }
    }

    @ViewBuilder private var connectionList: some View {
        if visibleConnections.isEmpty {
            ContentUnavailableView {
                Label("No matching connections", systemImage: "network.slash")
            } description: {
                Text("Change the current group, search, or tag filters.")
            } actions: {
                Button("Clear filters") {
                    connectionQuery = ""
                    selectedGroup = .all
                    selectedTags = []
                }
            }
        } else {
            List {
                ForEach(visibleConnections) { host in
                    ConnectionConsoleRow(host: host)
                        .draggable(host.id.uuidString)
                        .contextMenu {
                            Button("Connect") { model.connectFromConsole(host) }
                            Button("Edit") { model.beginEditHost(host) }
                            Button(host.isFavorite ? "Remove from Favorites" : "Add to Favorites") {
                                model.toggleHostFavorite(host.id)
                            }
                            Menu("Move to group") {
                                Button("Ungrouped") { model.moveHost(host.id, to: nil) }
                                ForEach(model.connectionGroups) { group in
                                    Button(group.name) { model.moveHost(host.id, to: group.id) }
                                }
                            }
                            Button("Duplicate") { model.duplicateHost(host) }
                            Divider()
                            Button("Delete", role: .destructive) { hostToDelete = host }
                        }
                        .overlay(alignment: .trailing) {
                            HStack(spacing: 8) {
                                Button {
                                    model.testConnection(host)
                                } label: {
                                    connectionTestSymbol(host)
                                }
                                .buttonStyle(.plain)
                                .help("Test connection")
                                Button("Edit") { model.beginEditHost(host) }
                                    .buttonStyle(.borderless)
                                Button("Connect") { model.connectFromConsole(host) }
                                    .buttonStyle(.borderedProminent)
                                    .controlSize(.small)
                            }
                            .padding(.trailing, 8)
                        }
                        .onTapGesture(count: 2) { model.connectFromConsole(host) }
                }
            }
            .listStyle(.inset)
            .scrollContentBackground(.hidden)
        }
    }

    private var workspacesPage: some View {
        VStack(spacing: 0) {
            pageTitle(
                "Workspaces",
                subtitle: "Manage complete task layouts without starting their terminals."
            ) {
                Button {
                    prompt = .createWorkspace()
                } label: {
                    Label("New workspace", systemImage: "plus")
                }
                .buttonStyle(.borderedProminent)
                if !model.workspaceTemplates.isEmpty {
                    Menu {
                        ForEach(model.workspaceTemplates) { template in
                            Button(template.name) {
                                model.instantiateTemplate(template, open: false)
                            }
                        }
                    } label: {
                        Label("From template", systemImage: "square.on.square")
                    }
                }
            }
            .padding(24)

            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                TextField("Search workspaces", text: $workspaceQuery)
                    .textFieldStyle(.plain)
                if !workspaceQuery.isEmpty {
                    Button { workspaceQuery = "" } label: {
                        Image(systemName: "xmark.circle.fill")
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.tertiary)
                }
            }
            .padding(.horizontal, 10)
            .frame(height: 30)
            .sunShellSurface(.field, radius: 6)
            .padding(.horizontal, 24)
            .padding(.bottom, 14)

            if visibleWorkspaces.isEmpty && visibleTemplates.isEmpty {
                ContentUnavailableView {
                    Label("No workspaces", systemImage: "rectangle.3.group")
                } description: {
                    Text("Create a blank workspace or start from a saved template.")
                } actions: {
                    Button("New workspace") { prompt = .createWorkspace() }
                        .buttonStyle(.borderedProminent)
                }
            } else {
                List {
                    if !visibleWorkspaces.isEmpty {
                        Section("WORKSPACES") {
                            ForEach(visibleWorkspaces) { workspace in
                                WorkspaceConsoleRow(workspace: workspace)
                                    .overlay(alignment: .trailing) {
                                        HStack(spacing: 8) {
                                            workspaceMenu(workspace)
                                            Button("Open") { model.openWorkspace(workspace.id) }
                                                .buttonStyle(.borderedProminent)
                                                .controlSize(.small)
                                        }
                                        .padding(.trailing, 8)
                                    }
                                    .onTapGesture(count: 2) { model.openWorkspace(workspace.id) }
                            }
                        }
                    }
                    if !visibleTemplates.isEmpty {
                        Section("TEMPLATES") {
                            ForEach(visibleTemplates) { template in
                                WorkspaceConsoleRow(workspace: template)
                                    .overlay(alignment: .trailing) {
                                        HStack(spacing: 8) {
                                            Menu {
                                                Button("Rename") { model.beginRenameTemplate(template) }
                                                Button("Duplicate") { model.duplicateTemplate(template) }
                                                Button("Delete", role: .destructive) {
                                                    model.templateToDelete = template
                                                }
                                            } label: {
                                                Image(systemName: "ellipsis.circle")
                                            }
                                            .menuStyle(.borderlessButton)
                                            Button("Create") {
                                                model.instantiateTemplate(template, open: false)
                                            }
                                            .buttonStyle(.bordered)
                                            .controlSize(.small)
                                        }
                                        .padding(.trailing, 8)
                                    }
                            }
                        }
                    }
                }
                .listStyle(.inset)
                .scrollContentBackground(.hidden)
            }
        }
    }

    private func workspaceMenu(_ workspace: Workspace) -> some View {
        Menu {
            Button("Rename") { prompt = .renameWorkspace(workspace) }
            Button("Duplicate") { _ = model.duplicateWorkspace(workspace) }
            Button("Save as template") { prompt = .saveTemplate(workspace) }
            Divider()
            Button("Delete", role: .destructive) { workspaceToDelete = workspace }
        } label: {
            Image(systemName: "ellipsis.circle")
        }
        .menuStyle(.borderlessButton)
        .frame(width: 24)
    }

    private var sshKeysPage: some View {
        VStack(spacing: 0) {
            pageTitle(
                "SSH Keys",
                subtitle: "Reference local private keys without copying them into SunShell."
            ) {
                Button {
                    keyEditorDraft = SSHPrivateKeyReference(name: "", filePath: "")
                } label: {
                    Label("Add key", systemImage: "plus")
                }
                .buttonStyle(.borderedProminent)
            }
            .padding(24)

            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                TextField("Search SSH keys", text: $keyQuery)
                    .textFieldStyle(.plain)
                if !keyQuery.isEmpty {
                    Button { keyQuery = "" } label: {
                        Image(systemName: "xmark.circle.fill")
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.tertiary)
                }
            }
            .padding(.horizontal, 10)
            .frame(height: 30)
            .sunShellSurface(.field, radius: 6)
            .padding(.horizontal, 24)
            .padding(.bottom, 14)

            if visibleKeys.isEmpty {
                ContentUnavailableView {
                    Label("No SSH keys", systemImage: "key.horizontal")
                } description: {
                    Text("Add a reference to an existing private key file.")
                } actions: {
                    Button("Add key") {
                        keyEditorDraft = SSHPrivateKeyReference(name: "", filePath: "")
                    }
                    .buttonStyle(.borderedProminent)
                }
            } else {
                List {
                    ForEach(visibleKeys) { key in
                        SSHPrivateKeyConsoleRow(key: key)
                            .overlay(alignment: .trailing) {
                                HStack(spacing: 8) {
                                    Text("\(model.privateKeyReferenceCount(key.id)) connections")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                    Button("Edit") { keyEditorDraft = key }
                                        .buttonStyle(.borderless)
                                    Menu {
                                        Button("Edit") { keyEditorDraft = key }
                                        Button("Remove", role: .destructive) { keyToDelete = key }
                                    } label: {
                                        Image(systemName: "ellipsis.circle")
                                    }
                                    .menuStyle(.borderlessButton)
                                }
                                .padding(.trailing, 8)
                            }
                            .onTapGesture(count: 2) { keyEditorDraft = key }
                    }
                }
                .listStyle(.inset)
                .scrollContentBackground(.hidden)
            }
        }
    }

    private func pageTitle<Actions: View>(
        _ title: LocalizedStringKey,
        subtitle: LocalizedStringKey,
        @ViewBuilder actions: () -> Actions
    ) -> some View {
        HStack(alignment: .center, spacing: 18) {
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.title2.weight(.semibold))
                Text(subtitle)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            actions()
        }
    }

    private func metricCard(
        title: LocalizedStringKey,
        value: Int,
        symbol: String,
        section: ConsoleSection
    ) -> some View {
        Button {
            model.selectedConsoleSection = section
        } label: {
            HStack(spacing: 12) {
                Image(systemName: symbol)
                    .font(.title3)
                    .foregroundStyle(theme.accent(for: colorScheme))
                    .frame(width: 34, height: 34)
                    .background(theme.selectionFill(for: colorScheme), in: RoundedRectangle(cornerRadius: 8))
                VStack(alignment: .leading, spacing: 1) {
                    Text("\(value)")
                        .font(.title3.weight(.semibold).monospacedDigit())
                    Text(title)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
            .padding(14)
            .frame(maxWidth: .infinity)
            .sunShellSurface(.raised, radius: 10)
        }
        .buttonStyle(.plain)
    }

    private func overviewSection<Content: View>(
        title: LocalizedStringKey,
        symbol: String,
        emptyText: LocalizedStringKey,
        isEmpty: Bool,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(title, systemImage: symbol)
                .font(.headline)
            VStack(spacing: 2) {
                content()
                if isEmpty {
                    Text(emptyText)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, minHeight: 74)
                }
            }
            .padding(6)
            .sunShellSurface(.raised, radius: 10)
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }

    private func count(for section: ConsoleSection) -> Int? {
        switch section {
        case .overview:
            nil
        case .connections:
            model.archive.hosts.count
        case .workspaces:
            model.regularWorkspaces.count
        case .sshKeys:
            model.archive.sshPrivateKeys.count
        }
    }

    private func connectionCount(for filter: ConnectionGroupFilter) -> Int {
        switch filter {
        case .all:
            model.archive.hosts.count
        case .ungrouped:
            model.archive.hosts.count { $0.groupID == nil }
        case .group(let id):
            model.archive.hosts.count { $0.groupID == id }
        }
    }

    private var visibleConnections: [HostProfile] {
        model.filteredConnections(query: connectionQuery, group: selectedGroup, tags: selectedTags)
    }

    private var visibleWorkspaces: [Workspace] {
        filtered(model.regularWorkspaces, query: workspaceQuery)
            .sorted { $0.updatedAt > $1.updatedAt }
    }

    private var visibleTemplates: [Workspace] {
        filtered(model.workspaceTemplates, query: workspaceQuery)
    }

    private func filtered(_ values: [Workspace], query: String) -> [Workspace] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return values }
        return values.filter { $0.name.localizedCaseInsensitiveContains(trimmed) }
    }

    private var visibleKeys: [SSHPrivateKeyReference] {
        let trimmed = keyQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return model.sshPrivateKeys }
        return model.sshPrivateKeys.filter {
            $0.name.localizedCaseInsensitiveContains(trimmed)
                || $0.filePath.localizedCaseInsensitiveContains(trimmed)
                || $0.fingerprint?.localizedCaseInsensitiveContains(trimmed) == true
                || $0.algorithm?.localizedCaseInsensitiveContains(trimmed) == true
        }
    }

    private var recentWorkspaces: [Workspace] {
        Array(model.regularWorkspaces.sorted { $0.updatedAt > $1.updatedAt }.prefix(5))
    }

    private var favoriteConnections: [HostProfile] {
        Array(model.archive.hosts.filter(\.isFavorite).sorted {
            $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }.prefix(5))
    }

    @ViewBuilder private func connectionTestSymbol(_ host: HostProfile) -> some View {
        switch model.connectionTestStates[host.id] {
        case .testing:
            ProgressView()
                .controlSize(.mini)
                .frame(width: 18, height: 18)
        case .completed(let report):
            Image(systemName: report.succeeded ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                .foregroundStyle(report.succeeded ? .green : .orange)
        case nil:
            Image(systemName: "bolt.horizontal.circle")
        }
    }

    private func submit(_ prompt: ConsoleTextPrompt) {
        do {
            switch prompt.kind {
            case .createWorkspace:
                _ = model.createWorkspace(named: prompt.value)
            case .renameWorkspace(let id):
                try model.renameWorkspace(id, name: prompt.value)
            case .createGroup:
                _ = try model.createConnectionGroup(name: prompt.value)
            case .renameGroup(let id):
                try model.renameConnectionGroup(id, name: prompt.value)
            case .saveTemplate(let id):
                guard let workspace = model.regularWorkspaces.first(where: { $0.id == id }) else {
                    return
                }
                try model.saveWorkspaceAsTemplate(workspace, name: prompt.value)
            }
        } catch {
            model.showNotice(error.localizedDescription, level: .error)
        }
        self.prompt = nil
    }

    private func binding<Value>(for value: Binding<Value?>) -> Binding<Bool> {
        Binding(
            get: { value.wrappedValue != nil },
            set: { if !$0 { value.wrappedValue = nil } }
        )
    }
}

private struct ConsoleTextPrompt: Identifiable {
    enum Kind {
        case createWorkspace
        case renameWorkspace(UUID)
        case createGroup
        case renameGroup(UUID)
        case saveTemplate(UUID)
    }

    let id = UUID()
    var kind: Kind
    var title: LocalizedStringKey
    var message: LocalizedStringKey
    var actionTitle: LocalizedStringKey
    var value: String

    static func createWorkspace() -> Self {
        .init(
            kind: .createWorkspace,
            title: "New workspace",
            message: "Enter a name for the workspace.",
            actionTitle: "Create",
            value: String(localized: "Untitled workspace")
        )
    }

    static func renameWorkspace(_ workspace: Workspace) -> Self {
        .init(
            kind: .renameWorkspace(workspace.id),
            title: "Rename workspace",
            message: "Choose a unique workspace name.",
            actionTitle: "Rename",
            value: workspace.name
        )
    }

    static func createGroup() -> Self {
        .init(
            kind: .createGroup,
            title: "New connection group",
            message: "Groups provide one level of organization.",
            actionTitle: "Create",
            value: ""
        )
    }

    static func renameGroup(_ group: ConnectionGroup) -> Self {
        .init(
            kind: .renameGroup(group.id),
            title: "Rename group",
            message: "Choose a unique group name.",
            actionTitle: "Rename",
            value: group.name
        )
    }

    static func saveTemplate(_ workspace: Workspace) -> Self {
        .init(
            kind: .saveTemplate(workspace.id),
            title: "Save as template",
            message: "Capture tabs, panes, connections, notes and tools.",
            actionTitle: "Save",
            value: workspace.name
        )
    }
}

private struct ConsoleTextPromptView: View {
    @Environment(\.dismiss) private var dismiss
    let prompt: ConsoleTextPrompt
    let onSubmit: (String) -> Void
    @State private var value: String

    init(prompt: ConsoleTextPrompt, onSubmit: @escaping (String) -> Void) {
        self.prompt = prompt
        self.onSubmit = onSubmit
        _value = State(initialValue: prompt.value)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(prompt.title)
                .font(.title3.weight(.semibold))
            Text(prompt.message)
                .font(.callout)
                .foregroundStyle(.secondary)
            TextField("", text: $value)
                .textFieldStyle(.roundedBorder)
                .onSubmit { submit() }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(prompt.actionTitle) { submit() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(22)
        .frame(width: 420)
    }

    private func submit() {
        onSubmit(value)
        dismiss()
    }
}

private struct ConnectionConsoleRow: View {
    @Environment(AppModel.self) private var model
    @Environment(\.sunShellTheme) private var theme
    @Environment(\.colorScheme) private var colorScheme
    let host: HostProfile
    var compact = false

    var body: some View {
        HStack(spacing: 11) {
            Button {
                model.toggleHostFavorite(host.id)
            } label: {
                Image(systemName: host.isFavorite ? "star.fill" : "star")
                    .foregroundStyle(host.isFavorite ? Color.yellow : Color.secondary.opacity(0.45))
            }
            .buttonStyle(.plain)
            .help(host.isFavorite ? "Remove from Favorites" : "Add to Favorites")

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 7) {
                    Text(host.name)
                        .font(.subheadline.weight(.medium))
                        .lineLimit(1)
                    if let group = model.connectionGroupName(for: host) {
                        Text(group)
                            .font(.caption2)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(theme.raisedFill(for: colorScheme), in: Capsule())
                    }
                }
                HStack(spacing: 7) {
                    Text(endpoint)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    if !compact, let key = model.privateKey(for: host) {
                        Label(key.name, systemImage: "key.horizontal")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    if !compact {
                        ForEach(host.tags.prefix(3), id: \.self) { tag in
                            Text(tag)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            Spacer()
        }
        .padding(.horizontal, compact ? 8 : 10)
        .frame(minHeight: compact ? 48 : 58)
        .contentShape(Rectangle())
    }

    private var endpoint: String {
        if case .configAlias(let alias) = host.openSSHSource { return "ssh \(alias)" }
        return "\(host.username)@\(host.host):\(host.port)"
    }
}

private struct WorkspaceConsoleRow: View {
    let workspace: Workspace
    var compact = false

    var body: some View {
        HStack(spacing: 11) {
            Image(systemName: workspace.isTemplate ? "square.on.square" : "rectangle.3.group")
                .font(.title3)
                .foregroundStyle(.secondary)
                .frame(width: 24)
            VStack(alignment: .leading, spacing: 3) {
                Text(workspace.name)
                    .font(.subheadline.weight(.medium))
                    .lineLimit(1)
                HStack(spacing: 5) {
                    Text("\(workspace.tabs.count) tabs")
                    Text("·")
                    Text("\(workspace.allTerminalIDs.count) panes")
                    Text("·")
                    Text("\(sshCount) SSH")
                    if !compact {
                        Text("·")
                        Text(workspace.updatedAt, style: .relative)
                    }
                }
                .font(.caption2)
                .foregroundStyle(.secondary)
            }
            Spacer()
        }
        .padding(.horizontal, compact ? 8 : 10)
        .frame(minHeight: compact ? 48 : 58)
        .contentShape(Rectangle())
    }

    private var sshCount: Int {
        workspace.tabs.flatMap(\.paneTree.terminalSessions).count {
            if case .ssh = $0.kind { return true }
            return false
        }
    }
}

private struct SSHPrivateKeyConsoleRow: View {
    @Environment(AppModel.self) private var model
    let key: SSHPrivateKeyReference
    @State private var inspection = SSHPrivateKeyInspection(health: .missing)

    var body: some View {
        HStack(spacing: 11) {
            Image(systemName: inspection.health.isUsable
                  ? "key.horizontal.fill" : "exclamationmark.triangle.fill")
                .font(.title3)
                .foregroundStyle(inspection.health.isUsable ? .green : .orange)
                .frame(width: 24)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Text(key.name)
                        .font(.subheadline.weight(.medium))
                    Text(inspection.algorithm ?? key.algorithm ?? "UNKNOWN")
                        .font(.caption2.weight(.bold).monospaced())
                        .foregroundStyle(.secondary)
                }
                Text(key.filePath)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Text(inspection.fingerprint ?? key.fingerprint ?? healthDescription)
                    .font(.caption2.monospaced())
                    .foregroundStyle(inspection.health.isUsable ? Color.secondary : Color.orange)
                    .lineLimit(1)
            }
            Spacer()
        }
        .padding(.horizontal, 10)
        .frame(minHeight: 66)
        .contentShape(Rectangle())
        .task(id: key.updatedAt) {
            inspection = model.privateKeyInspection(key)
        }
    }

    private var healthDescription: String {
        switch inspection.health {
        case .usable:
            "Ready"
        case .missing:
            "File is missing"
        case .unreadable:
            "File is not readable"
        case .unsafePermissions(let permissions):
            "Permissions \(String(permissions, radix: 8)) are too open"
        case .invalid(let detail):
            detail
        }
    }
}

private struct SSHPrivateKeyEditorView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var key: SSHPrivateKeyReference
    @State private var secret = ""
    @State private var rememberCredential: Bool
    @State private var saveInKeychain: Bool
    @State private var showFileImporter = false
    @State private var errorMessage: String?

    init(key: SSHPrivateKeyReference) {
        _key = State(initialValue: key)
        _rememberCredential = State(initialValue: key.secretID != nil)
        _saveInKeychain = State(initialValue: key.secretStorage == .keychain)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(key.name.isEmpty ? "Add SSH key" : "Edit SSH key")
                    .font(.title3.weight(.semibold))
                Spacer()
                Button("Cancel") { dismiss() }
                Button("Save") { save() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(key.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                              || key.filePath.isEmpty)
            }
            .padding(18)
            Divider()

            Form {
                TextField("Name", text: $key.name)
                HStack {
                    TextField("Private key file", text: $key.filePath)
                    Button("Choose…") { showFileImporter = true }
                }
                SecureField(
                    key.secretID == nil
                        ? "Passphrase (optional)"
                        : "Passphrase (leave blank to keep current)",
                    text: $secret
                )
                Toggle("Remember passphrase", isOn: $rememberCredential)
                if rememberCredential {
                    Toggle("Store in macOS Keychain", isOn: $saveInKeychain)
                }
                if let errorMessage {
                    Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                }
                Section {
                    Text("SunShell stores only this path, public fingerprint metadata and an opaque passphrase reference. The private key file is never copied or deleted.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)
            .padding(12)
        }
        .frame(width: 560, height: 430)
        .fileImporter(
            isPresented: $showFileImporter,
            allowedContentTypes: [.data],
            allowsMultipleSelection: false
        ) { result in
            if case .success(let urls) = result, let url = urls.first {
                key.filePath = url.path
                if key.name.isEmpty { key.name = url.lastPathComponent }
            }
        }
        .onChange(of: secret) { _, value in
            if !value.isEmpty { rememberCredential = true }
        }
    }

    private func save() {
        do {
            try model.saveSSHPrivateKey(
                key,
                secret: secret,
                rememberCredential: rememberCredential,
                saveInKeychain: saveInKeychain
            )
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

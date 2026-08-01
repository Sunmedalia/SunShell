import AppKit
import SwiftUI
import TaskShellCore
import UniformTypeIdentifiers

struct ManagementConsoleView: View {
    private struct RowClick {
        var id: UUID
        var uptime: TimeInterval
    }

    private static let connectionDragType = UTType(
        exportedAs: "dev.taskshell.connection",
        conformingTo: .data
    )
    @Environment(\.sunShellTheme) private var theme
    @Environment(AppModel.self) private var model
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var connectionQuery = ""
    @State private var workspaceQuery = ""
    @State private var keyQuery = ""
    @State private var selectedGroup: ConnectionGroupFilter = .all
    @State private var selectedTags: Set<String> = []
    @State private var workspaceMode: WorkspaceConsoleMode = .workspaces
    @State private var selection = ConsoleSelectionState()
    @State private var overviewWorkspaceID: UUID?
    @State private var workspaceIDToStop: UUID?
    @State private var prompt: ConsoleTextPrompt?
    @State private var keyEditorDraft: SSHPrivateKeyReference?
    @State private var showKeyImportOptions = false
    @State private var showKeyFileImporter = false
    @State private var showManualKeyImporter = false
    @State private var groupToDelete: ConnectionGroup?
    @State private var connectionIDsToDelete: Set<UUID> = []
    @State private var workspaceIDsToDelete: Set<UUID> = []
    @State private var templateToDelete: Workspace?
    @State private var keyToDelete: SSHPrivateKeyReference?
    @State private var keyInspections: [UUID: SSHPrivateKeyInspection] = [:]
    @State private var connectionDropTarget: ConnectionGroupFilter?
    @State private var connectionSelectionAnchorID: UUID?
    @State private var workspaceSelectionAnchorID: UUID?
    @State private var lastConnectionClick: RowClick?
    @State private var lastWorkspaceClick: RowClick?
    @State private var lastTemplateClick: RowClick?
    @State private var lastKeyClick: RowClick?
    @FocusState private var focusedSearch: ConsoleSection?

    var body: some View {
        HStack(spacing: 0) {
            navigation
                .frame(width: LayoutMetrics.consoleNavigationWidth)
            Rectangle()
                .fill(theme.separator(for: colorScheme))
                .frame(width: 1)
            page
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(theme.canvasBackground(for: colorScheme))
        .onChange(of: model.consoleCommandRequest) { _, request in
            guard let request else { return }
            model.consoleCommandRequest = nil
            switch request {
            case .focusSearch: focusCurrentSearch()
            case .createResource: createCurrentResource()
            }
        }
        .sheet(item: $prompt) { value in
            ConsoleTextPromptView(prompt: value) { submittedValue in
                var submitted = value
                submitted.value = submittedValue
                submit(submitted)
            }
        }
        .sheet(item: $keyEditorDraft) { draft in
            SSHPrivateKeyEditorView(key: draft)
                .environment(model)
        }
        .sheet(isPresented: $showManualKeyImporter) {
            SSHPrivateKeyManualImportView()
                .environment(model)
        }
        .fileImporter(
            isPresented: $showKeyFileImporter,
            allowedContentTypes: [.data],
            allowsMultipleSelection: false,
            onCompletion: handleKeyFileSelection
        )
        .confirmationDialog(
            "Add SSH key",
            isPresented: $showKeyImportOptions,
            titleVisibility: .visible
        ) {
            Button("Choose key file…") { showKeyFileImporter = true }
            Button("Enter key manually…") { showManualKeyImporter = true }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Reference an existing file or paste private key material into SunShell.")
        }
        .confirmationDialog(
            "Delete group?",
            isPresented: binding(for: $groupToDelete),
            titleVisibility: .visible
        ) {
            Button("Delete group", role: .destructive) { deletePendingGroup() }
            Button("Cancel", role: .cancel) { groupToDelete = nil }
        } message: {
            Text(groupDeletionMessage)
        }
        .confirmationDialog(
            connectionDeletionTitle,
            isPresented: Binding(
                get: { !connectionIDsToDelete.isEmpty },
                set: { if !$0 { connectionIDsToDelete = [] } }
            ),
            titleVisibility: .visible
        ) {
            Button("Delete", role: .destructive) { deletePendingConnections() }
            Button("Cancel", role: .cancel) { connectionIDsToDelete = [] }
        } message: {
            Text(connectionDeletionMessage)
        }
        .confirmationDialog(
            workspaceDeletionTitle,
            isPresented: Binding(
                get: { !workspaceIDsToDelete.isEmpty },
                set: { if !$0 { workspaceIDsToDelete = [] } }
            ),
            titleVisibility: .visible
        ) {
            Button("Delete", role: .destructive) { deletePendingWorkspaces() }
            Button("Cancel", role: .cancel) { workspaceIDsToDelete = [] }
        } message: {
            Text(workspaceDeletionMessage)
        }
        .confirmationDialog(
            "Stop workspace?",
            isPresented: Binding(
                get: { workspaceIDToStop != nil },
                set: { if !$0 { workspaceIDToStop = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("Stop workspace", role: .destructive) {
                guard let id = workspaceIDToStop else { return }
                workspaceIDToStop = nil
                Task { await model.stopWorkspace(id) }
            }
            Button("Cancel", role: .cancel) { workspaceIDToStop = nil }
        } message: {
            Text(workspaceStopMessage)
        }
        .confirmationDialog(
            "Delete template?",
            isPresented: binding(for: $templateToDelete),
            titleVisibility: .visible
        ) {
            Button("Delete", role: .destructive) {
                if let templateToDelete {
                    model.deleteTemplate(templateToDelete)
                    selection.templateID = ConsoleSelectionState.neighbor(
                        afterRemoving: [templateToDelete.id],
                        from: visibleTemplates.map(\.id)
                    )
                }
                self.templateToDelete = nil
            }
            Button("Cancel", role: .cancel) { templateToDelete = nil }
        } message: {
            Text("The template snapshot and its stopped port-forward definitions will be removed.")
        }
        .confirmationDialog(
            "Remove SSH key reference?",
            isPresented: binding(for: $keyToDelete),
            titleVisibility: .visible
        ) {
            Button("Remove reference", role: .destructive) {
                if let keyToDelete, model.deleteSSHPrivateKey(keyToDelete) {
                    selection.privateKeyID = ConsoleSelectionState.neighbor(
                        afterRemoving: [keyToDelete.id],
                        from: visibleKeys.map(\.id)
                    )
                }
                self.keyToDelete = nil
            }
            Button("Cancel", role: .cancel) { keyToDelete = nil }
        } message: {
            Text(keyRemovalMessage)
        }
        .task(id: privateKeyInspectionToken) {
            await refreshManagedKeyInspections()
        }
    }

    private var navigation: some View {
        VStack(spacing: 0) {
            HStack(spacing: SunShellSpacing.medium) {
                Image(systemName: "terminal.fill")
                    .font(.title3)
                    .foregroundStyle(theme.accent(for: colorScheme))
                VStack(alignment: .leading, spacing: 1) {
                    Text("SunShell")
                        .font(.headline)
                    Text("Management Console")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
            .padding(.horizontal, SunShellSpacing.large)
            .frame(height: LayoutMetrics.pageHeaderHeight)

            VStack(spacing: 3) {
                navigationButton(.overview, title: "Overview", symbol: "square.grid.2x2")
                navigationButton(.connections, title: "Connections", symbol: "network")
                navigationButton(.workspaces, title: "Workspaces", symbol: "rectangle.3.group")
                navigationButton(.sshKeys, title: "SSH Keys", symbol: "key.horizontal")
                navigationButton(.aiAgents, title: "AI & Agents", symbol: "sparkles")
            }
            .padding(.horizontal, 9)

            if model.selectedConsoleSection == .connections {
                connectionNavigation
                    .transition(.opacity)
            }

            Spacer()

            VStack(spacing: 8) {
                Divider()
                HStack {
                    Label("Local management", systemImage: "lock.shield")
                    Spacer()
                    SettingsLink {
                        Image(systemName: "gearshape")
                            .frame(width: LayoutMetrics.compactIconButtonSize,
                                   height: LayoutMetrics.compactIconButtonSize)
                    }
                    .buttonStyle(SunShellInteractiveButtonStyle(role: .icon))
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

    private var connectionNavigation: some View {
        VStack(alignment: .leading, spacing: 3) {
            Divider()
                .padding(.vertical, 7)
            HStack {
                Text("GROUPS")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(.secondary)
                Spacer()
                SunShellIconButton(
                    symbol: "plus",
                    help: "New group",
                    size: LayoutMetrics.compactIconButtonSize
                ) {
                    prompt = .createGroup()
                }
            }
            .padding(.horizontal, 17)
            .padding(.bottom, 2)

            groupNavigationButton(
                .all,
                title: String(localized: "All connections"),
                symbol: "tray.full"
            )
            groupNavigationButton(
                .favorites,
                title: String(localized: "Favorites"),
                symbol: "star"
            )
            groupNavigationButton(
                .ungrouped,
                title: String(localized: "Ungrouped"),
                symbol: "tray"
            )
                .onDrop(
                    of: [Self.connectionDragType],
                    isTargeted: connectionDropBinding(for: .ungrouped)
                ) { providers in
                    receiveConnectionDrop(providers, to: nil)
                }
                .help("Drag a connection here to move it. All Connections remains deduplicated.")

            ForEach(model.connectionGroups) { group in
                groupNavigationButton(.group(group.id), title: group.name, symbol: "folder")
                    .contextMenu {
                        Button("Rename") { prompt = .renameGroup(group) }
                        Button("Delete", role: .destructive) { groupToDelete = group }
                    }
                    .onDrop(
                        of: [Self.connectionDragType],
                        isTargeted: connectionDropBinding(for: .group(group.id))
                    ) { providers in
                        receiveConnectionDrop(providers, to: group.id)
                    }
                    .help("Drag a connection here to move it. All Connections remains deduplicated.")
            }
        }
        .padding(.horizontal, 9)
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
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 10)
            .frame(height: LayoutMetrics.navigationRowHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(SunShellInteractiveButtonStyle(
            role: .sidebar,
            selected: model.selectedConsoleSection == section
        ))
        .accessibilityValue(model.selectedConsoleSection == section ? "Selected" : "")
    }

    private func groupNavigationButton(
        _ filter: ConnectionGroupFilter,
        title: String,
        symbol: String
    ) -> some View {
        Button {
            selectedGroup = filter
            model.selectedConsoleSection = .connections
        } label: {
            HStack(spacing: 8) {
                Image(systemName: symbol)
                    .frame(width: 16)
                Text(title)
                    .lineLimit(1)
                Spacer()
                Text("\(connectionCount(for: filter))")
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 9)
            .frame(height: LayoutMetrics.standardControlHeight)
            .contentShape(Rectangle())
            .background(
                connectionDropTarget == filter
                    ? theme.accent(for: colorScheme).opacity(0.18)
                    : .clear,
                in: RoundedRectangle(cornerRadius: 6)
            )
            .overlay {
                if connectionDropTarget == filter {
                    RoundedRectangle(cornerRadius: 6)
                        .stroke(theme.accent(for: colorScheme), lineWidth: 1.5)
                }
            }
        }
        .buttonStyle(SunShellInteractiveButtonStyle(
            role: .sidebar,
            selected: selectedGroup == filter
        ))
        .accessibilityValue(selectedGroup == filter ? "Selected" : "")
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
        case .aiAgents:
            AIAgentConsoleView()
        }
    }

    private var overviewPage: some View {
        HStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: SunShellSpacing.xLarge) {
                    ConsolePageHeader(
                        title: "Overview",
                        subtitle: "Background activity, items that need attention, and recent resources."
                    ) {
                        SunShellIconMenu(
                            symbol: "plus",
                            help: "Create",
                            prominent: true
                        ) {
                            Button("New workspace", systemImage: "rectangle.3.group.badge.plus") {
                                prompt = .createWorkspace()
                            }
                            Button("New connection", systemImage: "network.badge.shield.half.filled") {
                                model.beginNewHost()
                            }
                            Button("Import ~/.ssh/config", systemImage: "square.and.arrow.down") {
                                model.prepareSSHConfigImport()
                            }
                        }
                    }

                    activityBand
                        .frame(maxWidth: .infinity)

                    if !attentionItems.isEmpty {
                        ConsoleSectionBox(title: "Needs attention", symbol: "exclamationmark.triangle") {
                            VStack(spacing: 0) {
                                ForEach(attentionItems) { item in
                                    Button {
                                        item.action()
                                    } label: {
                                        ConsoleAttentionRow(item: item)
                                    }
                                    .buttonStyle(SunShellInteractiveButtonStyle(role: .row))
                                    if item.id != attentionItems.last?.id { Divider() }
                                }
                            }
                        }
                    }

                    resourceMetrics
                        .frame(maxWidth: .infinity)

                    overviewResourceSections
                        .frame(maxWidth: .infinity)
                }
                .frame(maxWidth: .infinity, alignment: .topLeading)
                .padding(SunShellSpacing.page)
            }
            .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)

            if let workspace = overviewWorkspace {
                Rectangle()
                    .fill(theme.separator(for: colorScheme))
                    .frame(width: 1)
                ConsoleSlideInspector(onClose: {
                    overviewWorkspaceID = nil
                }) {
                    WorkspaceDetailView(
                        workspace: workspace,
                        activity: model.workspaceActivity(workspace),
                        onOpen: { model.openWorkspace(workspace.id) },
                        onStop: model.workspaceActivity(workspace).isActive
                            ? { workspaceIDToStop = workspace.id } : nil,
                        onRename: { prompt = .renameWorkspace(workspace) },
                        onDuplicate: { _ = model.duplicateWorkspace(workspace) },
                        onSaveTemplate: { prompt = .saveTemplate(workspace) },
                        onDelete: { workspaceIDsToDelete = [workspace.id] }
                    )
                }
                .frame(width: LayoutMetrics.consoleInspectorWidth)
                .layoutPriority(1)
                .transition(inspectorTransition)
            }
        }
        .animation(inspectorAnimation, value: overviewWorkspaceID != nil)
    }

    private var activityBand: some View {
        let totals = model.consoleActivityTotals
        let active = activeWorkspaces
        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("Background activity", systemImage: "waveform.path.ecg")
                    .font(.headline)
                Spacer()
                if totals.workspaces == 0 {
                    Label("No active sessions", systemImage: "checkmark.circle")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    Text("\(totals.workspaces) workspaces active")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: SunShellSpacing.large) {
                    activityMetrics
                    Spacer(minLength: 0)
                }
                LazyVGrid(
                    columns: [GridItem(.adaptive(minimum: 112), alignment: .leading)],
                    alignment: .leading,
                    spacing: SunShellSpacing.regular
                ) {
                    activityMetrics
                }
            }
            if active.isEmpty {
                Text("Opening a workspace or connecting creates activity here. Returning to the console keeps it running.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                Divider()
                ForEach(active.prefix(4), id: \.workspace.id) { value in
                    WorkspaceActivityRow(workspace: value.workspace, activity: value.activity)
                        .padding(.horizontal, 5)
                        .sunShellInteractiveRow(selected: overviewWorkspaceID == value.workspace.id)
                        .contentShape(Rectangle())
                        .onTapGesture(count: 2) {
                            model.openWorkspace(value.workspace.id)
                        }
                        .onTapGesture {
                            overviewWorkspaceID = value.workspace.id
                        }
                        .contextMenu {
                            Button("Open") { model.openWorkspace(value.workspace.id) }
                            if value.activity.isActive {
                                Button("Stop workspace", role: .destructive) {
                                    workspaceIDToStop = value.workspace.id
                                }
                            }
                        }
                }
            }
        }
        .padding(SunShellSpacing.large)
        .sunShellSurface(.panel, radius: LayoutMetrics.cardCornerRadius)
    }

    @ViewBuilder private var activityMetrics: some View {
        let totals = model.consoleActivityTotals
        activityMetric(totals.terminals, title: "Terminals", symbol: "terminal")
        activityMetric(totals.ssh, title: "SSH", symbol: "network")
        activityMetric(totals.agents, title: "Agents", symbol: "sparkles")
        activityMetric(totals.forwards, title: "Forwards", symbol: "arrow.left.arrow.right")
        activityMetric(totals.recordings, title: "Recording", symbol: "record.circle")
    }

    private func activityMetric(_ value: Int, title: LocalizedStringKey, symbol: String) -> some View {
        HStack(spacing: SunShellSpacing.small) {
            Image(systemName: symbol)
                .foregroundStyle(value > 0 ? theme.accent(for: colorScheme) : .secondary)
            Text("\(value)")
                .font(.callout.weight(.semibold).monospacedDigit())
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var resourceMetrics: some View {
        LazyVGrid(
            columns: [GridItem(.adaptive(minimum: 132), spacing: SunShellSpacing.small)],
            spacing: SunShellSpacing.small
        ) {
            compactMetric("Workspaces", value: model.regularWorkspaces.count, section: .workspaces)
            compactMetric(
                "Connections",
                value: model.deduplicatedConnections.count,
                section: .connections
            )
            compactMetric("Groups", value: model.connectionGroups.count, section: .connections)
            compactMetric("SSH Keys", value: model.archive.sshPrivateKeys.count, section: .sshKeys)
        }
    }

    private func compactMetric(
        _ title: LocalizedStringKey,
        value: Int,
        section: ConsoleSection
    ) -> some View {
        Button {
            model.selectedConsoleSection = section
        } label: {
            HStack(spacing: 6) {
                Text("\(value)")
                    .font(.callout.weight(.semibold).monospacedDigit())
                Text(title)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 10)
            .frame(height: LayoutMetrics.standardControlHeight)
            .frame(maxWidth: .infinity, alignment: .leading)
            .sunShellSurface(.field, radius: LayoutMetrics.cornerRadius)
        }
        .buttonStyle(SunShellInteractiveButtonStyle(role: .card))
    }

    private var recentWorkspaceSection: some View {
        ConsoleSectionBox(title: "Recent workspaces", symbol: "clock") {
            if recentWorkspaces.isEmpty {
                ConsoleEmptyRow(text: "No workspaces yet")
            } else {
                VStack(spacing: 0) {
                    ForEach(recentWorkspaces) { workspace in
                        WorkspaceResourceRow(
                            workspace: workspace,
                            activity: model.workspaceActivity(workspace),
                            compact: true
                        )
                        .padding(.horizontal, 6)
                        .sunShellInteractiveRow(selected: overviewWorkspaceID == workspace.id)
                        .contentShape(Rectangle())
                        .onTapGesture(count: 2) {
                            model.openWorkspace(workspace.id)
                        }
                        .onTapGesture {
                            overviewWorkspaceID = workspace.id
                        }
                        .contextMenu {
                            Button("Open") { model.openWorkspace(workspace.id) }
                            if model.workspaceActivity(workspace).isActive {
                                Button("Stop workspace", role: .destructive) {
                                    workspaceIDToStop = workspace.id
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    private var overviewResourceSections: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .top, spacing: SunShellSpacing.large) {
                recentWorkspaceSection
                    .frame(minWidth: 400, maxWidth: .infinity, alignment: .top)
                favoriteConnectionSection
                    .frame(minWidth: 300, maxWidth: .infinity, alignment: .top)
            }
            VStack(alignment: .leading, spacing: SunShellSpacing.large) {
                recentWorkspaceSection
                    .frame(maxWidth: .infinity, alignment: .top)
                favoriteConnectionSection
                    .frame(maxWidth: .infinity, alignment: .top)
            }
        }
    }

    // Follows the console-wide activation contract: a single click only
    // inspects (selects into the Connections page); double-click connects.
    private var favoriteConnectionSection: some View {
        ConsoleSectionBox(title: "Favorite connections", symbol: "star") {
            if favoriteConnections.isEmpty {
                ConsoleEmptyRow(text: "Favorite connections appear here")
            } else {
                VStack(spacing: 0) {
                    ForEach(favoriteConnections) { host in
                        ConnectionResourceRow(host: host, compact: true)
                            .sunShellInteractiveRow(selected: selection.connectionIDs.contains(host.id))
                            .contentShape(Rectangle())
                            .onTapGesture(count: 2) {
                                model.connectFromConsole(host)
                            }
                            .onTapGesture {
                                model.selectedConsoleSection = .connections
                                selection.connectionIDs = [host.id]
                            }
                            .contextMenu { connectionContextMenu(host) }
                    }
                }
            }
        }
    }

    private var connectionsPage: some View {
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                ConsolePageHeader(
                    title: "Connections",
                    subtitle: "Select to inspect. Double-click or press Return to connect."
                ) {
                    SunShellIconButton(
                        symbol: "plus",
                        help: "New connection",
                        prominent: true
                    ) {
                        model.beginNewHost()
                    }
                    SunShellIconMenu(symbol: "ellipsis", help: "More connection actions") {
                        Button("New group", systemImage: "folder.badge.plus") {
                            prompt = .createGroup()
                        }
                        Button("Import ~/.ssh/config", systemImage: "square.and.arrow.down") {
                            model.prepareSSHConfigImport()
                        }
                    }
                }
                .padding(.horizontal, SunShellSpacing.page)

                Divider()

                VStack(spacing: 0) {
                    connectionFilterBar
                    if !selectedTags.isEmpty { selectedTagBar }
                    if selection.connectionIDs.count > 1 { connectionBulkBar }
                    connectionList
                }
                .frame(maxHeight: .infinity, alignment: .top)
            }
            .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)

            if hasConnectionInspector {
                Rectangle()
                    .fill(theme.separator(for: colorScheme))
                    .frame(width: 1)
                ConsoleSlideInspector(onClose: closeConnectionInspector) {
                    connectionDetails
                }
                .frame(width: LayoutMetrics.consoleInspectorWidth)
                .layoutPriority(1)
                .transition(inspectorTransition)
            }
        }
        .animation(inspectorAnimation, value: hasConnectionInspector)
        .onChange(of: visibleConnections.map(\.id)) { _, visibleIDs in
            selection.reconcileConnections(visibleIDs: visibleIDs)
        }
    }

    private var connectionFilterBar: some View {
        ViewThatFits(in: .horizontal) {
            connectionFilterControls(compact: false)
            connectionFilterControls(compact: true)
        }
        .padding(.horizontal, SunShellSpacing.large)
        .frame(height: LayoutMetrics.filterBarHeight)
        .background(theme.sidebarBackground(for: colorScheme))
        .overlay(alignment: .bottom) { Divider() }
    }

    private func connectionFilterControls(compact: Bool) -> some View {
        HStack(spacing: SunShellSpacing.medium) {
            ConsoleSearchField(
                placeholder: "Search connections",
                text: $connectionQuery,
                isFocused: $focusedSearch,
                focusValue: .connections
            )
            .frame(maxWidth: compact ? .infinity : 360)

            connectionTagMenu(compact: compact)
            Spacer()
            if !compact {
                Text("\(visibleConnections.count) connections")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func connectionTagMenu(compact: Bool) -> some View {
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
            if compact {
                Image(systemName: selectedTags.isEmpty ? "tag" : "tag.fill")
                    .frame(width: LayoutMetrics.iconButtonSize,
                           height: LayoutMetrics.iconButtonSize)
            } else {
                Label(
                    selectedTags.isEmpty ? "Tags" : "\(selectedTags.count) tags",
                    systemImage: "tag"
                )
            }
        }
        .menuStyle(.borderlessButton)
        .buttonStyle(SunShellInteractiveButtonStyle(
            role: compact ? .icon : .control,
            selected: !selectedTags.isEmpty
        ))
        .menuIndicator(.hidden)
        .help("Filter by tag")
        .accessibilityLabel("Filter by tag")
    }

    private var selectedTagBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(selectedTags.sorted(), id: \.self) { tag in
                    Button {
                        selectedTags.remove(tag)
                    } label: {
                        Label(tag, systemImage: "xmark")
                            .font(.caption)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
                Button("Clear all") { selectedTags = [] }
                    .font(.caption)
                    .padding(.horizontal, 7)
                    .frame(height: 24)
                    .buttonStyle(SunShellInteractiveButtonStyle(role: .control))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 14)
        }
        .frame(height: 36)
        .background(theme.sidebarBackground(for: colorScheme))
        .overlay(alignment: .bottom) { Divider() }
    }

    private var connectionBulkBar: some View {
        ConsoleBulkBar(count: selection.connectionIDs.count, resourceName: "connections") {
            Menu("Move to group") {
                Button("Ungrouped") { model.moveHosts(selection.connectionIDs, to: nil) }
                ForEach(model.connectionGroups) { group in
                    Button(group.name) { model.moveHosts(selection.connectionIDs, to: group.id) }
                }
            }
            Button("Favorite") {
                model.setHostsFavorite(selection.connectionIDs, isFavorite: true)
            }
            Button("Unfavorite") {
                model.setHostsFavorite(selection.connectionIDs, isFavorite: false)
            }
            Button("Delete", role: .destructive) {
                connectionIDsToDelete = selection.connectionIDs
            }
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
            List(selection: $selection.connectionIDs) {
                // One immediate tap handler owns mouse selection and double-click
                // activation. Separate single/double recognizers make AppKit wait
                // for or discard the first click on selectable List rows.
                ForEach(visibleConnections) { host in
                    ConnectionResourceRow(host: host)
                        .sunShellInteractiveRow(selected: selection.connectionIDs.contains(host.id))
                        .tag(host.id)
                        .contentShape(Rectangle())
                        .highPriorityGesture(
                            TapGesture().onEnded { handleConnectionClick(host) }
                        )
                        .onDrag { connectionDragProvider(for: host) }
                        .contextMenu { connectionContextMenu(host) }
                }
            }
            .listStyle(.inset)
            .scrollContentBackground(.hidden)
            .environment(\.defaultMinListRowHeight, 58)
            // Scoped to list focus: text fields never see these as shortcuts.
            .onKeyPress(.return) { activateSelection(); return .handled }
            .onDeleteCommand { deleteSelection() }
        }
    }

    @ViewBuilder private var connectionDetails: some View {
        if selection.connectionIDs.count > 1 {
            MultiSelectionDetail(
                title: "\(selection.connectionIDs.count) connections selected",
                message: "Move, favorite, or delete the selected connections together.",
                symbol: "checkmark.circle"
            )
        } else if let host = selectedConnection {
            ConnectionDetailView(
                host: host,
                onConnect: { model.connectFromConsole(host) },
                onEdit: { model.beginEditHost(host) },
                onDuplicate: { duplicate(host) },
                onDelete: { connectionIDsToDelete = [host.id] }
            )
        } else {
            ConsoleDetailPlaceholder(
                symbol: "network",
                title: "Select a connection",
                message: "View authentication, routing, tags, and connection diagnostics."
            )
        }
    }

    @ViewBuilder private func connectionContextMenu(_ host: HostProfile) -> some View {
        Button("Connect in New Workspace") { model.connectFromConsole(host) }
        if !model.regularWorkspacesByRecency.isEmpty {
            Menu("Connect in Workspace") {
                ForEach(model.regularWorkspacesByRecency.prefix(12)) { workspace in
                    Button(workspace.name) {
                        model.connectFromConsole(host, into: .workspace(workspace.id))
                    }
                }
            }
        }
        Button("Test connection") { model.testConnection(host) }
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
        Button("Duplicate") { duplicate(host) }
        Divider()
        Button("Delete", role: .destructive) { connectionIDsToDelete = [host.id] }
    }

    private var workspacesPage: some View {
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                ConsolePageHeader(
                    title: "Workspaces",
                    subtitle: workspaceMode == .workspaces
                        ? "Select to inspect. Opening is the only action that starts saved terminals."
                        : "Create reusable layouts without starting their terminals."
                ) {
                    if workspaceMode == .workspaces {
                        SunShellIconButton(
                            symbol: "plus",
                            help: "New workspace",
                            prominent: true
                        ) {
                            prompt = .createWorkspace()
                        }
                    } else {
                        SunShellIconButton(
                            symbol: "plus",
                            help: "Create workspace from selected template",
                            prominent: true
                        ) {
                            if let template = selectedTemplate {
                                createWorkspace(from: template, open: false)
                            }
                        }
                        .disabled(selectedTemplate == nil)
                    }
                }
                .padding(.horizontal, SunShellSpacing.page)

                Divider()

                VStack(spacing: 0) {
                    workspaceFilterBar
                    if workspaceMode == .workspaces, selection.workspaceIDs.count > 1 {
                        workspaceBulkBar
                    }
                    workspaceList
                }
                .frame(maxHeight: .infinity, alignment: .top)
            }
            .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)

            if hasWorkspaceInspector {
                Rectangle()
                    .fill(theme.separator(for: colorScheme))
                    .frame(width: 1)
                ConsoleSlideInspector(onClose: closeWorkspaceInspector) {
                    workspaceDetails
                }
                .frame(width: LayoutMetrics.consoleInspectorWidth)
                .layoutPriority(1)
                .transition(inspectorTransition)
            }
        }
        .animation(inspectorAnimation, value: hasWorkspaceInspector)
        .onChange(of: visibleWorkspaces.map(\.id)) { _, visibleIDs in
            selection.reconcileWorkspaces(visibleIDs: visibleIDs)
        }
        .onChange(of: visibleTemplates.map(\.id)) { _, visibleIDs in
            selection.reconcileTemplates(visibleIDs: visibleIDs)
        }
    }

    private var workspaceFilterBar: some View {
        ViewThatFits(in: .horizontal) {
            workspaceFilterControls(compact: false)
            workspaceFilterControls(compact: true)
        }
        .padding(.horizontal, SunShellSpacing.large)
        .frame(height: LayoutMetrics.filterBarHeight)
        .background(theme.sidebarBackground(for: colorScheme))
        .overlay(alignment: .bottom) { Divider() }
    }

    private func workspaceFilterControls(compact: Bool) -> some View {
        HStack(spacing: SunShellSpacing.medium) {
            Picker("Workspace type", selection: $workspaceMode) {
                Text("Workspaces").tag(WorkspaceConsoleMode.workspaces)
                Text("Templates").tag(WorkspaceConsoleMode.templates)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: compact ? 148 : 220)

            ConsoleSearchField(
                placeholder: workspaceMode == .workspaces
                    ? "Search workspaces" : "Search templates",
                text: $workspaceQuery,
                isFocused: $focusedSearch,
                focusValue: .workspaces
            )
            .frame(maxWidth: compact ? .infinity : 360)

            Spacer()
            if !compact {
                Text(workspaceMode == .workspaces
                     ? "\(visibleWorkspaces.count) workspaces"
                     : "\(visibleTemplates.count) templates")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var workspaceBulkBar: some View {
        ConsoleBulkBar(count: selection.workspaceIDs.count, resourceName: "workspaces") {
            Button("Delete", role: .destructive) {
                workspaceIDsToDelete = selection.workspaceIDs
            }
        }
    }

    @ViewBuilder private var workspaceList: some View {
        if workspaceMode == .workspaces {
            if visibleWorkspaces.isEmpty {
                ContentUnavailableView {
                    Label("No workspaces", systemImage: "rectangle.3.group")
                } description: {
                    Text("Create a blank workspace or switch to Templates.")
                } actions: {
                    Button("New workspace") { prompt = .createWorkspace() }
                        .buttonStyle(.borderedProminent)
                }
            } else {
                List(selection: $selection.workspaceIDs) {
                    ForEach(visibleWorkspaces) { workspace in
                        WorkspaceResourceRow(
                            workspace: workspace,
                            activity: model.workspaceActivity(workspace)
                        )
                        .sunShellInteractiveRow(selected: selection.workspaceIDs.contains(workspace.id))
                        .tag(workspace.id)
                        .contentShape(Rectangle())
                        .highPriorityGesture(
                            TapGesture().onEnded { handleWorkspaceClick(workspace) }
                        )
                        .contextMenu { workspaceContextMenu(workspace) }
                    }
                }
                .listStyle(.inset)
                .scrollContentBackground(.hidden)
                .environment(\.defaultMinListRowHeight, 60)
                .onKeyPress(.return) { activateSelection(); return .handled }
                .onDeleteCommand { deleteSelection() }
            }
        } else if visibleTemplates.isEmpty {
            ContentUnavailableView {
                Label("No templates", systemImage: "square.on.square")
            } description: {
                Text("Save a workspace as a template to reuse its complete layout.")
            }
        } else {
            List(selection: $selection.templateID) {
                ForEach(visibleTemplates) { template in
                    WorkspaceResourceRow(
                        workspace: template,
                        activity: model.workspaceActivity(template)
                    )
                    .sunShellInteractiveRow(selected: selection.templateID == template.id)
                    .tag(template.id)
                    .contentShape(Rectangle())
                    .highPriorityGesture(
                        TapGesture().onEnded { handleTemplateClick(template) }
                    )
                    .contextMenu { templateContextMenu(template) }
                }
            }
            .listStyle(.inset)
            .scrollContentBackground(.hidden)
            .environment(\.defaultMinListRowHeight, 60)
            .onKeyPress(.return) { activateSelection(); return .handled }
            .onDeleteCommand { deleteSelection() }
        }
    }

    @ViewBuilder private var workspaceDetails: some View {
        if workspaceMode == .workspaces {
            if selection.workspaceIDs.count > 1 {
                MultiSelectionDetail(
                    title: "\(selection.workspaceIDs.count) workspaces selected",
                    message: "Deleting a running workspace stops its terminals, Agents, recordings, and bound forwards.",
                    symbol: "checkmark.circle"
                )
            } else if let workspace = selectedWorkspace {
                WorkspaceDetailView(
                    workspace: workspace,
                    activity: model.workspaceActivity(workspace),
                    onOpen: { model.openWorkspace(workspace.id) },
                    onStop: model.workspaceActivity(workspace).isActive
                        ? { workspaceIDToStop = workspace.id } : nil,
                    onRename: { prompt = .renameWorkspace(workspace) },
                    onDuplicate: { duplicate(workspace) },
                    onSaveTemplate: { prompt = .saveTemplate(workspace) },
                    onDelete: { workspaceIDsToDelete = [workspace.id] }
                )
            } else {
                ConsoleDetailPlaceholder(
                    symbol: "rectangle.3.group",
                    title: "Select a workspace",
                    message: "Review its layout and background activity before opening it."
                )
            }
        } else if let template = selectedTemplate {
            TemplateDetailView(
                template: template,
                onCreate: { createWorkspace(from: template, open: false) },
                onCreateAndOpen: { createWorkspace(from: template, open: true) },
                onRename: { prompt = .renameTemplate(template) },
                onDuplicate: { duplicateTemplate(template) },
                onDelete: { templateToDelete = template }
            )
        } else {
            ConsoleDetailPlaceholder(
                symbol: "square.on.square",
                title: "Select a template",
                message: "Review the saved layout or create a disconnected workspace from it."
            )
        }
    }

    @ViewBuilder private func workspaceContextMenu(_ workspace: Workspace) -> some View {
        Button("Open") { model.openWorkspace(workspace.id) }
        Button("Rename") { prompt = .renameWorkspace(workspace) }
        Button("Duplicate") { duplicate(workspace) }
        Button("Save as template") { prompt = .saveTemplate(workspace) }
        Divider()
        Button("Delete", role: .destructive) { workspaceIDsToDelete = [workspace.id] }
    }

    @ViewBuilder private func templateContextMenu(_ template: Workspace) -> some View {
        Button("Create workspace") { createWorkspace(from: template, open: false) }
        Button("Create and open") { createWorkspace(from: template, open: true) }
        Button("Rename") { prompt = .renameTemplate(template) }
        Button("Duplicate") { duplicateTemplate(template) }
        Divider()
        Button("Delete", role: .destructive) { templateToDelete = template }
    }

    private var sshKeysPage: some View {
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                ConsolePageHeader(
                    title: "SSH Keys",
                    subtitle: "Reference an existing key file or paste a key into SunShell-managed storage."
                ) {
                    SunShellIconButton(
                        symbol: "plus",
                        help: "Add SSH key",
                        prominent: true
                    ) {
                        showKeyImportOptions = true
                    }
                }
                .padding(.horizontal, SunShellSpacing.page)

                Divider()

                VStack(spacing: 0) {
                    HStack {
                        ConsoleSearchField(
                            placeholder: "Search SSH keys",
                            text: $keyQuery,
                            isFocused: $focusedSearch,
                            focusValue: .sshKeys
                        )
                        .frame(maxWidth: 420)
                        Spacer()
                        Text("\(visibleKeys.count) keys")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 14)
                    .frame(height: LayoutMetrics.filterBarHeight)
                    .background(theme.sidebarBackground(for: colorScheme))
                    .overlay(alignment: .bottom) { Divider() }

                    keyList
                }
                .frame(maxHeight: .infinity, alignment: .top)
            }
            .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)

            if hasSSHKeyInspector {
                Rectangle()
                    .fill(theme.separator(for: colorScheme))
                    .frame(width: 1)

                ConsoleSlideInspector(onClose: closeSSHKeyInspector) {
                    keyDetails
                }
                .frame(width: LayoutMetrics.consoleInspectorWidth)
                .layoutPriority(1)
                .transition(inspectorTransition)
            }
        }
        .animation(inspectorAnimation, value: hasSSHKeyInspector)
        .onChange(of: visibleKeys.map(\.id)) { _, visibleIDs in
            selection.reconcilePrivateKeys(visibleIDs: visibleIDs)
        }
    }

    @ViewBuilder private var keyList: some View {
        if visibleKeys.isEmpty {
            ContentUnavailableView {
                Label("No SSH keys", systemImage: "key.horizontal")
            } description: {
                Text("Choose an existing private key file or enter one manually.")
            } actions: {
                Button("Add key") { showKeyImportOptions = true }
                    .buttonStyle(.borderedProminent)
            }
        } else {
            List(selection: $selection.privateKeyID) {
                ForEach(visibleKeys) { key in
                    SSHPrivateKeyResourceRow(
                        key: key,
                        inspection: keyInspections[key.id]
                    )
                    .sunShellInteractiveRow(selected: selection.privateKeyID == key.id)
                    .tag(key.id)
                    .contentShape(Rectangle())
                    .highPriorityGesture(
                        TapGesture().onEnded { handleKeyClick(key) }
                    )
                    .contextMenu {
                        Button("Edit") { keyEditorDraft = key }
                        Button("Refresh status") { refreshKey(key, force: true) }
                        Button("Reveal in Finder") { revealKey(key) }
                        Divider()
                        Button("Remove", role: .destructive) { requestKeyRemoval(key) }
                    }
                }
            }
            .listStyle(.inset)
            .scrollContentBackground(.hidden)
            .environment(\.defaultMinListRowHeight, 68)
            .onKeyPress(.return) { activateSelection(); return .handled }
            .onDeleteCommand { deleteSelection() }
        }
    }

    @ViewBuilder private var keyDetails: some View {
        if let key = selectedKey {
            SSHPrivateKeyDetailView(
                key: key,
                inspection: keyInspections[key.id],
                references: model.privateKeyReferences(key.id),
                onEdit: { keyEditorDraft = key },
                onRefresh: { refreshKey(key, force: true) },
                onReveal: { revealKey(key) },
                onCopyFingerprint: { copyFingerprint(key) },
                onSelectConnection: { host in
                    selectedGroup = .all
                    selection.connectionIDs = [host.id]
                    model.selectedConsoleSection = .connections
                },
                onDelete: { requestKeyRemoval(key) }
            )
        } else {
            ConsoleDetailPlaceholder(
                symbol: "key.horizontal",
                title: "Select an SSH key",
                message: "Review its fingerprint, file health, credential storage, and references."
            )
        }
    }

    private var selectedConnection: HostProfile? {
        guard selection.connectionIDs.count == 1,
              let id = selection.connectionIDs.first else { return nil }
        return model.archive.hosts.first(where: { $0.id == id })
    }

    private var hasConnectionInspector: Bool {
        !selection.connectionIDs.isEmpty
    }

    private var hasWorkspaceInspector: Bool {
        if workspaceMode == .workspaces {
            return !selection.workspaceIDs.isEmpty
        }
        return selection.templateID != nil
    }

    private var hasSSHKeyInspector: Bool {
        selection.privateKeyID != nil
    }

    private var inspectorTransition: AnyTransition {
        guard !reduceMotion else { return .identity }
        return .move(edge: .trailing).combined(with: .opacity)
    }

    private var inspectorAnimation: Animation? {
        reduceMotion ? nil : .easeOut(duration: 0.18)
    }

    private func closeConnectionInspector() {
        selection.connectionIDs = []
    }

    private func closeWorkspaceInspector() {
        if workspaceMode == .workspaces {
            selection.workspaceIDs = []
        } else {
            selection.templateID = nil
        }
    }

    private func closeSSHKeyInspector() {
        selection.privateKeyID = nil
    }

    private var selectedWorkspace: Workspace? {
        guard selection.workspaceIDs.count == 1,
              let id = selection.workspaceIDs.first else { return nil }
        return model.regularWorkspaces.first(where: { $0.id == id })
    }

    private var selectedTemplate: Workspace? {
        guard let id = selection.templateID else { return nil }
        return model.workspaceTemplates.first(where: { $0.id == id })
    }

    private var selectedKey: SSHPrivateKeyReference? {
        guard let id = selection.privateKeyID else { return nil }
        return model.sshPrivateKeys.first(where: { $0.id == id })
    }

    private var visibleConnections: [HostProfile] {
        model.filteredConnections(query: connectionQuery, group: selectedGroup, tags: selectedTags)
    }

    private var visibleWorkspaces: [Workspace] {
        filterWorkspaces(model.regularWorkspacesByRecency)
    }

    private var visibleTemplates: [Workspace] {
        filterWorkspaces(model.workspaceTemplates)
    }

    private func filterWorkspaces(_ values: [Workspace]) -> [Workspace] {
        let trimmed = workspaceQuery.trimmingCharacters(in: .whitespacesAndNewlines)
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
        Array(model.regularWorkspacesByRecency.prefix(5))
    }

    private var overviewWorkspace: Workspace? {
        guard let overviewWorkspaceID else { return nil }
        return model.regularWorkspaces.first(where: { $0.id == overviewWorkspaceID })
    }

    private var favoriteConnections: [HostProfile] {
        Array(model.archive.hosts.filter(\.isFavorite).sorted {
            $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }.prefix(5))
    }

    private var activeWorkspaces: [(workspace: Workspace, activity: WorkspaceActivitySummary)] {
        model.regularWorkspaces.compactMap { workspace in
            let activity = model.workspaceActivity(workspace)
            return activity.isActive ? (workspace, activity) : nil
        }.sorted { $0.workspace.updatedAt > $1.workspace.updatedAt }
    }

    private var attentionItems: [ConsoleAttentionItem] {
        var values = model.regularWorkspaces.flatMap { workspace -> [ConsoleAttentionItem] in
            let activity = model.workspaceActivity(workspace)
            return activity.failureMessages.prefix(2).map { message in
                ConsoleAttentionItem(
                    id: "workspace-\(workspace.id)-\(message)",
                    title: workspace.name,
                    detail: message,
                    symbol: "rectangle.3.group",
                    action: { model.openWorkspace(workspace.id) }
                )
            }
        }
        values.append(contentsOf: model.sshPrivateKeys.compactMap { key in
            guard let inspection = keyInspections[key.id], !inspection.health.isUsable else {
                return nil
            }
            return ConsoleAttentionItem(
                id: "key-\(key.id)",
                title: key.name,
                detail: inspection.health.consoleDescription,
                symbol: "key.horizontal",
                action: {
                    selection.privateKeyID = key.id
                    model.selectedConsoleSection = .sshKeys
                }
            )
        })
        return values
    }

    private var privateKeyInspectionToken: String {
        model.sshPrivateKeys.map {
            "\($0.id.uuidString)-\($0.updatedAt.timeIntervalSinceReferenceDate)"
        }.joined(separator: "|")
    }

    private func count(for section: ConsoleSection) -> Int? {
        switch section {
        case .overview:
            nil
        case .connections:
            model.deduplicatedConnections.count
        case .workspaces:
            model.regularWorkspaces.count
        case .sshKeys:
            model.archive.sshPrivateKeys.count
        case .aiAgents:
            nil
        }
    }

    private func connectionCount(for filter: ConnectionGroupFilter) -> Int {
        switch filter {
        case .all:
            model.deduplicatedConnections.count
        case .favorites:
            model.archive.hosts.count(where: \.isFavorite)
        case .ungrouped:
            model.archive.hosts.count { $0.groupID == nil }
        case .group(let id):
            model.archive.hosts.count { $0.groupID == id }
        }
    }

    private func moveDroppedConnections(_ values: [String], to groupID: UUID?) -> Bool {
        var moveIDs: Set<UUID> = []
        for value in values {
            if let payload = ConnectionDragPayload.decode(value) {
                moveIDs.formUnion(payload.hostIDs)
            } else if let id = UUID(uuidString: value) {
                moveIDs.insert(id)
            }
        }
        guard !moveIDs.isEmpty else { return false }
        model.moveHosts(moveIDs, to: groupID)
        selection.connectionIDs = moveIDs
        let destination = groupID.flatMap { id in
            model.archive.connectionGroups.first(where: { $0.id == id })?.name
        } ?? String(localized: "Ungrouped")
        model.showNotice(
            String(localized: "Moved \(moveIDs.count) connections to \(destination)."),
            level: .success
        )
        return true
    }

    private func connectionDropBinding(
        for filter: ConnectionGroupFilter
    ) -> Binding<Bool> {
        Binding(
            get: { connectionDropTarget == filter },
            set: { isTargeted in
                if isTargeted {
                    connectionDropTarget = filter
                } else if connectionDropTarget == filter {
                    connectionDropTarget = nil
                }
            }
        )
    }

    private func receiveConnectionDrop(
        _ providers: [NSItemProvider],
        to groupID: UUID?
    ) -> Bool {
        let compatible = providers.filter {
            $0.hasItemConformingToTypeIdentifier(
                Self.connectionDragType.identifier
            )
        }
        guard !compatible.isEmpty else { return false }
        for provider in compatible {
            provider.loadDataRepresentation(
                forTypeIdentifier: Self.connectionDragType.identifier
            ) { data, _ in
                guard let data,
                      let value = String(data: data, encoding: .utf8) else { return }
                Task { @MainActor in
                    _ = moveDroppedConnections([value], to: groupID)
                    connectionDropTarget = nil
                }
            }
        }
        return true
    }

    private func connectionDragValue(for host: HostProfile) -> String {
        let ids = selection.connectionIDs.contains(host.id)
            ? selection.connectionIDs
            : Set([host.id])
        return ConnectionDragPayload(hostIDs: ids, source: selectedGroup).encoded()
            ?? host.id.uuidString
    }

    /// SwiftUI-native drag source carrying the same custom-UTI payload the
    /// group drop targets accept. Replaces the AppKit grab-handle pair.
    private func connectionDragProvider(for host: HostProfile) -> NSItemProvider {
        let payload = Data(connectionDragValue(for: host).utf8)
        let provider = NSItemProvider()
        provider.registerDataRepresentation(
            forTypeIdentifier: Self.connectionDragType.identifier,
            visibility: .all
        ) { completion in
            completion(payload, nil)
            return nil
        }
        return provider
    }

    private func handleConnectionClick(_ host: HostProfile) {
        let modifiers = NSEvent.modifierFlags
        let result = ConsoleSelectionState.selectionAfterClick(
            host.id,
            orderedIDs: visibleConnections.map(\.id),
            currentIDs: selection.connectionIDs,
            anchorID: connectionSelectionAnchorID,
            togglesSelection: modifiers.contains(.command),
            extendsRange: modifiers.contains(.shift)
        )
        selection.connectionIDs = result.ids
        connectionSelectionAnchorID = result.anchorID

        if registersDoubleClick(host.id, previous: lastConnectionClick) {
            lastConnectionClick = nil
            model.connectFromConsole(host)
        } else {
            lastConnectionClick = currentRowClick(host.id)
        }
    }

    private func handleWorkspaceClick(_ workspace: Workspace) {
        let modifiers = NSEvent.modifierFlags
        let result = ConsoleSelectionState.selectionAfterClick(
            workspace.id,
            orderedIDs: visibleWorkspaces.map(\.id),
            currentIDs: selection.workspaceIDs,
            anchorID: workspaceSelectionAnchorID,
            togglesSelection: modifiers.contains(.command),
            extendsRange: modifiers.contains(.shift)
        )
        selection.workspaceIDs = result.ids
        workspaceSelectionAnchorID = result.anchorID

        if registersDoubleClick(workspace.id, previous: lastWorkspaceClick) {
            lastWorkspaceClick = nil
            model.openWorkspace(workspace.id)
        } else {
            lastWorkspaceClick = currentRowClick(workspace.id)
        }
    }

    private func handleTemplateClick(_ template: Workspace) {
        selection.templateID = template.id
        if registersDoubleClick(template.id, previous: lastTemplateClick) {
            lastTemplateClick = nil
            createWorkspace(from: template, open: true)
        } else {
            lastTemplateClick = currentRowClick(template.id)
        }
    }

    private func handleKeyClick(_ key: SSHPrivateKeyReference) {
        selection.privateKeyID = key.id
        if registersDoubleClick(key.id, previous: lastKeyClick) {
            lastKeyClick = nil
            keyEditorDraft = key
        } else {
            lastKeyClick = currentRowClick(key.id)
        }
    }

    private func registersDoubleClick(_ id: UUID, previous: RowClick?) -> Bool {
        guard let previous, previous.id == id else { return false }
        return ProcessInfo.processInfo.systemUptime - previous.uptime <= NSEvent.doubleClickInterval
    }

    private func currentRowClick(_ id: UUID) -> RowClick {
        RowClick(id: id, uptime: ProcessInfo.processInfo.systemUptime)
    }

    private func duplicate(_ host: HostProfile) {
        let copy = model.duplicateHost(host)
        selectedGroup = .all
        selection.connectionIDs = [copy.id]
    }

    private func duplicate(_ workspace: Workspace) {
        guard let copy = model.duplicateWorkspace(workspace) else { return }
        workspaceMode = .workspaces
        selection.workspaceIDs = [copy.id]
    }

    private func duplicateTemplate(_ template: Workspace) {
        guard let copy = model.duplicateTemplate(template) else { return }
        selection.templateID = copy.id
    }

    private func createWorkspace(from template: Workspace, open: Bool) {
        guard let workspace = model.instantiateTemplate(template, open: open) else { return }
        if !open {
            workspaceMode = .workspaces
            selection.workspaceIDs = [workspace.id]
        }
    }

    private func deletePendingGroup() {
        guard let groupToDelete else { return }
        model.deleteConnectionGroup(groupToDelete.id)
        if selectedGroup == .group(groupToDelete.id) { selectedGroup = .all }
        self.groupToDelete = nil
    }

    private func deletePendingConnections() {
        let removed = connectionIDsToDelete
        let neighbor = ConsoleSelectionState.neighbor(
            afterRemoving: removed,
            from: visibleConnections.map(\.id)
        )
        _ = model.deleteHosts(removed)
        selection.connectionIDs = neighbor.map { [$0] } ?? []
        connectionIDsToDelete = []
    }

    private func deletePendingWorkspaces() {
        let removed = workspaceIDsToDelete
        let neighbor = ConsoleSelectionState.neighbor(
            afterRemoving: removed,
            from: visibleWorkspaces.map(\.id)
        )
        _ = model.deleteWorkspaces(removed)
        selection.workspaceIDs = neighbor.map { [$0] } ?? []
        workspaceIDsToDelete = []
    }

    private var groupDeletionMessage: String {
        guard let groupToDelete else { return "" }
        let count = model.archive.hosts.count { $0.groupID == groupToDelete.id }
        return String(localized: "\(count) connections will move to Ungrouped. No connection is deleted.")
    }

    private var connectionDeletionTitle: LocalizedStringKey {
        connectionIDsToDelete.count == 1 ? "Delete connection?" : "Delete connections?"
    }

    private var connectionDeletionMessage: String {
        let impact = model.connectionDeletionImpact(connectionIDsToDelete)
        guard !impact.affectedWorkspaceIDs.isEmpty else {
            return String(localized: "The selected connections will be removed.")
        }
        return String(
            localized: "\(impact.affectedWorkspaceIDs.count) workspaces reference these connections. Their panes remain saved but cannot reconnect until a connection is restored."
        )
    }

    private var workspaceDeletionTitle: LocalizedStringKey {
        workspaceIDsToDelete.count == 1 ? "Delete workspace?" : "Delete workspaces?"
    }

    private var workspaceDeletionMessage: String {
        let impact = model.workspaceDeletionImpact(workspaceIDsToDelete)
        guard !impact.activeWorkspaceIDs.isEmpty else {
            return String(localized: "\(impact.resourceCount) workspaces and \(impact.terminalCount) saved terminals will be removed.")
        }
        return String(
            localized: "\(impact.activeWorkspaceIDs.count) selected workspaces are active. Deleting stops \(impact.runningTerminalCount) terminals, \(impact.runningAgentCount) Agents, \(impact.runningForwardCount) forwards, and \(impact.recordingCount) recordings."
        )
    }

    private var workspaceStopMessage: String {
        guard let id = workspaceIDToStop,
              let workspace = model.regularWorkspaces.first(where: { $0.id == id }) else {
            return ""
        }
        let activity = model.workspaceActivity(workspace)
        return String(
            localized: "Stopping \(workspace.name) ends \(activity.runningTerminalCount) terminals, \(activity.runningAgentCount) Agents, \(activity.runningForwardCount) forwards, and \(activity.recordingCount) recordings. The workspace layout remains saved."
        )
    }

    private var keyRemovalMessage: String {
        guard let keyToDelete else { return "" }
        if SSHManagedPrivateKeyStore.owns(keyToDelete) {
            return String(
                localized: "SunShell will permanently delete the manually imported private key file, its metadata, and its saved passphrase."
            )
        }
        return String(
            localized: "SunShell removes its metadata and saved passphrase, but never deletes the referenced private key file."
        )
    }

    private func requestKeyRemoval(_ key: SSHPrivateKeyReference) {
        let references = model.privateKeyReferences(key.id)
        guard references.isEmpty else {
            let names = references.map(\.name).joined(separator: ", ")
            model.showNotice(
                String(localized: "Remove this key from these connections first: \(names)"),
                level: .warning
            )
            selection.privateKeyID = key.id
            return
        }
        keyToDelete = key
    }

    private func revealKey(_ key: SSHPrivateKeyReference) {
        NSWorkspace.shared.activateFileViewerSelecting([
            URL(fileURLWithPath: NSString(string: key.filePath).expandingTildeInPath)
        ])
    }

    private func copyFingerprint(_ key: SSHPrivateKeyReference) {
        guard let value = keyInspections[key.id]?.fingerprint ?? key.fingerprint else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
        model.showNotice(String(localized: "Fingerprint copied."), level: .success)
    }

    private func refreshKey(_ key: SSHPrivateKeyReference, force: Bool) {
        Task {
            let inspection = await model.privateKeyInspections.inspection(for: key, force: force)
            guard !Task.isCancelled else { return }
            keyInspections[key.id] = inspection
        }
    }

    private func refreshManagedKeyInspections() async {
        // Inspections run concurrently and publish incrementally, so rows fill
        // in as results arrive instead of waiting for the slowest key.
        let keys = model.sshPrivateKeys
        let service = model.privateKeyInspections
        await withTaskGroup(of: (UUID, SSHPrivateKeyInspection).self) { group in
            for key in keys {
                group.addTask { (key.id, await service.inspection(for: key)) }
            }
            for await (id, inspection) in group {
                guard !Task.isCancelled else { return }
                keyInspections[id] = inspection
            }
        }
    }

    private func handleKeyFileSelection(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            guard let url = urls.first else { return }
            keyEditorDraft = SSHPrivateKeyReference(
                name: url.deletingPathExtension().lastPathComponent,
                filePath: url.path
            )
        case .failure(let error):
            model.showNotice(error.localizedDescription, level: .error)
        }
    }

    private func submit(_ submitted: ConsoleTextPrompt) {
        do {
            switch submitted.kind {
            case .createWorkspace:
                let workspace = model.createWorkspace(named: submitted.value)
                workspaceMode = .workspaces
                selection.workspaceIDs = [workspace.id]
                model.selectedConsoleSection = .workspaces
            case .renameWorkspace(let id):
                try model.renameWorkspace(id, name: submitted.value)
            case .createGroup:
                let group = try model.createConnectionGroup(name: submitted.value)
                selectedGroup = .group(group.id)
                model.selectedConsoleSection = .connections
            case .renameGroup(let id):
                try model.renameConnectionGroup(id, name: submitted.value)
            case .saveTemplate(let id):
                guard let workspace = model.regularWorkspaces.first(where: { $0.id == id }) else {
                    return
                }
                let template = try model.saveWorkspaceAsTemplate(
                    workspace,
                    name: submitted.value
                )
                workspaceMode = .templates
                selection.templateID = template.id
            case .renameTemplate(let id):
                try model.renameTemplate(id, name: submitted.value)
            }
        } catch {
            model.showNotice(error.localizedDescription, level: .error)
        }
        prompt = nil
    }

    private func focusCurrentSearch() {
        switch model.selectedConsoleSection {
        case .overview:
            model.selectedConsoleSection = .connections
            focusedSearch = .connections
        case .connections, .workspaces, .sshKeys:
            focusedSearch = model.selectedConsoleSection
        case .aiAgents:
            break
        }
    }

    private func createCurrentResource() {
        switch model.selectedConsoleSection {
        case .overview, .workspaces:
            prompt = .createWorkspace()
        case .connections:
            model.beginNewHost()
        case .sshKeys:
            showKeyImportOptions = true
        case .aiAgents:
            break
        }
    }

    private func activateSelection() {
        switch model.selectedConsoleSection {
        case .overview:
            break
        case .connections:
            if let selectedConnection { model.connectFromConsole(selectedConnection) }
        case .workspaces:
            if workspaceMode == .workspaces, let selectedWorkspace {
                model.openWorkspace(selectedWorkspace.id)
            } else if let selectedTemplate {
                createWorkspace(from: selectedTemplate, open: true)
            }
        case .sshKeys:
            if let selectedKey { keyEditorDraft = selectedKey }
        case .aiAgents:
            break
        }
    }

    // Duplicate intentionally has no keyboard shortcut: ⌘D belongs to
    // "Split right" in the workspace, and a dual registration would leave
    // AppKit's resolution order undefined. Context menus cover duplication.
    private func deleteSelection() {
        switch model.selectedConsoleSection {
        case .overview:
            break
        case .connections:
            connectionIDsToDelete = selection.connectionIDs
        case .workspaces:
            if workspaceMode == .workspaces {
                workspaceIDsToDelete = selection.workspaceIDs
            } else {
                templateToDelete = selectedTemplate
            }
        case .sshKeys:
            if let selectedKey { requestKeyRemoval(selectedKey) }
        case .aiAgents:
            break
        }
    }

    private func binding<Value>(for value: Binding<Value?>) -> Binding<Bool> {
        Binding(
            get: { value.wrappedValue != nil },
            set: { if !$0 { value.wrappedValue = nil } }
        )
    }
}

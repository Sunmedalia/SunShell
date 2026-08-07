import AppKit
import SwiftUI
import TaskShellCore
import UniformTypeIdentifiers

struct InspectorView: View {
    @Environment(\.sunShellTheme) private var theme
    @Environment(AppModel.self) private var model
    @Environment(\.colorScheme) private var colorScheme
    var body: some View {
        if let workspace = model.selectedWorkspace {
            VStack(spacing: 0) {
                InspectorHeaderView(
                    title: InspectorPanelPresentation.label(workspace.activeInspector),
                    activePanel: workspace.activeInspector,
                    selectPanel: model.selectInspector
                )
                Rectangle().fill(theme.separator(for: colorScheme)).frame(height: 0.5)
                switch workspace.activeInspector {
                case .files: FilesInspector()
                case .snippets: SnippetsInspector()
                case .notes:
                    NotesInspector(workspaceID: workspace.id, persistedText: workspace.notesMarkdown)
                        .id(workspace.id)
                case .recordings: RecordingsInspector()
                case .git: GitInspectorView()
                case .assistant: AIInspector()
                case .agent: AgentInspector()
                case .connection: ConnectionInspector()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .background(theme.inspectorBackground(for: colorScheme))
        }
    }
}

/// Keeps the inspector switcher independent from the active panel title's
/// intrinsic width. Localized or accessibility-sized titles may truncate in
/// their slot, but the toolbar always begins at the same horizontal position.
enum InspectorHeaderLayout {
    static let horizontalPadding: CGFloat = 8
    static let titleSlotWidth: CGFloat = 68
    static let titleLeadingPadding: CGFloat = 4
    static let sectionSpacing: CGFloat = 4
    static let itemSpacing: CGFloat = 2

    static var toolbarLeadingEdge: CGFloat {
        horizontalPadding + titleSlotWidth + sectionSpacing
    }
}

struct InspectorHeaderView: View {
    @Environment(\.sunShellTheme) private var theme
    @Environment(\.colorScheme) private var colorScheme

    let title: LocalizedStringKey
    let activePanel: InspectorPanel
    let selectPanel: (InspectorPanel) -> Void

    var body: some View {
        HStack(spacing: InspectorHeaderLayout.sectionSpacing) {
            Text(title)
                .font(.system(size: 11, weight: .semibold))
                .lineLimit(1)
                .truncationMode(.tail)
                .padding(.leading, InspectorHeaderLayout.titleLeadingPadding)
                .frame(
                    width: InspectorHeaderLayout.titleSlotWidth,
                    alignment: .leading
                )
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: InspectorHeaderLayout.itemSpacing) {
                    ForEach(InspectorPanel.allCases, id: \.self) { panel in
                        Button { selectPanel(panel) } label: {
                            Label(
                                InspectorPanelPresentation.label(panel),
                                systemImage: InspectorPanelPresentation.icon(panel)
                            )
                            .labelStyle(.iconOnly)
                            .font(.system(size: 12))
                            .frame(
                                width: LayoutMetrics.iconButtonSize,
                                height: LayoutMetrics.iconButtonSize
                            )
                            .accessibilityLabel(Text(InspectorPanelPresentation.label(panel)))
                        }
                        .buttonStyle(SunShellInteractiveButtonStyle(
                            role: .icon,
                            selected: activePanel == panel
                        ))
                        .foregroundStyle(
                            activePanel == panel
                                ? theme.accent(for: colorScheme) : .secondary
                        )
                        .help(Text(InspectorPanelPresentation.label(panel)))
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, InspectorHeaderLayout.horizontalPadding)
        .frame(height: LayoutMetrics.tabBarHeight)
    }
}

enum InspectorPanelPresentation {
    static func icon(_ panel: InspectorPanel) -> String {
        switch panel {
        case .files: "folder"
        case .snippets: "chevron.left.forwardslash.chevron.right"
        case .notes: "note.text"
        case .recordings: "record.circle"
        case .git: "arrow.triangle.branch"
        case .assistant: "sparkles"
        case .agent: "cpu"
        case .connection: "wave.3.right"
        }
    }

    static func label(_ panel: InspectorPanel) -> LocalizedStringKey {
        switch panel {
        case .files: "Files"
        case .snippets: "Snippets"
        case .notes: "Notes"
        case .recordings: "Recordings"
        case .git: "Git"
        case .assistant: "AI"
        case .agent: "Agent CLIs"
        case .connection: "Session"
        }
    }
}

private struct FilesInspector: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        if let session = model.activeSession {
            switch session.kind {
            case .local:
                LocalFilesInspector(session: session)
            case .ssh:
                RemoteFilesInspector()
            }
        } else {
            InspectorEmptyState(
                title: "No terminal selected",
                systemImage: "terminal",
                description: "Select a terminal to browse its files."
            )
        }
    }
}

struct InspectorEmptyState: View {
    let title: LocalizedStringKey
    let systemImage: String
    let description: LocalizedStringKey
    var actionTitle: LocalizedStringKey?
    var action: (() -> Void)?

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: systemImage)
                .font(.system(size: 32, weight: .light))
                .foregroundStyle(.tertiary)
            Text(title).font(.title3.weight(.semibold))
            Text(description)
                .font(.caption).foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            if let actionTitle, let action {
                Button(actionTitle, action: action).buttonStyle(.bordered)
            }
        }
        .padding(.horizontal, 20).padding(.top, 34)
        .frame(maxWidth: .infinity, alignment: .top)
    }
}

private struct RemoteFilesInspector: View {
    @Environment(\.sunShellTheme) private var theme
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @State private var pathText = ""
    @State private var searchText = ""
    @State private var selection: Set<String> = []
    @State private var sort: FileBrowserSort = .name
    @State private var sortAscending = true
    @State private var showsHiddenFiles = true
    @State private var createName = ""
    @State private var renameName = ""
    @State private var renameEntry: RemoteFileEntry?
    @State private var deleteEntries: [RemoteFileEntry] = []
    @State private var permissionEntries: [RemoteFileEntry] = []
    @State private var permissionMode = "644"
    @State private var pendingUploadURLs: [URL] = []
    @State private var showCreate = false
    @State private var showPermissions = false
    @State private var showUploadConflict = false
    @State private var selectionAnchorPath: String?
    @State private var lastRowClick: FileBrowserRowClick<String>?
    @State private var showsTransfers = false

    var body: some View {
        Group {
            if let session, let host, case .ssh = session.kind, session.state != .disconnected,
               model.runtimes.state(for: session.id) == .running {
                VStack(spacing: 0) {
                    browserToolbar(session: session, host: host)
                    if state.isLoading && state.entries.isEmpty { ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity) }
                    else if let error = state.error, state.entries.isEmpty {
                        ContentUnavailableView("Could not load remote files", systemImage: "exclamationmark.triangle",
                                               description: Text(error))
                    } else {
                        fileList(session: session, host: host)
                    }
                    transferQueue
                }
                .task(id: session.id) {
                    await model.sftp.load(session: session, host: host, jumpHosts: jumpHosts)
                    pathText = model.sftp.state(for: session.id).currentPath
                }
                .onChange(of: state.currentPath) { _, value in pathText = value }
                .onChange(of: state.entries) { _, entries in
                    selection.formIntersection(Set(entries.map(\.path)))
                }
                .alert("New folder", isPresented: $showCreate) {
                    TextField("Folder name", text: $createName)
                    Button("Cancel", role: .cancel) {}
                    Button("Create") { createFolder(session: session, host: host) }.disabled(createName.isEmpty)
                }
                .alert("Rename", isPresented: Binding(get: { renameEntry != nil }, set: { if !$0 { renameEntry = nil } })) {
                    TextField("New name", text: $renameName)
                    Button("Cancel", role: .cancel) { renameEntry = nil }
                    Button("Rename") { rename(session: session, host: host) }.disabled(renameName.isEmpty)
                }
                .alert("Change permissions", isPresented: $showPermissions) {
                    TextField("Octal mode (for example 644)", text: $permissionMode)
                    Button("Cancel", role: .cancel) { permissionEntries = [] }
                    Button("Apply") { changePermissions(session: session, host: host) }
                        .disabled(!isPermissionModeValid)
                } message: {
                    Text("Apply the mode to \(permissionEntries.count) selected item(s).")
                }
                .confirmationDialog(deleteTitle, isPresented: Binding(
                    get: { !deleteEntries.isEmpty }, set: { if !$0 { deleteEntries = [] } }
                ), titleVisibility: .visible) {
                    Button("Delete", role: .destructive) { remove(session: session, host: host) }
                    Button("Cancel", role: .cancel) { deleteEntries = [] }
                } message: { Text(deleteMessage) }
                .confirmationDialog("Replace remote items?", isPresented: $showUploadConflict,
                                    titleVisibility: .visible) {
                    Button("Upload and replace", role: .destructive) {
                        model.sftp.enqueueUpload(urls: pendingUploadURLs, session: session, host: host)
                        pendingUploadURLs = []
                    }
                    Button("Cancel", role: .cancel) { pendingUploadURLs = [] }
                } message: {
                    Text("One or more names already exist in this directory. Matching remote files may be overwritten.")
                }
            } else {
                InspectorEmptyState(
                    title: "No SFTP session",
                    systemImage: "externaldrive.badge.xmark",
                    description: "Select a connected SSH terminal to browse remote files."
                )
            }
        }
    }

    private var session: TerminalSession? { model.activeSession }
    private var host: HostProfile? { session.flatMap(model.hostForSession) }
    private var jumpHosts: [HostProfile] { session.map(model.jumpHostsForSession) ?? [] }
    private var state: SFTPBrowserState { session.map { model.sftp.state(for: $0.id) } ?? .init() }

    private func browserToolbar(session: TerminalSession, host: HostProfile) -> some View {
        VStack(spacing: 7) {
            HStack {
                Label("Remote files", systemImage: "folder").font(.headline)
                Spacer()
                SunShellIconButton(symbol: "square.and.arrow.up", help: "Upload") {
                    uploadPicker(session: session, host: host)
                }
                SunShellIconButton(symbol: "folder.badge.plus", help: "New folder") {
                    createName = ""
                    showCreate = true
                }
                SunShellIconButton(symbol: "arrow.clockwise", help: "Refresh") {
                    refresh(session: session, host: host)
                }
                SunShellIconMenu(symbol: "ellipsis.circle", help: "File actions") {
                    Picker("Sort by", selection: $sort) {
                        Text("Name").tag(FileBrowserSort.name)
                        Text("Modified").tag(FileBrowserSort.modified)
                        Text("Size").tag(FileBrowserSort.size)
                    }
                    Button(sortAscending ? "Sort descending" : "Sort ascending") { sortAscending.toggle() }
                    Divider()
                    Toggle("Show hidden files", isOn: $showsHiddenFiles)
                    if !selection.isEmpty {
                        Divider()
                        Button("Download selected") { download(selectedEntries, session: session, host: host) }
                        Button("Copy remote path") { copyPaths(selectedEntries) }
                        Button("Change permissions…") { beginPermissions(selectedEntries) }
                        Button("Delete selected", role: .destructive) { deleteEntries = selectedEntries }
                    }
                }
            }
            HStack(spacing: 6) {
                SunShellIconButton(symbol: "chevron.left", help: "Back") {
                    goBack(session: session, host: host)
                }
                .disabled(!state.canGoBack)
                SunShellIconButton(symbol: "chevron.right", help: "Forward") {
                    goForward(session: session, host: host)
                }
                .disabled(!state.canGoForward)
                SunShellIconButton(symbol: "chevron.up", help: "Parent folder") {
                    navigate(parentPath, session: session, host: host)
                }
                .disabled(state.currentPath == "/" || state.currentPath.isEmpty)
                SunShellIconButton(symbol: "house", help: "Home folder") {
                    goHome(session: session, host: host)
                }
                .disabled(state.homePath.isEmpty || state.currentPath == state.homePath)
                TextField("Remote path", text: $pathText).textFieldStyle(.roundedBorder)
                    .onSubmit { navigate(pathText, session: session, host: host) }
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 3) {
                    ForEach(Array(SFTPPathQuoting.breadcrumbPaths(for: state.currentPath).enumerated()), id: \.offset) { index, crumb in
                        if index > 0 { Image(systemName: "chevron.right").font(.system(size: 7)).foregroundStyle(.tertiary) }
                        Button(crumb.name) { navigate(crumb.path, session: session, host: host) }
                            .font(.caption)
                            .padding(.horizontal, 4)
                            .frame(height: 22)
                            .buttonStyle(SunShellInteractiveButtonStyle(role: .control))
                            .foregroundStyle(.secondary)
                    }
                }
            }
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Filter files", text: $searchText).textFieldStyle(.plain)
                if !searchText.isEmpty {
                    SunShellIconButton(
                        symbol: "xmark.circle.fill",
                        help: "Clear filter",
                        tint: Color.secondary.opacity(0.65),
                        size: 22
                    ) { searchText = "" }
                }
            }
            .padding(.horizontal, SunShellSpacing.regular)
            .frame(height: LayoutMetrics.standardControlHeight)
            .background(Color.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 6))
            if let error = state.error, !state.entries.isEmpty {
                Text(error).font(.caption2).foregroundStyle(.red).lineLimit(2).frame(maxWidth: .infinity, alignment: .leading)
            }
        }.padding(12)
    }

    private func fileList(session: TerminalSession, host: HostProfile) -> some View {
        let entries = visibleEntries
        return List(selection: $selection) {
            ForEach(entries) { entry in
            FileBrowserRow(
                icon: icon(entry.kind),
                name: entry.name,
                leadingDetail: "\(size(entry)) · \(entry.permissions)",
                trailingDetail: entry.modifiedDescription,
                isDirectory: entry.kind == .directory
            )
            .sunShellInteractiveRow(selected: selection.contains(entry.path))
            .tag(entry.path)
            .contentShape(Rectangle())
            .highPriorityGesture(
                TapGesture().onEnded {
                    handleRowClick(entry, session: session, host: host)
                }
            )
            .contextMenu {
                if entry.kind == .directory { Button("Open") { navigate(entry.path, session: session, host: host) } }
                if entry.kind == .file, contextEntries(for: entry).count == 1,
                   FileBrowserTextEditing.supports(entry.name) {
                    Button("Edit with Vim/Vi") { editInTerminal(entry, session: session) }
                }
                Button("Download") { download(contextEntries(for: entry), session: session, host: host) }
                Button("Copy remote path") { copyPaths(contextEntries(for: entry)) }
                if entry.kind == .file, contextEntries(for: entry).count == 1 {
                    Button("Attach to AI") {
                        Task { await model.attachRemoteFileToAI(entry, session: session, host: host) }
                    }
                }
                if contextEntries(for: entry).count == 1 {
                    Button("Rename") { renameEntry = entry; renameName = entry.name }
                }
                Button("Change permissions…") { beginPermissions(contextEntries(for: entry)) }
                Divider()
                Button("Delete", role: .destructive) { deleteEntries = contextEntries(for: entry) }
            }
            }
        }
        .listStyle(.plain)
        .overlay {
            if state.entries.isEmpty { ContentUnavailableView("Empty folder", systemImage: "folder") }
            else if entries.isEmpty { ContentUnavailableView("No matching files", systemImage: "magnifyingglass") }
        }
        .dropDestination(for: URL.self) { urls, _ in
            queueUploads(urls, session: session, host: host)
            return !urls.isEmpty
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            HStack {
                Text("\(entries.count) item(s)")
                if !selection.isEmpty { Text("· \(selection.count) selected") }
                Spacer()
                if state.isLoading { ProgressView().controlSize(.mini) }
            }
            .font(.caption2).foregroundStyle(.secondary)
            .padding(.horizontal, 10).frame(height: 24)
            .background(theme.inspectorBackground(for: colorScheme))
        }
    }

    private var transferQueue: some View {
        VStack(spacing: 0) {
            Button {
                withAnimation(reduceMotion ? nil : .easeOut(duration: SunShellMotionTokens.selection)) {
                    showsTransfers.toggle()
                }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: runningTransferCount > 0
                        ? "arrow.up.arrow.down.circle.fill" : "arrow.up.arrow.down.circle")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(runningTransferCount > 0
                            ? theme.accent(for: colorScheme) : Color.secondary)
                        .frame(width: 22, height: 22)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Transfers")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.primary)
                        transferSummary
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 8)
                    if !activeJobs.isEmpty {
                        Text("\(activeJobs.count)")
                            .font(.system(size: 10, weight: .bold, design: .rounded))
                            .foregroundStyle(runningTransferCount > 0
                                ? theme.accent(for: colorScheme) : Color.secondary)
                            .padding(.horizontal, 6)
                            .frame(minHeight: 18)
                            .background(
                                (runningTransferCount > 0
                                    ? theme.accent(for: colorScheme) : Color.secondary)
                                    .opacity(0.13),
                                in: Capsule()
                            )
                    }
                    Image(systemName: "chevron.up")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.tertiary)
                        .rotationEffect(.degrees(showsTransfers ? 0 : 180))
                }
                .padding(.horizontal, 8)
                .frame(height: 38)
            }
            .buttonStyle(SunShellInteractiveButtonStyle(role: .control, selected: showsTransfers))

            if showsTransfers {
                Divider().opacity(0.55)
                transferQueueContent
                    .transition(.opacity.combined(with: .move(edge: .bottom)))
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(theme.inspectorBackground(for: colorScheme))
        .overlay(alignment: .top) {
            Divider().opacity(0.45)
        }
        .fixedSize(horizontal: false, vertical: true)
        .onChange(of: runningTransferCount) { oldValue, newValue in
            if oldValue == 0, newValue > 0 {
                withAnimation(reduceMotion ? nil : .easeOut(duration: SunShellMotionTokens.selection)) {
                    showsTransfers = true
                }
            }
        }
    }

    @ViewBuilder private var transferSummary: some View {
        if runningTransferCount > 0 {
            Text("\(runningTransferCount) active")
        } else if activeJobs.isEmpty {
            Text("No transfers")
        } else {
            Text("\(activeJobs.count) item(s)")
        }
    }

    @ViewBuilder private var transferQueueContent: some View {
        if activeJobs.isEmpty {
            HStack(spacing: 7) {
                Image(systemName: "tray")
                    .foregroundStyle(.tertiary)
                Text("No transfers")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
            }
            .padding(.horizontal, 10)
            .frame(height: 46)
        } else {
            ScrollView {
                LazyVStack(spacing: 6) {
                    ForEach(activeJobs) { job in
                        transferRow(job)
                    }
                }
                .padding(.horizontal, 2)
                .padding(.vertical, 7)
            }
            .frame(maxHeight: 176)

            if finishedTransferCount > 0 {
                Divider().opacity(0.45)
                HStack {
                    Spacer()
                    Button("Clear finished") { model.sftp.clearFinished() }
                        .font(.caption2)
                        .buttonStyle(.link)
                }
                .padding(.horizontal, 8)
                .frame(height: 28)
            }
        }
    }

    private func transferRow(_ job: TransferJob) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 7) {
                Image(systemName: transferSymbol(for: job))
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(transferTint(for: job))
                    .frame(width: 22, height: 22)
                    .background(transferTint(for: job).opacity(0.12), in: Circle())
                VStack(alignment: .leading, spacing: 1) {
                    Text(transferFilename(for: job))
                        .font(.caption.weight(.medium))
                        .lineLimit(1)
                    Text(transferStateTitle(job.state))
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(transferTint(for: job))
                }
                Spacer(minLength: 4)
                transferActions(for: job)
            }

            if let total = job.totalBytes, total > 0 {
                ProgressView(value: Double(job.completedBytes), total: Double(total))
                    .tint(transferTint(for: job))
                HStack {
                    Text(ByteCountFormatter.string(fromByteCount: job.completedBytes, countStyle: .file))
                    Spacer()
                    Text("\(Int(min(100, Double(job.completedBytes) / Double(total) * 100)))%")
                }
                .font(.system(size: 9, design: .monospaced))
                .foregroundStyle(.secondary)
            } else if job.state == .running {
                ProgressView()
                    .controlSize(.small)
            }

            if let error = job.error {
                Text(error)
                    .font(.caption2)
                    .foregroundStyle(.red)
                    .lineLimit(2)
            }
        }
        .padding(8)
        .sunShellSurface(.raised, radius: 7)
    }

    @ViewBuilder private func transferActions(for job: TransferJob) -> some View {
        HStack(spacing: 2) {
            if job.state == .failed || job.state == .cancelled {
                SunShellIconButton(symbol: "arrow.clockwise", help: "Retry", size: 22) {
                    model.sftp.retry(job.id)
                }
            }
            if job.state == .queued || job.state == .running {
                SunShellIconButton(symbol: "stop.fill", help: "Cancel", size: 22) {
                    model.sftp.cancel(job.id)
                }
            }
            if job.state == .completed, job.direction == .download {
                SunShellIconButton(symbol: "folder", help: "Show in Finder", size: 22) {
                    model.sftp.revealDownload(job)
                }
            }
            if job.state != .running {
                SunShellIconButton(symbol: "xmark", help: "Remove transfer", size: 22) {
                    model.sftp.removeJob(job.id)
                }
            }
        }
    }

    private func transferFilename(for job: TransferJob) -> String {
        URL(fileURLWithPath: job.direction == .upload ? job.source : job.destination)
            .lastPathComponent
    }

    private func transferSymbol(for job: TransferJob) -> String {
        switch job.state {
        case .completed: "checkmark"
        case .failed: "exclamationmark"
        case .cancelled: "slash"
        case .queued, .running: job.direction == .upload ? "arrow.up" : "arrow.down"
        }
    }

    private func transferTint(for job: TransferJob) -> Color {
        switch job.state {
        case .completed: .green
        case .failed: .red
        case .cancelled: .secondary
        case .queued: .secondary
        case .running: theme.accent(for: colorScheme)
        }
    }

    private func transferStateTitle(_ state: TransferState) -> LocalizedStringKey {
        switch state {
        case .queued: "Queued"
        case .running: "Running"
        case .completed: "Completed"
        case .failed: "Failed"
        case .cancelled: "Cancelled"
        }
    }

    private var activeJobs: [TransferJob] { guard let session else { return [] }; return model.sftp.jobs.filter { $0.sessionID == session.id } }
    private var runningTransferCount: Int { activeJobs.filter { $0.state == .queued || $0.state == .running }.count }
    private var finishedTransferCount: Int {
        activeJobs.filter { $0.state == .completed || $0.state == .failed || $0.state == .cancelled }.count
    }
    private var parentPath: String { SFTPPathQuoting.parent(of: state.currentPath) }

    private var visibleEntries: [RemoteFileEntry] {
        let filtered = state.entries.filter { entry in
            FileBrowserFilter.includes(
                name: entry.name,
                isHidden: entry.name.hasPrefix("."),
                showsHiddenFiles: showsHiddenFiles,
                searchText: searchText
            )
        }
        return filtered.sorted { lhs, rhs in
            if lhs.kind == .directory, rhs.kind != .directory { return true }
            if lhs.kind != .directory, rhs.kind == .directory { return false }
            let result: ComparisonResult
            switch sort {
            case .name: result = lhs.name.localizedStandardCompare(rhs.name)
            case .modified: result = lhs.modifiedDescription.localizedStandardCompare(rhs.modifiedDescription)
            case .size:
                if lhs.size == rhs.size { result = lhs.name.localizedStandardCompare(rhs.name) }
                else { result = lhs.size < rhs.size ? .orderedAscending : .orderedDescending }
            }
            return sortAscending ? result == .orderedAscending : result == .orderedDescending
        }
    }

    private var selectedEntries: [RemoteFileEntry] {
        state.entries.filter { selection.contains($0.path) }
    }

    private var deleteTitle: String {
        deleteEntries.count == 1 ? String(localized: "Delete remote item?") : String(localized: "Delete remote items?")
    }

    private var deleteMessage: String {
        if deleteEntries.count == 1 { return deleteEntries[0].path }
        return String(localized: "This permanently deletes \(deleteEntries.count) selected remote items, including folder contents.")
    }

    private var isPermissionModeValid: Bool { (try? SFTPPermissions.validate(permissionMode)) != nil }

    private func refresh(session: TerminalSession, host: HostProfile) { Task { await model.sftp.load(session: session, host: host, jumpHosts: jumpHosts, force: true) } }
    private func navigate(_ path: String, session: TerminalSession, host: HostProfile) { Task { await model.sftp.navigate(to: path, session: session, host: host, jumpHosts: jumpHosts) } }
    private func goBack(session: TerminalSession, host: HostProfile) {
        Task { await model.sftp.goBack(session: session, host: host, jumpHosts: jumpHosts) }
    }
    private func goForward(session: TerminalSession, host: HostProfile) {
        Task { await model.sftp.goForward(session: session, host: host, jumpHosts: jumpHosts) }
    }
    private func goHome(session: TerminalSession, host: HostProfile) {
        Task { await model.sftp.goHome(session: session, host: host, jumpHosts: jumpHosts) }
    }
    private func createFolder(session: TerminalSession, host: HostProfile) {
        let name = createName; createName = ""
        Task { do { try await model.sftp.createDirectory(name: name, session: session, host: host, jumpHosts: jumpHosts) } catch { model.banner = error.localizedDescription } }
    }
    private func rename(session: TerminalSession, host: HostProfile) {
        guard let entry = renameEntry else { return }; let name = renameName; renameEntry = nil
        Task { do { try await model.sftp.rename(entry, newName: name, session: session, host: host, jumpHosts: jumpHosts) } catch { model.banner = error.localizedDescription } }
    }
    private func remove(session: TerminalSession, host: HostProfile) {
        let entries = deleteEntries
        deleteEntries = []
        selection.subtract(entries.map(\.path))
        Task { do { try await model.sftp.remove(entries, session: session, host: host, jumpHosts: jumpHosts) } catch { model.banner = error.localizedDescription } }
    }
    private func beginPermissions(_ entries: [RemoteFileEntry]) {
        permissionEntries = entries
        if let permissions = entries.first?.permissions, permissions.count == 10 {
            permissionMode = symbolicModeToOctal(String(permissions.dropFirst()))
        } else { permissionMode = "644" }
        showPermissions = true
    }
    private func changePermissions(session: TerminalSession, host: HostProfile) {
        let entries = permissionEntries
        let mode = permissionMode
        permissionEntries = []
        Task {
            do { try await model.sftp.changePermissions(entries, mode: mode, session: session, host: host, jumpHosts: jumpHosts) }
            catch { model.banner = error.localizedDescription }
        }
    }
    private func uploadPicker(session: TerminalSession, host: HostProfile) {
        let panel = NSOpenPanel(); panel.allowsMultipleSelection = true; panel.canChooseFiles = true; panel.canChooseDirectories = true
        guard panel.runModal() == .OK else { return }
        queueUploads(panel.urls, session: session, host: host)
    }
    private func queueUploads(_ urls: [URL], session: TerminalSession, host: HostProfile) {
        guard !urls.isEmpty else { return }
        let existing = Set(state.entries.map { $0.name.precomposedStringWithCanonicalMapping })
        let hasConflict = urls.contains { existing.contains($0.lastPathComponent.precomposedStringWithCanonicalMapping) }
        if hasConflict {
            pendingUploadURLs = urls
            showUploadConflict = true
        } else {
            model.sftp.enqueueUpload(urls: urls, session: session, host: host)
        }
    }
    private func download(_ entries: [RemoteFileEntry], session: TerminalSession, host: HostProfile) {
        guard !entries.isEmpty else { return }
        if entries.count == 1, let entry = entries.first, entry.kind != .directory {
            let panel = NSSavePanel(); panel.nameFieldStringValue = entry.name; panel.canCreateDirectories = true
            guard panel.runModal() == .OK, let destination = panel.url else { return }
            model.sftp.enqueueDownload(entry: entry, destination: destination, session: session, host: host)
        } else {
            let panel = NSOpenPanel(); panel.canChooseFiles = false; panel.canChooseDirectories = true; panel.canCreateDirectories = true
            guard panel.runModal() == .OK, let directory = panel.url else { return }
            let conflicts = entries.filter { FileManager.default.fileExists(atPath: directory.appending(path: $0.name).path) }
            guard conflicts.isEmpty else {
                model.banner = String(localized: "The destination already contains \(conflicts.count) selected item(s). Choose another folder.")
                return
            }
            model.sftp.enqueueDownloads(entries: entries, destinationDirectory: directory, session: session, host: host)
        }
    }
    private func contextEntries(for entry: RemoteFileEntry) -> [RemoteFileEntry] {
        selection.contains(entry.path) ? selectedEntries : [entry]
    }
    private func copyPaths(_ entries: [RemoteFileEntry]) {
        let value = entries.map(\.path).joined(separator: "\n")
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
    }
    private func handleRowClick(
        _ entry: RemoteFileEntry,
        session: TerminalSession,
        host: HostProfile
    ) {
        let modifiers = NSEvent.modifierFlags
        let result = FileBrowserInteraction.selectionAfterClick(
            entry.path,
            orderedIDs: visibleEntries.map(\.path),
            currentIDs: selection,
            anchorID: selectionAnchorPath,
            togglesSelection: modifiers.contains(.command),
            extendsRange: modifiers.contains(.shift)
        )
        selection = result.ids
        selectionAnchorPath = result.anchorID

        let uptime = ProcessInfo.processInfo.systemUptime
        if FileBrowserInteraction.registersDoubleClick(
            entry.path,
            previous: lastRowClick,
            uptime: uptime,
            interval: NSEvent.doubleClickInterval
        ) {
            lastRowClick = nil
            if entry.kind == .directory {
                navigate(entry.path, session: session, host: host)
            } else if entry.kind == .file, FileBrowserTextEditing.supports(entry.name) {
                editInTerminal(entry, session: session)
            } else {
                download([entry], session: session, host: host)
            }
        } else {
            lastRowClick = .init(id: entry.path, uptime: uptime)
        }
    }
    private func editInTerminal(_ entry: RemoteFileEntry, session: TerminalSession) {
        model.editFileInTerminal(entry.path, sessionID: session.id)
    }
    private func symbolicModeToOctal(_ value: String) -> String {
        guard value.count >= 9 else { return "644" }
        let characters = Array(value.prefix(9))
        return stride(from: 0, to: 9, by: 3).map { index in
            let bits = characters[index..<(index + 3)]
            let number = (bits[bits.startIndex] == "r" ? 4 : 0) +
                (bits[bits.index(after: bits.startIndex)] == "w" ? 2 : 0) +
                (bits[bits.index(bits.startIndex, offsetBy: 2)] == "-" ? 0 : 1)
            return String(number)
        }.joined()
    }
    private func icon(_ kind: RemoteFileKind) -> String { switch kind { case .directory: "folder"; case .symbolicLink: "link"; case .file: "doc"; case .other: "questionmark.square" } }
    private func size(_ entry: RemoteFileEntry) -> String { entry.kind == .directory ? "Folder" : ByteCountFormatter.string(fromByteCount: entry.size, countStyle: .file) }
}
private struct SnippetsInspector: View {
    @Environment(AppModel.self) private var model
    @Environment(\.colorScheme) private var colorScheme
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
                            Label(dangerLabel(snippet.danger), systemImage: dangerIcon(snippet.danger))
                                .font(.system(size: 10, weight: .bold))
                                .foregroundStyle(dangerColor(snippet.danger))
                        }
                        Text(snippet.commandTemplate).font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary)
                        Button("Insert into terminal") { insert(snippet) }
                            .buttonStyle(.bordered).controlSize(.small)
                    }
                    .padding(10).frame(maxWidth: .infinity, alignment: .leading)
                    .sunShellSurface(.raised, radius: 7)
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
    private func dangerIcon(_ danger: SnippetDanger) -> String {
        switch danger { case .safe: "checkmark.shield"; case .caution: "exclamationmark.triangle"; case .destructive: "trash" }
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
                .sunShellSurface(.field, radius: 7)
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
            Text("The command is inserted only. SunShell never executes a snippet automatically.")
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
    let workspaceID: UUID
    let persistedText: String
    @State private var text: String
    @State private var lastCommittedText: String
    @State private var saveTask: Task<Void, Never>?

    init(workspaceID: UUID, persistedText: String) {
        self.workspaceID = workspaceID
        self.persistedText = persistedText
        _text = State(initialValue: persistedText)
        _lastCommittedText = State(initialValue: persistedText)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack { Label("Workspace notes", systemImage: "note.text").font(.headline); Spacer() }
                .padding(.horizontal, 14).frame(height: 42)
            Divider()
            TextEditor(text: $text)
                .font(.system(size: 13, design: .monospaced))
                .scrollContentBackground(.hidden).padding(9)
                .onChange(of: text) { _, value in scheduleSave(value) }
        }
        .frame(maxHeight: .infinity)
        .onChange(of: persistedText) { _, value in
            guard text == lastCommittedText else { return }
            lastCommittedText = value
            text = value
        }
        .onDisappear { commitPendingText() }
    }

    private func scheduleSave(_ value: String) {
        guard value != lastCommittedText else { return }
        saveTask?.cancel()
        saveTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled else { return }
            model.updateNotes(value, workspaceID: workspaceID)
            lastCommittedText = value
            saveTask = nil
        }
    }

    private func commitPendingText() {
        saveTask?.cancel()
        saveTask = nil
        guard text != lastCommittedText else { return }
        model.updateNotes(text, workspaceID: workspaceID)
        lastCommittedText = text
    }
}
private struct ConnectionInspector: View {
    @Environment(AppModel.self) private var model
    @State private var editingForward: PortForward?
    @State private var exposedForward: PortForward?
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 9) {
                    Text("Session").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    Divider()
                    VStack(spacing: 8) {
                        LabeledContent("State", value: stateText)
                        LabeledContent("Transport", value: transportText)
                        LabeledContent("Directory", value: model.activeSession?.directoryIntent ?? "~")
                        if let info = connectionInfo, sshSession != nil {
                            LabeledContent("Route", value: info.route)
                            if let date = info.lastConnectedAt {
                                LabeledContent("Last connected", value: date.formatted(date: .omitted, time: .standard))
                            }
                            if info.reconnectAttempt > 0 {
                                LabeledContent("Retry", value: "\(info.reconnectAttempt) / 5")
                            }
                            if let reason = info.lastDisconnectReason {
                                LabeledContent("Last disconnect") {
                                    Text(reason).multilineTextAlignment(.trailing).lineLimit(3)
                                }
                            }
                        }
                    }
                    .font(.caption).frame(maxWidth: .infinity)
                }
                if let session = sshSession {
                    forwardsSection(session: session)
                    if session.state == .disconnected {
                        Button("Reconnect") { model.reconnectActive() }.buttonStyle(.borderedProminent)
                    } else {
                        Button("Disconnect", role: .destructive) { model.disconnectActive() }
                    }
                }
            }.padding(12)
        }
        .sheet(item: $editingForward) { forward in
            PortForwardEditor(forward: forward).environment(model)
        }
        .confirmationDialog("Expose this port beyond this Mac?", isPresented: Binding(
            get: { exposedForward != nil }, set: { if !$0 { exposedForward = nil } }
        ), titleVisibility: .visible) {
            Button("Start anyway") {
                if let id = exposedForward?.id { model.startPortForward(id) }
                exposedForward = nil
            }
            Button("Cancel", role: .cancel) { exposedForward = nil }
        } message: {
            Text("A non-loopback bind address may expose this service to other devices. Remote forwards also depend on the server's GatewayPorts policy.")
        }
    }

    private var sshSession: TerminalSession? {
        guard let session = model.activeSession, case .ssh = session.kind else { return nil }
        return session
    }
    private var connectionInfo: TerminalConnectionInfo? {
        guard let id = model.activeSession?.id else { return nil }
        return model.runtimes.connectionInfo(for: id)
    }

    private func forwardsSection(session: TerminalSession) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Label("Port forwards", systemImage: "point.3.connected.trianglepath.dotted")
                    .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                Spacer()
                Button { editingForward = newForward(sessionID: session.id) } label: { Image(systemName: "plus") }
                    .buttonStyle(SunShellInteractiveButtonStyle(role: .icon))
                    .help("New port forward")
            }
            Divider()
            let sessionForwards = model.portForwards(for: session.id)
            VStack(spacing: 9) {
                if sessionForwards.isEmpty {
                    Text("No port forwards").font(.caption).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity).padding(.vertical, 10)
                }
                ForEach(sessionForwards) { forward in
                    forwardRow(forward)
                    if forward.id != sessionForwards.last?.id { Divider().opacity(0.3) }
                }
            }.frame(maxWidth: .infinity)
        }
    }

    private func forwardRow(_ forward: PortForward) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Image(systemName: forwardIcon(forward.kind)).foregroundStyle(forwardColor(forward.id))
                VStack(alignment: .leading, spacing: 2) {
                    Text(forward.name).font(.caption.weight(.semibold)).lineLimit(1)
                    Text(endpoint(forward)).font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(.secondary).lineLimit(2)
                }
                Spacer()
                forwardAction(forward)
            }
            TimelineView(.periodic(from: .now, by: 1)) { context in
                Text(status(forward.id, now: context.date)).font(.caption2).foregroundStyle(.secondary)
            }
            if case .failed(let error) = model.forwards.state(for: forward.id) {
                Text(error).font(.caption2).foregroundStyle(.red).lineLimit(3)
            }
        }
        .contextMenu {
            Button("Edit") { editingForward = forward }
            Button("Duplicate") { model.duplicatePortForward(forward) }
            Divider()
            Button("Delete", role: .destructive) { model.deletePortForward(forward.id) }
        }
    }

    @ViewBuilder private func forwardAction(_ forward: PortForward) -> some View {
        switch model.forwards.state(for: forward.id) {
        case .starting:
            ProgressView().controlSize(.small)
            Button("Stop") { model.stopPortForward(forward.id) }.controlSize(.mini)
        case .running:
            Button("Stop") { model.stopPortForward(forward.id) }.controlSize(.mini)
        case .stopped, .failed:
            Button("Start") { requestStart(forward) }.controlSize(.mini)
                .disabled(model.activeSession?.state == .disconnected)
        }
    }

    private func requestStart(_ forward: PortForward) {
        if OpenSSHForwardInvocation.isLoopback(forward.bindAddress) { model.startPortForward(forward.id) }
        else { exposedForward = forward }
    }

    private func newForward(sessionID: UUID) -> PortForward {
        PortForward(name: String(localized: "New local forward"), sessionID: sessionID, kind: .local,
                    bindPort: 8080, targetHost: "127.0.0.1", targetPort: 80)
    }

    private func endpoint(_ forward: PortForward) -> String {
        let listen = "\(forward.bindAddress):\(forward.bindPort)"
        guard forward.kind != .dynamic else { return "SOCKS  \(listen)" }
        return "\(listen)  →  \(forward.targetHost ?? "?"):\(forward.targetPort.map(String.init) ?? "?")"
    }

    private func status(_ id: UUID, now: Date) -> String {
        switch model.forwards.state(for: id) {
        case .stopped: String(localized: "Stopped")
        case .starting: String(localized: "Starting…")
        case .failed: String(localized: "Failed")
        case .running(let since):
            String(localized: "Listening · \(duration(now.timeIntervalSince(since)))")
        }
    }

    private func duration(_ interval: TimeInterval) -> String {
        let seconds = max(0, Int(interval)); let hours = seconds / 3600; let minutes = seconds % 3600 / 60
        return hours > 0 ? String(format: "%d:%02d:%02d", hours, minutes, seconds % 60)
            : String(format: "%02d:%02d", minutes, seconds % 60)
    }

    private func forwardIcon(_ kind: ForwardKind) -> String {
        switch kind { case .local: "arrow.right"; case .remote: "arrow.left"; case .dynamic: "network" }
    }
    private func forwardColor(_ id: UUID) -> Color {
        switch model.forwards.state(for: id) {
        case .running: .green; case .starting: .orange; case .failed: .red; case .stopped: .secondary
        }
    }
    private var stateText: String {
        guard let id = model.activeTab?.activePaneID else { return "Idle" }
        return switch model.runtimes.state(for: id) {
        case .running: "Connected"
        case .awaitingCredential: "Waiting for credential"
        case .awaitingHostTrust: "Waiting for host-key approval"
        case .connecting(let stage): stage
        case .reconnecting(let attempt, _): "Reconnecting (\(attempt))"
        case .stalled: "Startup stalled"
        case .exited: "Exited"
        case .blocked: "Blocked"
        case .failed: "Failed"
        case .idle: "Idle"
        }
    }
    private var transportText: String {
        guard let session = model.activeSession else { return String(localized: "None") }
        if session.kind == .local { return "Local PTY" }
        return model.runtimes.selection(for: session.id)?.engine == .citadel ? "Citadel" : "OpenSSH"
    }
}

private struct PortForwardEditor: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var draft: PortForward

    init(forward: PortForward) { _draft = State(initialValue: forward) }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Port forward").font(.title3.weight(.semibold))
            Form {
                TextField("Name", text: $draft.name)
                Picker("Type", selection: $draft.kind) {
                    Text("Local").tag(ForwardKind.local)
                    Text("Remote").tag(ForwardKind.remote)
                    Text("Dynamic SOCKS").tag(ForwardKind.dynamic)
                }
                TextField("Bind address", text: $draft.bindAddress)
                TextField("Bind port", value: $draft.bindPort, format: .number)
                if draft.kind != .dynamic {
                    TextField("Target host", text: Binding(get: { draft.targetHost ?? "" }, set: { draft.targetHost = $0 }))
                    TextField("Target port", value: Binding(get: { draft.targetPort ?? 0 }, set: { draft.targetPort = $0 }), format: .number)
                }
                if !OpenSSHForwardInvocation.isLoopback(draft.bindAddress) {
                    Text("Non-loopback addresses may expose the forwarded service to other devices.")
                        .font(.caption).foregroundStyle(.orange)
                }
                if draft.kind == .remote {
                    Text("Remote exposure is controlled by the SSH server's GatewayPorts policy.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }.formStyle(.grouped)
            HStack {
                Spacer(); Button("Cancel", role: .cancel) { dismiss() }
                Button("Save") { save() }.buttonStyle(.borderedProminent)
            }
        }.padding(20).frame(width: 470)
    }

    private func save() {
        do {
            if draft.kind == .dynamic { draft.targetHost = nil; draft.targetPort = nil }
            try model.savePortForward(draft); dismiss()
        } catch { model.banner = error.localizedDescription }
    }
}

struct SettingsView: View {
    @Environment(\.sunShellTheme) private var theme
    @Environment(AppModel.self) private var model
    @Environment(AppearanceController.self) private var appearance
    @Environment(\.colorScheme) private var colorScheme
    @AppStorage("terminalFontName") private var fontName = TerminalAppearance.defaultFontName
    @AppStorage("terminalFontSize") private var fontSize = 13.0
    @AppStorage("terminalFontThicken") private var fontThicken = false
    @AppStorage("useMetal") private var useMetal = true
    @AppStorage("terminalAudibleBell") private var terminalAudibleBell = true
    @AppStorage("pasteWarningEnabled") private var pasteWarningEnabled = true
    @AppStorage("defaultShell") private var defaultShell = ""
    @AppStorage("defaultRestorePolicy") private var restorePolicy = RestorePolicy.always.rawValue
    @AppStorage("interfaceLanguage") private var interfaceLanguage = "system"
    @AppStorage("autoReconnectSSH") private var autoReconnectSSH = true
    @State private var showingCustomThemeEditor = false
    @State private var selectingBackgroundImage = false
    @State private var backgroundImageError: String?
    var body: some View {
        TabView {
            settingsPage("General", subtitle: "Workspace and interface behavior") { generalSettings }
                .tabItem { Label("General", systemImage: "gearshape") }
            settingsPage("Terminal", subtitle: "Appearance, renderer and shell") { terminalSettings }
                .tabItem { Label("Terminal", systemImage: "terminal") }
            settingsPage("Connections", subtitle: "SSH reliability and reconnect behavior") { connectionSettings }
                .tabItem { Label("Connections", systemImage: "network") }
            settingsPage("Recordings", subtitle: "Output-only recording storage") { recordingSettings }
                .tabItem { Label("Recordings", systemImage: "record.circle") }
            settingsPage("AI", subtitle: "Providers, models and explicit context sharing") { AISettingsView() }
                .tabItem { Label("AI", systemImage: "sparkles") }
            settingsPage("Privacy", subtitle: "Local data and credential protection") { privacySettings }
                .tabItem { Label("Privacy", systemImage: "lock.shield") }
        }
        .frame(width: 720, height: 560)
        .tint(theme.accent(for: colorScheme))
        .onAppear {
            let normalizedFontName = TerminalAppearance.preferredFontName(
                TerminalAppearance.normalizedFontName(fontName),
                availableFontFamilies: TerminalAppearance.availableFontFamilies
            )
            if fontName != normalizedFontName {
                fontName = normalizedFontName
            }
        }
        .onChange(of: fontName) { _, _ in
            model.applyTerminalAppearance(isDark: colorScheme == .dark)
        }
        .onChange(of: fontSize) { _, _ in
            model.applyTerminalAppearance(isDark: colorScheme == .dark)
        }
        .onChange(of: fontThicken) { _, _ in
            model.applyTerminalAppearance(isDark: colorScheme == .dark)
        }
        .onChange(of: useMetal) { _, enabled in
            model.runtimes.setMetalRenderingEnabled(enabled)
        }
        .sheet(isPresented: $showingCustomThemeEditor) {
            CustomThemeEditorView(configuration: appearance.customThemeConfiguration) { configuration in
                appearance.setCustomTheme(configuration)
            }
            .environment(\.sunShellTheme, appearance.theme)
        }
        .fileImporter(
            isPresented: $selectingBackgroundImage,
            allowedContentTypes: [.image],
            allowsMultipleSelection: false
        ) { result in
            do {
                guard let url = try result.get().first else { return }
                try appearance.setBackgroundImage(url)
                backgroundImageError = nil
            } catch {
                backgroundImageError = error.localizedDescription
            }
        }
    }

    private var generalSettings: some View {
        Form {
            Section("Appearance") {
                Picker("Appearance mode", selection: Binding(
                    get: { appearance.mode }, set: { appearance.mode = $0 }
                )) {
                    Text("Follow system").tag(AppAppearanceMode.system)
                    Text("Light").tag(AppAppearanceMode.light)
                    Text("Dark").tag(AppAppearanceMode.dark)
                }
                .pickerStyle(.segmented)

                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 9) {
                    ForEach(appearance.themeDefinitions) { definition in
                        ThemePickerCard(
                            definition: definition,
                            selected: appearance.themeID == definition.id,
                            action: { appearance.selectTheme(definition.id) }
                        )
                    }
                }
                .padding(.vertical, 3)

                HStack {
                    Button("Customize theme…") { showingCustomThemeEditor = true }
                    Spacer()
                    if appearance.themeID == .custom {
                        Label("Custom theme selected", systemImage: "checkmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(theme.accent(for: colorScheme))
                    }
                }

                HStack {
                    ColorPicker("Accent color", selection: accentColorBinding, supportsOpacity: false)
                    if appearance.customAccentHex != nil {
                        Button("Reset accent") { appearance.resetCustomAccent() }
                            .buttonStyle(.link)
                    }
                }
                Text("The accent is adjusted automatically for readable contrast in light and dark appearances.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Workspace") {
                Picker("Restore sessions", selection: $restorePolicy) {
                    Text("Always").tag(RestorePolicy.always.rawValue)
                    Text("Ask").tag(RestorePolicy.ask.rawValue)
                    Text("Never").tag(RestorePolicy.never.rawValue)
                }.pickerStyle(.segmented)
            }
            Section("Language") {
                Picker("Interface language", selection: $interfaceLanguage) {
                    Text("Follow system").tag("system")
                    Text("English").tag("en")
                    Text("Simplified Chinese").tag("zh-Hans")
                }.pickerStyle(.segmented)
            }
        }.formStyle(.grouped).scrollContentBackground(.hidden)
    }

    private var terminalSettings: some View {
        Form {
            Section("Appearance & Terminal") {
                Text("Terminal background, foreground, cursor and ANSI colors follow the selected SunShell theme.")
                    .font(.caption).foregroundStyle(.secondary)
                Picker("Font", selection: $fontName) {
                    ForEach(TerminalAppearance.availableFontFamilies, id: \.self) { family in
                        Text(family)
                            .font(Font(TerminalAppearance.font(name: family, size: 13)))
                            .tag(family)
                    }
                }
                HStack {
                    Slider(value: $fontSize, in: 9...24, step: 1) { Text("Font size") }
                    Text("\(Int(fontSize)) pt").monospacedDigit().foregroundStyle(.secondary)
                        .frame(width: 42, alignment: .trailing)
                }
                Toggle("Thicker font strokes", isOn: $fontThicken)
                Text("Uses a heavier face from the selected font family while preserving terminal cell spacing.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                HStack {
                    Slider(value: backgroundOpacityBinding,
                           in: AppearanceController.minimumBackgroundOpacity...1,
                           step: 0.05) {
                        Text("Terminal background opacity")
                    }
                    Text(appearance.backgroundOpacity, format: .percent.precision(.fractionLength(0)))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .frame(width: 48, alignment: .trailing)
                }
                Toggle("Background blur", isOn: backgroundBlurEnabledBinding)
                Text("Uses a fixed system backdrop behind terminal content so glyph rendering remains sharp.")
                    .font(.caption).foregroundStyle(.secondary)
                if appearance.backgroundOpacity >= 1 {
                    Text("Lower terminal background opacity to make the backdrop visible.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                LabeledContent("Background image") {
                    HStack {
                        if let path = appearance.backgroundImagePath {
                            Text(URL(fileURLWithPath: path).lastPathComponent)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .foregroundStyle(.secondary)
                            Button("Change…") { selectingBackgroundImage = true }
                            Button("Remove", role: .destructive) {
                                appearance.removeBackgroundImage()
                                backgroundImageError = nil
                            }
                        } else {
                            Button("Choose…") { selectingBackgroundImage = true }
                        }
                    }
                }
                if appearance.backgroundImagePath != nil {
                    HStack {
                        Slider(value: backgroundImageOpacityBinding, in: 0.1...1, step: 0.05) {
                            Text("Image opacity")
                        }
                        Text(
                            appearance.backgroundImageOpacity,
                            format: .percent.precision(.fractionLength(0))
                        )
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .frame(width: 48, alignment: .trailing)
                    }
                    Picker("Image scaling", selection: backgroundImageModeBinding) {
                        Text("Fill").tag(TerminalBackgroundImageMode.fill)
                        Text("Fit").tag(TerminalBackgroundImageMode.fit)
                        Text("Stretch").tag(TerminalBackgroundImageMode.stretch)
                    }
                    .pickerStyle(.segmented)
                    Text("Terminal background opacity is layered over the image; terminal text remains fully opaque.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if let backgroundImageError {
                    Text(backgroundImageError)
                        .font(.caption)
                        .foregroundStyle(.red)
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text("liuxun@sunshell ~ % ssh production")
                    Text("0O 1Il | {} [] () => != ~/.")
                        .foregroundStyle(terminalPreviewForeground.opacity(0.72))
                }
                    .font(Font(TerminalAppearance.font(
                        name: fontName,
                        size: fontSize,
                        thicken: fontThicken
                    )))
                    .foregroundStyle(terminalPreviewForeground)
                    .padding(11).frame(maxWidth: .infinity, alignment: .leading)
                    .background {
                        TerminalCanvasBackgroundView(
                            color: terminalPreviewBackground,
                            imagePath: appearance.backgroundImagePath,
                            imageOpacity: appearance.backgroundImageOpacity,
                            imageMode: appearance.backgroundImageMode
                        )
                        .clipShape(RoundedRectangle(cornerRadius: 7))
                    }
                VStack(alignment: .leading, spacing: 5) {
                    Text("ANSI palette").font(.caption).foregroundStyle(.secondary)
                    HStack(spacing: 3) {
                        ForEach(Array(terminalPreviewTheme.palette.prefix(16).enumerated()), id: \.offset) { _, value in
                            Color(nsColor: NSColor(terminalHex: value) ?? .systemPink)
                                .frame(maxWidth: .infinity)
                        }
                    }
                    .frame(height: 14)
                    .clipShape(RoundedRectangle(cornerRadius: 3))
                }
                Toggle("Use Metal rendering", isOn: $useMetal).disabled(!MetalRuntimeSupport.isAvailable)
                if !MetalRuntimeSupport.isAvailable {
                    Text("Metal shader library is unavailable; using CoreGraphics rendering.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                TextField("Default shell", text: $defaultShell,
                          prompt: Text(ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"))
            }
            Section("Behavior") {
                Toggle("Audible bell", isOn: $terminalAudibleBell)
                Toggle("Warn before multi-line paste", isOn: $pasteWarningEnabled)
                Text("Non-web links printed by a terminal always ask before opening their handler.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }.formStyle(.grouped).scrollContentBackground(.hidden)
    }

    private var connectionSettings: some View {
        Form {
            Section("Reliability") {
                Toggle("Automatically reconnect SSH sessions", isOn: $autoReconnectSSH)
                Text("Unexpected network and transport failures retry after 1, 2, 4, 8 and 15 seconds. Authentication, host-key, proxy and configuration failures never retry automatically.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }.formStyle(.grouped).scrollContentBackground(.hidden)
    }

    private var recordingSettings: some View {
        Form {
            Section("Storage") {
                LabeledContent("Folder") {
                    HStack {
                        Text(model.recordings.directory.path).lineLimit(1).truncationMode(.middle)
                            .foregroundStyle(.secondary)
                        Button("Choose…") { model.chooseRecordingDirectory() }
                    }
                }
                Text("Recordings are explicit, output-only asciinema .cast files. Keystrokes and credentials are never captured as input events.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }.formStyle(.grouped).scrollContentBackground(.hidden)
    }

    private var privacySettings: some View {
        Form {
            Section("Local data") {
                Label("Terminal contents are saved only during an explicit recording. Credentials are encrypted in SunShell's local vault.",
                      systemImage: "lock.shield")
                Text("Workspace data, connection profiles and recordings stay on this Mac. Workspace exports never include credential values.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }.formStyle(.grouped).scrollContentBackground(.hidden)
    }

    private func settingsPage<Content: View>(_ title: LocalizedStringKey, subtitle: LocalizedStringKey,
                                             @ViewBuilder content: () -> Content) -> some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: SunShellSpacing.xSmall) {
                Text(title).font(.system(size: 20, weight: .semibold))
                Text(subtitle).font(.system(size: 12)).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, minHeight: LayoutMetrics.pageHeaderHeight,
                   alignment: .leading)
            .padding(.horizontal, SunShellSpacing.page)
            Rectangle().fill(theme.separator(for: colorScheme)).frame(height: 0.5)
            content().background(theme.canvasBackground(for: colorScheme))
        }
    }

    private var accentColorBinding: Binding<Color> {
        Binding(
            get: {
                let fallback = theme.definition.interfacePalette(for: colorScheme).accent
                return Color(nsColor: NSColor(terminalHex: appearance.customAccentHex ?? fallback) ?? .controlAccentColor)
            },
            set: { appearance.setCustomAccent(NSColor($0)) }
        )
    }

    private var backgroundOpacityBinding: Binding<Double> {
        Binding(
            get: { appearance.backgroundOpacity },
            set: { appearance.setBackgroundOpacity($0) }
        )
    }

    private var backgroundBlurEnabledBinding: Binding<Bool> {
        Binding(
            get: { appearance.backgroundBlurEnabled },
            set: { appearance.setBackgroundBlurEnabled($0) }
        )
    }

    private var backgroundImageOpacityBinding: Binding<Double> {
        Binding(
            get: { appearance.backgroundImageOpacity },
            set: { appearance.setBackgroundImageOpacity($0) }
        )
    }

    private var backgroundImageModeBinding: Binding<TerminalBackgroundImageMode> {
        Binding(
            get: { appearance.backgroundImageMode },
            set: { appearance.setBackgroundImageMode($0) }
        )
    }

    private var terminalPreviewTheme: TerminalTheme {
        colorScheme == .dark
            ? model.terminalAppearanceProfile.darkTheme
            : model.terminalAppearanceProfile.lightTheme
    }

    private var terminalPreviewForeground: Color {
        Color(nsColor: NSColor(terminalHex: terminalPreviewTheme.foreground) ?? .textColor)
    }

    private var terminalPreviewBackground: Color {
        Color(nsColor: NSColor(terminalHex: terminalPreviewTheme.background) ?? .black)
            .opacity(TerminalAppearance.effectiveBackgroundOpacity(appearance.backgroundOpacity))
    }
}

private struct ThemePickerCard: View {
    @Environment(\.sunShellTheme) private var currentTheme
    @Environment(\.colorScheme) private var colorScheme
    let definition: AppThemeDefinition
    let selected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 7) {
                HStack(spacing: 6) {
                    Text(LocalizedStringKey(definition.nameKey))
                        .font(.system(size: 11, weight: .semibold))
                    Spacer()
                    if selected {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(currentTheme.accent(for: colorScheme))
                    }
                }
                HStack(spacing: 5) {
                    palettePreview(definition.light, terminal: definition.terminalLight)
                    palettePreview(definition.dark, terminal: definition.terminalDark)
                }
            }
            .padding(9)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                selected ? currentTheme.selectionFill(for: colorScheme) : currentTheme.fieldFill(for: colorScheme),
                in: RoundedRectangle(cornerRadius: 7)
            )
            .overlay {
                RoundedRectangle(cornerRadius: 7)
                    .stroke(
                        selected ? currentTheme.accent(for: colorScheme) : currentTheme.separator(for: colorScheme),
                        lineWidth: selected ? 1.5 : 0.5
                    )
            }
        }
        .buttonStyle(SunShellInteractiveButtonStyle(
            role: .card,
            selected: selected
        ))
        .accessibilityLabel(Text(LocalizedStringKey(definition.nameKey)))
        .accessibilityValue(Text(selected ? "Selected" : "Not selected"))
    }

    private func palettePreview(_ palette: InterfacePalette,
                                terminal: TerminalPaletteSpecification) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                color(palette.sidebar).frame(width: 18)
                color(palette.canvas)
                    .overlay(alignment: .center) {
                        RoundedRectangle(cornerRadius: 2).fill(color(palette.raised))
                            .frame(width: 25, height: 9)
                    }
            }
            .frame(height: 20)
            HStack(spacing: 2) {
                ForEach(Array(terminal.anchors.enumerated()), id: \.offset) { _, value in
                    color(value)
                }
            }
            .padding(3)
            .frame(height: 12)
            .background(color(terminal.background))
        }
        .clipShape(RoundedRectangle(cornerRadius: 4))
        .overlay(RoundedRectangle(cornerRadius: 4).stroke(color(palette.separator), lineWidth: 0.5))
    }

    private func color(_ value: String) -> Color {
        Color(nsColor: NSColor(terminalHex: value) ?? .systemPink)
    }
}

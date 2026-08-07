import AppKit
import QuickLook
import SwiftUI
import TaskShellCore

struct LocalFilesInspector: View {
    @Environment(\.sunShellTheme) private var theme
    @Environment(AppModel.self) private var model
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.openWindow) private var openWindow
    let session: TerminalSession
    @State private var pathText = ""
    @State private var searchText = ""
    @State private var sort: FileBrowserSort = .name
    @State private var sortAscending = true
    @State private var showsHiddenFiles = false
    @State private var createName = ""
    @State private var renameName = ""
    @State private var renameEntry: LocalFileEntry?
    @State private var deleteEntries: [LocalFileEntry] = []
    @State private var pendingCopyURLs: [URL] = []
    @State private var showCreate = false
    @State private var showCopyConflict = false
    @State private var quickLookURL: URL?
    @State private var draggedLocalURLs: [URL] = []
    @State private var selectionAnchorID: String?
    @State private var lastRowClick: FileBrowserRowClick<String>?

    var body: some View {
        VStack(spacing: 0) {
            browserToolbar
            if state.isLoading, state.entries.isEmpty {
                ProgressView("Loading local files…")
                    .padding(.top, 36).frame(maxWidth: .infinity, alignment: .top)
            } else if let error = state.error, state.entries.isEmpty {
                InspectorEmptyState(
                    title: "Could not load local files",
                    systemImage: "exclamationmark.triangle",
                    description: LocalizedStringKey(error),
                    actionTitle: "Retry",
                    action: { refresh() }
                )
            } else {
                fileList
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .task(id: session.id) {
            await model.localFiles.activate(
                sessionID: session.id,
                terminalDirectories: model.activeLocalDirectoryCandidates
            )
            pathText = state.currentURL?.path ?? ""
        }
        .onChange(of: model.activeLocalDirectory) { _, directory in
            Task {
                await model.localFiles.synchronizeTerminalDirectory(directory, sessionID: session.id)
            }
        }
        .onChange(of: state.currentURL) { _, url in pathText = url?.path ?? "" }
        .onDisappear { model.localFiles.deactivate(sessionID: session.id) }
        .alert("New folder", isPresented: $showCreate) {
            TextField("Folder name", text: $createName)
            Button("Cancel", role: .cancel) {}
            Button("Create") { createDirectory() }.disabled(createName.isEmpty)
        }
        .alert("Rename", isPresented: Binding(
            get: { renameEntry != nil },
            set: { if !$0 { renameEntry = nil } }
        )) {
            TextField("New name", text: $renameName)
            Button("Cancel", role: .cancel) { renameEntry = nil }
            Button("Rename") { rename() }.disabled(renameName.isEmpty)
        }
        .confirmationDialog(
            deleteTitle,
            isPresented: Binding(
                get: { !deleteEntries.isEmpty },
                set: { if !$0 { deleteEntries = [] } }
            ),
            titleVisibility: .visible
        ) {
            Button("Move to Trash", role: .destructive) { moveToTrash() }
            Button("Cancel", role: .cancel) { deleteEntries = [] }
        } message: {
            Text("The selected items can be restored from the Trash.")
        }
        .confirmationDialog("Items already exist", isPresented: $showCopyConflict,
                            titleVisibility: .visible) {
            Button("Replace", role: .destructive) { copyPending(policy: .replace) }
            Button("Keep Both") { copyPending(policy: .keepBoth) }
            Button("Cancel", role: .cancel) { pendingCopyURLs = [] }
        } message: {
            Text("One or more names already exist in this folder.")
        }
        .quickLookPreview($quickLookURL)
    }

    private var state: LocalFileBrowserState { model.localFiles.state(for: session.id) }

    private var browserToolbar: some View {
        VStack(spacing: 7) {
            HStack {
                Label("Local files", systemImage: "folder").font(.headline)
                Spacer()
                SunShellIconButton(
                    symbol: state.isFollowingTerminal ? "link" : "link.badge.plus",
                    help: state.isFollowingTerminal
                        ? "Following terminal directory" : "Follow terminal directory"
                ) {
                    Task {
                        await model.localFiles.resumeFollowing(
                            sessionID: session.id,
                            terminalDirectories: model.activeLocalDirectoryCandidates
                        )
                    }
                }
                .disabled(state.isFollowingTerminal)
                SunShellIconButton(symbol: "folder.badge.plus", help: "New folder") {
                    createName = ""
                    showCreate = true
                }
                SunShellIconButton(symbol: "arrow.clockwise", help: "Refresh") {
                    refresh()
                }
                SunShellIconMenu(symbol: "ellipsis.circle", help: "File actions") {
                    Picker("Sort by", selection: $sort) {
                        Text("Name").tag(FileBrowserSort.name)
                        Text("Modified").tag(FileBrowserSort.modified)
                        Text("Size").tag(FileBrowserSort.size)
                    }
                    Button(sortAscending ? "Sort descending" : "Sort ascending") {
                        sortAscending.toggle()
                    }
                    Divider()
                    Toggle("Show hidden files", isOn: $showsHiddenFiles)
                    if !selectedEntries.isEmpty {
                        Divider()
                        Button("Open") { open(selectedEntries) }
                        Button("Reveal in Finder") { reveal(selectedEntries) }
                        Button("Copy local path") { copyPaths(selectedEntries) }
                        Button("Move to Trash", role: .destructive) { deleteEntries = selectedEntries }
                    }
                }
            }
            HStack(spacing: 6) {
                SunShellIconButton(symbol: "chevron.left", help: "Back") { goBack() }
                    .disabled(!state.canGoBack)
                SunShellIconButton(symbol: "chevron.right", help: "Forward") { goForward() }
                    .disabled(!state.canGoForward)
                SunShellIconButton(symbol: "chevron.up", help: "Parent folder") { goParent() }
                    .disabled(state.currentURL?.path == "/")
                SunShellIconButton(symbol: "house", help: "Home folder") { goHome() }
                    .disabled(state.currentURL == FileManager.default.homeDirectoryForCurrentUser)
                TextField("Local path", text: $pathText).textFieldStyle(.roundedBorder)
                    .onSubmit { navigate(pathText) }
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 3) {
                    ForEach(Array(breadcrumbs.enumerated()), id: \.offset) { index, crumb in
                        if index > 0 {
                            Image(systemName: "chevron.right")
                                .font(.system(size: 7)).foregroundStyle(.tertiary)
                        }
                        Button(crumb.name) { navigate(crumb.url) }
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
            if !state.isFollowingTerminal {
                HStack(spacing: 5) {
                    Image(systemName: "link.badge.plus")
                    Text("Browsing independently")
                    Spacer()
                    Button("Follow Terminal") {
                        Task {
                            await model.localFiles.resumeFollowing(
                                sessionID: session.id,
                                terminalDirectories: model.activeLocalDirectoryCandidates
                            )
                        }
                    }
                    .buttonStyle(.link)
                }
                .font(.caption2).foregroundStyle(.secondary)
            }
            if let error = state.error, !state.entries.isEmpty {
                HStack(alignment: .firstTextBaseline) {
                    Text(error).font(.caption2).foregroundStyle(.red).lineLimit(2)
                    Spacer()
                    Button("Retry") { refresh() }.buttonStyle(.link).font(.caption2)
                }
            }
        }
        .padding(12)
    }

    private var fileList: some View {
        List(selection: Binding(
            get: { state.selection },
            set: { model.localFiles.setSelection($0, sessionID: session.id) }
        )) {
            ForEach(visibleEntries) { entry in
                fileRow(entry)
                    .sunShellInteractiveRow(selected: state.selection.contains(entry.id))
                    .tag(entry.id)
                    .contentShape(Rectangle())
                    .highPriorityGesture(
                        TapGesture().onEnded { handleRowClick(entry) }
                    )
                    .onDrag {
                        draggedLocalURLs = contextEntries(for: entry).map(\.url)
                        return NSItemProvider(object: entry.url as NSURL)
                    }
                    .dropDestination(for: URL.self) { _, _ in
                        guard entry.isDirectory, !draggedLocalURLs.isEmpty else { return false }
                        let moving = state.entries.filter { draggedLocalURLs.contains($0.url) }
                        draggedLocalURLs = []
                        Task {
                            do {
                                try await model.localFiles.move(moving, into: entry.url, sessionID: session.id)
                            } catch { model.banner = error.localizedDescription }
                        }
                        return true
                    }
                    .contextMenu { contextMenu(for: entry) }
            }
        }
        .listStyle(.plain)
        .overlay(alignment: .top) {
            if state.entries.isEmpty {
                InspectorEmptyState(
                    title: "Empty folder",
                    systemImage: "folder",
                    description: "Drag files here or create a new folder."
                )
            } else if visibleEntries.isEmpty {
                InspectorEmptyState(
                    title: "No matching files",
                    systemImage: "magnifyingglass",
                    description: "Change the filter or hidden-file setting."
                )
            }
        }
        .dropDestination(for: URL.self) { urls, _ in
            beginCopy(urls)
            return !urls.isEmpty
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            HStack {
                Text("\(visibleEntries.count) item(s)")
                if !state.selection.isEmpty { Text("· \(state.selection.count) selected") }
                Spacer()
                if state.isLoading { ProgressView().controlSize(.mini) }
            }
            .font(.caption2).foregroundStyle(.secondary)
            .padding(.horizontal, 10).frame(height: 24)
            .background(theme.inspectorBackground(for: colorScheme))
        }
    }

    private func fileRow(_ entry: LocalFileEntry) -> some View {
        FileBrowserRow(
            icon: icon(entry),
            name: entry.name,
            leadingDetail: size(entry),
            trailingDetail: modified(entry),
            isDirectory: entry.isDirectory
        )
    }

    @ViewBuilder
    private func contextMenu(for entry: LocalFileEntry) -> some View {
        let entries = contextEntries(for: entry)
        if entry.isDirectory {
            Button("Open") { open(entries) }
        } else {
            if entries.count == 1, FileBrowserTextEditing.supports(entry.name) {
                Button("Edit with Vim/Vi") { editInTerminal(entry) }
            }
            Button("Open with Default App") { open(entries) }
        }
        if entries.count == 1 {
            Button("Quick Look") { quickLookURL = entry.url }
        }
        Button("Reveal in Finder") { reveal(entries) }
        Button("Copy local path") { copyPaths(entries) }
        if entry.kind == .file, entries.count == 1 {
            Button("Attach to AI") { model.attachLocalFileToAI(entry.url) }
        }
        if entries.count == 1 {
            Button("Rename") { renameEntry = entry; renameName = entry.name }
        }
        Divider()
        Button("Move to Trash", role: .destructive) { deleteEntries = entries }
    }

    private var visibleEntries: [LocalFileEntry] {
        let filtered = state.entries.filter { entry in
            FileBrowserFilter.includes(
                name: entry.name,
                isHidden: entry.isHidden,
                showsHiddenFiles: showsHiddenFiles,
                searchText: searchText
            )
        }
        return filtered.sorted { lhs, rhs in
            if lhs.isDirectory != rhs.isDirectory { return lhs.isDirectory }
            let result: ComparisonResult
            switch sort {
            case .name:
                result = lhs.name.localizedStandardCompare(rhs.name)
            case .modified:
                if lhs.modifiedAt == rhs.modifiedAt {
                    result = lhs.name.localizedStandardCompare(rhs.name)
                } else {
                    result = (lhs.modifiedAt ?? .distantPast) < (rhs.modifiedAt ?? .distantPast)
                        ? .orderedAscending : .orderedDescending
                }
            case .size:
                if lhs.size == rhs.size { result = lhs.name.localizedStandardCompare(rhs.name) }
                else { result = lhs.size < rhs.size ? .orderedAscending : .orderedDescending }
            }
            return sortAscending ? result == .orderedAscending : result == .orderedDescending
        }
    }

    private var selectedEntries: [LocalFileEntry] {
        state.entries.filter { state.selection.contains($0.id) }
    }

    private var breadcrumbs: [(name: String, url: URL)] {
        guard let current = state.currentURL else { return [] }
        let components = current.pathComponents
        var result: [(String, URL)] = []
        var url = URL(fileURLWithPath: "/", isDirectory: true)
        result.append(("/", url))
        for component in components where component != "/" {
            url.append(path: component, directoryHint: .isDirectory)
            result.append((component, url))
        }
        return result
    }

    private var deleteTitle: String {
        deleteEntries.count == 1
            ? String(localized: "Move item to Trash?")
            : String(localized: "Move items to Trash?")
    }

    private func contextEntries(for entry: LocalFileEntry) -> [LocalFileEntry] {
        state.selection.contains(entry.id) ? selectedEntries : [entry]
    }

    private func openEntry(_ entry: LocalFileEntry) {
        if entry.isDirectory {
            navigate(entry.url)
        } else if FileBrowserTextEditing.supports(entry.name) {
            editInTerminal(entry)
        } else {
            NSWorkspace.shared.open(entry.url)
        }
    }

    private func handleRowClick(_ entry: LocalFileEntry) {
        let modifiers = NSEvent.modifierFlags
        let result = FileBrowserInteraction.selectionAfterClick(
            entry.id,
            orderedIDs: visibleEntries.map(\.id),
            currentIDs: state.selection,
            anchorID: selectionAnchorID,
            togglesSelection: modifiers.contains(.command),
            extendsRange: modifiers.contains(.shift)
        )
        model.localFiles.setSelection(result.ids, sessionID: session.id)
        selectionAnchorID = result.anchorID

        let uptime = ProcessInfo.processInfo.systemUptime
        if FileBrowserInteraction.registersDoubleClick(
            entry.id,
            previous: lastRowClick,
            uptime: uptime,
            interval: NSEvent.doubleClickInterval
        ) {
            lastRowClick = nil
            openEntry(entry)
        } else {
            lastRowClick = .init(id: entry.id, uptime: uptime)
        }
    }

    private func open(_ entries: [LocalFileEntry]) {
        for entry in entries {
            if entry.isDirectory { navigate(entry.url) }
            else { NSWorkspace.shared.open(entry.url) }
        }
    }

    private func editInTerminal(_ entry: LocalFileEntry) {
        guard let editorID = model.makeFileEditorWindow(
            path: entry.url.path,
            sourceSession: session
        ) else { return }
        openWindow(id: FileEditorWindow.sceneID, value: editorID)
    }

    private func reveal(_ entries: [LocalFileEntry]) {
        NSWorkspace.shared.activateFileViewerSelecting(entries.map(\.url))
    }

    private func copyPaths(_ entries: [LocalFileEntry]) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(entries.map(\.url.path).joined(separator: "\n"), forType: .string)
    }

    private func navigate(_ url: URL) {
        Task { await model.localFiles.navigate(to: url, sessionID: session.id) }
    }

    private func navigate(_ path: String) {
        Task { await model.localFiles.navigate(to: path, sessionID: session.id) }
    }

    private func refresh() {
        Task { await model.localFiles.refresh(sessionID: session.id) }
    }

    private func goBack() {
        Task { await model.localFiles.goBack(sessionID: session.id) }
    }

    private func goForward() {
        Task { await model.localFiles.goForward(sessionID: session.id) }
    }

    private func goParent() {
        Task { await model.localFiles.goParent(sessionID: session.id) }
    }

    private func goHome() {
        Task { await model.localFiles.goHome(sessionID: session.id) }
    }

    private func createDirectory() {
        let name = createName
        createName = ""
        Task {
            do { try await model.localFiles.createDirectory(name: name, sessionID: session.id) }
            catch { model.banner = error.localizedDescription }
        }
    }

    private func rename() {
        guard let entry = renameEntry else { return }
        let name = renameName
        renameEntry = nil
        Task {
            do { try await model.localFiles.rename(entry, to: name, sessionID: session.id) }
            catch { model.banner = error.localizedDescription }
        }
    }

    private func moveToTrash() {
        let entries = deleteEntries
        deleteEntries = []
        Task {
            do { try await model.localFiles.moveToTrash(entries, sessionID: session.id) }
            catch { model.banner = error.localizedDescription }
        }
    }

    private func beginCopy(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        pendingCopyURLs = urls
        if model.localFiles.conflicts(copying: urls, sessionID: session.id).isEmpty {
            copyPending(policy: .keepBoth)
        } else {
            showCopyConflict = true
        }
    }

    private func copyPending(policy: LocalCopyConflictPolicy) {
        let urls = pendingCopyURLs
        pendingCopyURLs = []
        Task {
            do { try await model.localFiles.copy(urls, policy: policy, sessionID: session.id) }
            catch { model.banner = error.localizedDescription }
        }
    }

    private func icon(_ entry: LocalFileEntry) -> String {
        switch entry.kind {
        case .directory: "folder"
        case .symbolicLink: "link"
        case .file: "doc"
        case .other: "questionmark.square"
        }
    }

    private func size(_ entry: LocalFileEntry) -> String {
        entry.isDirectory ? String(localized: "Folder")
            : ByteCountFormatter.string(fromByteCount: entry.size, countStyle: .file)
    }

    private func modified(_ entry: LocalFileEntry) -> String {
        entry.modifiedAt?.formatted(date: .abbreviated, time: .shortened) ?? "—"
    }
}

import AppKit
import SwiftUI

private enum GitDestructiveAction: Identifiable {
    case discard(GitFileStatus)
    case deleteUntracked(GitFileStatus)
    case deleteBranch(GitBranch)

    var id: String {
        switch self {
        case .discard(let file): "discard:\(file.id)"
        case .deleteUntracked(let file): "delete:\(file.id)"
        case .deleteBranch(let branch): "branch:\(branch.id)"
        }
    }
}

struct GitInspectorView: View {
    @Environment(\.sunShellTheme) private var theme
    @Environment(AppModel.self) private var model
    @Environment(\.colorScheme) private var colorScheme
    @State private var pathText = ""
    @State private var destructiveAction: GitDestructiveAction?
    @State private var branchName = ""
    @State private var showsNewBranchPrompt = false
    @State private var showsLargeDiff = false

    var body: some View {
        @Bindable var git = model.git
        Group {
            if git.isDiscovering {
                VStack(spacing: 10) {
                    ProgressView()
                    Text("Finding Git repository…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let repository = git.repository {
                VStack(spacing: 0) {
                    repositoryHeader(repository)
                    Picker("Git view", selection: Binding(
                        get: { git.section },
                        set: { git.selectSection($0) }
                    )) {
                        Text("Changes").tag(GitInspectorSection.changes)
                        Text("History").tag(GitInspectorSection.history)
                        Text("Branches").tag(GitInspectorSection.branches)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .padding(.horizontal, 10)
                    .padding(.bottom, 8)
                    if let error = git.lastError {
                        Label(error, systemImage: "exclamationmark.triangle.fill")
                            .font(.caption2)
                            .foregroundStyle(.red)
                            .lineLimit(3)
                            .textSelection(.enabled)
                            .padding(.horizontal, 10)
                            .padding(.bottom, 7)
                    }
                    switch git.section {
                    case .changes:
                        changesView
                    case .history:
                        historyView
                    case .branches:
                        branchesView
                    }
                }
            } else {
                noRepositoryView
            }
        }
        .overlay(alignment: .bottom) {
            if let message = git.lastOperationMessage {
                Text(message)
                    .font(.caption)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(.regularMaterial, in: Capsule())
                    .padding(10)
                    .allowsHitTesting(false)
            }
        }
        .task(id: model.activeSession?.id) {
            pathText = currentDirectory
            model.synchronizeGitContext()
        }
        .onChange(of: currentDirectory) { _, value in
            if !value.isEmpty { pathText = value }
        }
        .alert("Create branch", isPresented: $showsNewBranchPrompt) {
            TextField("Branch name", text: $branchName)
            Button("Cancel", role: .cancel) { branchName = "" }
            Button("Create and switch") {
                let name = branchName
                branchName = ""
                Task { await model.git.createBranch(named: name) }
            }
            .disabled(model.git.isMutating)
        }
        .confirmationDialog(
            destructiveTitle,
            isPresented: Binding(
                get: { destructiveAction != nil },
                set: { if !$0 { destructiveAction = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("Continue", role: .destructive) {
                performDestructiveAction()
            }
            .disabled(model.git.isMutating)
            Button("Cancel", role: .cancel) { destructiveAction = nil }
        } message: {
            Text(destructiveMessage)
        }
        .sheet(isPresented: $showsLargeDiff) {
            LargeGitDiffView(
                title: model.git.selectedChange?.file.path ?? String(localized: "Diff"),
                document: model.git.largeDiff,
                isLoading: model.git.isLoadingLargeDiff
            )
        }
        .onChange(of: showsLargeDiff) { _, visible in
            if visible { model.git.loadLargeDiff() }
        }
    }

    private func repositoryHeader(_ repository: GitRepository) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 7) {
                Image(systemName: repository.isRemote ? "network" : "externaldrive")
                    .foregroundStyle(theme.accent(for: colorScheme))
                VStack(alignment: .leading, spacing: 1) {
                    Text(URL(fileURLWithPath: repository.root).lastPathComponent)
                        .font(.system(size: 12, weight: .semibold))
                        .lineLimit(1)
                    Text(repository.root)
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: 4)
                if model.git.isRefreshing || model.git.isMutating {
                    ProgressView().controlSize(.mini)
                }
                Button { model.git.refresh() } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.plain)
                .help("Refresh Git status")
                .disabled(model.git.isMutating)
            }
            HStack(spacing: 8) {
                Label(model.git.status.branch.name ?? String(localized: "Detached HEAD"),
                      systemImage: "point.topleft.down.to.point.bottomright.curvepath")
                    .font(.caption.weight(.medium))
                    .lineLimit(1)
                if model.git.status.branch.ahead > 0 {
                    Label("\(model.git.status.branch.ahead)", systemImage: "arrow.up")
                        .font(.caption2)
                }
                if model.git.status.branch.behind > 0 {
                    Label("\(model.git.status.branch.behind)", systemImage: "arrow.down")
                        .font(.caption2)
                }
                Spacer()
                Text("\(model.git.status.changeCount) changes")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(10)
    }

    private var changesView: some View {
        VStack(spacing: 0) {
            gitOperationToolbar
            VSplitView {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 9) {
                        changeGroup(
                            title: "Conflicts",
                            files: model.git.status.conflicts,
                            area: .workingTree,
                            tint: .red
                        )
                        changeGroup(
                            title: "Staged",
                            files: model.git.status.staged,
                            area: .staged,
                            tint: .green
                        )
                        changeGroup(
                            title: "Changes",
                            files: model.git.status.workingTree,
                            area: .workingTree,
                            tint: .orange
                        )
                        changeGroup(
                            title: "Untracked",
                            files: model.git.status.untracked,
                            area: .workingTree,
                            tint: .blue
                        )
                        if model.git.status.files.isEmpty {
                            ContentUnavailableView(
                                "Working tree clean",
                                systemImage: "checkmark.circle",
                                description: Text("There are no staged or unstaged changes.")
                            )
                            .padding(.top, 24)
                        }
                    }
                    .padding(8)
                }
                .frame(minHeight: 150)
                diffView
                    .frame(minHeight: 170)
            }
            commitBar
        }
    }

    private var gitOperationToolbar: some View {
        HStack(spacing: 7) {
            Button("Stage All") { Task { await model.git.stageAll() } }
                .disabled(model.git.status.files.isEmpty || model.git.isMutating)
            Button("Unstage All") { Task { await model.git.unstageAll() } }
                .disabled(model.git.status.staged.isEmpty || model.git.isMutating)
            Spacer()
            Button { Task { await model.git.fetchAll() } } label: {
                Image(systemName: "arrow.down.to.line.compact")
            }
            .help("Fetch all remotes")
            .disabled(model.git.isMutating)
            Button { Task { await model.git.pullFastForwardOnly() } } label: {
                Image(systemName: "arrow.down.circle")
            }
            .help("Pull (fast-forward only)")
            .disabled(model.git.status.branch.upstream == nil || model.git.isMutating)
            pushControl
        }
        .buttonStyle(.borderless)
        .controlSize(.small)
        .padding(.horizontal, 9)
        .frame(height: 32)
        .background(theme.raisedFill(for: colorScheme).opacity(0.45))
    }

    @ViewBuilder private var pushControl: some View {
        if model.git.status.branch.upstream != nil {
            Button { Task { await model.git.push() } } label: {
                Image(systemName: "arrow.up.circle")
            }
            .help("Push")
            .disabled(model.git.isMutating)
        } else {
            Menu {
                if model.git.remotes.isEmpty {
                    Text("No remotes")
                } else {
                    ForEach(model.git.remotes, id: \.self) { remote in
                        Button(remote + (remote == "origin" ? " (default)" : "")) {
                            Task { await model.git.push(remote: remote) }
                        }
                    }
                }
            } label: {
                Image(systemName: "arrow.up.circle")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("Push and set upstream")
            .disabled(model.git.isMutating)
        }
    }

    @ViewBuilder
    private func changeGroup(
        title: LocalizedStringKey,
        files: [GitFileStatus],
        area: GitChangeArea,
        tint: Color
    ) -> some View {
        if !files.isEmpty {
            VStack(alignment: .leading, spacing: 3) {
                HStack {
                    Text(title)
                        .font(.caption.weight(.semibold))
                    Text("\(files.count)")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .padding(.horizontal, 5)
                ForEach(files) { file in
                    changeRow(file, area: area, tint: tint)
                }
            }
        }
    }

    private func changeRow(
        _ file: GitFileStatus,
        area: GitChangeArea,
        tint: Color
    ) -> some View {
        let selection = GitChangeSelection(file: file, area: area)
        let selected = model.git.selectedChange?.file.path == file.path
            && model.git.selectedChange?.area == area
        return HStack(spacing: 4) {
            Button {
                model.git.selectChange(selection)
            } label: {
                HStack(spacing: 7) {
                    Text(changeCode(file, area: area))
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .foregroundStyle(tint)
                        .frame(width: 15)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(URL(fileURLWithPath: file.path).lastPathComponent)
                            .lineLimit(1)
                        Text(file.path)
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    Spacer(minLength: 4)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            fileAction(file, area: area)
        }
        .padding(.horizontal, 6)
        .frame(height: 35)
        .background(
            selected ? theme.selectionFill(for: colorScheme) : .clear,
            in: RoundedRectangle(cornerRadius: 6)
        )
        .contextMenu {
            if area == .staged {
                Button("Unstage") { Task { await model.git.unstage(file) } }
            } else if file.isUntracked {
                Button("Stage") { Task { await model.git.stage(file) } }
                Button("Delete…", role: .destructive) {
                    destructiveAction = .deleteUntracked(file)
                }
            } else {
                Button("Stage") { Task { await model.git.stage(file) } }
                Button("Discard changes…", role: .destructive) {
                    destructiveAction = .discard(file)
                }
            }
        }
        .disabled(model.git.isMutating)
    }

    @ViewBuilder private func fileAction(_ file: GitFileStatus, area: GitChangeArea) -> some View {
        if area == .staged {
            Button { Task { await model.git.unstage(file) } } label: {
                Image(systemName: "minus")
            }
            .buttonStyle(.plain)
            .help("Unstage file")
        } else {
            Button { Task { await model.git.stage(file) } } label: {
                Image(systemName: "plus")
            }
            .buttonStyle(.plain)
            .help("Stage file")
        }
    }

    private var diffView: some View {
        VStack(spacing: 0) {
            HStack {
                if let selection = model.git.selectedChange {
                    Text(selection.file.path)
                        .font(.caption.weight(.semibold))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                    if !model.git.diff.hunks.isEmpty,
                       !model.git.diff.isTruncated,
                       !selection.file.isConflicted {
                        Menu {
                            ForEach(model.git.diff.hunks) { hunk in
                                Button(hunk.header) {
                                    Task {
                                        if selection.area == .staged {
                                            await model.git.unstageHunk(hunk)
                                        } else {
                                            await model.git.stageHunk(hunk)
                                        }
                                    }
                                }
                            }
                        } label: {
                            Label(
                                selection.area == .staged ? "Unstage Hunk" : "Stage Hunk",
                                systemImage: "square.stack.3d.up"
                            )
                        }
                        .menuStyle(.borderlessButton)
                        .fixedSize()
                    }
                    Button { showsLargeDiff = true } label: {
                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                    }
                    .buttonStyle(.plain)
                    .help("Open large read-only diff")
                } else {
                    Text("Select a changed file")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                }
            }
            .padding(.horizontal, 9)
            .frame(height: 30)
            .background(theme.raisedFill(for: colorScheme).opacity(0.45))
            if model.git.isLoadingDiff {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if model.git.diff.patch.isEmpty {
                Text(model.git.selectedChange == nil
                     ? "Choose a file to inspect its diff."
                     : "No textual diff is available.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                GitDiffTextView(document: model.git.diff, maximumLineCount: 5_000)
            }
        }
    }

    private var commitBar: some View {
        VStack(spacing: 7) {
            TextField("Commit message", text: Binding(
                get: { model.git.commitMessage },
                set: { model.git.commitMessage = $0 }
            ), axis: .vertical)
            .lineLimit(2...4)
            HStack {
                if let error = model.git.lastError {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption2)
                        .foregroundStyle(.red)
                        .lineLimit(2)
                }
                Spacer()
                Button("Commit") { Task { await model.git.commit() } }
                    .buttonStyle(.borderedProminent)
                    .disabled(
                        model.git.status.staged.isEmpty
                            || model.git.commitMessage.trimmingCharacters(
                                in: .whitespacesAndNewlines
                            ).isEmpty
                            || model.git.isMutating
                    )
            }
        }
        .padding(9)
        .background(theme.raisedFill(for: colorScheme).opacity(0.5))
    }

    private var historyView: some View {
        VSplitView {
            ScrollView {
                LazyVStack(spacing: 2) {
                    ForEach(model.git.commits) { commit in
                        Button {
                            model.git.selectCommit(commit)
                        } label: {
                            HStack(alignment: .top, spacing: 8) {
                                Circle()
                                    .fill(theme.accent(for: colorScheme))
                                    .frame(width: 7, height: 7)
                                    .padding(.top, 5)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(commit.subject)
                                        .font(.caption.weight(.medium))
                                        .lineLimit(2)
                                    HStack {
                                        Text(commit.shortHash).monospaced()
                                        Text(commit.authorName)
                                        if let date = commit.authoredAt {
                                            Text(date, style: .relative)
                                        }
                                    }
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                }
                                Spacer()
                            }
                            .padding(7)
                            .contentShape(Rectangle())
                            .background(
                                model.git.selectedCommitID == commit.hash
                                    ? theme.selectionFill(for: colorScheme) : .clear,
                                in: RoundedRectangle(cornerRadius: 6)
                            )
                        }
                        .buttonStyle(.plain)
                    }
                    if model.git.hasMoreHistory {
                        Button("Load 100 more") { model.git.loadMoreHistory() }
                            .padding(10)
                    }
                }
                .padding(7)
            }
            .frame(minHeight: 180)
            ScrollView([.horizontal, .vertical]) {
                VStack(alignment: .leading, spacing: 8) {
                    if model.git.commitDetailIsTruncated {
                        Text("Commit patch was truncated for performance.")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Text(model.git.commitDetail.isEmpty
                         ? String(localized: "Select a commit to inspect its patch.")
                         : model.git.commitDetail)
                        .font(.system(size: 10, design: .monospaced))
                        .textSelection(.enabled)
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .topLeading)
            }
            .frame(minHeight: 170)
        }
    }

    private var branchesView: some View {
        VStack(spacing: 0) {
            HStack {
                Button("New Branch") {
                    branchName = ""
                    showsNewBranchPrompt = true
                }
                .disabled(model.git.isMutating)
                Spacer()
                Button("Fetch All") { Task { await model.git.fetchAll() } }
                    .disabled(model.git.isMutating)
            }
            .controlSize(.small)
            .padding(9)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 3) {
                    branchGroup(
                        title: "Local Branches",
                        values: model.git.branches.filter { !$0.isRemote }
                    )
                    branchGroup(
                        title: "Remote Branches",
                        values: model.git.branches.filter(\.isRemote)
                    )
                }
                .padding(8)
            }
        }
    }

    @ViewBuilder
    private func branchGroup(title: LocalizedStringKey, values: [GitBranch]) -> some View {
        if !values.isEmpty {
            Text(title)
                .font(.caption.weight(.semibold))
                .padding(.horizontal, 5)
                .padding(.top, 5)
            ForEach(values) { branch in
                Button {
                    Task { await model.git.switchBranch(branch) }
                } label: {
                    HStack(spacing: 7) {
                        Image(systemName: branch.isCurrent
                              ? "checkmark.circle.fill" : "arrow.triangle.branch")
                            .foregroundStyle(
                                branch.isCurrent ? theme.accent(for: colorScheme) : .secondary
                            )
                        VStack(alignment: .leading, spacing: 2) {
                            Text(branch.shortName)
                                .font(.caption.weight(branch.isCurrent ? .semibold : .regular))
                            HStack(spacing: 6) {
                                Text(String(branch.oid.prefix(8))).monospaced()
                                if branch.ahead > 0 { Text("↑\(branch.ahead)") }
                                if branch.behind > 0 { Text("↓\(branch.behind)") }
                                Text(branch.subject).lineLimit(1)
                            }
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        }
                        Spacer()
                    }
                    .padding(7)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(branch.isCurrent || model.git.isMutating)
                .contextMenu {
                    Button(branch.isRemote ? "Create tracking branch" : "Switch") {
                        Task { await model.git.switchBranch(branch) }
                    }
                    .disabled(branch.isCurrent)
                    if !branch.isRemote && !branch.isCurrent {
                        Divider()
                        Button("Safe Delete…", role: .destructive) {
                            destructiveAction = .deleteBranch(branch)
                        }
                    }
                }
            }
        }
    }

    private var noRepositoryView: some View {
        VStack(spacing: 12) {
            Image(systemName: "arrow.triangle.branch")
                .font(.system(size: 32, weight: .light))
                .foregroundStyle(.tertiary)
            Text("No Git repository")
                .font(.title3.weight(.semibold))
            Text("SunShell follows the active terminal directory. Enter a repository or provide a path below.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            HStack {
                TextField("Working directory", text: $pathText)
                    .textFieldStyle(.roundedBorder)
                if model.activeSession?.kind == .local {
                    Button { chooseLocalDirectory() } label: {
                        Image(systemName: "folder")
                    }
                }
            }
            Button("Use This Path") {
                model.setGitDirectoryOverride(pathText)
            }
            .buttonStyle(.borderedProminent)
            if let error = model.git.lastError {
                Text(error)
                    .font(.caption2)
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
            }
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    private var currentDirectory: String {
        guard let session = model.activeSession else { return "" }
        return model.git.directoryOverride(for: session.id)
            ?? model.runtimes.currentDirectory(for: session.id)
            ?? session.directoryIntent
            ?? (session.kind == .local
                ? FileManager.default.homeDirectoryForCurrentUser.path : "~")
    }

    private func chooseLocalDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let path = panel.url?.path {
            pathText = path
            model.setGitDirectoryOverride(path)
        }
    }

    private func changeCode(_ file: GitFileStatus, area: GitChangeArea) -> String {
        if file.isUntracked { return "?" }
        if file.isConflicted { return "!" }
        return String(area == .staged ? file.indexCode : file.workTreeCode)
    }

    private var destructiveTitle: String {
        switch destructiveAction {
        case .discard:
            String(localized: "Discard working-tree changes?")
        case .deleteUntracked:
            String(localized: "Delete this untracked file?")
        case .deleteBranch:
            String(localized: "Delete this branch?")
        case nil:
            ""
        }
    }

    private var destructiveMessage: String {
        switch destructiveAction {
        case .discard(let file):
            String(localized: "\(file.path) will be restored from the index. This cannot be undone.")
        case .deleteUntracked(let file):
            String(localized: "\(file.path) is not tracked by Git and will be permanently deleted.")
        case .deleteBranch(let branch):
            String(localized: "Git will use safe deletion for \(branch.shortName) and refuse if it is not merged.")
        case nil:
            ""
        }
    }

    private func performDestructiveAction() {
        let action = destructiveAction
        destructiveAction = nil
        Task {
            switch action {
            case .discard(let file):
                await model.git.discardWorkingChanges(file)
            case .deleteUntracked(let file):
                await model.git.deleteUntrackedFile(file)
            case .deleteBranch(let branch):
                await model.git.deleteBranch(branch)
            case nil:
                break
            }
        }
    }
}

private struct GitDiffTextView: View {
    let document: GitDiffDocument
    var maximumLineCount: Int?

    var body: some View {
        ScrollView([.horizontal, .vertical]) {
            LazyVStack(alignment: .leading, spacing: 0) {
                if isLimited {
                    Text("Diff output was truncated for performance.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .padding(7)
                }
                if document.isBinary {
                    Text("Binary file; patch contents are not displayed.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .padding(7)
                }
                ForEach(visibleLines) { line in
                    Text(line.text.isEmpty ? " " : line.text)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(foreground(line.kind))
                        .padding(.horizontal, 7)
                        .frame(minHeight: 16, alignment: .leading)
                        .background(background(line.kind))
                }
            }
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .topLeading)
        }
    }

    private var visibleLines: ArraySlice<GitDiffLine> {
        document.lines.prefix(maximumLineCount ?? document.lines.count)
    }

    private var isLimited: Bool {
        if document.isTruncated { return true }
        guard let maximumLineCount else { return false }
        return document.lines.count > maximumLineCount
    }

    private func foreground(_ kind: GitDiffLine.Kind) -> Color {
        switch kind {
        case .addition: .green
        case .deletion: .red
        case .hunk: .cyan
        case .metadata: .secondary
        case .context: .primary
        }
    }

    private func background(_ kind: GitDiffLine.Kind) -> Color {
        switch kind {
        case .addition: Color.green.opacity(0.08)
        case .deletion: Color.red.opacity(0.08)
        case .hunk: Color.cyan.opacity(0.08)
        case .metadata, .context: .clear
        }
    }
}

private struct LargeGitDiffView: View {
    @Environment(\.dismiss) private var dismiss
    let title: String
    let document: GitDiffDocument
    let isLoading: Bool

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(title)
                    .font(.headline)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            .padding(12)
            Divider()
            if isLoading {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if document.patch.isEmpty {
                Text("No textual diff is available.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                GitDiffTextView(document: document, maximumLineCount: nil)
            }
        }
        .frame(minWidth: 760, minHeight: 560)
    }
}

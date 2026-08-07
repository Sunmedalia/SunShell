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
    @State private var changeSearch = ""
    @State private var branchSearch = ""
    @State private var changeDisplayLimit = 500
    @State private var branchDisplayLimit = 500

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
        .onChange(of: model.git.repository?.id) { _, _ in
            changeSearch = ""
            branchSearch = ""
            changeDisplayLimit = 500
            branchDisplayLimit = 500
            model.git.filterChanges(matching: "")
            model.git.filterBranches(matching: "")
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
            if visible {
                model.git.loadLargeDiff()
            } else {
                model.git.cancelLargeDiff()
            }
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
                if let sessionID = model.activeSession?.id,
                   model.git.isDirectoryPinned(for: sessionID) {
                    Button {
                        model.resumeGitDirectoryFollowing()
                    } label: {
                        Image(systemName: "pin.slash")
                    }
                    .buttonStyle(SunShellInteractiveButtonStyle(role: .icon))
                    .help("Resume following terminal directory")
                }
                if model.git.isRefreshing || model.git.isMutating {
                    ProgressView().controlSize(.mini)
                }
                Button { model.git.refresh() } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(SunShellInteractiveButtonStyle(role: .icon))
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
            if let sessionID = model.activeSession?.id,
               model.git.isDirectoryPinned(for: sessionID) {
                Label("Pinned Git directory", systemImage: "pin.fill")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(10)
    }

    private var changesView: some View {
        VStack(spacing: 0) {
            gitOperationToolbar
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                TextField("Filter changed files", text: $changeSearch)
                    .textFieldStyle(.plain)
                    .onChange(of: changeSearch) { _, value in
                        changeDisplayLimit = 500
                        model.git.filterChanges(matching: value)
                    }
                if !changeSearch.isEmpty {
                    Button {
                        changeSearch = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                    }
                    .buttonStyle(SunShellInteractiveButtonStyle(role: .icon))
                    .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 10)
            .frame(height: 30)
            .background(theme.raisedFill(for: colorScheme).opacity(0.25))
            VSplitView {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 9) {
                        changeGroup(
                            title: "Conflicts",
                            files: visibleConflicts,
                            totalCount: model.git.filteredStatus.conflicts.count,
                            area: .workingTree,
                            tint: .red
                        )
                        changeGroup(
                            title: "Staged",
                            files: visibleStaged,
                            totalCount: model.git.filteredStatus.staged.count,
                            area: .staged,
                            tint: .green
                        )
                        changeGroup(
                            title: "Changes",
                            files: visibleWorkingTree,
                            totalCount: model.git.filteredStatus.workingTree.count,
                            area: .workingTree,
                            tint: .orange
                        )
                        changeGroup(
                            title: "Untracked",
                            files: visibleUntracked,
                            totalCount: model.git.filteredStatus.untracked.count,
                            area: .workingTree,
                            tint: .blue
                        )
                        if hasMoreFilteredChanges {
                            Button("Show 500 more") {
                                changeDisplayLimit += 500
                            }
                            .frame(maxWidth: .infinity)
                            .padding(8)
                        }
                        if model.git.filteredStatus.files.isEmpty {
                            ContentUnavailableView(
                                changeSearch.isEmpty
                                    ? String(localized: "Working tree clean")
                                    : String(localized: "No matching changes"),
                                systemImage: changeSearch.isEmpty
                                    ? "checkmark.circle" : "magnifyingglass",
                                description: Text(
                                    changeSearch.isEmpty
                                        ? String(
                                            localized:
                                                "There are no staged or unstaged changes."
                                        )
                                        : String(localized: "Try a different file filter.")
                                )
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
            .buttonStyle(SunShellInteractiveButtonStyle(role: .icon))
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
        totalCount: Int,
        area: GitChangeArea,
        tint: Color
    ) -> some View {
        if !files.isEmpty {
            VStack(alignment: .leading, spacing: 3) {
                HStack {
                    Text(title)
                        .font(.caption.weight(.semibold))
                    Text("\(totalCount)")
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
            .buttonStyle(SunShellInteractiveButtonStyle(
                role: .row,
                selected: selected
            ))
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
            .buttonStyle(SunShellInteractiveButtonStyle(role: .icon))
            .help("Unstage file")
        } else {
            Button { Task { await model.git.stage(file) } } label: {
                Image(systemName: "plus")
            }
            .buttonStyle(SunShellInteractiveButtonStyle(role: .icon))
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
                    if model.git.diff.supportsHunkOperations,
                       !model.git.diff.hunks.isEmpty {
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
                        .buttonStyle(SunShellInteractiveButtonStyle(role: .control))
                        .fixedSize()
                    }
                    Button { showsLargeDiff = true } label: {
                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                    }
                    .buttonStyle(SunShellInteractiveButtonStyle(role: .icon))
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
                        .buttonStyle(SunShellInteractiveButtonStyle(
                            role: .row,
                            selected: model.git.selectedCommitID == commit.hash
                        ))
                    }
                    if model.git.hasMoreHistory {
                        Button("Load 100 more") { model.git.loadMoreHistory() }
                            .padding(10)
                    }
                }
                .padding(7)
            }
            .frame(minHeight: 180)
            VStack(spacing: 0) {
                if model.git.commitDetailIsTruncated {
                    Text("Commit patch was truncated for performance.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .padding(7)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                GitAppKitTextView(
                    text: model.git.commitDetail.isEmpty
                        ? String(localized: "Select a commit to inspect its patch.")
                        : model.git.commitDetail,
                    highlightsDiff: true
                )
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
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                TextField("Filter branches", text: $branchSearch)
                    .textFieldStyle(.plain)
                    .onChange(of: branchSearch) { _, value in
                        branchDisplayLimit = 500
                        model.git.filterBranches(matching: value)
                    }
                if !branchSearch.isEmpty {
                    Button {
                        branchSearch = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                    }
                    .buttonStyle(SunShellInteractiveButtonStyle(role: .icon))
                    .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 10)
            .frame(height: 30)
            .background(theme.raisedFill(for: colorScheme).opacity(0.25))
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 3) {
                    branchGroup(
                        title: "Local Branches",
                        values: visibleLocalBranches
                    )
                    branchGroup(
                        title: "Remote Branches",
                        values: visibleRemoteBranches
                    )
                    if hasMoreFilteredBranches {
                        Button("Show 500 more") {
                            branchDisplayLimit += 500
                        }
                        .frame(maxWidth: .infinity)
                        .padding(8)
                    }
                    if model.git.filteredBranches.all.isEmpty, !branchSearch.isEmpty {
                        ContentUnavailableView(
                            "No matching branches",
                            systemImage: "magnifyingglass",
                            description: Text("Try a different branch filter.")
                        )
                        .padding(.top, 24)
                    }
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
                            HStack(spacing: 5) {
                                Text(branch.shortName)
                                    .font(
                                        .caption.weight(
                                            branch.isCurrent ? .semibold : .regular
                                        )
                                    )
                                if let path = branch.worktreePath,
                                   path != model.git.repository?.root {
                                    Label("Other worktree", systemImage: "rectangle.stack")
                                        .font(.system(size: 8))
                                        .foregroundStyle(.secondary)
                                        .help(path)
                                }
                            }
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
                .buttonStyle(SunShellInteractiveButtonStyle(role: .row))
                .disabled(
                    branch.isCurrent
                        || branchIsCheckedOutElsewhere(branch)
                        || model.git.isMutating
                )
                .contextMenu {
                    Button(branch.isRemote ? "Create tracking branch" : "Switch") {
                        Task { await model.git.switchBranch(branch) }
                    }
                    .disabled(branch.isCurrent || branchIsCheckedOutElsewhere(branch))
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
            if let sessionID = model.activeSession?.id,
               model.git.isDirectoryPinned(for: sessionID) {
                Button("Resume Following Terminal") {
                    model.resumeGitDirectoryFollowing()
                }
            }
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

    private var hasMoreFilteredChanges: Bool {
        let value = model.git.filteredStatus
        return value.conflicts.count
            + value.staged.count
            + value.workingTree.count
            + value.untracked.count > changeDisplayLimit
    }

    private var hasMoreFilteredBranches: Bool {
        model.git.filteredBranches.all.count > branchDisplayLimit
    }

    private var visibleConflicts: [GitFileStatus] {
        Array(model.git.filteredStatus.conflicts.prefix(changeDisplayLimit))
    }

    private var visibleStaged: [GitFileStatus] {
        limited(
            model.git.filteredStatus.staged,
            after: model.git.filteredStatus.conflicts.count,
            limit: changeDisplayLimit
        )
    }

    private var visibleWorkingTree: [GitFileStatus] {
        limited(
            model.git.filteredStatus.workingTree,
            after: model.git.filteredStatus.conflicts.count
                + model.git.filteredStatus.staged.count,
            limit: changeDisplayLimit
        )
    }

    private var visibleUntracked: [GitFileStatus] {
        limited(
            model.git.filteredStatus.untracked,
            after: model.git.filteredStatus.conflicts.count
                + model.git.filteredStatus.staged.count
                + model.git.filteredStatus.workingTree.count,
            limit: changeDisplayLimit
        )
    }

    private var visibleLocalBranches: [GitBranch] {
        Array(
            model.git.filteredBranches.local.prefix(branchDisplayLimit)
        )
    }

    private var visibleRemoteBranches: [GitBranch] {
        let localCount = model.git.filteredBranches.local.count
        let remaining = max(0, branchDisplayLimit - localCount)
        return Array(
            model.git.filteredBranches.remote.prefix(remaining)
        )
    }

    private func limited<Value>(
        _ values: [Value],
        after precedingCount: Int,
        limit: Int
    ) -> [Value] {
        let remaining = max(0, limit - precedingCount)
        return Array(values.prefix(remaining))
    }

    private func branchIsCheckedOutElsewhere(_ branch: GitBranch) -> Bool {
        guard let path = branch.worktreePath else { return false }
        return path != model.git.repository?.root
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
        VStack(spacing: 0) {
            if isLimited {
                Text("Diff output was truncated for performance.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .padding(7)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if document.isBinary {
                Text("Binary file; patch contents are not displayed.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .padding(7)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                GitAppKitTextView(text: document.patch, highlightsDiff: true)
            }
        }
    }

    private var isLimited: Bool {
        if document.isTruncated { return true }
        guard let maximumLineCount else { return false }
        return document.lines.count > maximumLineCount
    }

}

private struct LargeGitDiffView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(AppModel.self) private var model
    let title: String
    let document: GitDiffDocument
    let isLoading: Bool
    @State private var stream: GitByteStream?
    @State private var streamToken = UUID()
    @State private var streamError: String?

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(title)
                    .font(.headline)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
                if stream == nil {
                    Button("Stream Full Diff") {
                        startStreaming()
                    }
                    .disabled(isLoading)
                    .help("Stream up to 64 MB without building diff rows")
                } else {
                    Button("Back to Preview") {
                        stream?.cancel()
                        stream = nil
                    }
                }
                Button("Done") {
                    stream?.cancel()
                    dismiss()
                }
                    .keyboardShortcut(.cancelAction)
            }
            .padding(12)
            Divider()
            if let stream {
                GitStreamingTextView(stream: stream, token: streamToken)
            } else if isLoading {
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
            if let streamError {
                Text(streamError)
                    .font(.caption2)
                    .foregroundStyle(.red)
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .frame(minWidth: 760, minHeight: 560)
        .onDisappear {
            stream?.cancel()
        }
    }

    private func startStreaming() {
        streamError = nil
        Task {
            do {
                let value = try await model.git.streamSelectedDiff()
                streamToken = UUID()
                stream = value
            } catch {
                streamError = error.localizedDescription
            }
        }
    }
}

private struct GitAppKitTextView: NSViewRepresentable {
    @Environment(\.colorScheme) private var colorScheme
    let text: String
    var highlightsDiff = false

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> NSScrollView {
        Self.makeScrollView()
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        guard let textView = scrollView.documentView as? NSTextView else { return }
        let appearance = colorScheme
        guard context.coordinator.lastText != text
                || context.coordinator.lastAppearance != appearance
                || context.coordinator.lastHighlightsDiff != highlightsDiff else {
            return
        }
        context.coordinator.lastText = text
        context.coordinator.lastAppearance = appearance
        context.coordinator.lastHighlightsDiff = highlightsDiff
        textView.textStorage?.setAttributedString(
            Self.attributedText(
                text,
                highlightsDiff: highlightsDiff,
                colorScheme: appearance
            )
        )
        textView.scrollToBeginningOfDocument(nil)
    }

    fileprivate static func makeScrollView() -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
        scrollView.drawsBackground = false

        let textView = NSTextView()
        textView.isEditable = false
        textView.isSelectable = true
        textView.isRichText = true
        textView.importsGraphics = false
        textView.drawsBackground = false
        textView.textContainerInset = NSSize(width: 7, height: 7)
        textView.isHorizontallyResizable = true
        textView.isVerticallyResizable = true
        textView.autoresizingMask = [.width]
        textView.minSize = .zero
        textView.maxSize = NSSize(
            width: CGFloat.greatestFiniteMagnitude,
            height: CGFloat.greatestFiniteMagnitude
        )
        textView.textContainer?.containerSize = NSSize(
            width: CGFloat.greatestFiniteMagnitude,
            height: CGFloat.greatestFiniteMagnitude
        )
        textView.textContainer?.widthTracksTextView = false
        scrollView.documentView = textView
        return scrollView
    }

    private static func attributedText(
        _ text: String,
        highlightsDiff: Bool,
        colorScheme: ColorScheme
    ) -> NSAttributedString {
        let baseColor: NSColor = colorScheme == .dark ? .white : .textColor
        let value = NSMutableAttributedString(
            string: text,
            attributes: [
                .font: NSFont.monospacedSystemFont(ofSize: 10, weight: .regular),
                .foregroundColor: baseColor
            ]
        )
        // Large previews stay plain. NSTextView still lays them out as one
        // text storage instead of thousands of SwiftUI row views.
        guard highlightsDiff, text.utf8.count <= 2 * 1_024 * 1_024 else {
            return value
        }
        let source = text as NSString
        var location = 0
        while location < source.length {
            let range = source.lineRange(for: NSRange(location: location, length: 0))
            let line = source.substring(with: range)
            let foreground: NSColor?
            let background: NSColor?
            if line.hasPrefix("+"), !line.hasPrefix("+++") {
                foreground = .systemGreen
                background = NSColor.systemGreen.withAlphaComponent(0.08)
            } else if line.hasPrefix("-"), !line.hasPrefix("---") {
                foreground = .systemRed
                background = NSColor.systemRed.withAlphaComponent(0.08)
            } else if line.hasPrefix("@@") {
                foreground = .systemCyan
                background = NSColor.systemCyan.withAlphaComponent(0.08)
            } else {
                foreground = nil
                background = nil
            }
            if let foreground {
                value.addAttribute(.foregroundColor, value: foreground, range: range)
            }
            if let background {
                value.addAttribute(.backgroundColor, value: background, range: range)
            }
            location = NSMaxRange(range)
        }
        return value
    }

    final class Coordinator {
        var lastText: String?
        var lastAppearance: ColorScheme?
        var lastHighlightsDiff: Bool?
    }
}

private struct GitStreamingTextView: NSViewRepresentable {
    let stream: GitByteStream
    let token: UUID

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> NSScrollView {
        GitAppKitTextView.makeScrollView()
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        guard context.coordinator.token != token,
              let textView = scrollView.documentView as? NSTextView else {
            return
        }
        context.coordinator.start(
            stream: stream,
            token: token,
            textView: textView
        )
    }

    static func dismantleNSView(
        _ scrollView: NSScrollView,
        coordinator: Coordinator
    ) {
        coordinator.cancel()
    }

    @MainActor
    final class Coordinator {
        var token: UUID?
        private var task: Task<Void, Never>?
        private var cancelStream: (@Sendable () -> Void)?

        func start(
            stream: GitByteStream,
            token: UUID,
            textView: NSTextView
        ) {
            cancel()
            self.token = token
            cancelStream = stream.cancel
            textView.string = ""
            let attributes: [NSAttributedString.Key: Any] = [
                .font: NSFont.monospacedSystemFont(ofSize: 10, weight: .regular),
                .foregroundColor: NSColor.textColor
            ]
            task = Task { [weak textView] in
                var decoder = GitIncrementalUTF8Decoder()
                do {
                    for try await chunk in stream.chunks {
                        guard !Task.isCancelled, let textView else { return }
                        let value = decoder.decode(chunk)
                        if !value.isEmpty {
                            textView.textStorage?.append(
                                NSAttributedString(string: value, attributes: attributes)
                            )
                        }
                    }
                    guard let textView else { return }
                    let tail = decoder.finish()
                    if !tail.isEmpty {
                        textView.textStorage?.append(
                            NSAttributedString(string: tail, attributes: attributes)
                        )
                    }
                } catch is CancellationError {
                    return
                } catch {
                    guard let textView else { return }
                    let message = "\n\n\(error.localizedDescription)\n"
                    textView.textStorage?.append(
                        NSAttributedString(
                            string: message,
                            attributes: [
                                .font: NSFont.monospacedSystemFont(
                                    ofSize: 10,
                                    weight: .regular
                                ),
                                .foregroundColor: NSColor.systemRed
                            ]
                        )
                    )
                }
            }
        }

        func cancel() {
            task?.cancel()
            task = nil
            cancelStream?()
            cancelStream = nil
        }
    }
}

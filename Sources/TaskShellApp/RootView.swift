import AppKit
import SwiftUI
import TaskShellCore

struct RootView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.colorScheme) private var colorScheme
    @AppStorage("sidebarWidth") private var sidebarWidth = Double(LayoutMetrics.sidebarIdeal)
    @AppStorage("inspectorWidth") private var inspectorWidth = Double(LayoutMetrics.inspectorIdeal)
    var body: some View {
        @Bindable var model = model
        ZStack(alignment: .top) {
            HStack(spacing: 0) {
                if !model.focusMode {
                    SidebarView()
                        .frame(width: CGFloat(sidebarWidth))
                    ResizableDivider(width: Binding(
                        get: { CGFloat(sidebarWidth) }, set: { sidebarWidth = Double($0) }),
                        range: LayoutMetrics.sidebarMinimum...LayoutMetrics.sidebarMaximum,
                        direction: 1)
                }
                WorkspaceCanvasView().frame(maxWidth: .infinity, maxHeight: .infinity)
                if !model.focusMode, model.selectedWorkspace?.inspectorVisible == true {
                    ResizableDivider(width: Binding(
                        get: { CGFloat(inspectorWidth) }, set: { inspectorWidth = Double($0) }),
                        range: LayoutMetrics.inspectorMinimum...LayoutMetrics.inspectorMaximum,
                        direction: -1)
                    InspectorView()
                        .frame(width: CGFloat(inspectorWidth))
                }
            }
            if let notice = model.notice {
                AppNoticeView(notice: notice)
                    .padding(.top, 10)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .background(SunShellTheme.canvasBackground(for: colorScheme))
        .animation(.easeOut(duration: 0.16), value: model.notice?.id)
        .onAppear {
            sidebarWidth = Double(min(LayoutMetrics.sidebarMaximum,
                                      max(LayoutMetrics.sidebarMinimum, CGFloat(sidebarWidth))))
            inspectorWidth = Double(min(LayoutMetrics.inspectorMaximum,
                                        max(LayoutMetrics.inspectorMinimum, CGFloat(inspectorWidth))))
        }
        .toolbar { ToolbarView() }
        .sheet(isPresented: $model.showHostEditor) {
            if let draft = model.hostEditorDraft { HostEditorView(host: draft).environment(model) }
        }
        .sheet(isPresented: $model.showSSHImport) { SSHConfigImportView().environment(model) }
        .sheet(isPresented: Binding(
            get: { model.credentialPrompts.pendingRequest != nil },
            set: { if !$0, model.credentialPrompts.pendingRequest != nil { model.credentialPrompts.cancel() } }
        )) { ManagedCredentialPromptView().environment(model) }
        .confirmationDialog(hostKeyDialogTitle, isPresented: Binding(
            get: { model.hostKeyPrompts.pendingRequest != nil },
            set: { if !$0, model.hostKeyPrompts.pendingRequest != nil { model.hostKeyPrompts.reject() } }
        ), titleVisibility: .visible) {
            if model.hostKeyPrompts.pendingRequest?.previousFingerprint == nil {
                Button("Trust and connect") { model.hostKeyPrompts.trust() }
            } else {
                Button("Replace stored key", role: .destructive) { model.hostKeyPrompts.replaceChangedKey() }
            }
            Button("Cancel", role: .cancel) { model.hostKeyPrompts.reject() }
        } message: { Text(hostKeyDialogMessage) }
        .alert("Save as template", isPresented: $model.showSaveTemplate) {
            TextField("Template name", text: $model.templateNameDraft)
            Button("Cancel", role: .cancel) { model.templateNameDraft = "" }
            Button("Save") {
                do { try model.saveCurrentAsTemplate(name: model.templateNameDraft) }
                catch { model.banner = error.localizedDescription }
            }
        } message: { Text("Capture the current tabs, panes, connections, notes and tools as a reusable snapshot.") }
        .alert("Rename template", isPresented: Binding(
            get: { model.templateToRename != nil },
            set: { if !$0 { model.templateToRename = nil } }
        )) {
            TextField("Template name", text: $model.templateNameDraft)
            Button("Cancel", role: .cancel) { model.templateToRename = nil }
            Button("Rename") {
                guard let id = model.templateToRename?.id else { return }
                do { try model.renameTemplate(id, name: model.templateNameDraft) }
                catch { model.banner = error.localizedDescription }
            }
        }
        .confirmationDialog("Replace this template?", isPresented: Binding(
            get: { model.templateToOverwrite != nil },
            set: { if !$0 { model.templateToOverwrite = nil } }
        ), titleVisibility: .visible) {
            Button("Replace with current workspace", role: .destructive) {
                if let template = model.templateToOverwrite { model.overwriteTemplate(template) }
            }
            Button("Cancel", role: .cancel) { model.templateToOverwrite = nil }
        } message: { Text("The template snapshot will be replaced. Existing workspaces created from it are not changed.") }
        .confirmationDialog("Delete template?", isPresented: Binding(
            get: { model.templateToDelete != nil },
            set: { if !$0 { model.templateToDelete = nil } }
        ), titleVisibility: .visible) {
            Button("Delete", role: .destructive) {
                if let template = model.templateToDelete { model.deleteTemplate(template) }
            }
            Button("Cancel", role: .cancel) { model.templateToDelete = nil }
        } message: { Text("Existing workspaces created from this template are not affected.") }
        .confirmationDialog("Restore port forwards?", isPresented: Binding(
            get: { !model.pendingForwardRestoreIDs.isEmpty },
            set: { if !$0, !model.pendingForwardRestoreIDs.isEmpty { model.deferPendingForwardRestore() } }
        ), titleVisibility: .visible) {
            Button("Restore \(model.pendingForwardRestoreIDs.count) forwards") { model.restorePendingForwards() }
            Button("Not now", role: .cancel) { model.deferPendingForwardRestore() }
        } message: {
            Text("SunShell was closed while these forwards were active. Restoring them will open new SSH connections.")
        }
        .confirmationDialog("Restore SSH sessions?", isPresented: Binding(
            get: { model.pendingWorkspaceRestoreID != nil },
            set: { if !$0, model.pendingWorkspaceRestoreID != nil { model.deferPendingWorkspaceRestore() } }
        ), titleVisibility: .visible) {
            Button("Reconnect workspace") { model.restorePendingWorkspace() }
            Button("Not now", role: .cancel) { model.deferPendingWorkspaceRestore() }
        } message: {
            Text("SunShell will rebuild the saved tabs and panes, then reconnect SSH sessions in dependency order. Remote processes are not restored.")
        }
        .confirmationDialog("Close session and its port forwards?", isPresented: Binding(
            get: { model.pendingForwardClose != nil },
            set: { if !$0, model.pendingForwardClose != nil { model.cancelForwardBoundClose() } }
        ), titleVisibility: .visible) {
            Button("Close and stop forwards", role: .destructive) { model.confirmForwardBoundClose() }
            Button("Cancel", role: .cancel) { model.cancelForwardBoundClose() }
        } message: {
            Text("One or more active port forwards are bound to this SSH session.")
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
            model.forwards.stopEverything()
        }
    }

    private var hostKeyDialogTitle: String {
        model.hostKeyPrompts.pendingRequest?.previousFingerprint == nil
            ? String(localized: "Trust this SSH host?")
            : String(localized: "SSH host key changed")
    }

    private var hostKeyDialogMessage: String {
        guard let request = model.hostKeyPrompts.pendingRequest else { return "" }
        var lines = ["\(request.host):\(request.port)", request.keyType, request.fingerprint]
        if let previous = request.previousFingerprint {
            lines.append(String(localized: "Previous: \(previous)"))
            lines.append(String(localized: "The current connection is blocked. Replacing the stored key requires an explicit retry."))
        }
        if request.isJumpHost { lines.append(String(localized: "This key belongs to a jump host.")) }
        return lines.joined(separator: "\n")
    }
}

private struct ResizableDivider: View {
    @Binding var width: CGFloat
    let range: ClosedRange<CGFloat>
    let direction: CGFloat
    @State private var startWidth: CGFloat?
    @State private var hovering = false

    var body: some View {
        Rectangle()
            .fill(hovering ? Color.accentColor.opacity(0.45) : Color(nsColor: .separatorColor))
            .frame(width: 1)
            .overlay(Color.clear.frame(width: 8).contentShape(Rectangle()))
            .onHover { value in
                hovering = value
                if value { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() }
            }
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { value in
                    let initial = startWidth ?? width
                    if startWidth == nil { startWidth = initial }
                    width = min(range.upperBound, max(range.lowerBound,
                                                      initial + value.translation.width * direction))
                }
                .onEnded { _ in startWidth = nil })
            .accessibilityHidden(true)
    }
}

private struct AppNoticeView: View {
    @Environment(AppModel.self) private var model
    let notice: AppNotice

    var body: some View {
        HStack(spacing: 9) {
            Image(systemName: notice.level.symbol).foregroundStyle(notice.level.tint)
            Text(notice.message).font(.callout).lineLimit(3)
            if let title = notice.actionTitle, let action = notice.action {
                Button(title, action: action).buttonStyle(.link)
            }
            Button { model.dismissNotice() } label: {
                Image(systemName: "xmark").font(.caption.weight(.semibold))
            }
            .buttonStyle(.plain).accessibilityLabel("Dismiss")
        }
        .padding(.horizontal, 12).frame(minHeight: 36)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 9))
        .overlay(RoundedRectangle(cornerRadius: 9).stroke(notice.level.tint.opacity(0.28)))
        .shadow(color: .black.opacity(0.18), radius: 12, y: 5)
        .frame(maxWidth: 620)
    }
}

private struct ManagedCredentialPromptView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var prompts = model.credentialPrompts
        VStack(alignment: .leading, spacing: 16) {
            Text(promptTitle).font(.title3.weight(.semibold))
            if let request = prompts.pendingRequest {
                Text("\(request.profile.username)@\(request.profile.host)")
                    .font(.system(.body, design: .monospaced)).foregroundStyle(.secondary)
            }
            SecureField(String(localized: "Secret"), text: $prompts.secret)
                .textFieldStyle(.roundedBorder)
            Toggle("Store in macOS Keychain", isOn: $prompts.saveInKeychain)
                .disabled(prompts.pendingRequest?.allowsPersistentStorage != true)
            Text(prompts.saveInKeychain
                 ? "The credential is stored in macOS Keychain."
                 : "The credential is stored in SunShell's encrypted local vault.")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Cancel") { prompts.cancel() }.keyboardShortcut(.cancelAction)
                Button("Connect") { prompts.submit() }
                    .keyboardShortcut(.defaultAction).disabled(prompts.secret.isEmpty)
            }
        }.padding(22).frame(width: 420)
    }

    private var promptTitle: String {
        model.credentialPrompts.pendingRequest?.purpose == .privateKeyPassphrase
            ? String(localized: "Private-key passphrase")
            : String(localized: "SSH password")
    }
}

private struct SidebarView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        @Bindable var model = model
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search connections", text: $model.searchText).textFieldStyle(.plain)
                if !model.searchText.isEmpty {
                    Button { model.searchText = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain).foregroundStyle(.tertiary)
                        .accessibilityLabel("Clear search")
                }
            }
            .padding(.horizontal, 10).frame(height: 32)
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 7))
            .overlay {
                RoundedRectangle(cornerRadius: 7)
                    .stroke(Color(nsColor: .separatorColor), lineWidth: 0.5)
            }
            .padding(.horizontal, 10).padding(.top, 9).padding(.bottom, 7)

            List {
                Section {
                    ForEach(model.regularWorkspaces) { workspace in
                        Button { model.selectWorkspace(workspace.id) } label: {
                            WorkspaceSidebarRow(workspace: workspace,
                                                selected: workspace.id == model.selectedWorkspaceID)
                        }
                        .buttonStyle(.plain)
                    }
                } header: {
                    SidebarSectionHeader(title: "WORKSPACES") {
                        Menu {
                            Button("New blank workspace", systemImage: "rectangle.3.group.badge.plus") { model.createWorkspace() }
                            if !model.workspaceTemplates.isEmpty {
                                Menu("New from template", systemImage: "square.on.square") {
                                    ForEach(model.workspaceTemplates) { template in
                                        Button(template.name) { model.instantiateTemplate(template) }
                                    }
                                }
                            }
                            Divider()
                            Button("Save current as template", systemImage: "square.and.arrow.down") {
                                model.beginSaveCurrentAsTemplate()
                            }.disabled(model.selectedWorkspace == nil)
                        } label: { Image(systemName: "plus") }
                            .menuStyle(.borderlessButton).frame(width: 20)
                    }
                }

                Section {
                    if model.workspaceTemplates.isEmpty {
                        VStack(alignment: .leading, spacing: 7) {
                            Text("Save a workspace to reuse its complete task layout.")
                                .font(.caption).foregroundStyle(.secondary)
                            Button("Save current as template") { model.beginSaveCurrentAsTemplate() }
                                .buttonStyle(.link).disabled(model.selectedWorkspace == nil)
                        }.padding(.vertical, 5)
                    } else {
                        ForEach(model.workspaceTemplates) { template in TemplateRow(template: template) }
                    }
                } header: {
                    SidebarSectionHeader(title: "TEMPLATES") {
                        Button { model.beginSaveCurrentAsTemplate() } label: { Image(systemName: "plus") }
                            .buttonStyle(.plain).disabled(model.selectedWorkspace == nil)
                    }
                }

                Section {
                    if model.filteredHosts.isEmpty {
                        VStack(spacing: 8) {
                            Image(systemName: "network.slash").font(.title2).foregroundStyle(.tertiary)
                            Text(model.searchText.isEmpty ? "No saved connections" : "No matching connections")
                                .font(.subheadline.weight(.medium))
                            if model.searchText.isEmpty {
                                HStack(spacing: 12) {
                                    Button("New") { model.beginNewHost() }.buttonStyle(.link)
                                    Button("Import") { model.prepareSSHConfigImport() }.buttonStyle(.link)
                                }
                            }
                        }.frame(maxWidth: .infinity).padding(.vertical, 18)
                    } else {
                        ForEach(model.filteredHosts) { host in HostRow(host: host) }
                    }
                } header: {
                    SidebarSectionHeader(title: "CONNECTIONS") {
                        Menu {
                            Button("New connection", systemImage: "plus") { model.beginNewHost() }
                            Button("Import ~/.ssh/config", systemImage: "square.and.arrow.down") { model.prepareSSHConfigImport() }
                        } label: { Image(systemName: "plus") }
                            .menuStyle(.borderlessButton).frame(width: 20)
                    }
                }
            }
            .listStyle(.sidebar)
            .scrollContentBackground(.hidden)

            HStack {
                Label("Local only", systemImage: "lock.shield")
                Spacer()
                SettingsLink { Image(systemName: "gearshape") }
                    .buttonStyle(.plain).help("Settings")
            }
            .font(.caption).foregroundStyle(.secondary)
            .padding(.horizontal, 12).frame(height: 38)
            .overlay(alignment: .top) { Divider() }
        }
        .background(SunShellTheme.sidebarBackground(for: colorScheme))
    }
}

private struct SidebarSectionHeader<Accessory: View>: View {
    let title: LocalizedStringKey
    @ViewBuilder var accessory: Accessory

    var body: some View {
        HStack {
            Text(title).font(.system(size: 10, weight: .semibold)).tracking(0.65)
            Spacer(); accessory
        }.frame(maxWidth: .infinity)
    }
}

private struct WorkspaceSidebarRow: View {
    @Environment(\.colorScheme) private var colorScheme
    let workspace: Workspace
    let selected: Bool

    var body: some View {
        HStack(spacing: 9) {
            RoundedRectangle(cornerRadius: 2)
                .fill(selected ? SunShellTheme.accent(for: colorScheme) : .clear)
                .frame(width: 3, height: 25)
            VStack(alignment: .leading, spacing: 2) {
                Text(workspace.name).font(.subheadline.weight(selected ? .semibold : .regular)).lineLimit(1)
                Text("\(workspace.tabs.count) tabs · \(workspace.allTerminalIDs.count) panes")
                    .font(.caption2).foregroundStyle(.secondary)
            }
            Spacer()
        }
        .padding(.horizontal, 7).padding(.vertical, 5).contentShape(Rectangle())
        .background(selected ? SunShellTheme.selectionFill(for: colorScheme) : .clear,
                    in: RoundedRectangle(cornerRadius: 6))
    }
}

private struct TemplateRow: View {
    @Environment(AppModel.self) private var model
    @Environment(\.colorScheme) private var colorScheme
    let template: Workspace
    var body: some View {
        HStack(spacing: 9) {
            Image(systemName: "square.on.square").foregroundStyle(.cyan).frame(width: 18)
            VStack(alignment: .leading, spacing: 2) {
                Text(template.name).lineLimit(1)
                Text("\(template.tabs.count) tabs · \(template.allTerminalIDs.count) panes · \(sshCount) SSH")
                    .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            Button { model.instantiateTemplate(template) } label: {
                Image(systemName: "play.fill").font(.system(size: 9)).frame(width: 22, height: 22)
            }
            .buttonStyle(.plain).foregroundStyle(SunShellTheme.accent(for: colorScheme))
            .help("Create workspace")
        }
        .padding(.horizontal, 10).padding(.vertical, 7).contentShape(Rectangle())
        .background(SunShellTheme.raisedFill(for: colorScheme), in: RoundedRectangle(cornerRadius: 7))
        .onTapGesture(count: 2) { model.instantiateTemplate(template) }
        .contextMenu {
            Button("Create workspace") { model.instantiateTemplate(template) }
            Button("Rename") { model.beginRenameTemplate(template) }
            Button("Duplicate") { model.duplicateTemplate(template) }
            Button("Replace with current workspace") { model.templateToOverwrite = template }
                .disabled(model.selectedWorkspace == nil)
            Divider()
            Button("Delete", role: .destructive) { model.templateToDelete = template }
        }
    }
    private var sshCount: Int {
        template.tabs.flatMap(\.paneTree.terminalSessions).filter {
            if case .ssh = $0.kind { return true }; return false
        }.count
    }
}
private struct HostRow: View {
    @Environment(AppModel.self) private var model
    @Environment(\.colorScheme) private var colorScheme
    @State private var showDiagnostic = false
    let host: HostProfile
    var body: some View {
        HStack {
            Image(systemName: host.isFavorite ? "star.fill" : "circle.fill").font(.system(size: 7)).foregroundStyle(host.isFavorite ? .yellow : .green)
            VStack(alignment: .leading) {
                Text(host.name).lineLimit(1)
                HStack(spacing: 5) {
                    Text(subtitle).lineLimit(1)
                    Text(engineLabel).font(.system(size: 8, weight: .bold, design: .monospaced))
                        .padding(.horizontal, 4).padding(.vertical, 1)
                        .background(SunShellTheme.raisedFill(for: colorScheme), in: Capsule())
                }.font(.caption2).foregroundStyle(.secondary)
            }
            Spacer()
            Button {
                if case .completed = model.connectionTestStates[host.id] { showDiagnostic = true }
                else { model.testConnection(host) }
            } label: {
                switch model.connectionTestStates[host.id] {
                case .testing:
                    ProgressView().controlSize(.mini).frame(width: 20, height: 20)
                case .completed(let report):
                    Image(systemName: report.succeeded ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                        .foregroundStyle(report.succeeded ? .green : .orange).frame(width: 20, height: 20)
                case nil:
                    Image(systemName: "bolt.horizontal.circle").frame(width: 20, height: 20)
                }
            }
            .buttonStyle(.plain)
            .help(model.connectionTestStates[host.id].map { state in
                if case .testing = state { return String(localized: "Cancel connection test") }
                return String(localized: "Run connection test again")
            } ?? String(localized: "Test connection"))
            .popover(isPresented: $showDiagnostic, arrowEdge: .trailing) {
                if case .completed(let report) = model.connectionTestStates[host.id] {
                    ConnectionDiagnosticReportView(report: report) {
                        model.testConnection(host); showDiagnostic = false
                    }
                }
            }
            Button { model.beginEditHost(host) } label: {
                Image(systemName: "gearshape").frame(width: 20, height: 20)
            }
            .buttonStyle(.plain).foregroundStyle(.secondary).help("Connection settings")
        }
        .padding(.horizontal, 14).padding(.vertical, 7).contentShape(Rectangle())
        .onTapGesture(count: 2) { model.openHostInNewTab(host) }
        .onChange(of: model.connectionTestStates[host.id]) { _, state in
            if case .completed = state { showDiagnostic = true }
            if state == nil { showDiagnostic = false }
        }
        .contextMenu {
            Button("Open in new tab") { model.openHostInNewTab(host) }
            Button("Open in active pane") { model.replaceActivePane(with: host) }
            Button("Split to the right") { model.splitRight(with: host) }
            Divider()
            Button("Test connection") { model.testConnection(host) }
            Button("Edit") { model.beginEditHost(host) }
            Button("Duplicate") { model.duplicateHost(host) }
            Button("Delete", role: .destructive) { model.deleteHost(host) }
        }
    }

    private struct ConnectionDiagnosticReportView: View {
        let report: ConnectionDiagnosticReport
        let runAgain: () -> Void
        var body: some View {
            VStack(alignment: .leading, spacing: 12) {
                Label(report.summary, systemImage: report.succeeded ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    .font(.headline).foregroundStyle(report.succeeded ? .green : .orange)
                Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 7) {
                    GridRow { Text("Engine").foregroundStyle(.secondary); Text(report.engine.rawValue) }
                    GridRow { Text("Route").foregroundStyle(.secondary); Text(report.route) }
                    GridRow { Text("Duration").foregroundStyle(.secondary); Text(report.duration, format: .number.precision(.fractionLength(2))).monospacedDigit() }
                    if let kind = report.failureKind {
                        GridRow { Text("Category").foregroundStyle(.secondary); Text(kind.rawValue) }
                    }
                    if let status = report.exitStatus {
                        GridRow { Text("Exit status").foregroundStyle(.secondary); Text("\(status)") }
                    }
                }.font(.caption)
                if !report.detail.isEmpty {
                    Text(report.detail).font(.caption.monospaced()).textSelection(.enabled)
                        .lineLimit(6).padding(8).background(.quaternary, in: RoundedRectangle(cornerRadius: 7))
                }
                HStack {
                    Spacer()
                    Button("Run again", action: runAgain)
                }
            }
            .padding(16).frame(width: 360)
        }
    }
    private var subtitle: String {
        if case .configAlias(let alias) = host.openSSHSource { return "ssh \(alias)" }
        return "\(host.username)@\(host.host)"
    }
    private var engineLabel: String { host.engine == .citadel ? "CITADEL" : "OPENSSH" }
}

private struct ToolbarView: ToolbarContent {
    @Environment(AppModel.self) private var model
    var body: some ToolbarContent {
        ToolbarItemGroup(placement: .primaryAction) {
            Button { model.splitActive(.horizontal) } label: { Label("Split right", systemImage: "rectangle.split.2x1") }.help("Split right (⌘D)")
            Button { model.splitActive(.vertical) } label: { Label("Split down", systemImage: "rectangle.split.1x2") }.help("Split down (⇧⌘D)")
            Button { model.focusMode.toggle() } label: { Label("Focus mode", systemImage: model.focusMode ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right") }.help("Focus mode")
            Button { model.toggleInspector() } label: { Label("Toggle inspector", systemImage: "sidebar.right") }.help("Toggle inspector")
        }
    }
}

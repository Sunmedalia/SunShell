import AppKit
import SwiftUI
import TaskShellCore

struct RootView: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        @Bindable var model = model
        ZStack(alignment: .top) {
            HStack(spacing: 0) {
                if !model.focusMode { SidebarView().frame(width: 238); Divider().opacity(0.35) }
                WorkspaceCanvasView().frame(maxWidth: .infinity, maxHeight: .infinity)
                if !model.focusMode, model.selectedWorkspace?.inspectorVisible == true {
                    Divider().opacity(0.35); InspectorView().frame(width: 310)
                }
            }
            if let banner = model.banner {
                Text(banner).font(.callout).padding(.horizontal, 14).padding(.vertical, 8)
                    .background(.red.opacity(0.9), in: Capsule()).padding(.top, 12)
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .toolbar { ToolbarView() }
        .sheet(isPresented: $model.showHostEditor) {
            if let draft = model.hostEditorDraft { HostEditorView(host: draft).environment(model) }
        }
        .sheet(isPresented: $model.showSSHImport) { SSHConfigImportView().environment(model) }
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
            Text("TaskShell was closed while these forwards were active. Restoring them will open new SSH connections.")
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
}

private struct SidebarView: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        @Bindable var model = model
        VStack(alignment: .leading, spacing: 0) {
            HStack { Image(systemName: "terminal.fill").foregroundStyle(.cyan); Text("TaskShell").font(.system(size: 15, weight: .semibold, design: .rounded)); Spacer() }
                .padding(.horizontal, 14).frame(height: 48)
            TextField("Search connections", text: $model.searchText).textFieldStyle(.plain)
                .padding(8).background(.white.opacity(0.055), in: RoundedRectangle(cornerRadius: 7)).padding(.horizontal, 10)
            HStack {
                Text("WORKSPACES").font(.system(size: 10, weight: .bold)).tracking(0.8).foregroundStyle(.tertiary)
                Spacer()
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
                } label: { Image(systemName: "plus").font(.caption) }
                .menuStyle(.borderlessButton).frame(width: 18)
            }.padding(.horizontal, 13).padding(.top, 18).padding(.bottom, 7)
            ScrollView {
                LazyVStack(spacing: 3) {
                    ForEach(model.regularWorkspaces) { workspace in
                        Button { model.selectWorkspace(workspace.id) } label: {
                            HStack(spacing: 9) {
                                RoundedRectangle(cornerRadius: 2).fill(workspace.id == model.selectedWorkspaceID ? .cyan : .gray.opacity(0.45)).frame(width: 3, height: 22)
                                VStack(alignment: .leading, spacing: 2) { Text(workspace.name).lineLimit(1); Text("\(workspace.tabs.count) tabs · \(workspace.allTerminalIDs.count) panes").font(.caption2).foregroundStyle(.secondary) }
                                Spacer()
                            }.padding(.horizontal, 10).padding(.vertical, 7).contentShape(Rectangle())
                        }.buttonStyle(.plain).background(workspace.id == model.selectedWorkspaceID ? .white.opacity(0.065) : .clear, in: RoundedRectangle(cornerRadius: 7))
                    }
                }.padding(.horizontal, 7)
                HStack {
                    Text("TEMPLATES").font(.system(size: 10, weight: .bold)).tracking(0.8).foregroundStyle(.tertiary)
                    Spacer()
                    Button { model.beginSaveCurrentAsTemplate() } label: { Image(systemName: "plus").font(.caption) }
                        .buttonStyle(.plain).disabled(model.selectedWorkspace == nil)
                }.padding(.horizontal, 13).padding(.top, 18).padding(.bottom, 7)
                if model.workspaceTemplates.isEmpty {
                    Text("Save a workspace to reuse its complete task layout.")
                        .font(.caption2).foregroundStyle(.tertiary).padding(.horizontal, 14).padding(.bottom, 6)
                } else {
                    LazyVStack(spacing: 3) {
                        ForEach(model.workspaceTemplates) { template in TemplateRow(template: template) }
                    }.padding(.horizontal, 7)
                }
                HStack {
                    Text("CONNECTIONS").font(.system(size: 10, weight: .bold)).tracking(0.8).foregroundStyle(.tertiary)
                    Spacer()
                    Menu {
                        Button("New connection", systemImage: "plus") { model.beginNewHost() }
                        Button("Import ~/.ssh/config", systemImage: "square.and.arrow.down") { model.prepareSSHConfigImport() }
                    } label: { Image(systemName: "plus").font(.caption) }.menuStyle(.borderlessButton).frame(width: 18)
                }.padding(.horizontal, 13).padding(.top, 18).padding(.bottom, 7)
                if model.filteredHosts.isEmpty {
                    VStack(spacing: 8) { Image(systemName: "network.slash").font(.title2); Text("No saved connections").font(.caption); Text("Import ~/.ssh/config or add a host.").font(.caption2).foregroundStyle(.tertiary) }
                        .frame(maxWidth: .infinity).padding(.vertical, 28).foregroundStyle(.secondary)
                } else { ForEach(model.filteredHosts) { host in HostRow(host: host) } }
            }
            Spacer(minLength: 0)
            HStack { Label("Local only", systemImage: "lock.shield"); Spacer(); SettingsLink { Image(systemName: "gearshape") }.buttonStyle(.plain) }
                .font(.caption).foregroundStyle(.secondary).padding(12).overlay(alignment: .top) { Divider().opacity(0.3) }
        }.background(Color(red: 0.075, green: 0.086, blue: 0.105))
    }
}

private struct TemplateRow: View {
    @Environment(AppModel.self) private var model
    let template: Workspace
    var body: some View {
        HStack(spacing: 9) {
            Image(systemName: "square.on.square").foregroundStyle(.cyan).frame(width: 18)
            VStack(alignment: .leading, spacing: 2) {
                Text(template.name).lineLimit(1)
                Text("\(template.tabs.count) tabs · \(template.allTerminalIDs.count) panes · \(sshCount) SSH")
                    .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(); Image(systemName: "play.fill").font(.system(size: 8)).foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 10).padding(.vertical, 7).contentShape(Rectangle())
        .background(.white.opacity(0.025), in: RoundedRectangle(cornerRadius: 7))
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
    let host: HostProfile
    var body: some View {
        HStack {
            Image(systemName: host.isFavorite ? "star.fill" : "circle.fill").font(.system(size: 7)).foregroundStyle(host.isFavorite ? .yellow : .green)
            VStack(alignment: .leading) {
                Text(host.name).lineLimit(1)
                Text(subtitle).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
        }
        .padding(.horizontal, 14).padding(.vertical, 7).contentShape(Rectangle())
        .onTapGesture(count: 2) { model.openHostInNewTab(host) }
        .contextMenu {
            Button("Open in new tab") { model.openHostInNewTab(host) }
            Button("Open in active pane") { model.replaceActivePane(with: host) }
            Button("Split to the right") { model.splitRight(with: host) }
            Divider()
            Button("Edit") { model.beginEditHost(host) }
            Button("Duplicate") { model.duplicateHost(host) }
            Button("Delete", role: .destructive) { model.deleteHost(host) }
        }
    }
    private var subtitle: String {
        if case .configAlias(let alias) = host.openSSHSource { return "ssh \(alias)" }
        return "\(host.username)@\(host.host)"
    }
}

private struct ToolbarView: ToolbarContent {
    @Environment(AppModel.self) private var model
    var body: some ToolbarContent {
        ToolbarItemGroup(placement: .primaryAction) {
            Button { model.splitActive(.horizontal) } label: { Image(systemName: "rectangle.split.2x1") }.help("Split right (⌘D)")
            Button { model.splitActive(.vertical) } label: { Image(systemName: "rectangle.split.1x2") }.help("Split down (⇧⌘D)")
            Button { model.focusMode.toggle() } label: { Image(systemName: model.focusMode ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right") }.help("Focus mode")
            Button { model.toggleInspector() } label: { Image(systemName: "sidebar.right") }.help("Toggle inspector")
        }
    }
}

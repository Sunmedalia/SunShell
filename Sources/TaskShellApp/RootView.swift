import AppKit
import SwiftUI
import TaskShellCore
import UniformTypeIdentifiers

struct RootView: View {
    @Environment(\.sunShellTheme) private var theme
    @Environment(AppModel.self) private var model
    @Environment(AppearanceController.self) private var appearance
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage("sidebarWidth") private var sidebarWidth = Double(LayoutMetrics.sidebarIdeal)
    @AppStorage("inspectorWidth") private var inspectorWidth = Double(LayoutMetrics.inspectorIdeal)
    var body: some View {
        presentationRoot
        // Use one quiet hover language for every button that does not opt in
        // to a stronger bordered, prominent, link, row, or icon treatment.
        .buttonStyle(SunShellInteractiveButtonStyle(role: .control))
        .toolbar { ToolbarView() }
        .modifier(RootPresentationModifier(model: model))
        .modifier(TerminalPromptDialogs(model: model))
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
            model.forwards.stopEverything()
        }
        .modifier(ApplicationActivityModifier(model: model))
        .modifier(RootAppearanceModifier(model: model))
    }

    private var presentationRoot: some View {
        ZStack(alignment: .top) {
            if model.isWorkspaceOpen {
                TerminalWindowBackdropView(
                    enabled: appearance.backgroundBlurEnabled,
                    backgroundOpacity: appearance.backgroundOpacity
                )
                .ignoresSafeArea()
                WorkspaceLayoutView(sidebarWidth: $sidebarWidth, inspectorWidth: $inspectorWidth)
            } else {
                ManagementConsoleView()
            }
            if let notice = model.notice {
                AppNoticeView(notice: notice)
                    .padding(.top, 10)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .background(model.isWorkspaceOpen ? Color.clear : theme.canvasBackground(for: colorScheme))
        .background(WindowTransparencyConfigurator())
        .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: model.notice?.id)
        .onAppear {
            let normalizedSidebar = min(
                LayoutMetrics.sidebarMaximum,
                max(LayoutMetrics.sidebarMinimum, CGFloat(sidebarWidth))
            )
            let normalizedInspector = min(
                LayoutMetrics.inspectorMaximum,
                max(LayoutMetrics.inspectorMinimum, CGFloat(inspectorWidth))
            )
            sidebarWidth = Double(normalizedSidebar)
            inspectorWidth = Double(normalizedInspector)
            model.setApplicationActive(NSApplication.shared.isActive)
            model.synchronizeGitContext()
        }
    }
}

/// Every sheet, alert and confirmation dialog hung off the root.
///
/// They live in a modifier rather than `RootView.body` because a modifier's
/// `content` is not re-evaluated when the modifier body re-runs. Inline, the
/// dozen-plus prompt bindings they read made any one of them invalidate the
/// terminal canvas and the inspector as well.
private struct RootPresentationModifier: ViewModifier {
    let model: AppModel

    func body(content: Content) -> some View {
        @Bindable var model = model
        content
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
        .confirmationDialog("Reattach remote Agents?", isPresented: Binding(
            get: { !model.pendingRemoteAgentRestoreIDs.isEmpty },
            set: {
                if !$0, !model.pendingRemoteAgentRestoreIDs.isEmpty {
                    model.deferPendingRemoteAgentRestore()
                }
            }
        ), titleVisibility: .visible) {
            Button("Reattach \(model.pendingRemoteAgentRestoreIDs.count) Agents") {
                model.restorePendingRemoteAgents()
            }
            Button("Not now", role: .cancel) { model.deferPendingRemoteAgentRestore() }
        } message: {
            Text("Reattaching opens SSH connections but does not replay an unfinished Agent turn.")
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
        .confirmationDialog("Close remote Agent session?", isPresented: Binding(
            get: { model.pendingRemoteAgentClose != nil },
            set: { if !$0, model.pendingRemoteAgentClose != nil { model.cancelRemoteAgentClose() } }
        ), titleVisibility: .visible) {
            if model.pendingRemoteAgentCloseCanDetach {
                Button("Detach and keep Agent running") { model.detachPendingRemoteAgentClose() }
            }
            Button(model.pendingRemoteAgentCloseHasRunningForwards
                   ? "Stop remote Agent and port forwards" : "Stop remote Agent",
                   role: .destructive) {
                model.stopPendingRemoteAgentAndClose()
            }
            Button("Cancel", role: .cancel) { model.cancelRemoteAgentClose() }
        } message: {
            if model.pendingRemoteAgentCloseCanDetach {
                Text(model.pendingRemoteAgentCloseHasRunningForwards
                     ? "Detach keeps the tmux Agent running and asks separately before stopping bound port forwards. Stopping closes both."
                     : "The local SSH attachment will close. The tmux-backed Agent can be reattached later.")
            } else {
                Text("This Agent is not durable. Closing its SSH connection will stop the remote process.")
            }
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

/// The sidebar / canvas / inspector split.
///
/// Separated from `RootView` so it is the only reader of `selectedWorkspace`
/// and the resize state here: an inspector resize or a workspace selection
/// change must not re-evaluate the root's presentation modifiers.
private struct WorkspaceLayoutView: View {
    @Environment(AppModel.self) private var model
    @Binding var sidebarWidth: Double
    @Binding var inspectorWidth: Double
    @State private var liveSidebarWidth: CGFloat?
    @State private var liveInspectorWidth: CGFloat?

    var body: some View {
        workspaceLayout
            .onChange(of: wideInspectorMinimum) { _, minimum in
                if minimum > LayoutMetrics.inspectorMinimum {
                    inspectorWidth = Double(max(minimum, CGFloat(inspectorWidth)))
                }
            }
            .onChange(of: sidebarIsVisible) { _, visible in
                if !visible { liveSidebarWidth = nil }
            }
            .onChange(of: inspectorIsVisible) { _, visible in
                if !visible { liveInspectorWidth = nil }
            }
    }

    private var workspaceLayout: some View {
        HStack(spacing: 0) {
            if sidebarIsVisible {
                SidebarView().frame(width: effectiveSidebarWidth)
                ResizableDivider(width: Binding(
                    get: { effectiveSidebarWidth }, set: { liveSidebarWidth = $0 }),
                    range: LayoutMetrics.sidebarMinimum...LayoutMetrics.sidebarMaximum,
                    direction: 1) { value in
                        sidebarWidth = Double(value)
                        liveSidebarWidth = nil
                    }
            }
            WorkspaceCanvasView().frame(maxWidth: .infinity, maxHeight: .infinity)
            if !model.focusMode, model.selectedWorkspace?.inspectorVisible == true {
                ResizableDivider(width: Binding(
                    get: { effectiveInspectorWidth }, set: { liveInspectorWidth = $0 }),
                    range: wideInspectorMinimum...LayoutMetrics.inspectorMaximum,
                    direction: -1) { value in
                        inspectorWidth = Double(value)
                        liveInspectorWidth = nil
                }
                InspectorView()
                    .frame(width: effectiveInspectorWidth)
                    .frame(maxHeight: .infinity, alignment: .top)
            }
        }
    }

    private var wideInspectorMinimum: CGFloat {
        guard inspectorIsVisible, let panel = model.selectedWorkspace?.activeInspector else {
            return LayoutMetrics.inspectorMinimum
        }
        if panel == .git { return 420 }
        if panel == .assistant || panel == .agent { return 410 }
        return LayoutMetrics.inspectorMinimum
    }

    private var inspectorIsVisible: Bool {
        !model.focusMode && model.selectedWorkspace?.inspectorVisible == true
    }

    private var sidebarIsVisible: Bool { !model.focusMode && model.sidebarVisible }

    private var effectiveSidebarWidth: CGFloat { liveSidebarWidth ?? CGFloat(sidebarWidth) }
    private var effectiveInspectorWidth: CGFloat {
        max(wideInspectorMinimum, liveInspectorWidth ?? CGFloat(inspectorWidth))
    }
}

private struct WindowTransparencyConfigurator: NSViewRepresentable {
    func makeNSView(context: Context) -> WindowTransparencyConfigurationView {
        WindowTransparencyConfigurationView(frame: .zero)
    }

    func updateNSView(_ nsView: WindowTransparencyConfigurationView, context: Context) {
        nsView.configureWindow()
    }
}

private final class WindowTransparencyConfigurationView: NSView {
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        configureWindow()
    }

    func configureWindow() {
        guard let window else { return }
        WindowTransparencyConfiguration.apply(to: window)
    }
}

enum WindowTransparencyConfiguration {
    @MainActor static func apply(to window: NSWindow) {
        // Transparency belongs to the background surfaces, never to the
        // complete window or its terminal descendants.
        window.alphaValue = 1
        window.isOpaque = false
        window.backgroundColor = .clear
    }
}

/// Confirmation dialogs for terminal-originated actions: non-web link opens
/// and multi-line paste. Kept out of RootView.body for type-checker health.
private struct TerminalPromptDialogs: ViewModifier {
    let model: AppModel

    func body(content: Content) -> some View {
        content
            .alert("Open link from terminal?", isPresented: Binding(
                get: { model.pendingLinkOpen != nil },
                set: { if !$0 { model.pendingLinkOpen = nil } }
            ), presenting: model.pendingLinkOpen) { pending in
                Button("Open") {
                    NSWorkspace.shared.open(pending.url)
                    model.pendingLinkOpen = nil
                }
                Button("Copy link") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(pending.url.absoluteString, forType: .string)
                    model.pendingLinkOpen = nil
                }
                Button("Cancel", role: .cancel) { model.pendingLinkOpen = nil }
            } message: { pending in
                Text("The terminal reported a non-web link:\n\(pending.url.absoluteString)")
            }
            .alert("Paste multi-line text?", isPresented: Binding(
                get: { model.pendingPaste != nil },
                set: { if !$0 { model.pendingPaste = nil } }
            ), presenting: model.pendingPaste) { pending in
                Button("Paste") {
                    pending.proceed(nil)
                    model.pendingPaste = nil
                }
                Button("Paste as one line") {
                    pending.proceed(TerminalPastePolicy.flattenedToOneLine(pending.text))
                    model.pendingPaste = nil
                }
                Button("Cancel", role: .cancel) { model.pendingPaste = nil }
            } message: { pending in
                Text("The clipboard contains \(pending.lineCount) lines (\(pending.byteCount) bytes). A newline executes immediately in most shells.")
            }
    }
}

private struct ApplicationActivityModifier: ViewModifier {
    let model: AppModel

    func body(content: Content) -> some View {
        content
            .onReceive(
                NotificationCenter.default.publisher(
                    for: NSApplication.didBecomeActiveNotification
                )
            ) { _ in
                model.setApplicationActive(true)
            }
            .onReceive(
                NotificationCenter.default.publisher(
                    for: NSApplication.didResignActiveNotification
                )
            ) { _ in
                model.setApplicationActive(false)
            }
    }
}

private struct RootAppearanceModifier: ViewModifier {
    @Environment(\.sunShellTheme) private var theme
    @Environment(\.colorScheme) private var colorScheme
    @Environment(AppearanceController.self) private var appearance
    let model: AppModel

    func body(content: Content) -> some View {
        content
            .tint(theme.accent(for: colorScheme))
            .onAppear { applyAppearance() }
            .onChange(of: colorScheme) { _, _ in applyAppearance() }
            .onChange(of: appearance.themeID) { _, _ in applyAppearance() }
            .onChange(of: appearance.customAccentHex) { _, _ in applyAppearance() }
            .onChange(of: appearance.customThemeConfiguration) { _, _ in applyAppearance() }
            .onChange(of: appearance.backgroundOpacity) { _, _ in applyAppearance() }
    }

    private func applyAppearance() {
        model.applyTerminalAppearance(isDark: colorScheme == .dark)
    }
}

private struct ResizableDivider: View {
    @Environment(\.sunShellTheme) private var theme
    @Environment(\.colorScheme) private var colorScheme
    @Environment(AppModel.self) private var model
    @Binding var width: CGFloat
    let range: ClosedRange<CGFloat>
    let direction: CGFloat
    let onEnded: (CGFloat) -> Void
    @State private var startWidth: CGFloat?
    @State private var hovering = false
    @State private var resizeToken: TerminalInteractiveResizeCoordinator.Token?

    var body: some View {
        Rectangle()
            .fill(hovering ? theme.accent(for: colorScheme).opacity(0.45) : theme.separator(for: colorScheme))
            .frame(width: 1)
            .overlay(Color.clear.frame(width: 8).contentShape(Rectangle()))
            .onHover { value in
                hovering = value
            }
            .sunShellCursor(.resizeLeftRight)
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { value in
                    let initial = startWidth ?? width
                    if startWidth == nil {
                        startWidth = initial
                        resizeToken = model.runtimes.interactiveResizeCoordinator.begin()
                    }
                    width = min(range.upperBound, max(range.lowerBound,
                                                      initial + value.translation.width * direction))
                }
                .onEnded { _ in
                    let finalWidth = width
                    startWidth = nil
                    finishInteractiveResize()
                    onEnded(finalWidth)
                })
            .onDisappear { finishInteractiveResize() }
            .accessibilityHidden(true)
    }

    private func finishInteractiveResize() {
        guard let resizeToken else { return }
        self.resizeToken = nil
        model.runtimes.interactiveResizeCoordinator.end(resizeToken)
    }
}

private struct AppNoticeView: View {
    @Environment(\.sunShellTheme) private var theme
    @Environment(AppModel.self) private var model
    @Environment(\.colorScheme) private var colorScheme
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
                    .frame(width: LayoutMetrics.compactIconButtonSize,
                           height: LayoutMetrics.compactIconButtonSize)
            }
            .buttonStyle(SunShellInteractiveButtonStyle(role: .icon))
            .accessibilityLabel("Dismiss")
        }
        .padding(.horizontal, 12).frame(minHeight: 36)
        .background(theme.sidebarBackground(for: colorScheme), in: RoundedRectangle(cornerRadius: 8))
        .overlay(alignment: .leading) {
            RoundedRectangle(cornerRadius: 2).fill(notice.level.tint).frame(width: 3).padding(.vertical, 6)
        }
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(theme.separator(for: colorScheme), lineWidth: 0.5))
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
                if request.isRetry {
                    Label(
                        "The saved credential was rejected. Enter a new credential to continue.",
                        systemImage: "exclamationmark.triangle.fill"
                    )
                    .font(.caption)
                    .foregroundStyle(.orange)
                }
            }
            SecureField(String(localized: "Secret"), text: $prompts.secret)
                .textFieldStyle(.roundedBorder)
            Toggle("Remember this credential", isOn: $prompts.rememberCredential)
                .disabled(prompts.pendingRequest?.allowsPersistentStorage != true)
            if prompts.rememberCredential {
                Toggle("Store in macOS Keychain", isOn: $prompts.saveInKeychain)
                Text(prompts.saveInKeychain
                     ? "The credential is stored in macOS Keychain."
                     : "The credential is stored in SunShell's encrypted local vault.")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                Text("The credential will be used for this connection only.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                Button("Cancel") { prompts.cancel() }.keyboardShortcut(.cancelAction)
                Button(prompts.pendingRequest?.isRetry == true ? "Update and connect" : "Connect") {
                    prompts.submit()
                }
                    .keyboardShortcut(.defaultAction).disabled(prompts.secret.isEmpty)
            }
        }.padding(SunShellSpacing.page).frame(width: 420)
    }

    private var promptTitle: String {
        model.credentialPrompts.pendingRequest?.purpose == .privateKeyPassphrase
            ? String(localized: "Private-key passphrase")
            : String(localized: "SSH password")
    }
}

private struct SidebarView: View {
    @Environment(\.sunShellTheme) private var theme
    @Environment(AppModel.self) private var model
    @Environment(\.colorScheme) private var colorScheme
    @State private var hoveredWorkspaceID: UUID?
    @State private var terminalDropWorkspaceID: UUID?
    @State private var workspaceToRename: Workspace?
    @State private var workspaceNameDraft = ""
    @State private var workspaceToDelete: Workspace?
    @State private var collapsedConnectionGroupIDs: Set<UUID> = []
    @State private var isUngroupedConnectionGroupCollapsed = false
    @FocusState private var searchFocused: Bool

    var body: some View {
        @Bindable var model = model
        VStack(spacing: 0) {
            VStack(spacing: 8) {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("Search connections", text: $model.searchText)
                        .textFieldStyle(.plain)
                        .focused($searchFocused)
                    if model.searchText.isEmpty {
                        Text("⇧⌘P")
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(.tertiary)
                    } else {
                        SunShellIconButton(
                            symbol: "xmark.circle.fill",
                            help: "Clear search",
                            tint: .secondary,
                            size: 20
                        ) { model.searchText = "" }
                    }
                }
                .padding(.horizontal, SunShellSpacing.medium)
                .frame(height: LayoutMetrics.standardControlHeight)
                .sunShellSearchSurface(focused: searchFocused)
            }
            .padding(.horizontal, 10).padding(.top, 9).padding(.bottom, 6)

            List {
                Section {
                    ForEach(model.regularWorkspaces) { workspace in
                        HStack(spacing: 2) {
                            Button {
                                model.selectWorkspace(workspace.id)
                            } label: {
                                WorkspaceSidebarRow(
                                    workspace: workspace,
                                    selected: workspace.id == model.selectedWorkspaceID
                                )
                            }
                            .buttonStyle(SunShellInteractiveButtonStyle(
                                role: .sidebar,
                                selected: workspace.id == model.selectedWorkspaceID
                            ))
                            .frame(maxWidth: .infinity, alignment: .leading)

                            Menu {
                                workspaceActions(workspace)
                            } label: {
                                Image(systemName: "ellipsis")
                                    .frame(width: LayoutMetrics.iconButtonSize,
                                           height: LayoutMetrics.iconButtonSize)
                                    .contentShape(Rectangle())
                            }
                            .menuStyle(.borderlessButton)
                            .buttonStyle(SunShellInteractiveButtonStyle(role: .icon))
                            .fixedSize()
                            .opacity(
                                hoveredWorkspaceID == workspace.id
                                    || model.selectedWorkspaceID == workspace.id ? 1 : 0
                            )
                            .accessibilityLabel("Workspace actions")
                        }
                        .contentShape(Rectangle())
                        .background(
                            terminalDropWorkspaceID == workspace.id
                                ? theme.accent(for: colorScheme).opacity(0.14)
                                : .clear,
                            in: RoundedRectangle(cornerRadius: 6)
                        )
                        .onHover { hovering in
                            hoveredWorkspaceID = hovering ? workspace.id : nil
                        }
                        // Cross-workspace move: a dragged terminal tab or pane
                        // dropped on another workspace row moves there with its
                        // runtime intact (session IDs never change).
                        .onDrop(of: [UTType.text], isTargeted: Binding(
                            get: { terminalDropWorkspaceID == workspace.id },
                            set: { targeted in
                                let dragActive = model.interaction.draggedTabID != nil
                                    || model.interaction.draggedPaneID != nil
                                if targeted, dragActive, workspace.id != model.selectedWorkspaceID {
                                    terminalDropWorkspaceID = workspace.id
                                } else if terminalDropWorkspaceID == workspace.id {
                                    terminalDropWorkspaceID = nil
                                }
                            }
                        )) { _ in
                            terminalDropWorkspaceID = nil
                            return model.moveDraggedItem(toWorkspace: workspace.id)
                        }
                        .contextMenu {
                            workspaceActions(workspace)
                        }
                    }
                } header: {
                    SunShellSectionHeader("Workspaces", symbol: "rectangle.3.group") {
                        SunShellIconMenu(symbol: "plus", help: "New workspace") {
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
                        }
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
                    SunShellSectionHeader("Templates", symbol: "square.on.square") {
                        SunShellIconButton(symbol: "plus", help: "Save current as template") {
                            model.beginSaveCurrentAsTemplate()
                        }
                        .disabled(model.selectedWorkspace == nil)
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
                        // One grouping pass; filtering per group re-walked the
                        // filtered list once per group per body pass.
                        let hostsByGroup = Dictionary(
                            grouping: model.filteredHosts, by: \.groupID
                        )
                        ForEach(model.connectionGroups) { group in
                            let hosts = hostsByGroup[group.id] ?? []
                            if !hosts.isEmpty || model.searchText.isEmpty {
                                DisclosureGroup(
                                    isExpanded: connectionGroupExpansionBinding(for: group.id)
                                ) {
                                    ForEach(hosts) { host in HostRow(host: host) }
                                } label: {
                                    connectionGroupLabel(
                                        group.name,
                                        count: hosts.count,
                                        isExpanded: isConnectionGroupExpanded(group.id)
                                    )
                                }
                            }
                        }
                        let ungrouped = hostsByGroup[nil] ?? []
                        if !ungrouped.isEmpty {
                            DisclosureGroup(
                                isExpanded: ungroupedConnectionGroupExpansionBinding
                            ) {
                                ForEach(ungrouped) { host in HostRow(host: host) }
                            } label: {
                                connectionGroupLabel(
                                    String(localized: "Ungrouped"),
                                    count: ungrouped.count,
                                    isExpanded: isUngroupedConnectionGroupExpanded,
                                    symbol: "tray"
                                )
                            }
                        }
                    }
                } header: {
                    SunShellSectionHeader("Connections", symbol: "network") {
                        SunShellIconMenu(symbol: "plus", help: "New connection") {
                            Button("New connection", systemImage: "plus") { model.beginNewHost() }
                            Button("Import ~/.ssh/config", systemImage: "square.and.arrow.down") { model.prepareSSHConfigImport() }
                        }
                    }
                }
            }
            .listStyle(.sidebar)
            .scrollContentBackground(.hidden)

            HStack {
                Label(model.activeSession?.title ?? String(localized: "No terminal selected"), systemImage: "scope")
                    .lineLimit(1)
                    .help("Sidebar and inspector actions target the terminal most recently clicked with the mouse.")
                Spacer()
                SettingsLink {
                    Image(systemName: "gearshape")
                        .frame(width: LayoutMetrics.compactIconButtonSize,
                               height: LayoutMetrics.compactIconButtonSize)
                }
                .buttonStyle(SunShellInteractiveButtonStyle(role: .icon))
                .help("Settings")
            }
            .font(.caption).foregroundStyle(.secondary)
            .padding(.horizontal, 12).frame(height: 36)
            .overlay(alignment: .top) { Rectangle().fill(theme.separator(for: colorScheme)).frame(height: 0.5) }
        }
        .background(theme.sidebarBackground(for: colorScheme))
        .alert(
            "Rename workspace",
            isPresented: Binding(
                get: { workspaceToRename != nil },
                set: { if !$0 { workspaceToRename = nil } }
            )
        ) {
            TextField("Workspace name", text: $workspaceNameDraft)
            Button("Cancel", role: .cancel) {
                workspaceToRename = nil
            }
            Button("Rename") {
                renamePendingWorkspace()
            }
            .keyboardShortcut(.defaultAction)
            .disabled(workspaceNameDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        } message: {
            Text("Choose a unique workspace name.")
        }
        .confirmationDialog(
            "Delete workspace?",
            isPresented: Binding(
                get: { workspaceToDelete != nil },
                set: { if !$0 { workspaceToDelete = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("Delete workspace", role: .destructive) {
                deletePendingWorkspace()
            }
            Button("Cancel", role: .cancel) {
                workspaceToDelete = nil
            }
        } message: {
            Text(workspaceDeletionMessage)
        }
    }

    @ViewBuilder private func workspaceActions(_ workspace: Workspace) -> some View {
        Button("Rename", systemImage: "pencil") {
            workspaceNameDraft = workspace.name
            workspaceToRename = workspace
        }
        Divider()
        Button("Delete", systemImage: "trash", role: .destructive) {
            workspaceToDelete = workspace
        }
    }

    private func renamePendingWorkspace() {
        guard let workspace = workspaceToRename else { return }
        do {
            try model.renameWorkspace(workspace.id, name: workspaceNameDraft)
            workspaceToRename = nil
        } catch {
            model.banner = error.localizedDescription
        }
    }

    private func deletePendingWorkspace() {
        guard let workspace = workspaceToDelete else { return }
        workspaceToDelete = nil
        model.deleteWorkspace(workspace)
    }

    private func connectionGroupExpansionBinding(for groupID: UUID) -> Binding<Bool> {
        Binding(
            get: { isConnectionGroupExpanded(groupID) },
            set: { isExpanded in
                guard model.searchText.isEmpty else { return }
                if isExpanded {
                    collapsedConnectionGroupIDs.remove(groupID)
                } else {
                    collapsedConnectionGroupIDs.insert(groupID)
                }
            }
        )
    }

    private func isConnectionGroupExpanded(_ groupID: UUID) -> Bool {
        !collapsedConnectionGroupIDs.contains(groupID) || !model.searchText.isEmpty
    }

    private var ungroupedConnectionGroupExpansionBinding: Binding<Bool> {
        Binding(
            get: { isUngroupedConnectionGroupExpanded },
            set: { isExpanded in
                guard model.searchText.isEmpty else { return }
                isUngroupedConnectionGroupCollapsed = !isExpanded
            }
        )
    }

    private var isUngroupedConnectionGroupExpanded: Bool {
        !isUngroupedConnectionGroupCollapsed || !model.searchText.isEmpty
    }

    private func connectionGroupLabel(
        _ title: String,
        count: Int,
        isExpanded: Bool,
        symbol: String = "folder"
    ) -> some View {
        HStack(spacing: 6) {
            Label(
                title,
                systemImage: symbol == "folder" && isExpanded ? "folder.fill" : symbol
            )
            Spacer()
            Text(count, format: .number)
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.tertiary)
        }
        .font(.caption.weight(.medium))
        .foregroundStyle(.secondary)
    }

    private var workspaceDeletionMessage: String {
        guard let workspaceToDelete else { return "" }
        let impact = model.workspaceDeletionImpact([workspaceToDelete.id])
        guard !impact.activeWorkspaceIDs.isEmpty else {
            return String(
                localized: "This workspace and its \(impact.terminalCount) saved terminals will be removed."
            )
        }
        return String(
            localized: "Deleting this workspace stops \(impact.runningTerminalCount) terminals, \(impact.runningAgentCount) Agents, \(impact.runningForwardCount) forwards, and \(impact.recordingCount) recordings."
        )
    }
}

private struct WorkspaceSidebarRow: View {
    let workspace: Workspace
    let selected: Bool

    var body: some View {
        HStack(spacing: 9) {
            TaskFocusRail(active: selected).frame(height: 27)
            VStack(alignment: .leading, spacing: 2) {
                Text(workspace.name).font(.subheadline.weight(selected ? .semibold : .regular)).lineLimit(1)
                Text("\(workspace.tabs.count) tabs · \(workspace.allTerminalIDs.count) panes")
                    .font(.caption2).foregroundStyle(.secondary)
            }
            Spacer()
        }
        .padding(.horizontal, 7).padding(.vertical, 5).contentShape(Rectangle())
    }
}

private struct TemplateRow: View {
    @Environment(\.sunShellTheme) private var theme
    @Environment(AppModel.self) private var model
    @Environment(\.colorScheme) private var colorScheme
    let template: Workspace
    var body: some View {
        HStack(spacing: 9) {
            Image(systemName: "square.on.square").foregroundStyle(theme.accent(for: colorScheme)).frame(width: 18)
            VStack(alignment: .leading, spacing: 2) {
                Text(template.name).lineLimit(1)
                Text("\(template.tabs.count) tabs · \(template.allTerminalIDs.count) panes · \(sshCount) SSH")
                    .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            SunShellIconButton(symbol: "play.fill", help: "Create workspace",
                               tint: theme.accent(for: colorScheme)) { model.instantiateTemplate(template) }
                .opacity(0.82)
        }
        .padding(.horizontal, 10).padding(.vertical, 7).contentShape(Rectangle())
        .sunShellInteractiveRow()
        .focusable()
        .onKeyPress(.return) { model.instantiateTemplate(template); return .handled }
        .onKeyPress(.space) { model.instantiateTemplate(template); return .handled }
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
    @Environment(\.sunShellTheme) private var theme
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
                    Text(engineLabel)
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .padding(.horizontal, 4).padding(.vertical, 1)
                        .background(theme.raisedFill(for: colorScheme), in: Capsule())
                }.font(.caption2).foregroundStyle(.secondary)
            }
            Spacer()
            Button {
                if case .completed = model.connectionTestStates[host.id] { showDiagnostic = true }
                else { model.testConnection(host) }
            } label: {
                switch model.connectionTestStates[host.id] {
                case .testing:
                    ProgressView()
                        .controlSize(.mini)
                        .frame(width: LayoutMetrics.iconButtonSize,
                               height: LayoutMetrics.iconButtonSize)
                case .completed(let report):
                    Image(systemName: report.succeeded ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                        .foregroundStyle(report.succeeded ? .green : .orange)
                        .frame(width: LayoutMetrics.iconButtonSize,
                               height: LayoutMetrics.iconButtonSize)
                case nil:
                    Image(systemName: "bolt.horizontal.circle")
                        .frame(width: LayoutMetrics.iconButtonSize,
                               height: LayoutMetrics.iconButtonSize)
                }
            }
            .buttonStyle(SunShellInteractiveButtonStyle(role: .icon))
            .help(model.connectionTestStates[host.id].map { state in
                if case .testing = state { return String(localized: "Cancel connection test") }
                return String(localized: "Run connection test again")
            } ?? String(localized: "Test connection"))
            .popover(isPresented: $showDiagnostic, arrowEdge: .trailing) {
                if case .completed(let report) = model.connectionTestStates[host.id] {
                    ConnectionDiagnosticReportView(report: report) {
                        model.testConnection(host); showDiagnostic = false
                    } editConnection: {
                        model.beginEditHost(host); showDiagnostic = false
                    }
                }
            }
            Button { model.beginEditHost(host) } label: {
                Image(systemName: "gearshape")
                    .frame(width: LayoutMetrics.iconButtonSize,
                           height: LayoutMetrics.iconButtonSize)
            }
            .buttonStyle(SunShellInteractiveButtonStyle(role: .icon))
            .foregroundStyle(.secondary).help("Connection settings")
        }
        .padding(.horizontal, 10).padding(.vertical, 6).contentShape(Rectangle())
        .sunShellInteractiveRow()
        .focusable()
        .onKeyPress(.return) { model.openHostInNewTab(host); return .handled }
        .onKeyPress(.space) { model.openHostInNewTab(host); return .handled }
        .onTapGesture(count: 2) { model.openHostInNewTab(host) }
        .onDrag {
            model.beginConnectionDrag(host.id)
            let payload = WorkspaceDragPayload(
                kind: .connection,
                id: host.id,
                sourceTabID: nil
            )
            return NSItemProvider(object: payload.encodedString as NSString)
        }
        .help("Drag into a terminal half to split, or onto the tab bar to open a tab")
        .onChange(of: model.connectionTestStates[host.id]) { _, state in
            if case .completed = state { showDiagnostic = true }
            if state == nil { showDiagnostic = false }
        }
        .contextMenu {
            Button("Open in new tab") { model.openHostInNewTab(host) }
            Button("Open in active pane") { model.replaceActivePane(with: host) }
                .disabled(model.activeSession == nil)
            Button("Split to the right") { model.splitRight(with: host) }
                .disabled(model.activeSession == nil)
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
        let editConnection: () -> Void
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
                        .lineLimit(6).padding(8).sunShellSurface(.field, radius: 7)
                }
                HStack {
                    if report.failureKind == .hostKey {
                        Button("Connection Settings", action: editConnection)
                    }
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
        if model.isWorkspaceOpen {
            ToolbarItemGroup(placement: .navigation) {
                Button {
                    model.showConsole()
                } label: {
                    Image(systemName: "square.grid.2x2")
                }
                .accessibilityLabel("Management Console")
                .help("Back to Management Console")
                Button { model.toggleSidebar() } label: {
                    Image(systemName: "sidebar.left")
                }
                .accessibilityLabel(leftSidebarVisible ? "Hide left sidebar" : "Show left sidebar")
                .help(leftSidebarVisible ? "Hide left sidebar (⌃⌘S)" : "Show left sidebar (⌃⌘S)")
            }
            ToolbarItemGroup(placement: .primaryAction) {
                Menu {
                    Button("New tab like active terminal", systemImage: "plus") {
                        model.newTabMatchingActive()
                    }
                    Button("New local shell", systemImage: "terminal") {
                        model.newLocalTab()
                    }
                } label: {
                    Label("New terminal", systemImage: "plus")
                        .labelStyle(.iconOnly)
                }
                .accessibilityLabel("New terminal")
                .help("New terminal (⌘T)")

                Menu {
                    Button("Split right", systemImage: "rectangle.split.2x1") {
                        model.splitActive(.horizontal)
                    }
                    Button("Split down", systemImage: "rectangle.split.1x2") {
                        model.splitActive(.vertical)
                    }
                } label: {
                    Label("Split terminal", systemImage: "rectangle.split.2x1")
                        .labelStyle(.iconOnly)
                }
                .accessibilityLabel("Split terminal")
                .help("Split terminal (⌘D)")

                Button { model.toggleFocusMode() } label: { Label("Focus mode", systemImage: model.focusMode ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right") }.help("Focus mode")
                Button { model.toggleInspector() } label: {
                    Image(systemName: "sidebar.right")
                }
                .accessibilityLabel(inspectorVisible ? "Hide right sidebar" : "Show right sidebar")
                .help(inspectorVisible ? "Hide right sidebar (⌥⌘I)" : "Show right sidebar (⌥⌘I)")
            }
        } else if let workspace = model.backgroundWorkspace {
            ToolbarItemGroup(placement: .navigation) {
                Button {
                    model.returnToBackgroundWorkspace()
                } label: {
                    Image(systemName: "terminal")
                }
                .accessibilityLabel("Back to Terminal")
                .help("Back to \(workspace.name)")
            }
        }
    }

    private var inspectorVisible: Bool {
        !model.focusMode && model.selectedWorkspace?.inspectorVisible == true
    }

    private var leftSidebarVisible: Bool { !model.focusMode && model.sidebarVisible }
}

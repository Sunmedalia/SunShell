import AppKit
import SwiftUI
import TaskShellCore
import UniformTypeIdentifiers

private struct PendingAICommandRun {
    var command: String
    var targetID: UUID
    var targetTitle: String
}

struct AIInspector: View {
    @Environment(\.sunShellTheme) private var theme
    @Environment(AppModel.self) private var model
    @Environment(\.colorScheme) private var colorScheme
    @AppStorage("aiLiveTerminalContext") private var includeTerminalContext = false
    @State private var prompt = ""
    @State private var showFileImporter = false
    @State private var pendingSnippet: String?
    @State private var snippetName = "AI command"
    @State private var noteTextToAppend: String?
    @State private var conversationToDelete: AIConversation?
    @State private var pendingRun: PendingAICommandRun?
    @State private var terminalPreview: String?

    var body: some View {
        Group {
            if let workspace = model.selectedWorkspace {
                VStack(spacing: 0) {
                    conversationToolbar(workspaceID: workspace.id)
                    Rectangle().fill(theme.separator(for: colorScheme)).frame(height: 0.5)
                    terminalContextBar
                    Rectangle().fill(theme.separator(for: colorScheme)).frame(height: 0.5)
                    messages(workspaceID: workspace.id)
                    composer(workspaceID: workspace.id)
                }
                .fileImporter(isPresented: $showFileImporter,
                              allowedContentTypes: [.plainText, .sourceCode, .json, .xml],
                              allowsMultipleSelection: true) { result in
                    if case .success(let urls) = result { urls.forEach(model.attachLocalFileToAI) }
                    if case .failure(let error) = result { model.showNotice(error.localizedDescription, level: .error) }
                }
                .sheet(isPresented: Binding(get: { pendingSnippet != nil }, set: { if !$0 { pendingSnippet = nil } })) {
                    VStack(alignment: .leading, spacing: 14) {
                        Text("Save AI command").font(.title3.weight(.semibold))
                        TextField("Snippet name", text: $snippetName)
                        Text(pendingSnippet ?? "").font(.system(.body, design: .monospaced))
                            .padding(10).frame(maxWidth: .infinity, alignment: .leading)
                            .sunShellSurface(.field, radius: 7)
                        Text("Review the command before saving it. AI-generated commands are marked Caution.")
                            .font(.caption).foregroundStyle(.secondary)
                        HStack {
                            Spacer(); Button("Cancel") { pendingSnippet = nil }
                            Button("Save") {
                                if let command = pendingSnippet { model.saveAICommandAsSnippet(command, name: snippetName) }
                                pendingSnippet = nil
                            }.buttonStyle(.borderedProminent).disabled(snippetName.trimmingCharacters(in: .whitespaces).isEmpty)
                        }
                    }.padding(20).frame(width: 480)
                }
                .confirmationDialog("Append this AI response to workspace notes?", isPresented: Binding(
                    get: { noteTextToAppend != nil }, set: { if !$0 { noteTextToAppend = nil } }
                ), titleVisibility: .visible) {
                    Button("Append to notes") {
                        if let text = noteTextToAppend { model.appendAITextToNotes(text) }
                        noteTextToAppend = nil
                    }
                    Button("Cancel", role: .cancel) { noteTextToAppend = nil }
                }
                .confirmationDialog("Delete this AI conversation?", isPresented: Binding(
                    get: { conversationToDelete != nil }, set: { if !$0 { conversationToDelete = nil } }
                ), titleVisibility: .visible) {
                    Button("Delete", role: .destructive) {
                        if let id = conversationToDelete?.id { model.ai.deleteConversation(id) }
                        conversationToDelete = nil
                    }
                    Button("Cancel", role: .cancel) { conversationToDelete = nil }
                } message: { Text("The local conversation history will be permanently removed.") }
                .confirmationDialog("Run this AI command in the active terminal?", isPresented: Binding(
                    get: { pendingRun != nil }, set: { if !$0 { pendingRun = nil } }
                ), titleVisibility: .visible) {
                    Button("Run command") {
                        guard let pendingRun else { return }
                        model.runAICommand(pendingRun.command, targetID: pendingRun.targetID)
                        self.pendingRun = nil
                    }
                    Button("Cancel", role: .cancel) { pendingRun = nil }
                } message: {
                    if let pendingRun {
                        Text("Target: \(pendingRun.targetTitle)\n\n\(pendingRun.command)")
                    }
                }
            }
        }
        .onAppear { refreshTerminalPreview() }
        .onChange(of: model.activeSession?.id) { _, _ in refreshTerminalPreview() }
        .onChange(of: includeTerminalContext) { _, enabled in
            if enabled { refreshTerminalPreview() }
            else { terminalPreview = nil }
        }
    }

    private var terminalContextBar: some View {
        VStack(spacing: 5) {
            HStack(spacing: 7) {
                Image(systemName: "terminal.fill").foregroundStyle(theme.accent(for: colorScheme))
                VStack(alignment: .leading, spacing: 1) {
                    Text(model.activeSession?.title ?? String(localized: "No terminal selected"))
                        .font(.caption.weight(.semibold)).lineLimit(1)
                    Text(activeTerminalLocation).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer()
                Toggle("Live context", isOn: $includeTerminalContext)
                    .toggleStyle(.switch).controlSize(.mini).font(.caption2)
                Button {
                    model.attachActiveTerminalSnapshotToAI()
                    refreshTerminalPreview()
                } label: { Image(systemName: "arrow.clockwise") }
                    .buttonStyle(.plain).help("Refresh terminal context now")
                    .disabled(model.activeSession == nil)
            }
            Text(includeTerminalContext
                 ? "Recent terminal output and directory are refreshed with every request."
                 : "Terminal output will not be attached automatically.")
                .font(.caption2).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 10).padding(.vertical, 8)
        .background(theme.accent(for: colorScheme).opacity(includeTerminalContext ? 0.055 : 0))
    }

    private func conversationToolbar(workspaceID: UUID) -> some View {
        HStack(spacing: 8) {
            Menu {
                ForEach(model.ai.conversations(workspaceID: workspaceID)) { conversation in
                    Button(conversation.title) { model.ai.selectConversation(conversation.id) }
                }
            } label: {
                Text(model.ai.conversation(workspaceID: workspaceID)?.title ?? String(localized: "New conversation"))
                    .lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
            }.menuStyle(.borderlessButton)
            Button { _ = model.ai.newConversation(workspaceID: workspaceID) } label: { Image(systemName: "plus") }
                .buttonStyle(.plain).help("New AI conversation")
            if let conversation = model.ai.conversation(workspaceID: workspaceID) {
                Menu {
                    Picker("Provider", selection: Binding(
                        get: { conversation.providerProfileID ?? model.ai.defaultProfile?.id ?? UUID() },
                        set: { model.ai.setProvider($0, conversationID: conversation.id) }
                    )) {
                        ForEach(model.ai.profiles) { Text("\($0.name) · \($0.modelID.isEmpty ? "No model" : $0.modelID)").tag($0.id) }
                    }
                    Divider()
                    Button("Delete conversation", role: .destructive) { conversationToDelete = conversation }
                } label: { Image(systemName: "ellipsis.circle") }.menuStyle(.borderlessButton).frame(width: 20)
            }
        }.padding(.horizontal, 10).frame(height: 38)
    }

    @ViewBuilder private func messages(workspaceID: UUID) -> some View {
        if let conversation = model.ai.conversation(workspaceID: workspaceID), !conversation.messages.isEmpty {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        ForEach(conversation.messages) { message in
                            messageView(
                                message,
                                workspaceID: workspaceID,
                                isStreamingMessage: model.ai.isStreaming(workspaceID: workspaceID)
                                    && conversation.messages.last?.id == message.id
                            )
                            .id(message.id)
                        }
                        if model.ai.isStreaming(workspaceID: workspaceID) {
                            HStack(spacing: 7) {
                                ProgressView().controlSize(.small)
                                Text(model.ai.isReasoning(workspaceID: workspaceID)
                                     ? "Model is reasoning…" : "Waiting for model response…")
                                    .font(.caption).foregroundStyle(.secondary)
                            }.padding(.horizontal, 12)
                        }
                    }.padding(10)
                }
                .onChange(of: conversation.messages.last?.content) { _, _ in
                    guard let id = conversation.messages.last?.id else { return }
                    if model.ai.isStreaming(workspaceID: workspaceID) { proxy.scrollTo(id, anchor: .bottom) }
                    else { withAnimation { proxy.scrollTo(id, anchor: .bottom) } }
                }
            }
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    VStack(alignment: .leading, spacing: 5) {
                        Label("Terminal Copilot", systemImage: "sparkles")
                            .font(.title3.weight(.semibold))
                        Text("Understand the active terminal, diagnose failures and turn suggestions into commands.")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 8) {
                        copilotAction("Diagnose", symbol: "stethoscope",
                                      prompt: "Diagnose the most recent terminal failure. Identify the root cause from the observed output, then give the safest next command and a verification command.",
                                      workspaceID: workspaceID)
                        copilotAction("Explain screen", symbol: "text.magnifyingglass",
                                      prompt: "Explain what the active terminal is currently showing and what task appears to be in progress. Focus on the observed output.",
                                      workspaceID: workspaceID)
                        copilotAction("Next step", symbol: "arrow.right.circle",
                                      prompt: "Based on the active terminal state, recommend the single best next step. Include one command when appropriate and explain the expected result.",
                                      workspaceID: workspaceID)
                        copilotAction("Generate command", symbol: "chevron.left.forwardslash.chevron.right",
                                      prompt: "Generate the single best shell command for the current terminal task. Explain what it changes, then provide a verification command.",
                                      workspaceID: workspaceID)
                    }
                    if includeTerminalContext, let preview = activeTerminalPreview {
                        VStack(alignment: .leading, spacing: 7) {
                            Label("Terminal context preview", systemImage: "terminal")
                                .font(.caption.weight(.semibold))
                            Text(preview)
                                .font(.system(size: 10.5, design: .monospaced))
                                .foregroundStyle(.secondary).lineLimit(10)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .padding(10).sunShellSurface(.raised, radius: 7)
                    }
                    if !activeProviderReady {
                        HStack {
                            Label("Configure an AI provider before using Terminal Copilot.",
                                  systemImage: "exclamationmark.triangle")
                                .font(.caption).foregroundStyle(.orange)
                            Spacer()
                            SettingsLink { Text("Configure") }.buttonStyle(.link)
                        }
                    }
                }.padding(14)
            }
        }
    }

    private func copilotAction(_ title: LocalizedStringKey, symbol: String,
                               prompt: String, workspaceID: UUID) -> some View {
        Button {
            model.sendTerminalAI(prompt, workspaceID: workspaceID,
                                 includeTerminalContext: includeTerminalContext)
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                Image(systemName: symbol).font(.body).foregroundStyle(theme.accent(for: colorScheme))
                Text(title).font(.caption.weight(.semibold))
            }
            .frame(maxWidth: .infinity, minHeight: 54, alignment: .leading)
            .padding(9).sunShellSurface(.field, radius: 7)
        }
        .buttonStyle(.plain)
        .disabled(!activeProviderReady || model.activeSession == nil
                  || model.ai.isStreaming(workspaceID: workspaceID))
    }

    private func messageView(_ message: AIMessage, workspaceID: UUID,
                             isStreamingMessage: Bool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label(message.role == .user ? "You" : "Assistant",
                      systemImage: message.role == .user ? "person.crop.circle" : "sparkles")
                    .font(.caption.weight(.semibold))
                Spacer()
                Button { copy(message.content) } label: { Image(systemName: "doc.on.doc") }
                    .buttonStyle(.plain).help("Copy")
            }
            if !message.attachments.isEmpty {
                HStack(spacing: 4) {
                    ForEach(message.attachments) { attachment in
                        Label("\(attachment.title) · \(ByteCountFormatter.string(fromByteCount: Int64(attachment.byteCount), countStyle: .file))",
                              systemImage: attachmentIcon(attachment.source))
                            .font(.caption2).padding(.horizontal, 7).frame(height: 22)
                            .background(theme.accent(for: colorScheme).opacity(0.10), in: Capsule())
                    }
                }
            }
            if !message.content.isEmpty {
                Group {
                    if isStreamingMessage { Text(message.content) }
                    else { Text(markdown(message.content)) }
                }
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            if message.role == .assistant, !isStreamingMessage {
                ForEach(Array(ShellCodeExtractor.commands(in: message.content).enumerated()), id: \.offset) { _, command in
                    VStack(alignment: .leading, spacing: 6) {
                        Text(command).font(.system(size: 11, design: .monospaced)).textSelection(.enabled)
                        HStack {
                            Button("Insert") {
                                guard let target = model.activeSession?.id else { return }
                                model.insertAICommand(command, targetID: target)
                            }.disabled(model.activeSession == nil)
                            Button("Run") {
                                guard let target = model.activeSession else { return }
                                pendingRun = PendingAICommandRun(
                                    command: command,
                                    targetID: target.id,
                                    targetTitle: target.title
                                )
                            }
                                .disabled(model.activeSession == nil)
                            Button("Save snippet") { snippetName = "AI command"; pendingSnippet = command }
                        }.controlSize(.small)
                    }.padding(9).sunShellSurface(.field, radius: 6)
                }
                HStack {
                    Button("Append to notes") { noteTextToAppend = message.content }
                    Button("Regenerate") {
                        if let workspaceID = model.selectedWorkspaceID { model.ai.regenerate(workspaceID: workspaceID) }
                    }.disabled(model.ai.isStreaming(workspaceID: workspaceID))
                }.buttonStyle(.link).font(.caption)
            }
        }
        .padding(10).frame(maxWidth: .infinity, alignment: .leading)
        .background(message.role == .user ? theme.accent(for: colorScheme).opacity(0.07) : Color.primary.opacity(0.035),
                    in: RoundedRectangle(cornerRadius: 8))
    }

    private func composer(workspaceID: UUID) -> some View {
        let attachments = model.ai.pendingAttachments(workspaceID: workspaceID)
        return VStack(spacing: 7) {
            Rectangle().fill(theme.separator(for: colorScheme)).frame(height: 0.5)
            if !attachments.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 5) {
                        ForEach(attachments) { attachment in
                            HStack(spacing: 4) {
                                Text(attachment.title).lineLimit(1)
                                Button {
                                    model.ai.removeAttachment(attachment.id, workspaceID: workspaceID)
                                } label: { Image(systemName: "xmark") }
                                    .buttonStyle(.plain)
                            }.font(.caption2).padding(.horizontal, 7).frame(height: 23)
                                .background(theme.accent(for: colorScheme).opacity(0.12), in: Capsule())
                                .help(attachment.content)
                        }
                    }.padding(.horizontal, 10)
                }
            }
            if let error = model.ai.conversationError(workspaceID: workspaceID) {
                HStack(alignment: .top, spacing: 7) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    Text(error).font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    if model.ai.failedConversationID(workspaceID: workspaceID)
                        == model.ai.conversation(workspaceID: workspaceID)?.id {
                        Button("Retry") { model.ai.regenerate(workspaceID: workspaceID) }.controlSize(.small)
                    }
                    Button { model.ai.clearError(workspaceID: workspaceID) } label: { Image(systemName: "xmark") }
                        .buttonStyle(.plain).help("Dismiss")
                }
                .padding(8).sunShellSurface(.raised, radius: 7).padding(.horizontal, 10)
            }
            TextEditor(text: $prompt).font(.body).scrollContentBackground(.hidden)
                .padding(7).frame(minHeight: 62, maxHeight: 120).sunShellSurface(.field, radius: 7)
                .padding(.horizontal, 10)
                .onKeyPress(phases: .down) { keyPress in
                    guard keyPress.key == .return, keyPress.modifiers.contains(.command) else { return .ignored }
                    submit(workspaceID: workspaceID); return .handled
                }
            HStack(spacing: 10) {
                Menu {
                    Button("Current terminal context") { model.attachActiveTerminalSnapshotToAI() }
                    Button("Terminal selection") { model.attachActiveTerminalSelectionToAI() }
                    Button("Workspace notes") { model.attachWorkspaceNotesToAI() }
                    Button("Text file…") { showFileImporter = true }
                } label: { Image(systemName: "paperclip") }.menuStyle(.borderlessButton).frame(width: 20)
                Menu {
                    ForEach(model.ai.profiles) { profile in
                        Button {
                            model.ai.setProvider(profile.id, workspaceID: workspaceID)
                        } label: {
                            if profile.id == activeProfile?.id { Label(profile.name, systemImage: "checkmark") }
                            else { Text(profile.name) }
                        }
                    }
                } label: {
                    Text(providerSummary).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                }.menuStyle(.borderlessButton)
                Spacer()
                if model.ai.isStreaming(workspaceID: workspaceID) {
                    Button("Stop") { model.ai.stop(workspaceID: workspaceID) }.buttonStyle(.bordered)
                } else {
                    Button("Send") {
                        submit(workspaceID: workspaceID)
                    }.buttonStyle(.borderedProminent)
                        .disabled(!activeProviderReady
                                  || prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                  && attachments.isEmpty)
                }
            }.padding(.horizontal, 10)
            HStack(spacing: 6) {
                Label(model.activeSession?.title ?? String(localized: "No terminal selected"), systemImage: "scope")
                    .lineLimit(1).help("AI command actions target the terminal most recently clicked with the mouse.")
                Spacer()
                Text("⌘↩ Send").monospaced().foregroundStyle(.tertiary)
                if let activeProfile, !model.ai.hasCredential(activeProfile) {
                    SettingsLink { Label("Set API key", systemImage: "key") }.buttonStyle(.link)
                }
            }.font(.caption2).foregroundStyle(.secondary).padding(.horizontal, 10).padding(.bottom, 10)
        }
    }

    private var activeProfile: AIProviderProfile? {
        let conversation = model.selectedWorkspaceID.flatMap { model.ai.conversation(workspaceID: $0) }
        return model.ai.profile(forConversation: conversation)
    }

    private var providerSummary: String {
        guard let profile = activeProfile else { return String(localized: "No AI provider") }
        return "\(profile.name) · \(profile.modelID.isEmpty ? String(localized: "No model") : profile.modelID)"
    }
    private var activeTerminalLocation: String {
        guard let session = model.activeSession else { return String(localized: "Choose a terminal to enable Copilot") }
        // Debounced mirror, so the inspector does not observe the runtime
        // registry that every terminal mutates.
        return model.titles.directory(for: session) ?? "~"
    }
    private var activeTerminalPreview: String? {
        terminalPreview
    }
    private var activeProviderReady: Bool {
        guard let profile = activeProfile else { return false }
        return !profile.modelID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && model.ai.hasCredential(profile)
    }
    private func submit(workspaceID: UUID) {
        guard !model.ai.isStreaming(workspaceID: workspaceID) else { return }
        let value = prompt; prompt = ""
        model.sendTerminalAI(value, workspaceID: workspaceID, includeTerminalContext: includeTerminalContext)
    }
    private func refreshTerminalPreview() {
        guard includeTerminalContext, let sessionID = model.activeSession?.id else {
            terminalPreview = nil
            return
        }
        terminalPreview = model.runtimes.recentOutput(for: sessionID, maximumBytes: 2_048)
    }
    private func markdown(_ value: String) -> AttributedString { (try? AttributedString(markdown: value)) ?? AttributedString(value) }
    private func copy(_ value: String) { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(value, forType: .string) }
    private func attachmentIcon(_ source: AIContextSource) -> String {
        switch source {
        case .terminalSelection: "selection.pin.in.out"
        case .terminalSnapshot: "terminal.fill"
        case .workspaceNotes: "note.text"
        case .localFile: "doc"
        case .remoteFile: "network"
        }
    }
}

struct AISettingsView: View {
    @Environment(AppModel.self) private var model
    @State private var editingProfile: AIProviderProfile?

    var body: some View {
        Form {
            Section("Status") {
                if let profile = model.ai.defaultProfile {
                    HStack(spacing: 10) {
                        Image(systemName: providerReady(profile) ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                            .foregroundStyle(providerReady(profile) ? .green : .orange)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(providerReady(profile) ? "AI is ready" : "AI needs configuration")
                                .fontWeight(.medium)
                            Text("\(profile.name) · \(profile.modelID.isEmpty ? String(localized: "No model") : profile.modelID)")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Configure") { editingProfile = profile }
                    }
                } else {
                    Label("Add an AI provider to begin.", systemImage: "sparkles")
                }
            }
            Section("Providers") {
                ForEach(model.ai.profiles) { profile in
                    let credentialConfigured = model.ai.hasCredential(profile)
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack { Text(profile.name).fontWeight(.medium); if profile.isDefault { Text("DEFAULT").font(.system(size: 8, weight: .bold)).foregroundStyle(.blue) } }
                            Text("\(profile.baseURL.absoluteString) · \(profile.modelID.isEmpty ? "No model" : profile.modelID)")
                                .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            HStack(spacing: 8) {
                                Label(credentialConfigured ? "API key configured" : "Missing API key",
                                      systemImage: credentialConfigured ? "key.fill" : "key.slash")
                                if !profile.modelID.isEmpty {
                                    Label(profile.modelID, systemImage: "cpu")
                                }
                            }.font(.caption2).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if model.ai.testingProfileID == profile.id { ProgressView().controlSize(.mini) }
                        else { Button("Test") { Task { await model.ai.testConnection(profileID: profile.id) } } }
                        if let models = model.ai.discoveredModels[profile.id], !models.isEmpty {
                            Menu("Choose") {
                                ForEach(models) { modelValue in
                                    Button(modelValue.id) { model.ai.setModel(modelValue.id, profileID: profile.id) }
                                }
                            }
                        }
                        Button { editingProfile = profile } label: { Image(systemName: "pencil") }
                        Button(role: .destructive) { model.ai.deleteProfile(profile.id) } label: { Image(systemName: "trash") }
                    }
                    if let models = model.ai.discoveredModels[profile.id], !models.isEmpty {
                        Text("Discovered: \(models.prefix(8).map(\.id).joined(separator: ", "))")
                            .font(.caption2).foregroundStyle(.secondary).textSelection(.enabled)
                    }
                    if let status = model.ai.providerStatus[profile.id] {
                        let succeeded = !status.hasPrefix(String(localized: "Connection failed"))
                        Label(status, systemImage: succeeded ? "checkmark.circle.fill" : "xmark.circle.fill")
                            .font(.caption2).foregroundStyle(succeeded ? .green : .orange)
                    }
                }
                Menu("Add provider") {
                    Button("OpenAI") { editingProfile = .openAI.withFreshIdentity(defaultValue: model.ai.profiles.isEmpty) }
                    Button("OpenAI-compatible") {
                        editingProfile = .init(name: "Compatible API", baseURL: URL(string: "https://example.com/v1")!,
                                               dialect: .chatCompletions, isDefault: model.ai.profiles.isEmpty)
                    }
                    Button("DeepSeek") { editingProfile = .deepSeek.withFreshIdentity(defaultValue: model.ai.profiles.isEmpty) }
                    Button("Ollama") { editingProfile = .ollama.withFreshIdentity(defaultValue: model.ai.profiles.isEmpty) }
                }
            }
            Section("Privacy") {
                Label("Live terminal context is sent only while its visible toggle is enabled.", systemImage: "lock.shield")
                Text("Terminal snapshots may contain sensitive output. Conversation history stays on this Mac. AI commands require an explicit Insert or confirmed Run action.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let error = model.ai.error { Section { Text(error).foregroundStyle(.red) } }
        }.formStyle(.grouped).scrollContentBackground(.hidden)
            .sheet(item: $editingProfile) { AIProviderEditor(profile: $0).environment(model) }
    }

    private func providerReady(_ profile: AIProviderProfile) -> Bool {
        model.ai.hasCredential(profile)
            && !profile.modelID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

private struct AIProviderEditor: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var profile: AIProviderProfile
    @State private var baseURL: String
    @State private var apiKey = ""
    @State private var storeInKeychain: Bool
    @State private var error: String?
    @State private var testStatus: String?
    @State private var isTesting = false
    @State private var isDiscovering = false
    @State private var testSucceeded = false
    @State private var discoveredModels: [AIModel] = []

    init(profile: AIProviderProfile) {
        _profile = State(initialValue: profile); _baseURL = State(initialValue: profile.baseURL.absoluteString)
        _storeInKeychain = State(initialValue: profile.secretStorage == .keychain)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("AI provider").font(.title3.weight(.semibold))
            Form {
                TextField("Name", text: $profile.name)
                TextField("Base URL", text: $baseURL)
                Picker("API", selection: $profile.dialect) {
                    Text("Responses").tag(AIAPIDialect.responses)
                    Text("Chat Completions").tag(AIAPIDialect.chatCompletions)
                }
                TextField("Model ID", text: $profile.modelID)
                if !discoveredModels.isEmpty {
                    Picker("Available models", selection: $profile.modelID) {
                        if !discoveredModels.contains(where: { $0.id == profile.modelID }) {
                            Text(profile.modelID).tag(profile.modelID)
                        }
                        ForEach(discoveredModels) { Text($0.name).tag($0.id) }
                    }
                }
                SecureField(profile.secretID == nil ? "API key" : "API key (leave blank to keep current)", text: $apiKey)
                if profile.secretID != nil && apiKey.isEmpty {
                    Label("Saved API key will be kept", systemImage: "checkmark.shield")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Toggle("Store API key in macOS Keychain", isOn: $storeInKeychain)
                Toggle("Default provider", isOn: $profile.isDefault)
                Stepper("Timeout: \(profile.timeoutSeconds)s", value: $profile.timeoutSeconds, in: 10...300, step: 5)
            }.formStyle(.grouped)
            if let error { Text(error).font(.caption).foregroundStyle(.red) }
            if let testStatus {
                Label(testStatus, systemImage: testSucceeded ? "checkmark.circle.fill" : "xmark.circle.fill")
                    .font(.caption).foregroundStyle(testSucceeded ? .green : .orange)
                    .textSelection(.enabled)
            }
            HStack {
                Button {
                    Task { await discoverModels() }
                } label: {
                    if isDiscovering { ProgressView().controlSize(.small) }
                    else { Label("Discover models", systemImage: "magnifyingglass") }
                }
                .disabled(isTesting || isDiscovering)
                Button {
                    Task { await testDraft() }
                } label: {
                    if isTesting { ProgressView().controlSize(.small) }
                    else { Label("Test connection", systemImage: "bolt.horizontal.circle") }
                }
                .disabled(isTesting || isDiscovering || profile.modelID.trimmingCharacters(in: .whitespaces).isEmpty)
                Spacer(); Button("Cancel") { dismiss() }
                Button("Save") { save() }.buttonStyle(.borderedProminent)
                    .disabled(profile.name.trimmingCharacters(in: .whitespaces).isEmpty || profile.modelID.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }.padding(20).frame(width: 520)
    }

    private func save() {
        guard let url = URL(string: baseURL) else { error = AIError.invalidEndpoint.localizedDescription; return }
        profile.baseURL = url
        do {
            try model.ai.saveProfile(profile, apiKey: apiKey.nilIfEmpty, storeInKeychain: storeInKeychain)
            model.refreshRecentOutputCapture()
            dismiss()
        } catch { self.error = error.localizedDescription }
    }

    private func testDraft() async {
        guard let url = URL(string: baseURL) else {
            error = AIError.invalidEndpoint.localizedDescription; return
        }
        var draft = profile; draft.baseURL = url
        isTesting = true; error = nil; testStatus = nil; testSucceeded = false
        let started = ContinuousClock.now
        do {
            if let values = try? await model.ai.fetchModels(profile: draft, apiKeyOverride: apiKey.nilIfEmpty) {
                discoveredModels = values
            }
            let response = try await model.ai.testConnection(profile: draft, apiKeyOverride: apiKey.nilIfEmpty)
            let elapsed = ContinuousClock.now - started
            testSucceeded = true
            testStatus = "\(String(localized: "Connected")) · \(String(localized: "Model response")) "
                + "\(elapsed.formatted(.units(allowed: [.seconds, .milliseconds], width: .abbreviated))) · \(response)"
        } catch {
            testStatus = "\(String(localized: "Connection failed")) · \(error.localizedDescription)"
        }
        isTesting = false
    }

    private func discoverModels() async {
        guard let url = URL(string: baseURL) else {
            error = AIError.invalidEndpoint.localizedDescription; return
        }
        var draft = profile; draft.baseURL = url
        isDiscovering = true; error = nil; testStatus = nil; testSucceeded = false
        do {
            discoveredModels = try await model.ai.fetchModels(profile: draft, apiKeyOverride: apiKey.nilIfEmpty)
            testSucceeded = true
            testStatus = String(localized: "Found \(discoveredModels.count) models")
        } catch {
            testStatus = "\(String(localized: "Connection failed")) · \(error.localizedDescription)"
        }
        isDiscovering = false
    }
}

enum ShellCodeExtractor {
    static func commands(in value: String) -> [String] {
        let pattern = #"(?s)```(?:sh|bash|zsh|shell)?[ \t]*\n(.*?)```"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let range = NSRange(value.startIndex..<value.endIndex, in: value)
        return regex.matches(in: value, range: range).compactMap { match in
            guard let swiftRange = Range(match.range(at: 1), in: value) else { return nil }
            let command = String(value[swiftRange]).dropTrailingNewlines()
            return command.isEmpty ? nil : command
        }
    }
}

private extension AIProviderProfile {
    func withFreshIdentity(defaultValue: Bool) -> AIProviderProfile {
        var copy = self; copy.id = UUID(); copy.secretID = nil; copy.isDefault = defaultValue; return copy
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

import AppKit
import SwiftUI
import TaskShellCore
import UniformTypeIdentifiers

struct AIInspector: View {
    @Environment(AppModel.self) private var model
    @Environment(\.colorScheme) private var colorScheme
    @State private var prompt = ""
    @State private var showFileImporter = false
    @State private var pendingSnippet: String?
    @State private var snippetName = "AI command"
    @State private var noteTextToAppend: String?
    @State private var conversationToDelete: AIConversation?

    var body: some View {
        Group {
            if let workspace = model.selectedWorkspace {
                VStack(spacing: 0) {
                    conversationToolbar(workspaceID: workspace.id)
                    Rectangle().fill(SunShellTheme.separator(for: colorScheme)).frame(height: 0.5)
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
            }
        }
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
                            messageView(message).id(message.id)
                        }
                        if model.ai.isStreaming { ProgressView().controlSize(.small).padding(.horizontal, 12) }
                    }.padding(10)
                }
                .onChange(of: conversation.messages.last?.content) { _, _ in
                    if let id = conversation.messages.last?.id { withAnimation { proxy.scrollTo(id, anchor: .bottom) } }
                }
            }
        } else {
            ContentUnavailableView("Terminal AI", systemImage: "sparkles",
                                   description: Text("Only text you explicitly attach is sent to your selected provider."))
        }
    }

    private func messageView(_ message: AIMessage) -> some View {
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
                            .background(Color.accentColor.opacity(0.10), in: Capsule())
                    }
                }
            }
            if !message.content.isEmpty {
                Text(markdown(message.content)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
            }
            if message.role == .assistant {
                ForEach(Array(ShellCodeExtractor.commands(in: message.content).enumerated()), id: \.offset) { _, command in
                    VStack(alignment: .leading, spacing: 6) {
                        Text(command).font(.system(size: 11, design: .monospaced)).textSelection(.enabled)
                        HStack {
                            Button("Insert") {
                                guard let target = model.activeSession?.id else { return }
                                model.insertAICommand(command, targetID: target)
                            }.disabled(model.activeSession == nil)
                            Button("Save snippet") { snippetName = "AI command"; pendingSnippet = command }
                        }.controlSize(.small)
                    }.padding(9).sunShellSurface(.field, radius: 6)
                }
                HStack {
                    Button("Append to notes") { noteTextToAppend = message.content }
                    Button("Regenerate") {
                        if let workspaceID = model.selectedWorkspaceID { model.ai.regenerate(workspaceID: workspaceID) }
                    }.disabled(model.ai.isStreaming)
                }.buttonStyle(.link).font(.caption)
            }
        }
        .padding(10).frame(maxWidth: .infinity, alignment: .leading)
        .background(message.role == .user ? Color.accentColor.opacity(0.07) : Color.primary.opacity(0.035),
                    in: RoundedRectangle(cornerRadius: 8))
    }

    private func composer(workspaceID: UUID) -> some View {
        VStack(spacing: 7) {
            Rectangle().fill(SunShellTheme.separator(for: colorScheme)).frame(height: 0.5)
            if !model.ai.pendingAttachments.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 5) {
                        ForEach(model.ai.pendingAttachments) { attachment in
                            HStack(spacing: 4) {
                                Text(attachment.title).lineLimit(1)
                                Button { model.ai.removeAttachment(attachment.id) } label: { Image(systemName: "xmark") }
                                    .buttonStyle(.plain)
                            }.font(.caption2).padding(.horizontal, 7).frame(height: 23)
                                .background(Color.accentColor.opacity(0.12), in: Capsule())
                                .help(attachment.content)
                        }
                    }.padding(.horizontal, 10)
                }
            }
            if let error = model.ai.error {
                HStack(alignment: .top, spacing: 7) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    Text(error).font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    if model.ai.failedConversationID == model.ai.conversation(workspaceID: workspaceID)?.id {
                        Button("Retry") { model.ai.regenerate(workspaceID: workspaceID) }.controlSize(.small)
                    }
                    Button { model.ai.clearError() } label: { Image(systemName: "xmark") }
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
                if model.ai.isStreaming {
                    Button("Stop") { model.ai.stop() }.buttonStyle(.bordered)
                } else {
                    Button("Send") {
                        submit(workspaceID: workspaceID)
                    }.buttonStyle(.borderedProminent)
                        .disabled(prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && model.ai.pendingAttachments.isEmpty)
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
    private func submit(workspaceID: UUID) {
        guard !model.ai.isStreaming else { return }
        let value = prompt; prompt = ""; model.ai.send(value, workspaceID: workspaceID)
    }
    private func markdown(_ value: String) -> AttributedString { (try? AttributedString(markdown: value)) ?? AttributedString(value) }
    private func copy(_ value: String) { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(value, forType: .string) }
    private func attachmentIcon(_ source: AIContextSource) -> String {
        switch source { case .terminalSelection: "terminal"; case .workspaceNotes: "note.text"; case .localFile: "doc"; case .remoteFile: "network" }
    }
}

struct AISettingsView: View {
    @Environment(AppModel.self) private var model
    @State private var editingProfile: AIProviderProfile?

    var body: some View {
        Form {
            Section("Providers") {
                ForEach(model.ai.profiles) { profile in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack { Text(profile.name).fontWeight(.medium); if profile.isDefault { Text("DEFAULT").font(.system(size: 8, weight: .bold)).foregroundStyle(.blue) } }
                            Text("\(profile.baseURL.absoluteString) · \(profile.modelID.isEmpty ? "No model" : profile.modelID)")
                                .font(.caption).foregroundStyle(.secondary).lineLimit(1)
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
                Label("Only explicitly attached selections, notes and text files are sent.", systemImage: "lock.shield")
                Text("Conversation history stays on this Mac and is excluded from workspace exports by default. Commands are inserted without Return and are never executed automatically.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let error = model.ai.error { Section { Text(error).foregroundStyle(.red) } }
        }.formStyle(.grouped).scrollContentBackground(.hidden)
            .sheet(item: $editingProfile) { AIProviderEditor(profile: $0).environment(model) }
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
    @State private var testSucceeded = false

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
                SecureField(profile.secretID == nil ? "API key" : "API key (leave blank to keep current)", text: $apiKey)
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
                    Task { await testDraft() }
                } label: {
                    if isTesting { ProgressView().controlSize(.small) }
                    else { Label("Test connection", systemImage: "bolt.horizontal.circle") }
                }
                .disabled(isTesting || profile.modelID.trimmingCharacters(in: .whitespaces).isEmpty)
                Spacer(); Button("Cancel") { dismiss() }
                Button("Save") { save() }.buttonStyle(.borderedProminent)
                    .disabled(profile.name.trimmingCharacters(in: .whitespaces).isEmpty || profile.modelID.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }.padding(20).frame(width: 520)
    }

    private func save() {
        guard let url = URL(string: baseURL) else { error = AIError.invalidEndpoint.localizedDescription; return }
        profile.baseURL = url
        do { try model.ai.saveProfile(profile, apiKey: apiKey.nilIfEmpty, storeInKeychain: storeInKeychain); dismiss() }
        catch { self.error = error.localizedDescription }
    }

    private func testDraft() async {
        guard let url = URL(string: baseURL) else {
            error = AIError.invalidEndpoint.localizedDescription; return
        }
        var draft = profile; draft.baseURL = url
        isTesting = true; error = nil; testStatus = nil; testSucceeded = false
        let started = ContinuousClock.now
        do {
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

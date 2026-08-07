import SwiftUI
import TaskShellCore

private struct AgentAPIProfileEditorDraft: Identifiable, Equatable {
    var id: UUID
    var name: String
    var backend: AgentBackendKind
    var baseURL: String
    var modelID: String
    var authenticationMode: AgentAPIAuthenticationMode
    var secretReference: AgentSecretReference?
    var isDefault: Bool
    var createdAt: Date
    var storage: SecretStorage
    var apiKey = ""

    init(profile: AgentAPIProfile) {
        id = profile.id
        name = profile.name
        backend = profile.backend
        baseURL = profile.baseURL
        modelID = profile.modelID
        authenticationMode = profile.authenticationMode
        secretReference = profile.secretReference
        isDefault = profile.isDefault
        createdAt = profile.createdAt
        storage = profile.secretReference?.storage ?? .sunShell
    }

    var profile: AgentAPIProfile {
        AgentAPIProfile(
            id: id,
            name: name,
            backend: backend,
            baseURL: baseURL,
            modelID: modelID,
            authenticationMode: authenticationMode,
            secretReference: secretReference,
            isDefault: isDefault,
            createdAt: createdAt,
            updatedAt: .now
        )
    }
}

struct AgentAPIProfilesView: View {
    @Environment(\.sunShellTheme) private var theme
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @Environment(AppModel.self) private var model
    @State private var selectedProfileID: UUID?
    @State private var editorDraft: AgentAPIProfileEditorDraft?
    @State private var isSaving = false
    @State private var errorMessage: String?
    @State private var profileToDelete: AgentAPIProfile?
    private let embedded: Bool

    init(embedded: Bool = false) {
        self.embedded = embedded
    }

    var body: some View {
        Group {
            if embedded {
                content
            } else {
                content.frame(width: 820, height: 610)
            }
        }
        .background(theme.inspectorBackground(for: colorScheme))
        .task {
            await model.agentAPIProfiles.load()
            normalizeSelection()
        }
        .onChange(of: selectedProfileID) { _, _ in loadEditorDraft(); errorMessage = nil }
        .onChange(of: model.agentAPIProfiles.profiles) { _, _ in normalizeSelection() }
        .confirmationDialog("Delete this API profile?", isPresented: Binding(
            get: { profileToDelete != nil },
            set: { if !$0 { profileToDelete = nil } }
        ), titleVisibility: .visible) {
            Button("Delete Profile", role: .destructive) {
                guard let profile = profileToDelete else { return }
                profileToDelete = nil
                Task {
                    do {
                        try await model.agentAPIProfiles.deleteProfile(profile.id)
                        normalizeSelection()
                        errorMessage = model.agentAPIProfiles.lastError
                    } catch {
                        errorMessage = error.localizedDescription
                    }
                }
            }
            Button("Cancel", role: .cancel) { profileToDelete = nil }
        } message: {
            Text("The saved API key will also be removed from SunShell and macOS Keychain.")
        }
    }

    private var content: some View {
        VStack(spacing: 0) {
            if !embedded {
                header
                Rectangle().fill(theme.separator(for: colorScheme)).frame(height: 0.5)
            }
            HSplitView {
                sidebar
                    .frame(minWidth: 205, idealWidth: 220, maxWidth: 260)
                detail
                    .frame(minWidth: 420, maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private var header: some View {
        HStack(spacing: 12) {
            Image(systemName: "key.horizontal.fill")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(theme.accent(for: colorScheme))
                .frame(width: 34, height: 34)
                .background(
                    theme.selectionFill(for: colorScheme),
                    in: RoundedRectangle(cornerRadius: 8)
                )
            VStack(alignment: .leading, spacing: 2) {
                Text("Agent API Profiles").font(.title3.weight(.semibold))
                Text("Configure third-party endpoints for remote Claude Code and Codex CLI.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
        }
        .padding(.horizontal, 18)
        .frame(height: 66)
    }

    private var sidebar: some View {
        VStack(spacing: 0) {
            List(selection: $selectedProfileID) {
                ForEach(sortedProfiles) { profile in
                    // Credential/test-status badges show without selecting
                    // the row, mirroring AISettingsView's provider rows.
                    let hasCredential = model.agentAPIProfiles.hasCredential(profile)
                    let status = model.agentAPIProfiles.statusByProfileID[profile.id]
                    HStack(spacing: 9) {
                        Image(systemName: apiBackendSymbol(profile.backend))
                            .foregroundStyle(theme.accent(for: colorScheme))
                            .frame(width: 18)
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 5) {
                                Text(profile.name).lineLimit(1)
                                if profile.isDefault {
                                    Image(systemName: "star.fill")
                                        .font(.system(size: 10))
                                        .foregroundStyle(.secondary)
                                }
                            }
                            Text(profile.backend == .claudeCode ? "Claude Code" : "Codex CLI")
                                .font(.caption2).foregroundStyle(.secondary)
                            HStack(spacing: 6) {
                                Label(hasCredential ? "API key configured" : "Missing API key",
                                      systemImage: hasCredential ? "key.fill" : "key.slash")
                                if let status {
                                    let succeeded = !status.hasPrefix(String(localized: "Connection failed"))
                                    Label(status, systemImage: succeeded ? "checkmark.circle.fill" : "xmark.circle.fill")
                                        .foregroundStyle(succeeded ? .green : .orange)
                                }
                            }
                            .font(.caption2).foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                        }
                    }
                    .tag(profile.id)
                    .padding(.vertical, 2)
                }
            }
            .listStyle(.sidebar)
            Rectangle().fill(theme.separator(for: colorScheme)).frame(height: 0.5)
            HStack {
                Menu {
                    Button("Claude Code Profile", systemImage: "sparkles") {
                        addProfile(backend: .claudeCode)
                    }
                    Button("Codex CLI Profile", systemImage: "chevron.left.forwardslash.chevron.right") {
                        addProfile(backend: .codexCLI)
                    }
                } label: {
                    Image(systemName: "plus")
                        .frame(width: LayoutMetrics.iconButtonSize,
                               height: LayoutMetrics.iconButtonSize)
                }
                .menuStyle(.borderlessButton)
                .buttonStyle(SunShellInteractiveButtonStyle(role: .icon))
                Button {
                    profileToDelete = selectedProfile
                } label: {
                    Image(systemName: "minus")
                        .frame(width: LayoutMetrics.iconButtonSize,
                               height: LayoutMetrics.iconButtonSize)
                }
                .buttonStyle(SunShellInteractiveButtonStyle(role: .icon))
                .disabled(selectedProfile == nil)
                Button {
                    duplicateSelectedProfile()
                } label: {
                    Image(systemName: "doc.on.doc")
                        .frame(width: LayoutMetrics.iconButtonSize,
                               height: LayoutMetrics.iconButtonSize)
                }
                .buttonStyle(SunShellInteractiveButtonStyle(role: .icon))
                .help("Duplicate Profile")
                .disabled(selectedProfile == nil || isSaving)
                Button {
                    setSelectedProfileAsDefault()
                } label: {
                    Image(systemName: "star")
                        .frame(width: LayoutMetrics.iconButtonSize,
                               height: LayoutMetrics.iconButtonSize)
                }
                .buttonStyle(SunShellInteractiveButtonStyle(role: .icon))
                .help("Set as Default")
                .disabled(selectedProfile?.isDefault != false || isSaving)
                Spacer()
            }
            .padding(.horizontal, 9)
            .frame(height: 36)
        }
    }

    @ViewBuilder private var detail: some View {
        if let draftBinding = Binding($editorDraft) {
            AgentAPIProfileEditor(
                draft: draftBinding,
                hasSavedCredential: selectedProfile.map(model.agentAPIProfiles.hasCredential) ?? false,
                status: selectedProfileID.flatMap { model.agentAPIProfiles.statusByProfileID[$0] },
                saveError: errorMessage,
                isSaving: isSaving,
                isTesting: selectedProfileID == model.agentAPIProfiles.testingProfileID,
                onSave: { save() },
                onTest: { testDraft() }
            )
        } else {
            ContentUnavailableView {
                Label("No API Profile", systemImage: "key.horizontal")
            } description: {
                Text("Add a Claude Code or Codex CLI API profile.")
            }
        }
    }

    private var sortedProfiles: [AgentAPIProfile] {
        model.agentAPIProfiles.profiles.sorted {
            if $0.backend != $1.backend { return $0.backend.rawValue < $1.backend.rawValue }
            if $0.isDefault != $1.isDefault { return $0.isDefault }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }

    private var selectedProfile: AgentAPIProfile? {
        guard let selectedProfileID else { return nil }
        return model.agentAPIProfiles.profile(id: selectedProfileID)
    }

    private func normalizeSelection() {
        if let selectedProfileID,
           model.agentAPIProfiles.profile(id: selectedProfileID) != nil {
            loadEditorDraft()
            return
        }
        selectedProfileID = sortedProfiles.first?.id
        loadEditorDraft()
    }

    private func loadEditorDraft() {
        editorDraft = selectedProfile.map(AgentAPIProfileEditorDraft.init)
    }

    private func addProfile(backend: AgentBackendKind) {
        let template = backend == .claudeCode
            ? AgentAPIProfile.deepSeekClaude
            : AgentAPIProfile.codexResponses
        var profile = template
        profile.id = UUID()
        profile.name = backend == .claudeCode ? "Claude API" : "Codex Responses API"
        profile.isDefault = model.agentAPIProfiles.profiles(for: backend).isEmpty
        profile.createdAt = .now
        profile.updatedAt = .now
        selectedProfileID = profile.id
        editorDraft = AgentAPIProfileEditorDraft(profile: profile)
    }

    private func save() {
        guard let editorDraft else { return }
        isSaving = true
        errorMessage = nil
        Task {
            do {
                try await model.agentAPIProfiles.saveProfile(
                    editorDraft.profile,
                    apiKey: editorDraft.apiKey.isEmpty ? nil : editorDraft.apiKey,
                    storage: editorDraft.storage
                )
                selectedProfileID = editorDraft.id
                loadEditorDraft()
                errorMessage = model.agentAPIProfiles.lastError
            } catch {
                errorMessage = error.localizedDescription
            }
            isSaving = false
        }
    }

    /// Tests the in-memory draft directly — mirrors the AI provider editor's
    /// non-destructive "Test connection": nothing is persisted, so a failed
    /// test never leaves a half-applied save or a rotated credential behind.
    private func testDraft() {
        guard let editorDraft else { return }
        Task {
            await model.agentAPIProfiles.testDraft(
                editorDraft.profile,
                apiKeyOverride: editorDraft.apiKey.isEmpty ? nil : editorDraft.apiKey
            )
        }
    }

    private func duplicateSelectedProfile() {
        guard let selectedProfileID else { return }
        isSaving = true
        errorMessage = nil
        Task {
            do {
                let copy = try await model.agentAPIProfiles.duplicateProfile(selectedProfileID)
                self.selectedProfileID = copy?.id
                loadEditorDraft()
            } catch {
                errorMessage = error.localizedDescription
            }
            isSaving = false
        }
    }

    private func setSelectedProfileAsDefault() {
        guard let selectedProfileID else { return }
        isSaving = true
        errorMessage = nil
        Task {
            do {
                try await model.agentAPIProfiles.setDefaultProfile(selectedProfileID)
                loadEditorDraft()
            } catch {
                errorMessage = error.localizedDescription
            }
            isSaving = false
        }
    }
}

/// Standalone "create one new profile for this backend" flow, presented as a
/// sheet on top of the New Remote Agent wizard so a missing profile never
/// forces the user to abandon their in-progress draft. Reuses the same
/// editor, validation, and save path as the full profiles console.
struct AgentAPIProfileCreationSheet: View {
    @Environment(\.sunShellTheme) private var theme
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dismiss) private var dismiss
    @Environment(AppModel.self) private var model
    @State private var draft: AgentAPIProfileEditorDraft
    @State private var isSaving = false
    @State private var errorMessage: String?

    let onCreated: (UUID) -> Void

    init(backend: AgentBackendKind, onCreated: @escaping (UUID) -> Void) {
        self.onCreated = onCreated
        let template = backend == .claudeCode
            ? AgentAPIProfile.deepSeekClaude
            : AgentAPIProfile.codexResponses
        var profile = template
        profile.id = UUID()
        profile.name = backend == .claudeCode ? "Claude API" : "Codex Responses API"
        // An inline-created profile should not silently steal default status
        // from an existing one; saveProfile only auto-defaults when a
        // backend has none yet, so this is safe either way.
        profile.isDefault = false
        profile.createdAt = .now
        profile.updatedAt = .now
        _draft = State(initialValue: AgentAPIProfileEditorDraft(profile: profile))
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Rectangle().fill(theme.separator(for: colorScheme)).frame(height: 0.5)
            AgentAPIProfileEditor(
                draft: $draft,
                hasSavedCredential: false,
                status: model.agentAPIProfiles.statusByProfileID[draft.id],
                saveError: errorMessage,
                isSaving: isSaving,
                isTesting: draft.id == model.agentAPIProfiles.testingProfileID,
                onSave: { save() },
                onTest: { testDraft() }
            )
        }
        .frame(width: 520, height: 520)
        .background(theme.inspectorBackground(for: colorScheme))
    }

    private var header: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text("New API Profile").font(.title3.weight(.semibold))
                Text("Configure the endpoint this Agent session will use.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Button("Cancel") { dismiss() }
        }
        .padding(.horizontal, 18)
        .frame(height: 56)
    }

    private func save() {
        isSaving = true
        errorMessage = nil
        Task {
            do {
                try await model.agentAPIProfiles.saveProfile(
                    draft.profile,
                    apiKey: draft.apiKey.isEmpty ? nil : draft.apiKey,
                    storage: draft.storage
                )
                let newID = draft.id
                isSaving = false
                onCreated(newID)
            } catch {
                errorMessage = error.localizedDescription
                isSaving = false
            }
        }
    }

    private func testDraft() {
        Task {
            await model.agentAPIProfiles.testDraft(
                draft.profile,
                apiKeyOverride: draft.apiKey.isEmpty ? nil : draft.apiKey
            )
        }
    }
}

private func apiBackendSymbol(_ backend: AgentBackendKind) -> String {
    switch backend {
    case .sunShellNative:
        "sun.max.fill"
    case .codexCLI:
        "chevron.left.forwardslash.chevron.right"
    case .claudeCode:
        "sparkles"
    case .custom:
        "cpu"
    }
}

private struct AgentAPIProfileEditor: View {
    @Environment(\.sunShellTheme) private var theme
    @Environment(\.colorScheme) private var colorScheme
    @Binding var draft: AgentAPIProfileEditorDraft
    let hasSavedCredential: Bool
    let status: String?
    let saveError: String?
    let isSaving: Bool
    let isTesting: Bool
    let onSave: () -> Void
    let onTest: () -> Void

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                section("Provider", symbol: "network") {
                    row("Backend") {
                        Picker("Backend", selection: $draft.backend) {
                            Text("Claude Code").tag(AgentBackendKind.claudeCode)
                            Text("Codex CLI").tag(AgentBackendKind.codexCLI)
                        }
                        .labelsHidden()
                        .pickerStyle(.segmented)
                        .disabled(true)
                    }
                    field("Name", placeholder: "Team API", text: $draft.name)
                    field("Base URL", placeholder: baseURLPlaceholder, text: $draft.baseURL)
                    field("Model", placeholder: modelPlaceholder, text: $draft.modelID)
                    row("Protocol") {
                        Text(draft.backend == .claudeCode
                             ? "Anthropic Messages"
                             : "OpenAI Responses")
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                    }
                    Toggle("Default for this backend", isOn: $draft.isDefault)
                        .toggleStyle(.switch)
                }

                section("Credential", symbol: "lock.shield") {
                    row("Authentication") {
                        if draft.backend == .claudeCode {
                            Picker("Authentication", selection: $draft.authenticationMode) {
                                Text("API Key (x-api-key)")
                                    .tag(AgentAPIAuthenticationMode.apiKey)
                                Text("Bearer Token")
                                    .tag(AgentAPIAuthenticationMode.bearerToken)
                            }
                            .labelsHidden()
                            .pickerStyle(.menu)
                        } else {
                            Text("API Key (OPENAI_API_KEY)")
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                        }
                    }
                    SecureField(
                        credentialPlaceholder,
                        text: $draft.apiKey
                    )
                    .textFieldStyle(.plain)
                    .padding(.horizontal, 9)
                    .frame(height: 31)
                    .sunShellSurface(.field, radius: 7)
                    row("Storage") {
                        Picker("Storage", selection: $draft.storage) {
                            Text("Encrypted vault").tag(SecretStorage.sunShell)
                            Text("macOS Keychain").tag(SecretStorage.keychain)
                        }
                        .labelsHidden()
                        .pickerStyle(.menu)
                    }
                    Label(
                        hasSavedCredential ? "A credential is saved. Enter a new value only to replace it."
                            : "The API key is never written to the workspace, session log, SSH command, or remote config.",
                        systemImage: hasSavedCredential ? "checkmark.shield.fill" : "shield.lefthalf.filled"
                    )
                    .font(.caption)
                    .foregroundStyle(hasSavedCredential ? .green : .secondary)
                }

                section("Connection test", symbol: "wave.3.right.circle") {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Effective configuration")
                            .font(.caption.weight(.semibold))
                        Text(effectiveConfigurationSummary)
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                    Text(testExplanation)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if let status {
                        Label(status, systemImage: status.hasPrefix("Connection failed")
                              ? "xmark.circle.fill" : "checkmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(status.hasPrefix("Connection failed") ? .red : .green)
                            .textSelection(.enabled)
                    }
                    if let saveError {
                        Text(saveError).font(.caption).foregroundStyle(.red)
                    }
                    HStack {
                        Spacer()
                        Button(action: onTest) {
                            if isTesting {
                                ProgressView().controlSize(.small)
                            } else {
                                Text("Test from This Mac")
                            }
                        }
                        .disabled(isSaving || isTesting)
                        Button("Save", action: onSave)
                            .buttonStyle(.borderedProminent)
                            .disabled(isSaving || isTesting)
                    }
                }
            }
            .padding(SunShellSpacing.page)
        }
        .background(theme.canvasBackground(for: colorScheme))
        .onChange(of: draft.backend) { oldValue, newValue in
            guard oldValue != newValue else { return }
            let preset = newValue == .claudeCode
                ? AgentAPIProfile.deepSeekClaude
                : AgentAPIProfile.codexResponses
            draft.baseURL = preset.baseURL
            draft.modelID = preset.modelID
            draft.authenticationMode = preset.authenticationMode
            draft.apiKey = ""
            draft.secretReference = nil
        }
    }

    private var baseURLPlaceholder: String {
        draft.backend == .claudeCode
            ? "https://api.example.com/anthropic"
            : "https://api.example.com/v1"
    }

    private var modelPlaceholder: String {
        draft.backend == .claudeCode ? "claude-compatible-model" : "responses-compatible-model"
    }

    private var testExplanation: String {
        if draft.backend == .codexCLI {
            return "Sends one minimal request to Base URL + /responses. The provider must implement the OpenAI Responses API. This may incur a small usage charge."
        }
        let authentication = draft.authenticationMode == .apiKey
            ? "x-api-key authentication"
            : "Bearer authentication"
        return "Sends one minimal request to Base URL + /v1/messages using \(authentication). This may incur a small usage charge."
    }

    private var credentialPlaceholder: String {
        let credentialName = draft.backend == .claudeCode
            && draft.authenticationMode == .bearerToken
            ? "Bearer token"
            : "API key"
        return hasSavedCredential
            ? "Leave blank to keep the saved \(credentialName.lowercased())"
            : credentialName
    }

    private var effectiveConfigurationSummary: String {
        guard let resolved = try? ResolvedAgentAPIConfiguration(profile: draft.profile.snapshot) else {
            return "Invalid configuration"
        }
        let credentialStatus = hasSavedCredential || !draft.apiKey.isEmpty
            ? "Credential available"
            : "Credential missing"
        return "\(resolved.clientSummary) · \(resolved.protocolSummary)\n\(resolved.authenticationSummary) · \(credentialStatus)\n\(draft.baseURL)\n\(draft.modelID)"
    }

    private func section<Content: View>(
        _ title: LocalizedStringKey,
        symbol: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 11) {
            Label(title, systemImage: symbol)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            content()
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .sunShellSurface(.raised, radius: 9)
    }

    private func row<Content: View>(
        _ title: LocalizedStringKey,
        @ViewBuilder content: () -> Content
    ) -> some View {
        HStack {
            Text(title).font(.callout)
            Spacer(minLength: 20)
            content().frame(maxWidth: 310)
        }
    }

    private func field(
        _ title: LocalizedStringKey,
        placeholder: String,
        text: Binding<String>
    ) -> some View {
        row(title) {
            TextField(placeholder, text: text)
                .textFieldStyle(.plain)
                .padding(.horizontal, 9)
                .frame(height: 31)
                .sunShellSurface(.field, radius: 7)
        }
    }
}

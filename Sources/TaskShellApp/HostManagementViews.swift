import SwiftUI
import TaskShellCore

struct HostEditorView: View {
    @Environment(\.sunShellTheme) private var theme
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @State private var host: HostProfile
    @State private var tagsText: String
    @State private var secret = ""
    @State private var rememberCredential = true
    @State private var saveInKeychain = false
    @State private var errorMessage: String?

    init(host: HostProfile) {
        _host = State(initialValue: host)
        _tagsText = State(initialValue: host.tags.joined(separator: ", "))
        _saveInKeychain = State(initialValue: host.authentication.secretStorage == .keychain)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(host.name.isEmpty ? "New connection" : "Edit connection").font(.title3.weight(.semibold))
                Spacer()
                Button("Cancel") { dismiss() }
                Button("Save") { save() }.keyboardShortcut(.defaultAction).disabled(!isValid)
            }.padding(18).background(theme.sidebarBackground(for: colorScheme))
            Rectangle().fill(theme.separator(for: colorScheme)).frame(height: 0.5)
            ScrollView {
                VStack(spacing: 14) {
                editorSection("Connection", symbol: "network") {
                    connectionField("Name", text: $host.name)
                    if case .configAlias(let alias) = host.openSSHSource {
                        AlignedFormRow("SSH config alias") { Text(alias).font(.body.monospaced()) }
                        helpText("Host details are resolved live by OpenSSH.")
                    } else {
                        connectionField("Host", text: $host.host)
                        AlignedFormRow("Port") {
                            TextField("Port", value: $host.port, format: .number)
                                .labelsHidden().textFieldStyle(.plain).padding(.horizontal, 8)
                                .frame(height: LayoutMetrics.controlHeight).sunShellSurface(.field, radius: 5)
                        }
                        connectionField("Username", text: $host.username)
                    }
                }
                editorSection("Authentication", symbol: "key") {
                    AlignedFormRow("Method") {
                        Picker("Method", selection: $host.authentication.kind) {
                            Text("SSH Agent").tag(AuthenticationKind.agent)
                            Text("Private key").tag(AuthenticationKind.privateKey)
                            Text("Password").tag(AuthenticationKind.password)
                        }.labelsHidden().pickerStyle(.menu).disabled(isConfigAlias)
                    }
                    if host.authentication.kind == .privateKey, !isConfigAlias {
                        AlignedFormRow("Private key") {
                            Picker("Private key", selection: $host.authentication.privateKeyID) {
                                Text("Select a managed key").tag(UUID?.none)
                                ForEach(model.sshPrivateKeys) { key in
                                    Text(key.name).tag(Optional(key.id))
                                }
                            }
                            .labelsHidden()
                            .pickerStyle(.menu)
                        }
                        if model.sshPrivateKeys.isEmpty {
                            helpText("Add a private key in Management Console → SSH Keys.", tint: .orange)
                        } else if let key = selectedPrivateKey {
                            helpText("\(key.filePath)")
                        }
                        helpText("The key passphrase is managed once on the SSH Keys page and reused by every connection.")
                    }
                    if host.authentication.kind == .password, !isConfigAlias {
                        AlignedFormRow("Password") {
                            SecureField(secretPlaceholder, text: $secret)
                                .textFieldStyle(.plain).padding(.horizontal, 8)
                                .frame(height: LayoutMetrics.controlHeight).sunShellSurface(.field, radius: 5)
                        }
                        AlignedFormRow("Remember credential") {
                            Toggle("Remember this credential", isOn: $rememberCredential).labelsHidden()
                        }
                        if rememberCredential {
                            AlignedFormRow("macOS Keychain") {
                                Toggle("Store in macOS Keychain", isOn: $saveInKeychain).labelsHidden()
                            }
                            if hasUnchangedSavedCredential {
                                helpText("A saved credential is available and will be reused. Leave the field blank to keep it.",
                                         tint: .green)
                            } else if hasReplacementCredential {
                                helpText("The new credential will replace the saved credential after you save.")
                            } else {
                                helpText(saveInKeychain ? "The credential is stored in macOS Keychain."
                                         : "The credential is saved by default in SunShell's encrypted local vault.")
                            }
                        } else {
                            helpText("The saved credential will be removed. SunShell will ask again on the next connection.")
                        }
                    }
                }
                if !isConfigAlias {
                    editorSection("Proxy", symbol: "shield.lefthalf.filled") {
                        AlignedFormRow("Type") {
                            Picker("Type", selection: $host.proxy.kind) {
                                Text("None").tag(ProxyKind.none)
                                Text("HTTP CONNECT").tag(ProxyKind.http)
                                Text("SOCKS5").tag(ProxyKind.socks5)
                            }.labelsHidden().pickerStyle(.menu)
                        }
                        if host.proxy.isEnabled {
                            connectionField("Proxy host", text: $host.proxy.host)
                            AlignedFormRow("Proxy port") {
                                TextField("Proxy port", value: $host.proxy.port, format: .number)
                                    .labelsHidden().textFieldStyle(.plain).padding(.horizontal, 8)
                                    .frame(height: LayoutMetrics.controlHeight).sunShellSurface(.field, radius: 5)
                            }
                            helpText("Proxy connections use the system OpenSSH client and /usr/bin/nc.")
                            if !host.jumpHostIDs.isEmpty {
                                helpText("Disable the direct proxy or remove the ProxyJump chain before saving.", tint: .red)
                            }
                        }
                    }
                }
                editorSection("Options", symbol: "slider.horizontal.3") {
                    AlignedFormRow("SSH engine") {
                        Picker("SSH engine", selection: $host.engine) {
                            Text("OpenSSH (compatible)").tag(TransportEngine.openSSH)
                            Text("Citadel (managed)").tag(TransportEngine.citadel)
                        }.labelsHidden().pickerStyle(.menu)
                            .disabled(isConfigAlias || !citadelAvailable || host.proxy.isEnabled)
                    }
                    if isConfigAlias {
                        helpText("SSH config aliases always use OpenSSH so Include, Match, ProxyJump and Agent settings stay live.")
                    } else if host.proxy.isEnabled {
                        helpText("Proxy connections use OpenSSH for compatibility.")
                    } else if !citadelAvailable {
                        helpText("Citadel managed SSH requires macOS 15 or later. This connection will use OpenSSH.")
                    } else if host.authentication.kind == .agent {
                        helpText("SSH Agent authentication uses OpenSSH in this version.")
                    } else if host.engine == .citadel {
                        helpText("Managed PTY, host-key TOFU and reconnect are handled in-process. SFTP and forwarding still use OpenSSH.")
                    }
                    connectionField("Tags", text: $tagsText)
                    AlignedFormRow("Group") {
                        Picker("Group", selection: $host.groupID) {
                            Text("Ungrouped").tag(UUID?.none)
                            ForEach(model.connectionGroups) { group in
                                Text(group.name).tag(Optional(group.id))
                            }
                        }
                        .labelsHidden()
                        .pickerStyle(.menu)
                    }
                    AlignedFormRow("Favorite") { Toggle("Favorite", isOn: $host.isFavorite).labelsHidden() }
                    AlignedFormRow("Timeout") {
                        Stepper("\(host.connectionTimeoutSeconds)s", value: $host.connectionTimeoutSeconds, in: 3...120)
                    }
                    AlignedFormRow("Keepalive") {
                        Stepper("\(host.keepaliveSeconds)s", value: $host.keepaliveSeconds, in: 0...300, step: 5)
                    }
                    AlignedFormRow("First-use host key") {
                        Toggle("Automatically trust new host keys",
                               isOn: $host.automaticallyTrustNewHostKeys)
                            .toggleStyle(.switch)
                    }
                    helpText(
                        host.automaticallyTrustNewHostKeys
                            ? "New host keys are accepted and saved automatically. Changed fingerprints are still rejected."
                            : "SunShell will show the host fingerprint for approval on first connection."
                    )
                }
                if !isConfigAlias {
                    editorSection("Jump hosts", symbol: "point.3.connected.trianglepath.dotted") {
                        AlignedFormRow("ProxyJump chain") {
                            Menu {
                                ForEach(jumpCandidates) { candidate in
                                    Button {
                                        if host.jumpHostIDs.contains(candidate.id) { host.jumpHostIDs.removeAll { $0 == candidate.id } }
                                        else { host.jumpHostIDs.append(candidate.id) }
                                    } label: {
                                        Label(candidate.name, systemImage: host.jumpHostIDs.contains(candidate.id) ? "checkmark" : "circle")
                                    }
                                }
                            } label: { Text(jumpHostSummary).lineLimit(1) }
                                .disabled(jumpCandidates.isEmpty)
                        }
                        helpText("Nested jump-host dependencies are expanded from gateway to target.")
                    }
                }
                if let errorMessage {
                    Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption).foregroundStyle(.red).frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10).sunShellSurface(.raised, radius: 6)
                }
                }.padding(18)
            }.background(theme.canvasBackground(for: colorScheme))
        }.frame(width: 620, height: 720)
        .onChange(of: host.authentication.kind) { _, kind in
            if kind == .agent { host.engine = .openSSH }
            if kind == .privateKey, host.authentication.privateKeyID == nil {
                host.authentication.privateKeyID = model.sshPrivateKeys.first?.id
            }
        }
        .onChange(of: host.engine) { _, engine in
            if engine == .citadel, host.authentication.kind == .agent { host.authentication.kind = .password }
        }
        .onChange(of: host.proxy.kind) { _, kind in
            if kind != .none { host.engine = .openSSH }
        }
        .onChange(of: rememberCredential) { _, remember in
            if !remember { secret = "" }
        }
    }

    private var isConfigAlias: Bool { if case .configAlias = host.openSSHSource { true } else { false } }
    private func connectionField(_ label: LocalizedStringKey, text: Binding<String>) -> some View {
        AlignedFormRow(label) {
            TextField(label, text: text).labelsHidden().textFieldStyle(.plain).padding(.horizontal, 8)
                .frame(height: LayoutMetrics.controlHeight).sunShellSurface(.field, radius: 5)
        }
    }
    private func editorSection<Content: View>(_ title: LocalizedStringKey, symbol: String,
                                              @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            SunShellSectionHeader(title, symbol: symbol) { EmptyView() }
            Rectangle().fill(Color(nsColor: .separatorColor)).frame(height: 0.5)
            content()
        }
        .padding(14).sunShellSurface(.raised, radius: 8)
    }
    private func helpText(_ value: LocalizedStringKey, tint: Color = .secondary) -> some View {
        Text(value).font(.caption).foregroundStyle(tint)
            .padding(.leading, LayoutMetrics.formLabelWidth + 14).frame(maxWidth: .infinity, alignment: .leading)
    }
    private var citadelAvailable: Bool { if #available(macOS 15.0, *) { true } else { false } }
    private var hasUnchangedSavedCredential: Bool {
        rememberCredential && host.authentication.kind == .password
            && host.authentication.secretID != nil && secret.isEmpty
    }
    private var hasReplacementCredential: Bool {
        rememberCredential && host.authentication.secretID != nil && !secret.isEmpty
    }
    private var secretPlaceholder: String {
        if hasUnchangedSavedCredential {
            return String(localized: "Saved credential — leave blank to keep")
        }
        return String(localized: "Secret")
    }
    private var jumpCandidates: [HostProfile] { model.archive.hosts.filter { $0.id != host.id } }
    private var selectedPrivateKey: SSHPrivateKeyReference? {
        guard let id = host.authentication.privateKeyID else { return nil }
        return model.archive.sshPrivateKeys.first(where: { $0.id == id })
    }
    private var jumpHostSummary: String {
        let names = host.jumpHostIDs.compactMap { id in model.archive.hosts.first { $0.id == id }?.name }
        return names.isEmpty ? String(localized: "None") : names.joined(separator: " → ")
    }
    private var isValid: Bool {
        !host.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && (isConfigAlias || (!host.host.isEmpty && !host.username.isEmpty && (1...65535).contains(host.port)))
            && (isConfigAlias || host.authentication.kind != .privateKey
                || host.authentication.privateKeyID != nil)
            && (!host.proxy.isEnabled || (!host.proxy.host.isEmpty && (1...65535).contains(host.proxy.port)))
            && !(host.proxy.isEnabled && !host.jumpHostIDs.isEmpty)
    }
    private func save() {
        if isConfigAlias || host.authentication.kind == .agent || host.proxy.isEnabled || !citadelAvailable {
            host.engine = .openSSH
        }
        host.tags = tagsText.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        Task {
            do {
                try await model.saveHost(
                    host,
                    secret: host.authentication.kind == .password ? secret : nil,
                    saveInKeychain: saveInKeychain,
                    rememberCredential: host.authentication.kind == .password
                        ? rememberCredential : false
                )
                dismiss()
            }
            catch { errorMessage = error.localizedDescription }
        }
    }
}

struct SSHConfigImportView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var selected: Set<UUID> = []
    var body: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Import SSH config").font(.title3.weight(.semibold))
                    Text("Aliases remain linked to ~/.ssh/config.").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Cancel") { dismiss() }
                Button("Import") { model.importHosts(selected); dismiss() }.keyboardShortcut(.defaultAction).disabled(selected.isEmpty)
            }.padding(18)
            Divider()
            if model.importCandidates.isEmpty {
                ContentUnavailableView("Nothing to import", systemImage: "checkmark.circle",
                                       description: Text("All concrete Host aliases are already available."))
            } else {
                List(model.importCandidates, selection: $selected) { host in
                    HStack {
                        Image(systemName: selected.contains(host.id) ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(selected.contains(host.id) ? .cyan : .secondary)
                        VStack(alignment: .leading) {
                            Text(host.name)
                            Text("\(host.username)@\(host.host):\(host.port)").font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                    }
                    .sunShellInteractiveRow(selected: selected.contains(host.id))
                    .contentShape(Rectangle())
                    .onTapGesture {
                        if !selected.insert(host.id).inserted { selected.remove(host.id) }
                    }
                }
            }
        }.frame(width: 560, height: 480).onAppear { selected = Set(model.importCandidates.map(\.id)) }
    }
}

private extension Binding where Value == String {
    init(_ source: Binding<String?>, replacingNilWith replacement: String) {
        self.init(get: { source.wrappedValue ?? replacement }, set: { source.wrappedValue = $0.isEmpty ? nil : $0 })
    }
}

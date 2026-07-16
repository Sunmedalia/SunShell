import SwiftUI
import TaskShellCore

struct HostEditorView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var host: HostProfile
    @State private var tagsText: String
    @State private var secret = ""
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
            }.padding(18)
            Divider()
            Form {
                Section("Connection") {
                    connectionField("Name", text: $host.name)
                    if case .configAlias(let alias) = host.openSSHSource {
                        LabeledContent("SSH config alias", value: alias)
                        Text("Host details are resolved live by OpenSSH.").font(.caption).foregroundStyle(.secondary)
                    } else {
                        connectionField("Host", text: $host.host)
                        LabeledContent("Port") {
                            TextField("Port", value: $host.port, format: .number)
                                .labelsHidden()
                                .multilineTextAlignment(.leading)
                                .frame(maxWidth: .infinity)
                        }
                        connectionField("Username", text: $host.username)
                    }
                }
                Section("Authentication") {
                    Picker("Method", selection: $host.authentication.kind) {
                        Text("SSH Agent").tag(AuthenticationKind.agent)
                        Text("Private key").tag(AuthenticationKind.privateKey)
                        Text("Password").tag(AuthenticationKind.password)
                    }.disabled(isConfigAlias)
                    if host.authentication.kind == .privateKey, !isConfigAlias {
                        TextField("Private key path", text: Binding($host.authentication.privateKeyPath, replacingNilWith: ""))
                        Text("Citadel supports Ed25519 and RSA private keys. Other formats automatically remain on OpenSSH.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if host.authentication.kind != .agent, !isConfigAlias {
                        SecureField(host.authentication.kind == .password ? "Password" : "Key passphrase", text: $secret)
                        Toggle("Store in macOS Keychain", isOn: $saveInKeychain)
                        Text(saveInKeychain
                             ? "The credential is stored in macOS Keychain."
                             : "The credential is saved by default in SunShell's encrypted local vault.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                if !isConfigAlias {
                    Section("Proxy") {
                        Picker("Type", selection: $host.proxy.kind) {
                            Text("None").tag(ProxyKind.none)
                            Text("HTTP CONNECT").tag(ProxyKind.http)
                            Text("SOCKS5").tag(ProxyKind.socks5)
                        }
                        if host.proxy.isEnabled {
                            connectionField("Proxy host", text: $host.proxy.host)
                            LabeledContent("Proxy port") {
                                TextField("Proxy port", value: $host.proxy.port, format: .number)
                                    .labelsHidden().multilineTextAlignment(.leading).frame(maxWidth: .infinity)
                            }
                            Text("Proxy connections use the system OpenSSH client and /usr/bin/nc.")
                                .font(.caption).foregroundStyle(.secondary)
                            if !host.jumpHostIDs.isEmpty {
                                Text("Disable the direct proxy or remove the ProxyJump chain before saving.")
                                    .font(.caption).foregroundStyle(.red)
                            }
                        }
                    }
                }
                Section("Options") {
                    Picker("SSH engine", selection: $host.engine) {
                        Text("OpenSSH (compatible)").tag(TransportEngine.openSSH)
                        Text("Citadel (managed)").tag(TransportEngine.citadel)
                    }
                    .disabled(isConfigAlias || !citadelAvailable || host.proxy.isEnabled)
                    if isConfigAlias {
                        Text("SSH config aliases always use OpenSSH so Include, Match, ProxyJump and Agent settings stay live.")
                            .font(.caption).foregroundStyle(.secondary)
                    } else if host.proxy.isEnabled {
                        Text("Proxy connections use OpenSSH for compatibility.")
                            .font(.caption).foregroundStyle(.secondary)
                    } else if !citadelAvailable {
                        Text("Citadel managed SSH requires macOS 15 or later. This connection will use OpenSSH.")
                            .font(.caption).foregroundStyle(.secondary)
                    } else if host.authentication.kind == .agent {
                        Text("SSH Agent authentication uses OpenSSH in this version.")
                            .font(.caption).foregroundStyle(.secondary)
                    } else if host.engine == .citadel {
                        Text("Managed PTY, host-key TOFU and reconnect are handled in-process. SFTP and forwarding still use OpenSSH.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    TextField("Tags (comma separated)", text: $tagsText)
                    Toggle("Favorite", isOn: $host.isFavorite)
                    Stepper("Connection timeout: \(host.connectionTimeoutSeconds)s", value: $host.connectionTimeoutSeconds, in: 3...120)
                    Stepper("Keepalive: \(host.keepaliveSeconds)s", value: $host.keepaliveSeconds, in: 0...300, step: 5)
                }
                if !isConfigAlias {
                    Section("Jump hosts") {
                        Menu {
                            ForEach(jumpCandidates) { candidate in
                                Button {
                                    if host.jumpHostIDs.contains(candidate.id) { host.jumpHostIDs.removeAll { $0 == candidate.id } }
                                    else { host.jumpHostIDs.append(candidate.id) }
                                } label: {
                                    Label(candidate.name, systemImage: host.jumpHostIDs.contains(candidate.id) ? "checkmark" : "circle")
                                }
                            }
                        } label: {
                            HStack {
                                Text("ProxyJump chain")
                                Spacer()
                                Text(jumpHostSummary).foregroundStyle(.secondary).lineLimit(1)
                            }
                        }.disabled(jumpCandidates.isEmpty)
                        Text("Nested jump-host dependencies are expanded from gateway to target.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                if let errorMessage { Text(errorMessage).foregroundStyle(.red) }
            }.formStyle(.grouped)
        }.frame(width: 620, height: 720)
        .onChange(of: host.authentication.kind) { _, kind in
            if kind == .agent { host.engine = .openSSH }
        }
        .onChange(of: host.engine) { _, engine in
            if engine == .citadel, host.authentication.kind == .agent { host.authentication.kind = .password }
        }
        .onChange(of: host.proxy.kind) { _, kind in
            if kind != .none { host.engine = .openSSH }
        }
    }

    private var isConfigAlias: Bool { if case .configAlias = host.openSSHSource { true } else { false } }
    private func connectionField(_ label: LocalizedStringKey, text: Binding<String>) -> some View {
        LabeledContent(label) { TextField(label, text: text).labelsHidden() }
    }
    private var citadelAvailable: Bool { if #available(macOS 15.0, *) { true } else { false } }
    private var jumpCandidates: [HostProfile] { model.archive.hosts.filter { $0.id != host.id } }
    private var jumpHostSummary: String {
        let names = host.jumpHostIDs.compactMap { id in model.archive.hosts.first { $0.id == id }?.name }
        return names.isEmpty ? String(localized: "None") : names.joined(separator: " → ")
    }
    private var isValid: Bool {
        !host.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && (isConfigAlias || (!host.host.isEmpty && !host.username.isEmpty && (1...65535).contains(host.port)))
            && (!host.proxy.isEnabled || (!host.proxy.host.isEmpty && (1...65535).contains(host.proxy.port)))
            && !(host.proxy.isEnabled && !host.jumpHostIDs.isEmpty)
    }
    private func save() {
        if isConfigAlias || host.authentication.kind == .agent || host.proxy.isEnabled || !citadelAvailable {
            host.engine = .openSSH
        }
        host.tags = tagsText.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        Task {
            do { try await model.saveHost(host, secret: secret, saveInKeychain: saveInKeychain); dismiss() }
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
                    }.contentShape(Rectangle()).onTapGesture { if !selected.insert(host.id).inserted { selected.remove(host.id) } }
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

import AppKit
import SwiftUI
import TaskShellCore

private enum AIAgentConsoleMode: String, CaseIterable, Identifiable {
    case assistant
    case agentCLIs
    case apiProfiles

    var id: String { rawValue }
}

private struct PendingAgentInstallation: Identifiable {
    var backend: AgentBackendKind
    var hostID: UUID
    var id: String { "\(backend.rawValue)-\(hostID.uuidString)" }
}

struct AIAgentConsoleView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.sunShellTheme) private var theme
    @Environment(\.colorScheme) private var colorScheme
    @State private var mode: AIAgentConsoleMode = .assistant
    @State private var selectedHostID: UUID?
    @State private var runningBackend: AgentBackendKind?
    @State private var pendingInstallation: PendingAgentInstallation?
    @State private var statusMessage: String?
    @State private var statusIsError = false

    var body: some View {
        VStack(spacing: 0) {
            ConsolePageHeader(
                title: "AI & Agents",
                subtitle: "Configure the sidebar AI, Agent APIs, and remote Claude Code or Codex CLI."
            ) {
                Picker("Configuration", selection: $mode) {
                    Text("Sidebar AI").tag(AIAgentConsoleMode.assistant)
                    Text("Agent CLIs").tag(AIAgentConsoleMode.agentCLIs)
                    Text("Agent API Profiles").tag(AIAgentConsoleMode.apiProfiles)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 300)
            }
            .padding(.horizontal, SunShellSpacing.page)

            Divider()

            switch mode {
            case .assistant:
                AISettingsView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            case .agentCLIs:
                agentInstaller
            case .apiProfiles:
                AgentAPIProfilesView(embedded: true)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .onAppear {
            normalizeHostSelection()
        }
        .onChange(of: model.archive.hosts.map(\.id)) { _, _ in
            normalizeHostSelection()
        }
        .confirmationDialog(
            "Install remote Agent CLI?",
            isPresented: Binding(
                get: { pendingInstallation != nil },
                set: { if !$0 { pendingInstallation = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("Install and verify") {
                guard let request = pendingInstallation else { return }
                pendingInstallation = nil
                Task { await install(request) }
            }
            Button("Cancel", role: .cancel) { pendingInstallation = nil }
        } message: {
            Text(installationConfirmationMessage)
        }
    }

    private var agentInstaller: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: SunShellSpacing.large) {
                ConsoleSectionBox(title: "Target connection", symbol: "network") {
                    if model.archive.hosts.isEmpty {
                        ContentUnavailableView {
                            Label("No connections", systemImage: "network.slash")
                        } description: {
                            Text("Create a Connection before installing a remote Agent CLI.")
                        }
                    } else {
                        HStack {
                            Picker("Connection", selection: hostSelection) {
                                ForEach(sortedHosts) { host in
                                    Text(connectionLabel(host))
                                        .tag(Optional(host.id))
                                }
                            }
                            .frame(maxWidth: 520)
                            Spacer()
                            Label(
                                "Installation runs through this Connection",
                                systemImage: "lock.shield"
                            )
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        }
                        .padding(SunShellSpacing.medium)
                    }
                }

                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .top, spacing: SunShellSpacing.medium) {
                        agentInstallerCards
                    }
                    VStack(alignment: .leading, spacing: SunShellSpacing.medium) {
                        agentInstallerCards
                    }
                }

                ConsoleSectionBox(title: "Configuration", symbol: "key.horizontal") {
                    VStack(alignment: .leading, spacing: SunShellSpacing.regular) {
                        Text(
                            "API keys stay in SunShell Vault or macOS Keychain and are injected only when an Agent starts. The installer never writes API credentials to the server."
                        )
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        Button("Configure Agent API profiles") {
                            mode = .apiProfiles
                        }
                    }
                    .padding(SunShellSpacing.medium)
                }

                if let statusMessage {
                    ConsoleSectionBox(
                        title: statusIsError ? "Installation failed" : "Agent status",
                        symbol: statusIsError
                            ? "exclamationmark.triangle" : "checkmark.circle"
                    ) {
                        Text(statusMessage)
                            .font(.system(.caption, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(SunShellSpacing.medium)
                    }
                }
            }
            .frame(maxWidth: LayoutMetrics.readableContentMaximum)
            .frame(maxWidth: .infinity, alignment: .topLeading)
            .padding(SunShellSpacing.large)
        }
    }

    @ViewBuilder private var agentInstallerCards: some View {
        installerCard(
            backend: .codexCLI,
            title: "Codex CLI",
            symbol: "chevron.left.forwardslash.chevron.right",
            package: "@openai/codex"
        )
        installerCard(
            backend: .claudeCode,
            title: "Claude Code",
            symbol: "sparkles",
            package: "@anthropic-ai/claude-code"
        )
    }

    private func installerCard(
        backend: AgentBackendKind,
        title: LocalizedStringKey,
        symbol: String,
        package: String
    ) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Image(systemName: symbol)
                    .font(.title2)
                    .foregroundStyle(theme.accent(for: colorScheme))
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.headline)
                    Text(package)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if let info = installedInfo(for: backend) {
                    Label(info.version, systemImage: "checkmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(.green)
                }
            }

            Text(
                backend == .codexCLI
                    ? "Install or update Codex CLI, then verify app-server and exec support."
                    : "Install or update Claude Code, then verify streaming Agent support."
            )
            .font(.callout)
            .foregroundStyle(.secondary)

            Text((try? AgentInstallationService.displayCommand(for: backend)) ?? "")
                .font(.system(.caption, design: .monospaced))
                .textSelection(.enabled)
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    theme.selectionFill(for: colorScheme),
                    in: RoundedRectangle(cornerRadius: 6)
                )

            HStack {
                Button("Check") {
                    Task { await check(backend) }
                }
                .disabled(selectedHostID == nil || runningBackend != nil)
                Button("Copy command") {
                    copyInstallCommand(backend)
                }
                Spacer()
                Button {
                    guard let selectedHostID else { return }
                    pendingInstallation = .init(
                        backend: backend,
                        hostID: selectedHostID
                    )
                } label: {
                    if runningBackend == backend {
                        ProgressView().controlSize(.small)
                    } else {
                        Label("Install & configure", systemImage: "arrow.down.circle")
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(selectedHostID == nil || runningBackend != nil)
            }
        }
        .padding(SunShellSpacing.medium)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .sunShellSurface(.panel, radius: LayoutMetrics.cardCornerRadius)
    }

    private var sortedHosts: [HostProfile] {
        model.archive.hosts.sorted {
            $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
    }

    private func connectionLabel(_ host: HostProfile) -> String {
        host.name + " — " + host.username + "@" + host.host + ":" + String(host.port)
    }

    private var hostSelection: Binding<UUID?> {
        Binding(
            get: { selectedHostID },
            set: { selectedHostID = $0; statusMessage = nil }
        )
    }

    private func installedInfo(for backend: AgentBackendKind) -> AgentDriverInfo? {
        guard let selectedHostID else { return nil }
        return model.agents.capabilities[selectedHostID]?.first {
            $0.backend == backend
        }
    }

    private var installationConfirmationMessage: String {
        guard let request = pendingInstallation,
              let host = model.archive.hosts.first(where: { $0.id == request.hostID }),
              let command = try? AgentInstallationService.displayCommand(for: request.backend) else {
            return ""
        }
        return String(
            localized: "SunShell will connect to \(host.name), install Node.js/npm if missing, run “\(command)”, and verify the CLI. This may request sudo privileges."
        )
    }

    private func normalizeHostSelection() {
        if let selectedHostID,
           model.archive.hosts.contains(where: { $0.id == selectedHostID }) {
            return
        }
        selectedHostID = sortedHosts.first?.id
    }

    private func check(_ backend: AgentBackendKind) async {
        guard let selectedHostID else { return }
        runningBackend = backend
        statusMessage = nil
        statusIsError = false
        defer { runningBackend = nil }
        do {
            let info = try await model.probeRemoteAgent(backend, on: selectedHostID)
            guard let executablePath = info.executableURL?.path else {
                throw TaskShellError.unsupported(
                    String(localized: "The selected agent CLI was not found on this host.")
                )
            }
            statusMessage = String(
                localized: "Found \(info.backend == .codexCLI ? "Codex CLI" : "Claude Code") \(info.version) at \(executablePath)."
            )
        } catch {
            statusIsError = true
            statusMessage = error.localizedDescription
        }
    }

    private func install(_ request: PendingAgentInstallation) async {
        runningBackend = request.backend
        statusMessage = nil
        statusIsError = false
        defer { runningBackend = nil }
        do {
            let result = try await model.installRemoteAgent(
                request.backend,
                on: request.hostID
            )
            guard let executablePath = result.driverInfo.executableURL?.path else {
                throw TaskShellError.unsupported(
                    String(localized: "The selected agent CLI was not found on this host.")
                )
            }
            statusMessage = [
                String(
                    localized: "Verified \(result.driverInfo.version) at \(executablePath)."
                ),
                result.output
            ]
            .filter { !$0.isEmpty }
            .joined(separator: "\n\n")
        } catch {
            statusIsError = true
            statusMessage = error.localizedDescription
        }
    }

    private func copyInstallCommand(_ backend: AgentBackendKind) {
        guard let command = try? AgentInstallationService.displayCommand(for: backend) else {
            return
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(command, forType: .string)
        statusIsError = false
        statusMessage = String(localized: "Installation command copied.")
    }
}

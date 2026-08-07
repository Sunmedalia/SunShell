import AppKit
import SwiftUI
import TaskShellCore

/// Shared fallback label for a remote Agent session launched without a
/// configured Agent API profile, so the picker, launch summary, and session
/// detail badge all back onto one localization key instead of drifting.
let remoteCLILoginLabel = String(localized: "Remote CLI login")

enum AgentInspectorScope: Equatable, Sendable {
    case remoteCLIs
    case sidebarAI

    func includes(_ backend: AgentBackendKind) -> Bool {
        switch self {
        case .remoteCLIs:
            backend != .sunShellNative
        case .sidebarAI:
            backend == .sunShellNative
        }
    }
}

enum NewRemoteAgentWizardStep: Int, CaseIterable, Sendable {
    case target
    case access
    case task

    var title: LocalizedStringKey {
        switch self {
        case .target: "Target"
        case .access: "Access"
        case .task: "Task"
        }
    }

    var symbol: String {
        switch self {
        case .target: "network"
        case .access: "lock.shield"
        case .task: "text.bubble"
        }
    }
}

struct RemoteAgentWizardDraft: Equatable, Sendable {
    var backend: AgentBackendKind = .codexCLI
    var hostID: UUID?
    var workingDirectory = ""
    var additionalDirectories = ""
    var model = ""
    var effort = ""
    var approvalPolicy: AgentApprovalPolicy = .onRequest
    var sandboxPolicy: AgentSandboxPolicy = .readOnly
    var prompt = ""
    var experience: AgentExperience = .native
    var apiProfileID: UUID?

    var normalizedWorkingDirectory: String? {
        guard let value = normalized(workingDirectory) else { return nil }
        // Remote commands are shell-quoted; a quoted "~" does not expand.
        // A relative dot reliably means the SSH account's login directory.
        if value == "~" {
            if backend == .sunShellNative, hostID == nil {
                return FileManager.default.homeDirectoryForCurrentUser.path
            }
            return "."
        }
        return value
    }

    var normalizedModel: String? {
        normalized(model)
    }

    var normalizedAdditionalDirectories: [String] {
        var seen: Set<String> = []
        return additionalDirectories.split(
            whereSeparator: \.isNewline
        ).compactMap { line in
            let value = String(line)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty, seen.insert(value).inserted else { return nil }
            return value
        }
    }

    var normalizedEffort: String? {
        normalized(effort)
    }

    var normalizedPrompt: String {
        prompt.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Claude Code's non-interactive protocol cannot safely represent all
    /// write/full-access approval prompts, so those modes stay attached to a
    /// visible TUI terminal.
    var requiresInteractiveTerminal: Bool {
        backend == .claudeCode && sandboxPolicy != .readOnly
    }

    var resolvedExperience: AgentExperience {
        if backend == .sunShellNative { return .native }
        return requiresInteractiveTerminal ? .terminal : experience
    }

    mutating func enforceExperienceConstraints() {
        if backend == .sunShellNative {
            experience = .native
        } else if requiresInteractiveTerminal {
            experience = .terminal
        }
    }

    func canAdvance(from step: NewRemoteAgentWizardStep, availableHostIDs: Set<UUID>) -> Bool {
        switch step {
        case .target:
            if backend == .sunShellNative {
                return hostID == nil || hostID.map(availableHostIDs.contains) == true
            }
            guard let hostID else { return false }
            return availableHostIDs.contains(hostID) && backend != .custom
        case .access:
            return true
        case .task:
            return !normalizedPrompt.isEmpty
        }
    }

    func launchConfiguration(
        defaultWorkingDirectory: String = ".",
        apiProfile: AgentAPIProfile? = nil,
        aiProviderProfile: AIProviderProfile? = nil
    ) -> AgentLaunchConfiguration {
        let profileModel = (
            backend == .sunShellNative
                ? aiProviderProfile?.modelID
                : apiProfile?.modelID
        )?.trimmingCharacters(in: .whitespacesAndNewlines)
        let selectedModel = normalizedModel
            ?? profileModel.flatMap { $0.isEmpty ? nil : $0 }
        var snapshot = backend == .sunShellNative ? nil : apiProfile?.snapshot
        snapshot?.modelID = selectedModel ?? ""
        var aiSnapshot = backend == .sunShellNative
            ? aiProviderProfile?.agentSnapshot
            : nil
        aiSnapshot?.modelID = selectedModel ?? ""
        return AgentLaunchConfiguration(
            backend: backend,
            workingDirectory: normalizedWorkingDirectory ?? defaultWorkingDirectory,
            model: selectedModel,
            effort: normalizedEffort,
            approvalPolicy: approvalPolicy,
            sandboxPolicy: sandboxPolicy,
            additionalDirectories: normalizedAdditionalDirectories,
            apiProfile: snapshot,
            aiProviderProfile: aiSnapshot
        )
    }

    private func normalized(_ value: String) -> String? {
        let result = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return result.isEmpty ? nil : result
    }
}

struct AgentSessionActionAvailability: Equatable, Sendable {
    var canSend: Bool
    var canStop: Bool
    var canResume: Bool
    var canOpenTerminal: Bool

    static func make(state: AgentSessionState) -> Self {
        switch state {
        case .idle:
            .init(canSend: true, canStop: true, canResume: false, canOpenTerminal: true)
        case .starting:
            .init(canSend: false, canStop: true, canResume: false, canOpenTerminal: true)
        case .running, .awaitingApproval, .awaitingUserInput:
            .init(canSend: false, canStop: true, canResume: false, canOpenTerminal: true)
        case .cancelling:
            .init(canSend: false, canStop: false, canResume: false, canOpenTerminal: false)
        case .completed, .cancelled, .failed, .interrupted:
            .init(canSend: false, canStop: false, canResume: true, canOpenTerminal: true)
        }
    }
}

enum AgentTimelineTone: Equatable, Sendable {
    case neutral
    case accent
    case success
    case warning
    case danger
}

enum AgentTimelinePayload: Equatable, Sendable {
    case text(String, monospaced: Bool)
    case markdown(String)
    case approval(AgentApprovalRequest)
    case userInput(AgentUserInputRequest)
    case usage(AgentUsage)
    case none
}

struct AgentTimelineItem: Identifiable, Equatable, Sendable {
    var id: UUID
    var sequence: Int
    var timestamp: Date
    var title: String
    var symbol: String
    var tone: AgentTimelineTone
    var payload: AgentTimelinePayload
}

/// Converts the transport's granular event stream into a bounded number of
/// SwiftUI rows. Streaming deltas are deliberately coalesced so long-running
/// agents do not create thousands of views or trigger a layout pass per token.
enum AgentTimelineReducer {
    static let defaultEventLimit = 1_500

    static func items(from events: [AgentEvent], eventLimit: Int = defaultEventLimit) -> [AgentTimelineItem] {
        guard eventLimit > 0 else { return [] }
        let signpost = PerformanceSignposts.begin("AgentTimelineReduce")
        defer { PerformanceSignposts.end("AgentTimelineReduce", signpost) }
        // AgentManager normalizes sequence numbers before insertion and the
        // journal loader preserves file order, so sorting on every SwiftUI body
        // evaluation only repeats work on the main actor.
        let ordered = events.suffix(eventLimit)
        var result: [AgentTimelineItem] = []
        result.reserveCapacity(min(ordered.count, 256))
        var queuedInputIDs: Set<UUID> = []
        var projectContextIDs: Set<UUID> = []
        for event in ordered {
            if case .inputQueued(let input) = event.kind,
               !queuedInputIDs.insert(input.id).inserted {
                continue
            }
            if case .projectContextReloaded(let snapshot) = event.kind,
               !projectContextIDs.insert(snapshot.id).inserted {
                continue
            }
            append(event, to: &result)
        }
        return result
    }

    static func pendingApprovalID(in events: [AgentEvent]) -> UUID? {
        var resolved: Set<UUID> = []
        for event in events.reversed() {
            switch event.kind {
            case .approvalResolved(let requestID, _):
                resolved.insert(requestID)
            case .approvalRequested(let request) where !resolved.contains(request.id):
                return request.id
            default:
                continue
            }
        }
        return nil
    }

    private static func append(_ event: AgentEvent, to result: inout [AgentTimelineItem]) {
        switch event.kind {
        case .sessionMetadata:
            result.append(item(event, title: "Session ready", symbol: "link.circle",
                               tone: .success, payload: .none))
        case .assistantTextDelta(let text):
            appendMarkdown(text, event: event, to: &result)
        case .reasoningDelta(let text):
            appendText(text, title: "Reasoning", symbol: "brain", tone: .neutral,
                       monospaced: false, event: event, to: &result)
        case .toolStarted(let tool):
            result.append(item(event, title: tool.name, symbol: "wrench.and.screwdriver", tone: .neutral,
                               payload: textPayload(tool.inputSummary)))
        case .toolOutput(_, let stream, let text):
            appendText(text, title: stream == .stderr ? "Tool error" : "Tool output",
                       symbol: "terminal", tone: stream == .stderr ? .warning : .neutral,
                       monospaced: true, event: event, to: &result)
        case .toolFinished(_, let succeeded, let message):
            result.append(item(event, title: succeeded ? "Tool finished" : "Tool failed",
                               symbol: succeeded ? "checkmark.circle" : "xmark.circle",
                               tone: succeeded ? .success : .danger, payload: textPayload(message)))
        case .commandStarted(let command):
            let directory = command.workingDirectory.map { "\($0)\n" } ?? ""
            result.append(item(event, title: "Command", symbol: "terminal.fill", tone: .neutral,
                               payload: .text(directory + command.redactedCommand, monospaced: true)))
        case .commandOutput(_, let stream, let text):
            appendText(text, title: stream == .stderr ? "Command error" : "Command output",
                       symbol: "text.alignleft", tone: stream == .stderr ? .warning : .neutral,
                       monospaced: true, event: event, to: &result)
        case .commandFinished(_, let exitCode):
            let succeeded = exitCode == 0
            let detail = exitCode.map { "Exit code \($0)" }
            result.append(item(event, title: succeeded ? "Command finished" : "Command exited",
                               symbol: succeeded ? "checkmark.circle" : "exclamationmark.circle",
                               tone: succeeded ? .success : .warning, payload: textPayload(detail)))
        case .fileChanged(let change):
            result.append(item(event, title: fileChangeTitle(change.kind), symbol: "doc.badge.ellipsis",
                               tone: .accent, payload: .text(change.path, monospaced: true)))
        case .approvalRequested(let request):
            result.append(item(event, title: request.title, symbol: "hand.raised.fill", tone: .warning,
                               payload: .approval(request)))
        case .approvalResolved(_, let decision):
            result.append(item(event, title: approvalTitle(decision), symbol: approvalSymbol(decision),
                               tone: decision == .deny ? .danger : .success, payload: .none))
        case .userInputRequested(let request):
            result.append(item(event, title: "Input requested", symbol: "questionmark.bubble",
                               tone: .warning, payload: .userInput(request)))
        case .usage(let usage):
            result.append(item(event, title: "Usage", symbol: "gauge.with.dots.needle.33percent",
                               tone: .neutral, payload: .usage(usage)))
        case .inputQueued(let input):
            result.append(item(
                event,
                title: input.kind == .steer
                    ? String(localized: "Steer queued")
                    : String(localized: "Follow-up queued"),
                symbol: "text.line.last.and.arrowtriangle.forward",
                tone: .accent,
                payload: .text(input.prompt, monospaced: false)
            ))
        case .queuedInputConsumed:
            result.append(item(
                event,
                title: String(localized: "Queued input sent"),
                symbol: "arrow.up.circle",
                               tone: .success, payload: .none))
        case .queuedInputCancelled:
            result.append(item(
                event,
                title: String(localized: "Queued input cancelled"),
                symbol: "xmark.circle",
                               tone: .warning, payload: .none))
        case .contextUsage(let usage):
            let percent = Int((usage.fraction * 100).rounded())
            result.append(item(
                event,
                title: String(localized: "Context"),
                symbol: "gauge.with.dots.needle.67percent",
                tone: percent >= 90 ? .warning : .neutral,
                payload: .text(
                    String.localizedStringWithFormat(
                        String(localized: "%lld%@ · %lld / %lld tokens"),
                        percent,
                        "%",
                        usage.estimatedTokens,
                        usage.contextWindowTokens
                    ),
                    monospaced: false
                )
            ))
        case .contextCompacted(let record):
            result.append(item(
                event,
                title: String(localized: "Context compacted"),
                symbol: "arrow.down.right.and.arrow.up.left",
                tone: .success,
                payload: .text(record.summary, monospaced: false)
            ))
        case .projectContextReloaded(let snapshot):
            var details = snapshot.sources.map { source in
                source.wasTruncated
                    ? "\(source.path) · \(String(localized: "truncated"))"
                    : source.path
            }
            details += snapshot.omittedPaths.map {
                "\($0) · \(String(localized: "omitted"))"
            }
            if details.isEmpty {
                details = [String(localized: "No project instruction files found.")]
            }
            result.append(item(
                event,
                title: String(localized: "Project context loaded"),
                symbol: "arrow.clockwise",
                tone: .success,
                payload: .text(details.joined(separator: "\n"), monospaced: true)
            ))
        case .turnCompleted:
            result.append(item(event, title: "Turn completed", symbol: "checkmark.circle.fill",
                               tone: .success, payload: .none))
        case .failed(let message):
            result.append(item(event, title: "Agent failed", symbol: "xmark.octagon.fill",
                               tone: .danger, payload: .text(message, monospaced: false)))
        }
    }

    private static func appendText(_ text: String, title: String, symbol: String,
                                   tone: AgentTimelineTone, monospaced: Bool,
                                   event: AgentEvent, to result: inout [AgentTimelineItem]) {
        guard !text.isEmpty else { return }
        if let lastIndex = result.indices.last,
           result[lastIndex].title == title,
           result[lastIndex].symbol == symbol,
           result[lastIndex].tone == tone,
           case .text(let prior, let priorMonospaced) = result[lastIndex].payload,
           priorMonospaced == monospaced {
            result[lastIndex].payload = .text(prior + text, monospaced: monospaced)
            result[lastIndex].sequence = event.sequence
            result[lastIndex].timestamp = event.timestamp
            return
        }
        result.append(item(event, title: title, symbol: symbol, tone: tone,
                           payload: .text(text, monospaced: monospaced)))
    }

    private static func appendMarkdown(
        _ text: String,
        event: AgentEvent,
        to result: inout [AgentTimelineItem]
    ) {
        guard !text.isEmpty else { return }
        if let lastIndex = result.indices.last,
           result[lastIndex].title == "Agent",
           result[lastIndex].symbol == "sparkles",
           result[lastIndex].tone == .accent,
           case .markdown(let prior) = result[lastIndex].payload {
            result[lastIndex].payload = .markdown(prior + text)
            result[lastIndex].sequence = event.sequence
            result[lastIndex].timestamp = event.timestamp
            return
        }
        result.append(item(event, title: "Agent", symbol: "sparkles", tone: .accent,
                           payload: .markdown(text)))
    }

    private static func item(_ event: AgentEvent, title: String, symbol: String,
                             tone: AgentTimelineTone, payload: AgentTimelinePayload) -> AgentTimelineItem {
        AgentTimelineItem(id: event.id, sequence: event.sequence, timestamp: event.timestamp,
                          title: title, symbol: symbol, tone: tone, payload: payload)
    }

    private static func textPayload(_ value: String?) -> AgentTimelinePayload {
        guard let value, !value.isEmpty else { return .none }
        return .text(value, monospaced: false)
    }

    private static func fileChangeTitle(_ kind: AgentFileChangeKind) -> String {
        switch kind {
        case .created: "File created"
        case .modified: "File modified"
        case .deleted: "File deleted"
        case .renamed: "File renamed"
        }
    }

    private static func approvalTitle(_ decision: AgentApprovalDecision) -> String {
        switch decision {
        case .approveOnce: "Approved once"
        case .approveForSession: "Approved for session"
        case .deny: "Denied"
        }
    }

    private static func approvalSymbol(_ decision: AgentApprovalDecision) -> String {
        decision == .deny ? "xmark.circle.fill" : "checkmark.circle.fill"
    }
}

struct NewRemoteAgentWizard: View {
    @Environment(\.sunShellTheme) private var theme
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @Environment(AppModel.self) private var model
    @State private var step = NewRemoteAgentWizardStep.target
    @State private var draft: RemoteAgentWizardDraft
    @State private var isLaunching = false
    @State private var errorMessage: String?
    @State private var offersLoginTerminal = false
    @State private var showsProfileCreation = false
    @State private var showsAIProviderSettings = false
    @State private var workingDirectoryInput = RemoteAgentWorkingDirectoryInputState()
    @State private var apiProfileSelection: RemoteAgentAPIProfileSelectionState
    @State private var targetAPITestTask: Task<Void, Never>?
    @State private var targetAPITestGeneration = RemoteAgentAPITestGenerationState()
    @State private var targetAPITestStatus: String?
    @State private var targetAPITestSucceeded = false

    let scope: AgentInspectorScope
    let hosts: [HostProfile]
    let onLaunch: @MainActor (RemoteAgentWizardDraft) async throws -> Void
    let onOpenLoginTerminal: @MainActor (UUID) -> Void

    // Read live from the model rather than captured at init: a profile
    // created inline via the "+" button must be visible to this picker the
    // moment it's saved, without needing the wizard itself to be recreated.
    private var apiProfiles: [AgentAPIProfile] { model.agentAPIProfiles.profiles }

    init(scope: AgentInspectorScope = .remoteCLIs,
         hosts: [HostProfile],
         initialHostID: UUID? = nil,
         onOpenLoginTerminal: @escaping @MainActor (UUID) -> Void = { _ in },
         onLaunch: @escaping @MainActor (RemoteAgentWizardDraft) async throws -> Void) {
        self.scope = scope
        self.hosts = hosts
        self.onLaunch = onLaunch
        self.onOpenLoginTerminal = onOpenLoginTerminal
        var initial = RemoteAgentWizardDraft()
        initial.backend = scope == .sidebarAI ? .sunShellNative : .codexCLI
        initial.hostID = initialHostID
            ?? (scope == .remoteCLIs && hosts.count == 1 ? hosts.first?.id : nil)
        _draft = State(initialValue: initial)
        _apiProfileSelection = State(
            initialValue: RemoteAgentAPIProfileSelectionState(backend: initial.backend)
        )
    }

    var body: some View {
        VStack(spacing: 0) {
            wizardHeader
            Rectangle().fill(theme.separator(for: colorScheme)).frame(height: 0.5)
            HStack(spacing: 0) {
                stepRail
                Rectangle().fill(theme.separator(for: colorScheme)).frame(width: 0.5)
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        stepContent
                        if let errorMessage {
                            VStack(alignment: .leading, spacing: 8) {
                                Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                                    .font(.caption).foregroundStyle(.red)
                                if offersLoginTerminal, let hostID = draft.hostID {
                                    Button("Open Login Terminal", systemImage: "terminal") {
                                        dismiss()
                                        onOpenLoginTerminal(hostID)
                                    }
                                    .buttonStyle(.bordered).controlSize(.small)
                                }
                            }
                            .padding(10).frame(maxWidth: .infinity, alignment: .leading)
                            .sunShellSurface(.raised, radius: 7)
                        }
                    }
                    .padding(22)
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                }
                .background(theme.canvasBackground(for: colorScheme))
            }
            Rectangle().fill(theme.separator(for: colorScheme)).frame(height: 0.5)
            wizardFooter
        }
        .frame(width: 680, height: 610)
        .background(theme.inspectorBackground(for: colorScheme))
        .interactiveDismissDisabled(isLaunching)
        .onAppear {
            applyInitialWorkingDirectoryDefault()
            applyInitialAPIProfileDefault()
        }
        .onDisappear {
            workingDirectoryInput.cancelPending()
            cancelTargetAPITest(clearStatus: false)
        }
        .onChange(of: model.remoteAgentWorkingDirectorySources()) { _, sources in
            workingDirectoryInput.sourcesChanged(sources, target: workingDirectoryTarget)
        }
        .onChange(of: draft.backend) { _, _ in
            if draft.backend == .sunShellNative {
                draft.apiProfileID = nil
            } else {
                apiProfileSelection.backendChanged(
                    to: draft.backend,
                    defaultProfileID: model.agentAPIProfiles.defaultProfile(
                        for: draft.backend
                    )?.id
                )
            }
            cancelTargetAPITest()
            enforceInteractiveTerminalIfNeeded()
            updateWorkingDirectoryForTarget()
        }
        .onChange(of: draft.hostID) { _, _ in
            cancelTargetAPITest()
            updateWorkingDirectoryForTarget()
        }
        .onChange(of: selectedAPIProfileID) { _, newValue in
            cancelTargetAPITest()
            let modelID = if draft.backend == .sunShellNative {
                model.ai.profiles.first(where: { $0.id == newValue })?.modelID
            } else {
                apiProfiles.first(where: { $0.id == newValue })?.modelID
            }
            if let modelID, !modelID.isEmpty {
                draft.model = modelID
            }
        }
        .onChange(of: draft.sandboxPolicy) { _, _ in enforceInteractiveTerminalIfNeeded() }
        .sheet(isPresented: $showsProfileCreation) {
            AgentAPIProfileCreationSheet(backend: draft.backend) { newProfileID in
                apiProfileSelection.profileCreated(newProfileID)
                showsProfileCreation = false
            }
            .environment(model)
        }
        .sheet(isPresented: $showsAIProviderSettings) {
            VStack(spacing: 0) {
                HStack {
                    Text("AI").font(.title3.weight(.semibold))
                    Spacer()
                    Button("Done") { showsAIProviderSettings = false }
                        .keyboardShortcut(.defaultAction)
                }
                .padding()
                Divider()
                AISettingsView()
            }
            .frame(width: 720, height: 600)
            .environment(model)
        }
    }

    private var wizardHeader: some View {
        HStack(spacing: 12) {
            Image(systemName: "cpu")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(theme.accent(for: colorScheme))
                .frame(width: 34, height: 34)
                .background(theme.selectionFill(for: colorScheme), in: RoundedRectangle(cornerRadius: 8))
            VStack(alignment: .leading, spacing: 2) {
                Text(wizardTitle).font(.title3.weight(.semibold))
                Text(wizardSubtitle)
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
        }
        .padding(.horizontal, 20).frame(height: 68)
    }

    private var wizardTitle: LocalizedStringKey {
        scope == .sidebarAI ? "New AI Agent" : "New Remote Agent"
    }

    private var wizardSubtitle: LocalizedStringKey {
        scope == .sidebarAI
            ? "Run the built-in AI Agent on this Mac or through an SSH connection."
            : "Run Codex CLI or Claude Code through an SSH connection."
    }

    private var stepRail: some View {
        VStack(alignment: .leading, spacing: 5) {
            ForEach(NewRemoteAgentWizardStep.allCases, id: \.self) { candidate in
                HStack(spacing: 9) {
                    Image(systemName: candidate.rawValue < step.rawValue ? "checkmark.circle.fill" : candidate.symbol)
                        .frame(width: 18).foregroundStyle(candidate.rawValue <= step.rawValue
                                                         ? theme.accent(for: colorScheme) : .secondary)
                    Text(candidate.title).font(.system(size: 12, weight: candidate == step ? .semibold : .regular))
                    Spacer()
                }
                .padding(.horizontal, 10).frame(height: 36)
                .background(candidate == step ? theme.selectionFill(for: colorScheme) : .clear,
                            in: RoundedRectangle(cornerRadius: 7))
            }
            Spacer()
            Label("Starts read-only", systemImage: "lock.fill")
                .font(.caption2).foregroundStyle(.secondary).padding(.horizontal, 10)
        }
        .padding(12).frame(width: 158)
    }

    @ViewBuilder private var stepContent: some View {
        switch step {
        case .target: targetStep
        case .access: accessStep
        case .task: taskStep
        }
    }

    private var targetStep: some View {
        VStack(alignment: .leading, spacing: 18) {
            if draft.backend == .sunShellNative {
                stepHeading(
                    "Choose where SunShell Native runs",
                    detail: "Run on this Mac or use an existing SSH connection."
                )
            } else {
                stepHeading(
                    "Choose an agent and host",
                    detail: "SunShell probes the CLI over the selected SSH connection."
                )
            }
            if scope == .sidebarAI {
                Label(
                    "Built into Sidebar AI · no external Agent runtime required",
                    systemImage: "sun.max.fill"
                )
                .font(.callout)
                .foregroundStyle(.secondary)
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .sunShellSurface(.raised, radius: 8)
            } else {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Agent").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    HStack(spacing: 10) {
                        backendCard(
                            .codexCLI,
                            title: "Codex CLI",
                            detail: "Structured events and resumable sessions",
                            symbol: "chevron.left.forwardslash.chevron.right"
                        )
                        backendCard(
                            .claudeCode,
                            title: "Claude Code",
                            detail: "Interactive TUI for write access",
                            symbol: "sparkles"
                        )
                    }
                }
            }
            editorSection("Execution target", symbol: "server.rack") {
                wizardRow("Host") {
                    Picker("Host", selection: $draft.hostID) {
                        Text(
                            draft.backend == .sunShellNative
                                ? "This Mac"
                                : "Select a host…"
                        ).tag(nil as UUID?)
                        ForEach(sortedHosts) { host in
                            Text("\(host.name) · \(host.username)@\(host.host)").tag(Optional(host.id))
                        }
                    }
                    .labelsHidden().pickerStyle(.menu).frame(maxWidth: .infinity, alignment: .leading)
                }
                if hosts.isEmpty, draft.backend != .sunShellNative {
                    Label("Create an SSH connection before starting a remote agent.",
                          systemImage: "exclamationmark.triangle.fill")
                        .font(.caption).foregroundStyle(.orange)
                } else if let host = selectedHost {
                    Label("\(host.username)@\(host.host):\(host.port)", systemImage: "lock.shield")
                        .font(.caption.monospaced()).foregroundStyle(.secondary)
                }
            }
        }
    }

    private var accessStep: some View {
        VStack(alignment: .leading, spacing: 18) {
            stepHeading("Set the working context", detail: "Read-only is the safest default. Increase access only when the task needs it.")
            editorSection("Workspace", symbol: "folder") {
                wizardTextField(
                    "Working directory",
                    placeholder: "Local or remote project path",
                    text: workingDirectoryBinding
                )
                wizardRow("Additional directories") {
                    TextField(
                        "One path per line",
                        text: $draft.additionalDirectories,
                        axis: .vertical
                    )
                    .textFieldStyle(.plain)
                    .lineLimit(1...3)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 6)
                    .sunShellSurface(.field, radius: 5)
                }
                wizardTextField("Model", placeholder: "Provider default", text: $draft.model)
                if draft.backend == .codexCLI {
                    wizardTextField("Reasoning effort", placeholder: "Provider default", text: $draft.effort)
                }
            }
            editorSection("API", symbol: "key.horizontal") {
                wizardRow("Provider") {
                    Picker("API Provider", selection: apiProfileBinding) {
                        if draft.backend != .sunShellNative {
                            Text(remoteCLILoginLabel).tag(nil as UUID?)
                        }
                        if draft.backend == .sunShellNative {
                            ForEach(model.ai.profiles) { profile in
                                Text(profile.name).tag(Optional(profile.id))
                            }
                        } else {
                            ForEach(filteredAPIProfiles) { profile in
                                Text(profile.name).tag(Optional(profile.id))
                            }
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    // Native uses the Sidebar AI provider editor; external
                    // CLIs use the isolated Agent API profile editor.
                    Button {
                        if draft.backend == .sunShellNative {
                            showsAIProviderSettings = true
                        } else {
                            showsProfileCreation = true
                        }
                    } label: {
                        Image(systemName: "plus")
                    }
                    .buttonStyle(SunShellInteractiveButtonStyle(role: .icon))
                    .accessibilityLabel(
                        draft.backend == .sunShellNative
                            ? String(localized: "AI")
                            : String(localized: "New API profile")
                    )
                    .help(
                        draft.backend == .sunShellNative
                            ? String(
                                localized: "Choose a Sidebar AI provider for SunShell Native."
                            )
                            : String(
                                localized: "Create a new Agent API profile for this backend"
                            )
                    )
                }
                Text(apiProfileExplanation)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if let profile = selectedAPIProfile, profile.secretReference == nil {
                    Label("Save an API key for this profile from Agent API Profiles before continuing.",
                          systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
                if let profile = selectedAPIProfile {
                    apiProfileEffectiveSummary(profile)
                    targetAPITestControls(profile)
                }
            }
            if scope == .remoteCLIs {
                editorSection("Experience", symbol: "rectangle.split.2x1") {
                    wizardRow("Run in") {
                        Picker("Experience", selection: $draft.experience) {
                            Text("Native Inspector").tag(AgentExperience.native)
                            Text("Terminal TUI").tag(AgentExperience.terminal)
                        }
                        .labelsHidden().pickerStyle(.segmented)
                        .disabled(draft.requiresInteractiveTerminal)
                    }
                    Text(experienceExplanation)
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            editorSection("Permissions", symbol: "lock.shield") {
                wizardRow("Filesystem") {
                    Picker("Filesystem", selection: $draft.sandboxPolicy) {
                        Text("Read-only").tag(AgentSandboxPolicy.readOnly)
                        Text("Workspace write").tag(AgentSandboxPolicy.workspaceWrite)
                        Text("Full access").tag(AgentSandboxPolicy.dangerFullAccess)
                    }.labelsHidden().pickerStyle(.segmented)
                }
                wizardRow("Approvals") {
                    Picker("Approvals", selection: $draft.approvalPolicy) {
                        Text("Untrusted only").tag(AgentApprovalPolicy.untrusted)
                        Text("Ask as needed").tag(AgentApprovalPolicy.onRequest)
                        Text("Never ask").tag(AgentApprovalPolicy.never)
                    }.labelsHidden().pickerStyle(.menu)
                }
                permissionExplanation
            }
            if draft.requiresInteractiveTerminal {
                Label("Claude Code needs an attached TUI for write or full access. Open Terminal will stay enabled.",
                      systemImage: "terminal.fill")
                    .font(.caption).foregroundStyle(.orange)
                    .padding(10).frame(maxWidth: .infinity, alignment: .leading)
                    .sunShellSurface(.raised, radius: 7)
            } else if draft.sandboxPolicy == .dangerFullAccess {
                Label("Full access lets the agent modify files outside the configured directories.",
                      systemImage: "exclamationmark.triangle.fill")
                    .font(.caption).foregroundStyle(.red)
                    .padding(10).frame(maxWidth: .infinity, alignment: .leading)
                    .sunShellSurface(.raised, radius: 7)
            }
        }
    }

    private var taskStep: some View {
        VStack(alignment: .leading, spacing: 18) {
            stepHeading(
                "Describe the task",
                detail: "The first prompt starts immediately after the agent is ready."
            )
            VStack(alignment: .leading, spacing: 8) {
                Text("Prompt").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                ZStack(alignment: .topLeading) {
                    if draft.prompt.isEmpty {
                        Text("Inspect this project, find the bottleneck, and verify the fix…")
                            .font(.body).foregroundStyle(.tertiary).padding(.horizontal, 9).padding(.vertical, 10)
                    }
                    TextEditor(text: $draft.prompt)
                        .font(.body).scrollContentBackground(.hidden).padding(4)
                }
                .frame(minHeight: 150).sunShellSurface(.field, radius: 7)
            }
            editorSection("Launch summary", symbol: "list.bullet.rectangle") {
                summaryRow("Agent", value: backendLabel(draft.backend))
                summaryRow(
                    "Host",
                    value: draft.backend == .sunShellNative && draft.hostID == nil
                        ? "This Mac"
                        : (selectedHost?.name ?? "Not selected")
                )
                summaryRow("Directory", value: resolvedDraft.normalizedWorkingDirectory ?? ".", monospaced: true)
                if !draft.normalizedAdditionalDirectories.isEmpty {
                    summaryRow(
                        "Additional directories",
                        value: draft.normalizedAdditionalDirectories.joined(separator: ", "),
                        monospaced: true
                    )
                }
                summaryRow("Access", value: sandboxLabel(draft.sandboxPolicy))
                summaryRow("Approvals", value: approvalLabel(draft.approvalPolicy))
                if scope == .remoteCLIs {
                    summaryRow("Experience", value: experienceLabel(draft.resolvedExperience))
                }
                summaryRow(
                    "API",
                    value: selectedAIProvider?.name
                        ?? selectedAPIProfile?.name
                        ?? remoteCLILoginLabel
                )
            }
        }
    }

    private var wizardFooter: some View {
        HStack {
            Button("Cancel") { dismiss() }.disabled(isLaunching)
            Spacer()
            if step != .target {
                Button("Back") { move(by: -1) }.disabled(isLaunching)
            }
            if step == .task {
                Button {
                    launch()
                } label: {
                    if isLaunching { ProgressView().controlSize(.small) }
                    else { Text("Start Agent") }
                }
                .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                .disabled(isLaunching || !canAdvance)
            } else {
                Button("Continue") { move(by: 1) }
                    .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                    .disabled(!canAdvance)
            }
        }
        .padding(.horizontal, 20).frame(height: 58)
    }

    private func backendCard(_ backend: AgentBackendKind, title: LocalizedStringKey,
                             detail: LocalizedStringKey, symbol: String) -> some View {
        Button { draft.backend = backend } label: {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Image(systemName: symbol).foregroundStyle(theme.accent(for: colorScheme))
                    Spacer()
                    Image(systemName: draft.backend == backend ? "checkmark.circle.fill" : "circle")
                        .foregroundStyle(draft.backend == backend ? theme.accent(for: colorScheme) : .secondary)
                }
                Text(title).font(.callout.weight(.semibold))
                Text(detail).font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.leading)
            }
            .padding(12).frame(maxWidth: .infinity, minHeight: 104, alignment: .topLeading)
            .background(draft.backend == backend ? theme.selectionFill(for: colorScheme)
                        : theme.fieldFill(for: colorScheme),
                        in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8)
                .stroke(draft.backend == backend ? theme.accent(for: colorScheme)
                        : theme.separator(for: colorScheme), lineWidth: draft.backend == backend ? 1 : 0.5))
        }
        .buttonStyle(SunShellInteractiveButtonStyle(
            role: .card,
            selected: draft.backend == backend
        ))
    }

    private func stepHeading(_ title: LocalizedStringKey, detail: LocalizedStringKey) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).font(.title3.weight(.semibold))
            Text(detail).font(.callout).foregroundStyle(.secondary)
        }
    }

    private func editorSection<Content: View>(_ title: LocalizedStringKey, symbol: String,
                                              @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            SunShellSectionHeader(title, symbol: symbol) { EmptyView() }
            Rectangle().fill(theme.separator(for: colorScheme)).frame(height: 0.5)
            content()
        }
        .padding(14).sunShellSurface(.raised, radius: 8)
    }

    private func wizardRow<Content: View>(_ title: LocalizedStringKey,
                                          @ViewBuilder content: () -> Content) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(title).font(.caption).foregroundStyle(.secondary).frame(width: 108, alignment: .trailing)
            content().frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func wizardTextField(_ title: LocalizedStringKey, placeholder: LocalizedStringKey,
                                 text: Binding<String>) -> some View {
        wizardRow(title) {
            TextField(placeholder, text: text).textFieldStyle(.plain).padding(.horizontal, 8)
                .frame(height: LayoutMetrics.controlHeight).sunShellSurface(.field, radius: 5)
        }
    }

    @ViewBuilder private var permissionExplanation: some View {
        switch draft.sandboxPolicy {
        case .readOnly:
            Label("The agent can inspect files and report changes, but cannot write them.", systemImage: "eye")
                .font(.caption).foregroundStyle(.secondary)
        case .workspaceWrite:
            Label("Writes are limited to the working directory and configured workspace roots.", systemImage: "pencil")
                .font(.caption).foregroundStyle(.orange)
        case .dangerFullAccess:
            Label("Shell commands and file writes are not sandboxed.", systemImage: "exclamationmark.triangle.fill")
                .font(.caption).foregroundStyle(.red)
        }
    }

    private func summaryRow(_ title: LocalizedStringKey, value: String, monospaced: Bool = false) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title).foregroundStyle(.secondary)
            Spacer(minLength: 16)
            Text(value).font(monospaced ? .caption.monospaced() : .caption).lineLimit(1)
        }.font(.caption)
    }

    private var sortedHosts: [HostProfile] {
        hosts.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private var filteredAPIProfiles: [AgentAPIProfile] {
        apiProfiles.filter { $0.backend == draft.backend }.sorted {
            if $0.isDefault != $1.isDefault { return $0.isDefault }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }

    private var selectedAPIProfileID: UUID? {
        draft.backend == .sunShellNative
            ? draft.apiProfileID
            : apiProfileSelection.selectedProfileID
    }

    private var apiProfileBinding: Binding<UUID?> {
        Binding(
            get: { selectedAPIProfileID },
            set: { newValue in
                if draft.backend == .sunShellNative {
                    draft.apiProfileID = newValue
                } else {
                    apiProfileSelection.userSelected(newValue)
                }
            }
        )
    }

    private var selectedAPIProfile: AgentAPIProfile? {
        guard let id = selectedAPIProfileID else { return nil }
        return apiProfiles.first { $0.id == id && $0.backend == draft.backend }
    }

    private var selectedAIProvider: AIProviderProfile? {
        guard draft.backend == .sunShellNative, let id = draft.apiProfileID else { return nil }
        return model.ai.profiles.first { $0.id == id }
    }

    private var apiProfileExplanation: String {
        if let profile = selectedAIProvider {
            return String(
                localized: "Uses \(profile.baseURL.absoluteString). Requests are sent from this Mac; the key is never sent to the SSH target."
            )
        }
        if draft.backend == .sunShellNative {
            return String(localized: "Choose a Sidebar AI provider for SunShell Native.")
        }
        guard let profile = selectedAPIProfile else {
            return String(localized: "Use the account already logged in on the remote host.")
        }
        if profile.backend == .codexCLI {
            return String(localized: "Uses \(profile.baseURL). Codex providers must support the Responses API.")
        }
        return String(localized: "Uses \(profile.baseURL). The API key is injected over SSH stdin and is never added to the command line.")
    }

    @ViewBuilder
    private func apiProfileEffectiveSummary(_ profile: AgentAPIProfile) -> some View {
        if let resolved = try? ResolvedAgentAPIConfiguration(profile: profile.snapshot) {
            VStack(alignment: .leading, spacing: 3) {
                Text("\(resolved.clientSummary) · \(resolved.protocolSummary)")
                Text("\(resolved.authenticationSummary) · \(apiCredentialStatus(profile))")
                Text(profile.baseURL)
                Text(profile.modelID)
            }
            .font(.caption2.monospaced())
            .foregroundStyle(.secondary)
            .textSelection(.enabled)
        }
    }

    private func apiCredentialStatus(_ profile: AgentAPIProfile) -> String {
        model.agentAPIProfiles.hasCredential(profile)
            ? "Credential saved"
            : "Credential missing"
    }

    @ViewBuilder
    private func targetAPITestControls(_ profile: AgentAPIProfile) -> some View {
        if draft.backend != .sunShellNative {
            VStack(alignment: .leading, spacing: 7) {
                HStack {
                    Button {
                        testAPIProfileOnTarget(profile)
                    } label: {
                        if targetAPITestTask != nil {
                            ProgressView().controlSize(.small)
                        } else {
                            Text("Test from Target")
                        }
                    }
                    .disabled(
                        targetAPITestTask != nil
                            || draft.hostID == nil
                            || !model.agentAPIProfiles.hasCredential(profile)
                    )
                    if let targetAPITestStatus {
                        Label(
                            targetAPITestStatus,
                            systemImage: targetAPITestSucceeded
                                ? "checkmark.circle.fill"
                                : "xmark.circle.fill"
                        )
                        .font(.caption)
                        .foregroundStyle(targetAPITestSucceeded ? .green : .red)
                        .textSelection(.enabled)
                    }
                }
                Text("Sends one real request from the selected Target with at most 16 output tokens. It may incur a small API charge and does not change remote CLI configuration.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func testAPIProfileOnTarget(_ profile: AgentAPIProfile) {
        guard let hostID = draft.hostID else { return }
        cancelTargetAPITest()
        let profileID = profile.id
        let generation = targetAPITestGeneration.start(
            profileID: profileID,
            hostID: hostID
        )
        targetAPITestTask = Task {
            defer {
                if targetAPITestGeneration.accepts(
                    generation: generation,
                    profileID: profileID,
                    hostID: hostID
                ) {
                    targetAPITestTask = nil
                    targetAPITestGeneration.cancel()
                }
            }
            do {
                let result = try await model.testAgentAPIProfile(profile, on: hostID)
                try Task.checkCancellation()
                guard targetAPITestGeneration.accepts(
                    generation: generation,
                    profileID: profileID,
                    hostID: hostID
                ),
                      selectedAPIProfileID == profileID,
                      draft.hostID == hostID else { return }
                let elapsed = result.elapsed.formatted(
                    .units(allowed: [.seconds, .milliseconds], width: .abbreviated)
                )
                targetAPITestStatus = "\(result.responseSummary) · \(elapsed)"
                targetAPITestSucceeded = true
            } catch is CancellationError {
                return
            } catch {
                guard targetAPITestGeneration.accepts(
                    generation: generation,
                    profileID: profileID,
                    hostID: hostID
                ),
                      selectedAPIProfileID == profileID,
                      draft.hostID == hostID else { return }
                targetAPITestStatus = error.localizedDescription
                targetAPITestSucceeded = false
            }
        }
    }

    private func cancelTargetAPITest(clearStatus: Bool = true) {
        targetAPITestTask?.cancel()
        targetAPITestTask = nil
        targetAPITestGeneration.cancel()
        if clearStatus {
            targetAPITestStatus = nil
            targetAPITestSucceeded = false
        }
    }

    private var selectedHost: HostProfile? {
        guard let id = draft.hostID else { return nil }
        return hosts.first { $0.id == id }
    }

    private var canAdvance: Bool {
        guard draft.canAdvance(from: step, availableHostIDs: Set(hosts.map(\.id))) else {
            return false
        }
        if step == .access, draft.backend == .sunShellNative {
            guard let selectedAIProvider else { return false }
            return draft.normalizedModel != nil
                || !selectedAIProvider.modelID
                    .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        guard step == .access, selectedAPIProfileID != nil else { return true }
        guard let profile = selectedAPIProfile, profile.secretReference != nil else { return false }
        return draft.normalizedModel != nil
            || !profile.modelID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func move(by offset: Int) {
        guard let candidate = NewRemoteAgentWizardStep(rawValue: step.rawValue + offset) else { return }
        step = candidate; errorMessage = nil
    }

    private func enforceInteractiveTerminalIfNeeded() {
        draft.enforceExperienceConstraints()
    }

    private var workingDirectoryTarget: RemoteAgentWorkingDirectoryTarget? {
        RemoteAgentWorkingDirectoryTarget.make(
            backend: draft.backend,
            hostID: draft.hostID
        )
    }

    private var workingDirectoryBinding: Binding<String> {
        Binding(
            get: { workingDirectoryInput.value },
            set: { workingDirectoryInput.userChangedValue($0) }
        )
    }

    private var resolvedDraft: RemoteAgentWizardDraft {
        var value = draft
        value.workingDirectory = workingDirectoryInput.value
        if value.backend != .sunShellNative {
            value.apiProfileID = apiProfileSelection.selectedProfileID
        }
        return value
    }

    private func applyInitialAPIProfileDefault() {
        guard draft.backend != .sunShellNative else { return }
        apiProfileSelection.applyInitialDefault(
            model.agentAPIProfiles.defaultProfile(for: draft.backend)?.id
        )
    }

    private func applyInitialWorkingDirectoryDefault() {
        workingDirectoryInput.applyInitialDefault(
            sources: model.remoteAgentWorkingDirectorySources(),
            target: workingDirectoryTarget
        )
    }

    private func updateWorkingDirectoryForTarget() {
        workingDirectoryInput.targetChanged(
            sources: model.remoteAgentWorkingDirectorySources(),
            target: workingDirectoryTarget
        )
    }

    private var experienceExplanation: String {
        if draft.requiresInteractiveTerminal {
            return String(localized: "Claude Code write access runs in its attached Terminal TUI.")
        }
        switch draft.experience {
        case .native:
            return String(localized: "Recommended. Stream events, approvals, and follow-up prompts in Agent Inspector.")
        case .terminal:
            return String(localized: "Open the interactive CLI in a terminal without starting a second native session.")
        }
    }

    private func launch() {
        guard canAdvance else { return }
        isLaunching = true; errorMessage = nil; offersLoginTerminal = false
        let launchDraft = resolvedDraft
        Task {
            do {
                try await onLaunch(launchDraft)
                dismiss()
            } catch {
                errorMessage = error.localizedDescription
                if let runtimeError = error as? RemoteAgentRuntimeError,
                   case .remoteCommandFailed(let status, _) = runtimeError {
                    offersLoginTerminal = status == 255
                }
                isLaunching = false
            }
        }
    }
}

struct AgentSessionDetailView: View {
    @Environment(\.sunShellTheme) private var theme
    @Environment(\.colorScheme) private var colorScheme
    @State private var prompt = ""
    @State private var queuedInputKind = AgentQueuedInputKind.steer
    @FocusState private var composerFocused: Bool

    let session: AgentSession
    let hostName: String
    let driverVersion: String?
    let events: [AgentEvent]
    let onSend: (UUID, String) -> Void
    let onQueue: (UUID, String, AgentQueuedInputKind) -> Void
    let onCancelQueued: (UUID, UUID) -> Void
    let onCompact: (UUID) -> Void
    let onReloadContext: (UUID) -> Void
    let onStop: (UUID) -> Void
    let onResume: (UUID) -> Void
    let onOpenTerminal: (UUID) -> Void
    let onViewDiff: (UUID) -> Void
    let onApproval: (UUID, AgentApprovalRequest, AgentApprovalDecision) -> Void

    var body: some View {
        VStack(spacing: 0) {
            sessionHeader
            Rectangle().fill(theme.separator(for: colorScheme)).frame(height: 0.5)
            timeline
            Rectangle().fill(theme.separator(for: colorScheme)).frame(height: 0.5)
            composer
        }
    }

    private var sessionHeader: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 9) {
                Image(systemName: backendSymbol(session.backend))
                    .foregroundStyle(theme.accent(for: colorScheme))
                    .frame(width: 28, height: 28)
                    .background(theme.selectionFill(for: colorScheme), in: RoundedRectangle(cornerRadius: 7))
                VStack(alignment: .leading, spacing: 2) {
                    Text(backendLabel(session.backend)).font(.callout.weight(.semibold))
                    Text(versionAndDate).font(.caption2).foregroundStyle(.secondary)
                }
                Spacer(minLength: 4)
                if session.isArchived {
                    SunShellStatusBadge(title: "Archived", symbol: "archivebox", tint: .gray)
                } else {
                    statusBadge(session.state)
                }
            }
            HStack(spacing: 6) {
                metadataBadge(hostName, symbol: "server.rack")
                metadataBadge(session.configuration.workingDirectory, symbol: "folder", monospaced: true)
                metadataBadge(sandboxLabel(session.configuration.sandboxPolicy), symbol: "lock.shield")
                metadataBadge(
                    session.configuration.aiProviderProfile?.name
                        ?? session.configuration.apiProfile?.name
                        ?? remoteCLILoginLabel,
                    symbol: "key.horizontal"
                )
                if let usageSummary {
                    metadataBadge(usageSummary, symbol: "gauge.with.dots.needle.67percent")
                }
                if let contextSummary {
                    metadataBadge(contextSummary, symbol: "rectangle.compress.vertical")
                }
            }
            HStack(spacing: 7) {
                Button("View Diff", systemImage: "doc.text.magnifyingglass") { onViewDiff(session.id) }
                    .buttonStyle(.bordered).controlSize(.small)
                Button(terminalButtonTitle,
                       systemImage: "terminal") { onOpenTerminal(session.id) }
                    .buttonStyle(.bordered).controlSize(.small)
                    .disabled(!canOpenTerminal)
                    .help(terminalHelp)
                if session.backend == .sunShellNative {
                    Menu {
                        if !activeQueuedInputs.isEmpty {
                            Section("Queued input") {
                                ForEach(activeQueuedInputs) { input in
                                    Button(
                                        "Cancel \(input.kind == .steer ? "Steer" : "Follow-up"): \(String(input.prompt.prefix(32)))",
                                        systemImage: "xmark.circle"
                                    ) {
                                        onCancelQueued(session.id, input.id)
                                    }
                                }
                            }
                        }
                        Button(
                            "Compact context",
                            systemImage: "arrow.down.right.and.arrow.up.left"
                        ) {
                            onCompact(session.id)
                        }
                        .disabled(session.state != .idle)
                        Button("Reload project context", systemImage: "arrow.clockwise") {
                            onReloadContext(session.id)
                        }
                        .disabled(session.state != .idle)
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                    .menuStyle(.borderlessButton)
                    .buttonStyle(SunShellInteractiveButtonStyle(role: .icon))
                    .frame(width: LayoutMetrics.iconButtonSize,
                           height: LayoutMetrics.iconButtonSize)
                }
                Spacer(minLength: 4)
                if canResumeNative {
                    Button("Resume", systemImage: "play.fill") { onResume(session.id) }
                        .buttonStyle(.borderedProminent).controlSize(.small)
                }
                if session.experience == .native, availability.canStop {
                    Button("Stop", systemImage: "stop.fill", role: .destructive) { onStop(session.id) }
                        .buttonStyle(.bordered).controlSize(.small)
                }
            }
        }
        .padding(10)
    }

    private var timeline: some View {
        let items = timelineItems
        let lastItemID = items.last?.id
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if items.isEmpty {
                        ContentUnavailableView("Waiting for agent", systemImage: "ellipsis.bubble",
                                               description: Text("Events appear here as the remote task runs."))
                            .frame(maxWidth: .infinity).padding(.vertical, 36)
                    } else {
                        ForEach(items) { item in
                            AgentTimelineRow(item: item, isLast: item.id == lastItemID,
                                             activeApprovalID: pendingApprovalID,
                                             onApproval: { request, decision in
                                                 onApproval(session.id, request, decision)
                                             })
                                .id(item.id)
                        }
                    }
                    Color.clear.frame(height: 1).id("agent-timeline-bottom")
                }
                .padding(.horizontal, 10).padding(.vertical, 8)
            }
            .onChange(of: events.last?.id) { _, _ in
                proxy.scrollTo("agent-timeline-bottom", anchor: .bottom)
            }
        }
    }

    @ViewBuilder private var composer: some View {
        if session.experience == .terminal {
            Label("Follow-up input stays in the attached CLI Terminal.", systemImage: "terminal")
                .font(.caption).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading).padding(10)
        } else {
            HStack(alignment: .bottom, spacing: 7) {
                TextField("Follow up…", text: $prompt, axis: .vertical)
                    .textFieldStyle(.plain).lineLimit(1...5).padding(.horizontal, 8).padding(.vertical, 7)
                    .sunShellSurface(.field, radius: 7).focused($composerFocused)
                    .onSubmit { sendPrompt() }
                if canQueueNative {
                    Picker("Queue mode", selection: $queuedInputKind) {
                        Text("Steer").tag(AgentQueuedInputKind.steer)
                        Text("Follow-up").tag(AgentQueuedInputKind.followUp)
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .frame(width: 82)
                }
                Button { sendPrompt() } label: {
                    Image(systemName: "arrow.up").font(.system(size: 11, weight: .bold))
                        .frame(width: 28, height: 28)
                }
                .buttonStyle(.borderedProminent).buttonBorderShape(.circle)
                .disabled(session.isArchived || (!availability.canSend && !canQueueNative)
                          || prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .help(sendPromptHelp)
            }
            .padding(10)
        }
    }

    private var timelineItems: [AgentTimelineItem] {
        AgentTimelineReducer.items(from: events)
    }

    private var pendingApprovalID: UUID? {
        guard session.state == .awaitingApproval else { return nil }
        return AgentTimelineReducer.pendingApprovalID(in: events)
    }

    private var activeQueuedInputs: [AgentQueuedInput] {
        var values: [UUID: AgentQueuedInput] = [:]
        var order: [UUID] = []
        for event in events {
            switch event.kind {
            case .inputQueued(let input):
                if values[input.id] == nil {
                    order.append(input.id)
                }
                values[input.id] = input
            case .queuedInputConsumed(let id), .queuedInputCancelled(let id):
                values[id] = nil
            default:
                break
            }
        }
        return order.compactMap { values[$0] }
    }

    private var availability: AgentSessionActionAvailability {
        AgentSessionActionAvailability.make(state: session.state)
    }

    private var canHandoffToTerminal: Bool {
        if session.experience == .terminal { return true }
        guard availability.canStop else { return true }
        return session.externalSessionID?.isEmpty == false
    }

    private var canOpenTerminal: Bool {
        session.backend != .sunShellNative
            && !session.isArchived && (session.experience == .terminal
            || (availability.canOpenTerminal && canHandoffToTerminal)
        )
    }

    private var canQueueNative: Bool {
        guard session.backend == .sunShellNative else { return false }
        return switch session.state {
        case .running, .awaitingApproval, .awaitingUserInput:
            true
        default:
            false
        }
    }

    private var canResumeNative: Bool {
        !session.isArchived && session.experience == .native && availability.canResume
            && session.externalSessionID?.isEmpty == false
    }

    private var terminalButtonTitle: LocalizedStringKey {
        if session.experience == .terminal { return "Open Terminal" }
        return availability.canStop ? "Move to Terminal" : "Open Terminal"
    }

    private var terminalHelp: LocalizedStringKey {
        if session.isArchived { return "Unarchive this session before opening its Terminal." }
        if session.experience == .terminal {
            return "Attach the saved terminal Agent without starting a second session."
        }
        if availability.canStop, !canHandoffToTerminal {
            return "Wait until the native agent publishes a resumable session ID."
        }
        return availability.canStop
            ? "Stop the native session, then attach its terminal without replaying the prompt."
            : "Open this agent in Terminal."
    }

    private func sendPrompt() {
        let value = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !session.isArchived, session.experience == .native,
              availability.canSend || canQueueNative, !value.isEmpty else { return }
        prompt = ""
        if canQueueNative {
            onQueue(session.id, value, queuedInputKind)
        } else {
            onSend(session.id, value)
        }
        composerFocused = true
    }

    private var sendPromptHelp: LocalizedStringKey {
        if session.isArchived { return "Unarchive this session before sending a follow-up." }
        if canQueueNative {
            return queuedInputKind == .steer
                ? "Queue this Steer after the current tool batch."
                : "Queue this Follow-up when the agent would otherwise finish."
        }
        switch session.state {
        case .idle:
            return "Send prompt"
        case .starting:
            return "Wait for the agent to start before sending a follow-up."
        case .running:
            return "Wait for the current turn to finish before sending a follow-up."
        case .awaitingApproval:
            return "Resolve the pending approval before sending a follow-up."
        case .awaitingUserInput:
            return "Answer the pending request before sending a follow-up."
        case .cancelling:
            return "Wait for the agent to stop before continuing."
        case .completed, .cancelled, .failed, .interrupted:
            return "Resume this session before sending a follow-up."
        }
    }

    private func metadataBadge(_ value: String, symbol: String, monospaced: Bool = false) -> some View {
        Label {
            Text(value).font(monospaced ? .system(size: 9, design: .monospaced) : .system(size: 9))
                .lineLimit(1).truncationMode(.middle)
        } icon: { Image(systemName: symbol).font(.system(size: 9)) }
            .foregroundStyle(.secondary).padding(.horizontal, 6).frame(height: 21)
            .background(theme.raisedFill(for: colorScheme), in: Capsule())
            .frame(maxWidth: .infinity)
    }

    private func statusBadge(_ state: AgentSessionState) -> some View {
        let presentation = agentStatus(state)
        return SunShellStatusBadge(title: presentation.label, symbol: presentation.symbol,
                                   tint: toneColor(presentation.tone, accent: theme.accent(for: colorScheme)))
    }

    private func relativeDate(_ date: Date) -> String {
        date.formatted(.relative(presentation: .named))
    }

    private var versionAndDate: String {
        let version = driverVersion?.trimmingCharacters(in: .whitespacesAndNewlines)
        let versionLabel: String
        if let version, !version.isEmpty {
            let format = session.backend == .sunShellNative
                ? String(localized: "Native %@")
                : String(localized: "CLI %@")
            versionLabel = String.localizedStringWithFormat(format, version)
        } else {
            versionLabel = session.backend == .sunShellNative
                ? String(localized: "Native version unavailable")
                : String(localized: "CLI version unavailable")
        }
        return "\(versionLabel) · \(relativeDate(session.createdAt))"
    }

    private var usageSummary: String? {
        guard let usage = events.reversed().compactMap({ event -> AgentUsage? in
            guard case .usage(let value) = event.kind else { return nil }
            return value
        }).first else { return nil }
        let tokens = (usage.inputTokens ?? 0) + (usage.outputTokens ?? 0)
        if let cost = usage.costUSD {
            return "\(tokens) tok · $\(cost.formatted(.number.precision(.fractionLength(4))))"
        }
        return "\(tokens) tok"
    }

    private var contextSummary: String? {
        guard let usage = events.reversed().compactMap({ event -> AgentContextUsage? in
            guard case .contextUsage(let value) = event.kind else { return nil }
            return value
        }).first else {
            return nil
        }
        return String.localizedStringWithFormat(
            String(localized: "%lld%@ context"),
            Int((usage.fraction * 100).rounded()),
            "%"
        )
    }
}

struct AgentInspectorContent: View {
    @Environment(\.sunShellTheme) private var theme
    @Environment(\.colorScheme) private var colorScheme
    @State private var sessionToDelete: AgentSession?

    let scope: AgentInspectorScope
    let sessions: [AgentSession]
    let selectedSessionID: UUID?
    let selectedEvents: [AgentEvent]
    let hostName: (AgentSession) -> String
    let driverVersion: (AgentSession) -> String?
    let onSelect: (UUID) -> Void
    let onNew: () -> Void
    let onSettings: () -> Void
    let onSend: (UUID, String) -> Void
    let onQueue: (UUID, String, AgentQueuedInputKind) -> Void
    let onCancelQueued: (UUID, UUID) -> Void
    let onCompact: (UUID) -> Void
    let onReloadContext: (UUID) -> Void
    let onStop: (UUID) -> Void
    let onResume: (UUID) -> Void
    let onOpenTerminal: (UUID) -> Void
    let onViewDiff: (UUID) -> Void
    let onArchive: (UUID, Bool) -> Void
    let onDelete: (UUID) -> Void
    let onApproval: (UUID, AgentApprovalRequest, AgentApprovalDecision) -> Void

    var body: some View {
        VStack(spacing: 0) {
            inspectorToolbar
            Rectangle().fill(theme.separator(for: colorScheme)).frame(height: 0.5)
            if let session = selectedSession {
                AgentSessionDetailView(
                    session: session,
                    hostName: hostName(session),
                    driverVersion: driverVersion(session),
                    events: selectedEvents,
                    onSend: onSend,
                    onQueue: onQueue,
                    onCancelQueued: onCancelQueued,
                    onCompact: onCompact,
                    onReloadContext: onReloadContext,
                    onStop: onStop,
                    onResume: onResume,
                    onOpenTerminal: onOpenTerminal,
                    onViewDiff: onViewDiff,
                    onApproval: onApproval
                )
            } else {
                ContentUnavailableView {
                    Label(emptyTitle, systemImage: scope == .sidebarAI ? "sun.max.fill" : "cpu")
                } description: {
                    Text(emptyDescription)
                } actions: {
                    Button(newAgentTitle, action: onNew)
                    .buttonStyle(.borderedProminent)
                }
            }
        }
        .confirmationDialog("Delete this agent session?", isPresented: Binding(
            get: { sessionToDelete != nil }, set: { if !$0 { sessionToDelete = nil } }
        ), titleVisibility: .visible) {
            Button("Delete Session", role: .destructive) {
                if let id = sessionToDelete?.id { onDelete(id) }
                sessionToDelete = nil
            }
            Button("Cancel", role: .cancel) { sessionToDelete = nil }
        } message: {
            Text(deleteMessage)
        }
    }

    private var inspectorToolbar: some View {
        HStack(spacing: 8) {
            if sessions.isEmpty {
                Label(noSessionsTitle, systemImage: scope == .sidebarAI ? "sun.max.fill" : "cpu")
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            } else {
                Menu {
                    ForEach(sessions) { session in
                        Button {
                            onSelect(session.id)
                        } label: {
                            Label(sessionMenuTitle(session),
                                  systemImage: session.id == selectedSession?.id ? "checkmark" : backendSymbol(session.backend))
                        }
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: selectedSession.map { backendSymbol($0.backend) } ?? "cpu")
                        Text(selectedSession.map(sessionMenuTitle) ?? "Select agent")
                            .lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
                        Image(systemName: "chevron.up.chevron.down").font(.system(size: 8))
                    }
                    .font(.caption)
                    .padding(.horizontal, SunShellSpacing.regular)
                    .frame(height: LayoutMetrics.standardControlHeight)
                    .sunShellSurface(.field, radius: 6)
                }
                .menuStyle(.borderlessButton)
                .buttonStyle(SunShellInteractiveButtonStyle(role: .control))
                .frame(maxWidth: .infinity)
                .contextMenu {
                    if let selectedSession {
                        Button(selectedSession.isArchived ? "Unarchive Session" : "Archive Session",
                               systemImage: selectedSession.isArchived ? "tray.and.arrow.up" : "archivebox") {
                            onArchive(selectedSession.id, !selectedSession.isArchived)
                        }
                        Button("Delete Session", systemImage: "trash", role: .destructive) {
                            sessionToDelete = selectedSession
                        }
                    }
                }
            }
            Button(action: onNew) {
                Image(systemName: "plus")
                    .frame(width: LayoutMetrics.iconButtonSize,
                           height: LayoutMetrics.iconButtonSize)
            }
            .buttonStyle(SunShellInteractiveButtonStyle(role: .icon))
            .help(Text(newAgentTitle))
            Button(action: onSettings) {
                Image(systemName: "gearshape")
                    .frame(width: LayoutMetrics.iconButtonSize,
                           height: LayoutMetrics.iconButtonSize)
            }
            .buttonStyle(SunShellInteractiveButtonStyle(role: .icon))
            .help(Text(settingsTitle))
            if let selectedSession {
                Menu {
                    Button(selectedSession.isArchived ? "Unarchive Session" : "Archive Session",
                           systemImage: selectedSession.isArchived ? "tray.and.arrow.up" : "archivebox") {
                        onArchive(selectedSession.id, !selectedSession.isArchived)
                    }
                    Button("Delete Session", systemImage: "trash", role: .destructive) {
                        sessionToDelete = selectedSession
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .frame(width: LayoutMetrics.iconButtonSize,
                               height: LayoutMetrics.iconButtonSize)
                }
                .menuStyle(.borderlessButton)
                .buttonStyle(SunShellInteractiveButtonStyle(role: .icon))
                .help("Agent session actions")
            }
        }
        .padding(.horizontal, 10).frame(height: 38)
    }

    private var emptyTitle: LocalizedStringKey {
        scope == .sidebarAI ? "AI Agent" : "Remote Agents"
    }

    private var emptyDescription: LocalizedStringKey {
        scope == .sidebarAI
            ? "Let Sidebar AI inspect and change a project on this Mac or over SSH."
            : "Run Codex CLI or Claude Code over an SSH connection."
    }

    private var newAgentTitle: LocalizedStringKey {
        scope == .sidebarAI ? "New AI Agent" : "New Remote Agent"
    }

    private var noSessionsTitle: LocalizedStringKey {
        scope == .sidebarAI ? "No AI Agent sessions" : "No remote Agent sessions"
    }

    private var settingsTitle: LocalizedStringKey {
        scope == .sidebarAI ? "AI Providers" : "Agent API Profiles"
    }

    private var deleteMessage: LocalizedStringKey {
        scope == .sidebarAI
            ? "The saved AI Agent timeline and canonical session record will be removed."
            : "The saved event timeline will be removed. Durable Terminal agents must be stopped from their tab before deletion."
    }

    private var selectedSession: AgentSession? {
        if let selectedSessionID,
           let selected = sessions.first(where: { $0.id == selectedSessionID }) { return selected }
        return sessions.first
    }

    private func sessionMenuTitle(_ session: AgentSession) -> String {
        let archived = session.isArchived ? " · Archived" : ""
        return "\(backendLabel(session.backend)) · \(hostName(session))\(archived)"
    }
}

struct AgentDiffPresentation: Identifiable {
    let id = UUID()
    var title: String
    var repository: String
    var status: String
    var diff: String
}

struct AgentDiffSheet: View {
    @Environment(\.dismiss) private var dismiss
    let presentation: AgentDiffPresentation

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(presentation.title).font(.headline)
                    Text(presentation.repository).font(.caption.monospaced())
                        .foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                }
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
            .padding(12)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text("Git status").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    Text(presentation.status.isEmpty ? "Working tree clean" : presentation.status)
                        .font(.system(size: 11, design: .monospaced)).textSelection(.enabled)
                    Divider()
                    Text("Tracked diff").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    Text(presentation.diff.isEmpty ? "No tracked changes" : presentation.diff)
                        .font(.system(size: 11, design: .monospaced)).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(12)
            }
        }
        .frame(minWidth: 720, minHeight: 520)
    }
}

struct AgentInspector: View {
    @Environment(AppModel.self) private var model
    @State private var showsNewAgent = false
    @State private var showsSettings = false
    @State private var diffPresentation: AgentDiffPresentation?

    let scope: AgentInspectorScope

    init(scope: AgentInspectorScope = .remoteCLIs) {
        self.scope = scope
    }

    var body: some View {
        AgentInspectorContent(
            scope: scope,
            sessions: workspaceSessions,
            selectedSessionID: selectedSession?.id,
            selectedEvents: selectedSession.map { model.agents.events(for: $0.id) } ?? [],
            hostName: hostName,
            driverVersion: driverVersion,
            onSelect: { model.agents.selectedSessionID = $0 },
            onNew: {
                Task {
                    if scope == .remoteCLIs {
                        await model.agentAPIProfiles.load()
                    }
                    showsNewAgent = true
                }
            },
            onSettings: {
                Task {
                    if scope == .remoteCLIs {
                        await model.agentAPIProfiles.load()
                    }
                    showsSettings = true
                }
            },
            onSend: send,
            onQueue: queue,
            onCancelQueued: cancelQueuedInput,
            onCompact: compactContext,
            onReloadContext: reloadProjectContext,
            onStop: stop,
            onResume: resume,
            onOpenTerminal: openSelectedTerminal,
            onViewDiff: viewDiff,
            onArchive: archiveSession,
            onDelete: deleteSession,
            onApproval: respondToApproval
        )
        .sheet(isPresented: $showsNewAgent) {
            NewRemoteAgentWizard(scope: scope,
                                 hosts: model.availableNetworkHosts,
                                 initialHostID: model.activeSession.flatMap(model.hostForSession)?.id,
                                 onOpenLoginTerminal: { hostID in
                                     guard let host = model.host(hostID) else { return }
                                     model.openHostInNewTab(host)
                                 }) { draft in
                try await launch(draft)
            }
            .environment(model)
        }
        .sheet(isPresented: $showsSettings) {
            if scope == .sidebarAI {
                NavigationStack {
                    AISettingsView()
                        .navigationTitle("AI Providers")
                        .toolbar {
                            ToolbarItem(placement: .confirmationAction) {
                                Button("Done") { showsSettings = false }
                            }
                        }
                }
                .frame(width: 720, height: 600)
                .environment(model)
            } else {
                AgentAPIProfilesView()
                    .environment(model)
            }
        }
        .sheet(item: $diffPresentation) { presentation in
            AgentDiffSheet(presentation: presentation)
        }
        .task(id: model.selectedWorkspaceID) {
            if scope == .remoteCLIs {
                await model.agentAPIProfiles.load()
            }
            await model.agents.load()
            normalizeSelection()
        }
    }

    private var workspaceSessions: [AgentSession] {
        guard let workspaceID = model.selectedWorkspaceID else { return [] }
        return model.agents.sessions.filter {
            $0.workspaceID == workspaceID && scope.includes($0.backend)
        }.sorted {
            if $0.isArchived != $1.isArchived { return !$0.isArchived }
            return $0.updatedAt > $1.updatedAt
        }
    }

    private var selectedSession: AgentSession? {
        if let selectedID = model.agents.selectedSessionID,
           let session = workspaceSessions.first(where: { $0.id == selectedID }) { return session }
        return workspaceSessions.first
    }

    private func hostName(_ session: AgentSession) -> String {
        guard let hostID = session.hostID else { return String(localized: "This Mac") }
        return model.host(hostID)?.name ?? String(localized: "Missing host")
    }

    private func driverVersion(_ session: AgentSession) -> String? {
        guard let hostID = session.hostID else { return session.driverInfo?.version }
        return model.agents.capabilities[hostID]?.first { $0.backend == session.backend }?.version
            ?? session.driverInfo?.version
    }

    private func normalizeSelection() {
        guard model.agents.selectedSessionID != selectedSession?.id else { return }
        model.agents.selectedSessionID = selectedSession?.id
    }

    private func launch(_ draft: RemoteAgentWizardDraft) async throws {
        guard let workspaceID = model.selectedWorkspaceID else { return }
        let host = draft.hostID.flatMap(model.resolvedHost)
        if draft.backend != .sunShellNative, host == nil {
            throw TaskShellError.processFailed(String(localized: "Select an available SSH host."))
        }
        AgentNotifications.requestAuthorization()
        let jumpHosts = host.map(model.resolvedJumpHosts) ?? []
        let apiProfile = model.agentAPIProfiles.profile(id: draft.apiProfileID)
        let aiProvider = model.ai.profiles.first { $0.id == draft.apiProfileID }
        let configuration = draft.launchConfiguration(
            apiProfile: apiProfile,
            aiProviderProfile: aiProvider
        )
        if configuration.backend == .sunShellNative {
            let sessionID = try await model.agents.start(
                configuration: configuration,
                workspaceID: workspaceID,
                host: host,
                jumpHosts: jumpHosts,
                prompt: draft.normalizedPrompt
            )
            model.agents.selectedSessionID = sessionID
            return
        }
        guard let host else { return }
        let driverInfo = try await probe(configuration.backend, host: host, jumpHosts: jumpHosts)

        if draft.resolvedExperience == .terminal || !supportsNativeExperience(driverInfo) {
            if draft.resolvedExperience == .native {
                model.showNotice(
                    String(localized: "This CLI version does not expose a supported structured protocol. SunShell opened its Terminal TUI instead."),
                    level: .warning
                )
            }
            try await openAgentTUI(draft: draft, configuration: configuration,
                                   host: host, driverInfo: driverInfo)
            return
        }

        let sessionID = try await model.agents.start(
            configuration: configuration, workspaceID: workspaceID,
            host: host, jumpHosts: jumpHosts, prompt: draft.normalizedPrompt
        )
        model.agents.selectedSessionID = sessionID
    }

    private func probe(_ backend: AgentBackendKind, host: HostProfile,
                       jumpHosts: [HostProfile]) async throws -> AgentDriverInfo {
        let info = try await model.agents.probe(
            backend: backend, host: host, jumpHosts: jumpHosts
        )
        guard info.executableURL?.path.hasPrefix("/") == true else {
            throw TaskShellError.unsupported(String(localized: "The selected agent CLI was not found on this host."))
        }
        return info
    }

    private func supportsNativeExperience(_ info: AgentDriverInfo) -> Bool {
        switch info.backend {
        case .sunShellNative:
            true
        case .codexCLI:
            info.capabilities.contains(.appServer) || info.capabilities.contains(.execJSON)
        case .claudeCode:
            info.capabilities.contains(.streamJSON)
        case .custom:
            false
        }
    }

    private func openAgentTUI(draft: RemoteAgentWizardDraft,
                              configuration: AgentLaunchConfiguration,
                              host: HostProfile, driverInfo: AgentDriverInfo) async throws {
        guard let workspaceID = model.selectedWorkspaceID else { return }
        var session = AgentSession(workspaceID: workspaceID, hostID: host.id,
                                   experience: .terminal,
                                   driverInfo: driverInfo,
                                   configuration: configuration, state: .running)
        let persistence = try terminalPersistence(
            sessionID: session.id, driverInfo: driverInfo, hostName: host.name
        )
        guard let executablePath = driverInfo.executableURL?.path else {
            throw TaskShellError.unsupported(
                String(localized: "The selected agent CLI was not found on this host.")
            )
        }
        let command: RemoteAgentCommand
        switch configuration.backend {
        case .sunShellNative:
            return
        case .codexCLI:
            command = try CodexRemoteAgentDriver.terminalCommand(
                configuration: configuration, externalSessionID: nil,
                initialPrompt: nil, executablePath: executablePath
            )
        case .claudeCode:
            command = try ClaudeRemoteAgentDriver.terminalCommand(
                configuration: configuration, externalSessionID: nil,
                initialPrompt: nil, executablePath: executablePath
            )
        case .custom:
            return
        }
        let launch = RemoteAgentLaunch(
            agentSessionID: session.id,
            backend: configuration.backend, command: command,
            workingDirectory: configuration.workingDirectory,
            persistence: persistence.value, restoreBehavior: persistence.restoreBehavior
        )
        session.terminalLaunch = launch
        try await model.agents.registerTerminalSession(session)
        model.openAgentTerminal(session, launch: launch, initialPrompt: draft.normalizedPrompt)
    }

    private func send(_ sessionID: UUID, prompt: String) {
        guard workspaceSessions.first(where: { $0.id == sessionID })?.experience == .native else { return }
        Task {
            do { try await model.agents.send(.prompt(prompt), to: sessionID) }
            catch { model.showNotice(error.localizedDescription, level: .error) }
        }
    }

    private func queue(
        _ sessionID: UUID,
        prompt: String,
        kind: AgentQueuedInputKind
    ) {
        guard workspaceSessions.first(where: { $0.id == sessionID })?.backend
            == .sunShellNative else {
            return
        }
        Task {
            do {
                try await model.agents.send(
                    .enqueue(.init(kind: kind, prompt: prompt)),
                    to: sessionID
                )
            } catch {
                model.showNotice(error.localizedDescription, level: .error)
            }
        }
    }

    private func compactContext(_ sessionID: UUID) {
        Task {
            do {
                try await model.agents.send(.compactContext, to: sessionID)
            } catch {
                model.showNotice(error.localizedDescription, level: .error)
            }
        }
    }

    private func cancelQueuedInput(_ sessionID: UUID, inputID: UUID) {
        Task {
            do {
                try await model.agents.send(.cancelQueuedInput(inputID), to: sessionID)
            } catch {
                model.showNotice(error.localizedDescription, level: .error)
            }
        }
    }

    private func reloadProjectContext(_ sessionID: UUID) {
        Task {
            do {
                try await model.agents.send(.reloadProjectContext, to: sessionID)
            } catch {
                model.showNotice(error.localizedDescription, level: .error)
            }
        }
    }

    private func stop(_ sessionID: UUID) {
        guard workspaceSessions.first(where: { $0.id == sessionID })?.experience == .native else { return }
        Task { await model.agents.stop(sessionID) }
    }

    private func resume(_ sessionID: UUID) {
        guard let session = workspaceSessions.first(where: { $0.id == sessionID }),
              session.experience == .native,
              session.externalSessionID?.isEmpty == false else {
            model.showNotice(String(localized: "The agent host is no longer available."), level: .error)
            return
        }
        let host = session.hostID.flatMap(model.resolvedHost)
        if session.hostID != nil, host == nil {
            model.showNotice(String(localized: "The agent host is no longer available."), level: .error)
            return
        }
        Task {
            do {
                let jumpHosts = host.map(model.resolvedJumpHosts) ?? []
                try await model.agents.resume(session.id, host: host, jumpHosts: jumpHosts)
            } catch {
                model.showNotice(error.localizedDescription, level: .error)
            }
        }
    }

    private func openSelectedTerminal(_ sessionID: UUID) {
        Task {
            do {
                guard var session = model.agents.sessions.first(where: { $0.id == sessionID }) else { return }
                let launch = try await preparedTerminalLaunch(for: session)
                if AgentSessionActionAvailability.make(state: session.state).canStop {
                    if session.experience == .terminal {
                        var terminalSession = session
                        terminalSession.terminalLaunch = launch
                        terminalSession.state = .running
                        try await model.agents.registerTerminalSession(terminalSession)
                        model.openAgentTerminal(terminalSession, launch: launch)
                        return
                    }
                    guard session.externalSessionID?.isEmpty == false else {
                        model.showNotice(
                            String(localized: "This native agent is not resumable yet. Wait for its session ID before moving it to Terminal."),
                            level: .warning
                        )
                        return
                    }
                    await model.agents.stop(sessionID)
                    guard let stopped = model.agents.sessions.first(where: { $0.id == sessionID }) else { return }
                    session = stopped
                }
                session.experience = .terminal
                session.terminalLaunch = launch
                session.state = .running
                try await model.agents.registerTerminalSession(session)
                model.openAgentTerminal(session, launch: launch)
            }
            catch { model.showNotice(error.localizedDescription, level: .error) }
        }
    }

    private func viewDiff(_ sessionID: UUID) {
        guard let session = workspaceSessions.first(where: { $0.id == sessionID }) else { return }
        Task {
            do {
                let status: String
                let diff: String
                if let hostID = session.hostID {
                    guard let host = model.resolvedHost(hostID) else {
                        throw TaskShellError.processFailed(
                            String(localized: "The agent host is no longer available.")
                        )
                    }
                    let jumpHosts = model.resolvedJumpHosts(for: host)
                    diff = try await model.agents.gitDiff(
                        sessionID: sessionID,
                        host: host,
                        jumpHosts: jumpHosts
                    )
                    status = model.agents.gitStatuses[sessionID]?.output ?? ""
                } else {
                    let local = try await model.agents.localGitDiff(sessionID: sessionID)
                    status = local.status
                    diff = local.diff
                }
                diffPresentation = AgentDiffPresentation(
                    title: "\(backendLabel(session.backend)) Diff",
                    repository: session.configuration.workingDirectory,
                    status: status,
                    diff: diff
                )
            } catch {
                if session.backend == .sunShellNative {
                    model.showNotice(error.localizedDescription, level: .error)
                } else {
                    model.showNotice(error.localizedDescription, level: .error,
                                     actionTitle: String(localized: "Open Terminal")) {
                        openSelectedTerminal(sessionID)
                    }
                }
            }
        }
    }

    private func deleteSession(_ sessionID: UUID) {
        if let session = workspaceSessions.first(where: { $0.id == sessionID }),
           session.experience == .terminal,
           session.state != .cancelled,
           let launch = session.terminalLaunch,
           case .tmux = launch.persistence {
            model.showNotice(
                String(localized: "Stop the durable remote Agent from its Terminal tab before deleting its saved session."),
                level: .warning,
                actionTitle: String(localized: "Open Terminal")
            ) { openSelectedTerminal(sessionID) }
            return
        }
        Task { await model.agents.remove(sessionID) }
    }

    private func archiveSession(_ sessionID: UUID, archived: Bool) {
        guard let session = workspaceSessions.first(where: { $0.id == sessionID }) else { return }
        if archived, session.experience == .terminal,
           session.state != .cancelled,
           let launch = session.terminalLaunch,
           case .tmux = launch.persistence {
            model.showNotice(
                String(localized: "Stop the durable Terminal Agent before archiving its session."),
                level: .warning,
                actionTitle: String(localized: "Open Terminal")
            ) { openSelectedTerminal(sessionID) }
            return
        }
        Task {
            if archived, session.experience == .native,
               AgentSessionActionAvailability.make(state: session.state).canStop {
                await model.agents.stop(sessionID)
            }
            await model.agents.setArchived(archived, sessionID: sessionID)
        }
    }

    private func preparedTerminalLaunch(for session: AgentSession) async throws -> RemoteAgentLaunch {
        guard let hostID = session.hostID, let host = model.resolvedHost(hostID) else {
            throw TaskShellError.processFailed(String(localized: "The agent host is no longer available."))
        }
        let jumpHosts = model.resolvedJumpHosts(for: host)
        let driverInfo = try await probe(session.backend, host: host, jumpHosts: jumpHosts)
        guard var launch = model.agents.terminalLaunch(for: session.id) else {
            throw TaskShellError.unsupported(String(localized: "This agent session cannot be opened in a terminal."))
        }
        let persistence = try terminalPersistence(
            sessionID: session.id, driverInfo: driverInfo, hostName: host.name
        )
        guard let executablePath = driverInfo.executableURL?.path else {
            throw TaskShellError.unsupported(
                String(localized: "The selected agent CLI was not found on this host.")
            )
        }
        launch.command.executable = executablePath
        launch.agentSessionID = session.id
        launch.persistence = persistence.value
        launch.restoreBehavior = persistence.restoreBehavior
        return launch
    }

    private func terminalPersistence(
        sessionID: UUID, driverInfo: AgentDriverInfo, hostName: String
    ) throws -> (value: RemoteAgentPersistence, restoreBehavior: RemoteAgentRestoreBehavior) {
        if driverInfo.capabilities.contains(.tmux) {
            return (.tmux(TmuxSessionIdentity(id: sessionID)), .ask)
        }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(localized: "tmux is unavailable on \(hostName)")
        alert.informativeText = String(localized: "Without tmux, this Agent will terminate when the SSH connection closes and cannot be restored. Continue with a direct terminal session?")
        alert.addButton(withTitle: String(localized: "Continue Without tmux"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        guard alert.runModal() == .alertFirstButtonReturn else {
            throw TaskShellError.processFailed(String(localized: "Terminal Agent launch cancelled."))
        }
        return (.direct, .never)
    }

    private func respondToApproval(_ sessionID: UUID, request: AgentApprovalRequest,
                                   decision: AgentApprovalDecision) {
        Task {
            do {
                try await model.agents.respondApproval(sessionID: sessionID,
                                                       requestID: request.id, decision: decision)
            } catch {
                model.showNotice(error.localizedDescription, level: .error)
            }
        }
    }
}

struct AgentTimelineRow: View {
    @Environment(\.sunShellTheme) private var theme
    @Environment(\.colorScheme) private var colorScheme
    let item: AgentTimelineItem
    let isLast: Bool
    let activeApprovalID: UUID?
    let onApproval: (AgentApprovalRequest, AgentApprovalDecision) -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 9) {
            VStack(spacing: 0) {
                Image(systemName: item.symbol).font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(toneColor(item.tone, accent: theme.accent(for: colorScheme)))
                    .frame(width: 22, height: 22)
                    .background(toneColor(item.tone, accent: theme.accent(for: colorScheme)).opacity(0.11), in: Circle())
                if !isLast {
                    Rectangle().fill(theme.separator(for: colorScheme))
                        .frame(width: 1).frame(minHeight: 18)
                }
            }
            VStack(alignment: .leading, spacing: 5) {
                HStack(alignment: .firstTextBaseline) {
                    Text(item.title).font(.caption.weight(.semibold))
                    Spacer()
                    Text(item.timestamp, style: .time)
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(.tertiary)
                }
                payload
            }
            .padding(.bottom, isLast ? 2 : 11)
        }
    }

    @ViewBuilder private var payload: some View {
        switch item.payload {
        case .text(let value, let monospaced):
            Text(value)
                .font(monospaced ? .system(size: 10.5, design: .monospaced) : .system(size: 11.5))
                .foregroundStyle(monospaced ? .secondary : .primary)
                .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                .padding(monospaced ? 7 : 0)
                .background(monospaced ? theme.fieldFill(for: colorScheme) : .clear,
                            in: RoundedRectangle(cornerRadius: 5))
        case .markdown(let value):
            AgentMarkdownView(source: value)
        case .approval(let request):
            VStack(alignment: .leading, spacing: 7) {
                Text(request.detail).font(.caption).foregroundStyle(.secondary)
                if let command = request.command {
                    Text(command.redactedCommand).font(.system(size: 10.5, design: .monospaced))
                        .textSelection(.enabled).padding(7).frame(maxWidth: .infinity, alignment: .leading)
                        .background(theme.fieldFill(for: colorScheme), in: RoundedRectangle(cornerRadius: 5))
                }
                HStack {
                    Button("Deny", role: .destructive) { onApproval(request, .deny) }
                    Spacer()
                    Button("Allow once") { onApproval(request, .approveOnce) }
                    Button("Allow session") { onApproval(request, .approveForSession) }
                }
                .buttonStyle(.bordered).controlSize(.mini)
                .disabled(activeApprovalID != request.id)
            }
            .padding(8).background(Color.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))
        case .userInput(let request):
            Text(request.prompt).font(.caption).foregroundStyle(.secondary)
                .padding(8).frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))
        case .usage(let usage):
            Text(usageDescription(usage)).font(.caption).foregroundStyle(.secondary)
        case .none:
            EmptyView()
        }
    }

    private func usageDescription(_ usage: AgentUsage) -> String {
        var components: [String] = []
        if let input = usage.inputTokens { components.append("\(input) input") }
        if let output = usage.outputTokens { components.append("\(output) output") }
        if let cost = usage.costUSD { components.append(cost.formatted(.currency(code: "USD"))) }
        return components.isEmpty ? "Usage updated" : components.joined(separator: " · ")
    }
}

private func backendLabel(_ backend: AgentBackendKind) -> String {
    switch backend {
    case .sunShellNative: "SunShell Native"
    case .codexCLI: "Codex CLI"
    case .claudeCode: "Claude Code"
    case .custom: "Custom agent"
    }
}

private func backendSymbol(_ backend: AgentBackendKind) -> String {
    switch backend {
    case .sunShellNative: "sun.max.fill"
    case .codexCLI: "chevron.left.forwardslash.chevron.right"
    case .claudeCode: "sparkles"
    case .custom: "cpu"
    }
}

private func sandboxLabel(_ policy: AgentSandboxPolicy) -> String {
    switch policy {
    case .readOnly: "Read-only"
    case .workspaceWrite: "Workspace write"
    case .dangerFullAccess: "Full access"
    }
}

private func approvalLabel(_ policy: AgentApprovalPolicy) -> String {
    switch policy {
    case .untrusted: "Untrusted only"
    case .onRequest: "Ask as needed"
    case .never: "Never ask"
    }
}

private func experienceLabel(_ experience: AgentExperience) -> String {
    switch experience {
    case .native: "Native Inspector"
    case .terminal: "Terminal TUI"
    }
}

private func agentStatus(_ state: AgentSessionState) -> (label: String, symbol: String, tone: AgentTimelineTone) {
    switch state {
    case .idle: ("Idle", "circle", .neutral)
    case .starting: ("Starting", "arrow.triangle.2.circlepath", .warning)
    case .running: ("Running", "play.circle.fill", .success)
    case .awaitingApproval: ("Approval", "hand.raised.fill", .warning)
    case .awaitingUserInput: ("Input", "questionmark.bubble.fill", .warning)
    case .cancelling: ("Stopping", "stop.circle", .warning)
    case .completed: ("Completed", "checkmark.circle.fill", .success)
    case .cancelled: ("Cancelled", "stop.circle.fill", .neutral)
    case .failed: ("Failed", "xmark.octagon.fill", .danger)
    case .interrupted: ("Interrupted", "pause.circle.fill", .warning)
    }
}

private func toneColor(_ tone: AgentTimelineTone, accent: Color) -> Color {
    switch tone {
    case .neutral: .secondary
    case .accent: accent
    case .success: .green
    case .warning: .orange
    case .danger: .red
    }
}

extension AppModel {
    /// Creates a normal SSH tab whose launch intent is the manager-provided
    /// agent attach command. Keeping this mutation in AppModel's module avoids
    /// duplicating terminal runtime behavior inside the inspector view.
    func openAgentTerminal(_ session: AgentSession, launch: RemoteAgentLaunch,
                           initialPrompt: String? = nil) {
        guard launch.command.executable.hasPrefix("/") else {
            showNotice(String(localized: "The remote agent executable has not been verified."), level: .error)
            return
        }
        guard let hostID = session.hostID,
              let host = resolvedHost(hostID),
              var workspace = selectedWorkspace else {
            showNotice(String(localized: "The agent host is no longer available."), level: .error)
            return
        }
        let title = "\(backendLabel(session.backend)) · \(host.name)"
        let terminal = TerminalSession(
            kind: .ssh(hostID: hostID),
            title: title,
            directoryIntent: session.configuration.workingDirectory,
            colorMark: "violet",
            launchIntent: .remoteAgent(launch)
        )
        let tab = WorkspaceTab(title: title, paneTree: .terminal(terminal), activePaneID: terminal.id)
        workspace.tabs.append(tab)
        workspace.activeTabID = tab.id
        workspace.updatedAt = .now
        selectedWorkspace = workspace
        if let agentSessionID = launch.agentSessionID {
            Task { await agents.markTerminalSession(agentSessionID, state: .running) }
        }
        if let initialPrompt { queueRemoteAgentInitialPrompt(initialPrompt, for: terminal.id) }
        DispatchQueue.main.async { self.runtimes.focus(terminal.id) }
    }
}

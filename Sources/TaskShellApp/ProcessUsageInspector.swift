import Foundation
import SwiftUI
import TaskShellCore

struct ProcessUsageEntry: Identifiable, Equatable, Sendable {
    var processID: Int32
    var cpuPercent: Double
    var memoryPercent: Double
    var state: String
    var command: String

    var id: String { "\(processID)-\(command)" }
    var displayName: String {
        guard command.contains("/") else { return command }
        return URL(fileURLWithPath: command).lastPathComponent
    }
}

struct ProcessUsageSnapshot: Equatable, Sendable {
    var processes: [ProcessUsageEntry]
    var capturedAt: Date

    var totalCPUPercent: Double { processes.reduce(0) { $0 + $1.cpuPercent } }
    var totalMemoryPercent: Double { processes.reduce(0) { $0 + $1.memoryPercent } }
}

enum ProcessUsageParser {
    static func parse(_ output: String, capturedAt: Date = .now) -> ProcessUsageSnapshot {
        let processes = output.split(whereSeparator: \.isNewline).compactMap { line -> ProcessUsageEntry? in
            let fields = line.split(maxSplits: 4, whereSeparator: \.isWhitespace)
            guard fields.count == 5,
                  let processID = Int32(fields[0]),
                  let cpuPercent = Double(fields[1]),
                  let memoryPercent = Double(fields[2]) else { return nil }
            return ProcessUsageEntry(
                processID: processID,
                cpuPercent: max(0, cpuPercent),
                memoryPercent: max(0, memoryPercent),
                state: String(fields[3]),
                command: String(fields[4])
            )
        }
        .sorted {
            if $0.cpuPercent != $1.cpuPercent { return $0.cpuPercent > $1.cpuPercent }
            if $0.memoryPercent != $1.memoryPercent { return $0.memoryPercent > $1.memoryPercent }
            return $0.processID < $1.processID
        }
        return ProcessUsageSnapshot(processes: processes, capturedAt: capturedAt)
    }
}

enum ProcessUsageMonitor {
    private static let marker = "__SUNSHELL_PROCESS_SAMPLE_7E4A3D__"
    private static let script = """
    while :; do
      (LC_ALL=C ps -eo pid=,pcpu=,pmem=,stat=,comm= --sort=-pcpu 2>/dev/null || \
       LC_ALL=C ps -axo pid=,pcpu=,pmem=,state=,comm= 2>/dev/null)
      printf '%s\\n' '__SUNSHELL_PROCESS_SAMPLE_7E4A3D__'
      sleep 2
    done
    """

    static func localSpecification() -> RemoteProcessSpecification {
        RemoteProcessSpecification(
            executableURL: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", script],
            environment: safeLocalEnvironment()
        )
    }

    static func remoteCommand() -> RemoteAgentCommand {
        RemoteAgentCommand(executable: "/bin/sh", arguments: ["-c", script])
    }

    static func snapshots(
        specification: RemoteProcessSpecification
    ) -> AsyncThrowingStream<ProcessUsageSnapshot, Error> {
        AsyncThrowingStream(bufferingPolicy: .bufferingNewest(2)) { continuation in
            let task = Task {
                let supervisor = RemoteAgentProcessSupervisor(
                    outputFormat: .lines,
                    maximumLineBytes: 64 * 1_024
                )
                do {
                    try await withTaskCancellationHandler {
                        try await supervisor.start(specification)
                        var lines: [String] = []
                        var errors: [String] = []
                        var terminationStatus: Int32?
                        for try await event in supervisor.events {
                            try Task.checkCancellation()
                            switch event {
                            case .stdoutLine(let line) where line == marker:
                                continuation.yield(ProcessUsageParser.parse(lines.joined(separator: "\n")))
                                lines.removeAll(keepingCapacity: true)
                            case .stdoutLine(let line):
                                lines.append(line)
                            case .stderrLine(let line):
                                errors.append(line)
                                if errors.count > 8 { errors.removeFirst() }
                            case .terminated(let status, _):
                                terminationStatus = status
                            case .json:
                                break
                            }
                        }
                        if !Task.isCancelled, terminationStatus != 0 {
                            let detail = errors.joined(separator: "\n")
                            throw TaskShellError.processFailed(
                                detail.isEmpty
                                    ? String(localized: "The process monitor stopped unexpectedly.")
                                    : detail
                            )
                        }
                    } onCancel: {
                        Task { await supervisor.stop(gracePeriod: .zero) }
                    }
                    continuation.finish()
                } catch is CancellationError {
                    await supervisor.stop(gracePeriod: .zero)
                    continuation.finish()
                } catch {
                    await supervisor.stop(gracePeriod: .zero)
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private static func safeLocalEnvironment() -> [String: String] {
        let allowed = Set(["HOME", "LANG", "LC_ALL", "PATH", "TMPDIR"])
        var environment = ProcessInfo.processInfo.environment.filter { allowed.contains($0.key) }
        environment["PATH"] = environment["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"
        return environment
    }
}

extension AppModel {
    func processUsageSnapshots(
        for session: TerminalSession
    ) throws -> AsyncThrowingStream<ProcessUsageSnapshot, Error> {
        let specification: RemoteProcessSpecification
        switch session.kind {
        case .local:
            specification = ProcessUsageMonitor.localSpecification()
        case .ssh:
            guard let host = hostForSession(session) else {
                throw TaskShellError.processFailed(
                    String(localized: "The process monitor connection is no longer available.")
                )
            }
            specification = try OpenSSHRemoteProcessSpecificationBuilder(
                host: host,
                jumpHosts: jumpHostsForSession(session),
                credentialProvider: credentialPrompts,
                hostKeyApprovalHandler: hostKeyPrompts
            ).make(command: ProcessUsageMonitor.remoteCommand(), workingDirectory: nil)
        }
        return ProcessUsageMonitor.snapshots(specification: specification)
    }
}

struct ProcessUsageInspector: View {
    @Environment(\.sunShellTheme) private var theme
    @Environment(AppModel.self) private var model
    @Environment(\.colorScheme) private var colorScheme
    @State private var snapshot: ProcessUsageSnapshot?
    @State private var errorMessage: String?
    @State private var searchText = ""
    @State private var refreshGeneration = 0
    @State private var isStarting = true

    var body: some View {
        Group {
            if let session = model.activeSession {
                content(session: session)
                    .task(id: "\(session.id.uuidString)-\(refreshGeneration)") {
                        await monitor(session)
                    }
            } else {
                InspectorEmptyState(
                    title: "No terminal selected",
                    systemImage: "chart.bar.xaxis",
                    description: "Select a terminal to monitor its processes."
                )
            }
        }
    }

    private func content(session: TerminalSession) -> some View {
        VStack(spacing: 0) {
            header(session: session)
            Rectangle().fill(theme.separator(for: colorScheme)).frame(height: 0.5)
            if let snapshot {
                summary(snapshot)
                processList(snapshot)
            } else if let errorMessage {
                InspectorEmptyState(
                    title: "Could not load processes",
                    systemImage: "exclamationmark.triangle",
                    description: LocalizedStringKey(errorMessage),
                    actionTitle: "Retry",
                    action: restart
                )
            } else {
                ProgressView("Loading processes…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private func header(session: TerminalSession) -> some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                Label("Live processes", systemImage: session.kind == .local ? "desktopcomputer" : "network")
                    .font(.headline)
                Spacer()
                HStack(spacing: 4) {
                    Circle().fill(statusTint).frame(width: 6, height: 6)
                    Text(statusLabel)
                }
                .font(.caption2).foregroundStyle(.secondary)
                SunShellIconButton(symbol: "arrow.clockwise", help: "Refresh") { restart() }
                    .disabled(isStarting)
            }
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Filter processes", text: $searchText).textFieldStyle(.plain)
                if !searchText.isEmpty {
                    Button { searchText = "" } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                    }
                    .buttonStyle(SunShellInteractiveButtonStyle(role: .icon))
                }
            }
            .padding(.horizontal, 9).frame(height: 30)
            .background(Color.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 6))
        }
        .padding(12)
    }

    private func summary(_ snapshot: ProcessUsageSnapshot) -> some View {
        HStack(spacing: 8) {
            metricCard("CPU", value: percent(snapshot.totalCPUPercent), tint: .cyan)
            metricCard("Memory", value: percent(snapshot.totalMemoryPercent), tint: .purple)
            metricCard("Processes", value: "\(snapshot.processes.count)", tint: .green)
        }
        .padding(.horizontal, 12).padding(.bottom, 10)
    }

    private func metricCard(_ title: LocalizedStringKey, value: String, tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.caption2).foregroundStyle(.secondary)
            Text(value).font(.system(size: 13, weight: .semibold, design: .monospaced))
                .foregroundStyle(tint)
        }
        .padding(8).frame(maxWidth: .infinity, alignment: .leading)
        .sunShellSurface(.raised, radius: 7)
    }

    private func processList(_ snapshot: ProcessUsageSnapshot) -> some View {
        let processes = filtered(snapshot.processes)
        return ScrollView {
            LazyVStack(spacing: 1) {
                ForEach(processes.prefix(150)) { process in
                    processRow(process)
                }
            }
            .padding(.horizontal, 8).padding(.bottom, 10)
        }
        .overlay {
            if processes.isEmpty {
                ContentUnavailableView("No matching processes", systemImage: "magnifyingglass")
            }
        }
    }

    private func processRow(_ process: ProcessUsageEntry) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(process.displayName).font(.system(size: 11, weight: .medium)).lineLimit(1)
                    Text("PID \(process.processID) · \(process.state)")
                        .font(.system(size: 9.5, design: .monospaced)).foregroundStyle(.secondary)
                }
                Spacer(minLength: 6)
                VStack(alignment: .trailing, spacing: 2) {
                    Text("CPU \(percent(process.cpuPercent))")
                    Text("MEM \(percent(process.memoryPercent))").foregroundStyle(.secondary)
                }
                .font(.system(size: 9.5, weight: .medium, design: .monospaced))
            }
            ProgressView(value: min(process.cpuPercent, 100), total: 100)
                .progressViewStyle(.linear).tint(.cyan).controlSize(.mini)
        }
        .padding(.horizontal, 8).padding(.vertical, 7)
        .background(Color.primary.opacity(0.025), in: RoundedRectangle(cornerRadius: 6))
        .help(process.command)
    }

    private func filtered(_ processes: [ProcessUsageEntry]) -> [ProcessUsageEntry] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return processes }
        return processes.filter {
            $0.command.localizedCaseInsensitiveContains(query)
                || String($0.processID).contains(query)
        }
    }

    private func percent(_ value: Double) -> String { String(format: "%.1f%%", value) }

    private func restart() {
        isStarting = true
        errorMessage = nil
        refreshGeneration &+= 1
    }

    @MainActor private func monitor(_ session: TerminalSession) async {
        snapshot = nil
        isStarting = true
        errorMessage = nil
        do {
            let updates = try model.processUsageSnapshots(for: session)
            for try await update in updates {
                guard !Task.isCancelled else { return }
                snapshot = update
                isStarting = false
                errorMessage = nil
            }
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled else { return }
            errorMessage = error.localizedDescription
            isStarting = false
        }
    }

    private var statusTint: Color {
        if isStarting { return .secondary }
        return errorMessage == nil ? .green : .orange
    }

    private var statusLabel: LocalizedStringKey {
        if isStarting { return "Starting…" }
        return errorMessage == nil ? "Live · 2s" : "Paused"
    }
}

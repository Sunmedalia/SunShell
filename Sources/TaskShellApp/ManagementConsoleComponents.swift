import AppKit
import SwiftUI
import TaskShellCore
import UniformTypeIdentifiers

struct ConsolePageHeader<Actions: View>: View {
    let title: LocalizedStringKey
    let subtitle: LocalizedStringKey
    @ViewBuilder let actions: () -> Actions

    var body: some View {
        HStack(alignment: .center, spacing: SunShellSpacing.large) {
            VStack(alignment: .leading, spacing: SunShellSpacing.xSmall) {
                Text(title)
                    .font(.system(size: 20, weight: .semibold))
                Text(subtitle)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer()
            actions()
        }
        .frame(minHeight: LayoutMetrics.pageHeaderHeight)
    }
}

struct ConsoleSearchField: View {
    @Environment(\.sunShellTheme) private var theme
    @Environment(\.colorScheme) private var colorScheme
    let placeholder: LocalizedStringKey
    @Binding var text: String
    let isFocused: FocusState<ConsoleSection?>.Binding
    let focusValue: ConsoleSection

    var body: some View {
        HStack(spacing: SunShellSpacing.regular) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
            TextField(placeholder, text: $text)
                .textFieldStyle(.plain)
                .focused(isFocused, equals: focusValue)
            if !text.isEmpty {
                Button {
                    text = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                }
                .buttonStyle(.plain)
                .foregroundStyle(.tertiary)
                .accessibilityLabel("Clear search")
            }
        }
        .padding(.horizontal, SunShellSpacing.medium)
        .frame(height: LayoutMetrics.standardControlHeight)
        .sunShellSurface(.field, radius: LayoutMetrics.cornerRadius)
    }
}

struct ConsoleSectionBox<Content: View>: View {
    let title: LocalizedStringKey
    let symbol: String
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: SunShellSpacing.regular) {
            Label(title, systemImage: symbol)
                .font(.system(size: 13, weight: .semibold))
            content()
                .sunShellSurface(.panel, radius: LayoutMetrics.cardCornerRadius)
        }
    }
}

struct ConsoleBulkBar<Actions: View>: View {
    @Environment(\.sunShellTheme) private var theme
    @Environment(\.colorScheme) private var colorScheme
    let count: Int
    let resourceName: LocalizedStringKey
    @ViewBuilder let actions: () -> Actions

    var body: some View {
        HStack(spacing: SunShellSpacing.medium) {
            Label("\(count) selected", systemImage: "checkmark.circle.fill")
                .font(.callout.weight(.medium))
                .foregroundStyle(theme.accent(for: colorScheme))
            Text(resourceName)
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
            actions()
                .controlSize(.small)
        }
        .padding(.horizontal, SunShellSpacing.large)
        .frame(height: LayoutMetrics.filterBarHeight)
        .background(theme.selectionFill(for: colorScheme))
        .overlay(alignment: .bottom) { Divider() }
    }
}

struct ConsoleEmptyRow: View {
    let text: LocalizedStringKey

    var body: some View {
        Text(text)
            .font(.system(size: 12))
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, minHeight: 80)
    }
}

struct ConsoleAttentionItem: Identifiable {
    let id: String
    let title: String
    let detail: String
    let symbol: String
    let action: () -> Void
}

struct ConsoleAttentionRow: View {
    let item: ConsoleAttentionItem

    var body: some View {
        HStack(spacing: SunShellSpacing.medium) {
            Image(systemName: item.symbol)
                .foregroundStyle(.orange)
                .frame(width: 22)
            VStack(alignment: .leading, spacing: 2) {
                Text(item.title)
                    .font(.subheadline.weight(.medium))
                Text(item.detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            Spacer()
            Image(systemName: "chevron.right")
                .font(.caption)
                .foregroundStyle(.tertiary)
        }
        .padding(.horizontal, SunShellSpacing.medium)
        .frame(minHeight: 52)
        .contentShape(Rectangle())
    }
}

struct WorkspaceActivityRow: View {
    let workspace: Workspace
    let activity: WorkspaceActivitySummary

    var body: some View {
        HStack(spacing: 10) {
            Circle()
                .fill(activity.needsAttention ? Color.orange : Color.green)
                .frame(width: 7, height: 7)
            VStack(alignment: .leading, spacing: 2) {
                Text(workspace.name)
                    .font(.subheadline.weight(.medium))
                    .lineLimit(1)
                Text(activity.summaryText)
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Label("Open", systemImage: "arrow.right.circle")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 4)
        .frame(height: 38)
        .contentShape(Rectangle())
    }
}

struct ConnectionResourceRow: View {
    @Environment(\.sunShellTheme) private var theme
    @Environment(AppModel.self) private var model
    @Environment(\.colorScheme) private var colorScheme
    let host: HostProfile
    var compact = false
    @State private var keyInspection: SSHPrivateKeyInspection?

    var body: some View {
        HStack(spacing: 11) {
            Image(systemName: host.isFavorite ? "star.fill" : leadingSymbol)
                .foregroundStyle(host.isFavorite ? Color.yellow : leadingColor)
                .frame(width: 20)

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 7) {
                    Text(host.name)
                        .font(.subheadline.weight(.medium))
                        .lineLimit(1)
                    if let group = model.connectionGroupName(for: host), !compact {
                        Text(group)
                            .font(.system(size: 10.5))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(theme.raisedFill(for: colorScheme), in: Capsule())
                    }
                }
                HStack(spacing: 7) {
                    Text(host.endpointDescription)
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    if !compact {
                        Text(host.authentication.consoleLabel)
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(.secondary)
                        ForEach(host.tags.prefix(2), id: \.self) { tag in
                            Text(tag)
                                .font(.system(size: 10.5))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                }
            }
            Spacer()
        }
        .padding(.horizontal, compact ? 8 : 10)
        .frame(minHeight: compact ? 48 : 58)
        .contentShape(Rectangle())
        .task(id: managedKey?.updatedAt) {
            guard let managedKey else {
                keyInspection = nil
                return
            }
            keyInspection = await model.privateKeyInspections.inspection(for: managedKey)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(host.name), \(host.endpointDescription)")
    }

    private var managedKey: SSHPrivateKeyReference? {
        model.privateKey(for: host)
    }

    private var leadingSymbol: String {
        if let keyInspection, !keyInspection.health.isUsable {
            return "exclamationmark.triangle.fill"
        }
        return "network"
    }

    private var leadingColor: Color {
        if let keyInspection, !keyInspection.health.isUsable { return .orange }
        return .secondary
    }
}

struct WorkspaceResourceRow: View {
    let workspace: Workspace
    let activity: WorkspaceActivitySummary
    var compact = false

    var body: some View {
        HStack(spacing: 11) {
            ZStack(alignment: .bottomTrailing) {
                Image(systemName: workspace.isTemplate ? "square.on.square" : "rectangle.3.group")
                    .font(.title3)
                    .foregroundStyle(.secondary)
                if activity.isActive {
                    Circle()
                        .fill(activity.needsAttention ? Color.orange : Color.green)
                        .frame(width: 7, height: 7)
                        .overlay(Circle().stroke(Color(nsColor: .windowBackgroundColor), lineWidth: 1))
                }
            }
            .frame(width: 24)

            VStack(alignment: .leading, spacing: 4) {
                Text(workspace.name)
                    .font(.subheadline.weight(.medium))
                    .lineLimit(1)
                HStack(spacing: 5) {
                    Text("\(workspace.tabs.count) tabs")
                    Text("·")
                    Text("\(workspace.allTerminalIDs.count) panes")
                    Text("·")
                    Text("\(sshCount) SSH")
                    if activity.runningForwardCount > 0 {
                        Text("·")
                        Text("\(activity.runningForwardCount) forwards")
                    }
                    if activity.recordingCount > 0 {
                        Text("·")
                        Label("\(activity.recordingCount)", systemImage: "record.circle.fill")
                            .foregroundStyle(.red)
                    }
                    if !compact {
                        Text("·")
                        // Static text: `style: .relative` installs a live
                        // per-row timer that invalidates each row continuously.
                        Text(Self.relativeFormatter.localizedString(
                            for: workspace.updatedAt, relativeTo: .now
                        ))
                    }
                }
                .font(.caption2)
                .foregroundStyle(.secondary)
            }
            Spacer()
        }
        .padding(.horizontal, compact ? 8 : 10)
        .frame(minHeight: compact ? 48 : 60)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }

    private var sshCount: Int {
        workspace.tabs.flatMap(\.paneTree.terminalSessions).count {
            if case .ssh = $0.kind { return true }
            return false
        }
    }

    private static let relativeFormatter: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .short
        return formatter
    }()
}

struct SSHPrivateKeyResourceRow: View {
    @Environment(AppModel.self) private var model
    let key: SSHPrivateKeyReference
    let inspection: SSHPrivateKeyInspection?

    var body: some View {
        HStack(spacing: 11) {
            Image(systemName: statusSymbol)
                .font(.title3)
                .foregroundStyle(statusColor)
                .frame(width: 24)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text(key.name)
                        .font(.subheadline.weight(.medium))
                        .lineLimit(1)
                    Text(inspection?.algorithm ?? key.algorithm ?? "UNKNOWN")
                        .font(.caption2.weight(.bold).monospaced())
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text("\(model.privateKeyReferenceCount(key.id)) refs")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Text(key.filePath)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Text(inspection?.fingerprint ?? key.fingerprint ?? statusText)
                    .font(.caption2.monospaced())
                    .foregroundStyle(inspection?.health.isUsable == false ? Color.orange : Color.secondary)
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 10)
        .frame(minHeight: 68)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }

    private var statusSymbol: String {
        guard let inspection else { return "clock" }
        return inspection.health.isUsable
            ? "key.horizontal.fill" : "exclamationmark.triangle.fill"
    }

    private var statusColor: Color {
        guard let inspection else { return .secondary }
        return inspection.health.isUsable ? .green : .orange
    }

    private var statusText: String {
        inspection?.health.consoleDescription ?? String(localized: "Checking…")
    }
}

struct ConsoleDetailPlaceholder: View {
    let symbol: String
    let title: LocalizedStringKey
    let message: LocalizedStringKey

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: symbol)
                .font(.system(size: 34, weight: .light))
                .foregroundStyle(.tertiary)
            Text(title)
                .font(.headline)
            Text(message)
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(28)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.22))
    }
}

struct MultiSelectionDetail: View {
    let title: LocalizedStringKey
    let message: LocalizedStringKey
    let symbol: String

    var body: some View {
        ConsoleDetailPlaceholder(symbol: symbol, title: title, message: message)
    }
}

struct ConsoleDetailHeader<Actions: View>: View {
    let symbol: String
    let title: String
    let subtitle: String
    @ViewBuilder let actions: () -> Actions

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: symbol)
                    .font(.title2)
                    .foregroundStyle(.secondary)
                    .frame(width: 28)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.title3.weight(.semibold))
                        .lineLimit(2)
                    Text(subtitle)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .lineLimit(2)
                }
                Spacer()
            }
            HStack(spacing: 8) {
                actions()
            }
        }
    }
}

struct ConsoleDetailSection<Content: View>: View {
    let title: LocalizedStringKey
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .textCase(.uppercase)
            content()
        }
    }
}

struct ConsoleDetailField: View {
    let label: LocalizedStringKey
    let value: String
    var monospaced = false
    var tint: Color = .primary

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(width: 84, alignment: .leading)
            Text(value)
                .font(monospaced ? .caption.monospaced() : .caption)
                .foregroundStyle(tint)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

struct ConnectionDetailView: View {
    @Environment(AppModel.self) private var model
    let host: HostProfile
    let onConnect: () -> Void
    let onEdit: () -> Void
    let onDuplicate: () -> Void
    let onDelete: () -> Void
    @State private var keyInspection: SSHPrivateKeyInspection?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                ConsoleDetailHeader(
                    symbol: host.isFavorite ? "star.fill" : "network",
                    title: host.name,
                    subtitle: host.endpointDescription
                ) {
                    Button("Connect", action: onConnect)
                        .buttonStyle(.borderedProminent)
                    Button("Edit", action: onEdit)
                        .buttonStyle(.bordered)
                }

                Divider()

                ConsoleDetailSection(title: "Connection") {
                    ConsoleDetailField(
                        label: "Address",
                        value: host.endpointDescription,
                        monospaced: true
                    )
                    ConsoleDetailField(label: "Engine", value: host.engine.consoleLabel)
                    ConsoleDetailField(
                        label: "Source",
                        value: host.sourceDescription,
                        monospaced: true
                    )
                    ConsoleDetailField(
                        label: "Group",
                        value: model.connectionGroupName(for: host)
                            ?? String(localized: "Ungrouped")
                    )
                    ConsoleDetailField(
                        label: "Tags",
                        value: host.tags.isEmpty
                            ? String(localized: "None") : host.tags.joined(separator: ", ")
                    )
                }

                ConsoleDetailSection(title: "Authentication") {
                    ConsoleDetailField(
                        label: "Method",
                        value: host.authentication.consoleLabel
                    )
                    if let key = model.privateKey(for: host) {
                        ConsoleDetailField(label: "SSH key", value: key.name)
                        ConsoleDetailField(
                            label: "Key status",
                            value: keyInspection?.health.consoleDescription
                                ?? String(localized: "Checking…"),
                            tint: keyInspection?.health.isUsable == false ? .orange : .secondary
                        )
                    }
                    ConsoleDetailField(
                        label: "Credential",
                        value: credentialDescription
                    )
                }

                if !host.jumpHostIDs.isEmpty || host.proxy.isEnabled {
                    ConsoleDetailSection(title: "Routing") {
                        if !host.jumpHostIDs.isEmpty {
                            ConsoleDetailField(label: "ProxyJump", value: jumpHostDescription)
                        }
                        if host.proxy.isEnabled {
                            ConsoleDetailField(
                                label: "Proxy",
                                value: "\(host.proxy.kind.rawValue.uppercased()) \(host.proxy.host):\(host.proxy.port)",
                                monospaced: true
                            )
                        }
                    }
                }

                connectionTestSection

                Divider()
                Menu("Move to group") {
                    Button("Ungrouped") { model.moveHost(host.id, to: nil) }
                    ForEach(model.connectionGroups) { group in
                        Button(group.name) { model.moveHost(host.id, to: group.id) }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Button("Duplicate", action: onDuplicate)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button(host.isFavorite ? "Remove from Favorites" : "Add to Favorites") {
                    model.toggleHostFavorite(host.id)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Button("Delete connection", role: .destructive, action: onDelete)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(18)
        }
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.22))
        .task(id: managedKey?.updatedAt) {
            guard let managedKey else {
                keyInspection = nil
                return
            }
            keyInspection = await model.privateKeyInspections.inspection(for: managedKey)
        }
    }

    @ViewBuilder private var connectionTestSection: some View {
        ConsoleDetailSection(title: "Connection test") {
            switch model.connectionTestStates[host.id] {
            case .testing:
                HStack {
                    ProgressView()
                        .controlSize(.small)
                    Text("Testing connection…")
                        .font(.caption)
                    Spacer()
                    Button("Cancel") { model.testConnection(host) }
                        .controlSize(.small)
                }
            case .completed(let report):
                VStack(alignment: .leading, spacing: 7) {
                    Label(
                        report.summary,
                        systemImage: report.succeeded
                            ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"
                    )
                    .font(.caption.weight(.medium))
                    .foregroundStyle(report.succeeded ? Color.green : Color.orange)
                    ConsoleDetailField(label: "Route", value: report.route)
                    ConsoleDetailField(
                        label: "Duration",
                        value: report.duration.formatted(
                            .number.precision(.fractionLength(2))
                        ) + "s",
                        monospaced: true
                    )
                    if !report.detail.isEmpty {
                        Text(report.detail)
                            .font(.caption2.monospaced())
                            .textSelection(.enabled)
                            .lineLimit(5)
                            .padding(8)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(
                                Color(nsColor: .textBackgroundColor),
                                in: RoundedRectangle(cornerRadius: 6)
                            )
                    }
                    Button("Run again") { model.testConnection(host) }
                        .controlSize(.small)
                }
            case nil:
                VStack(alignment: .leading, spacing: 7) {
                    Text("Tests are started only when requested.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Button("Test connection") { model.testConnection(host) }
                        .controlSize(.small)
                }
            }
        }
    }

    private var managedKey: SSHPrivateKeyReference? {
        model.privateKey(for: host)
    }

    private var credentialDescription: String {
        if host.authentication.kind == .privateKey {
            guard let managedKey else { return String(localized: "Managed key missing") }
            return managedKey.secretID == nil
                ? String(localized: "Prompt when required")
                : managedKey.secretStorage.consoleLabel
        }
        guard host.authentication.secretID != nil else {
            return String(localized: "Prompt when required")
        }
        return host.authentication.secretStorage.consoleLabel
    }

    private var jumpHostDescription: String {
        host.jumpHostIDs.compactMap { id in
            model.archive.hosts.first(where: { $0.id == id })?.name
        }.joined(separator: " → ")
    }
}

struct ConsoleSlideInspector<Content: View>: View {
    @Environment(\.sunShellTheme) private var theme
    @Environment(\.colorScheme) private var colorScheme
    let onClose: () -> Void
    @ViewBuilder let content: Content

    init(
        onClose: @escaping () -> Void,
        @ViewBuilder content: () -> Content
    ) {
        self.onClose = onClose
        self.content = content()
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Details")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Button(action: onClose) {
                    Image(systemName: "xmark")
                }
                .buttonStyle(.plain)
                .help("Close details")
                .accessibilityLabel("Close details")
            }
            .padding(.horizontal, 14)
            .frame(height: 40)

            Rectangle()
                .fill(theme.separator(for: colorScheme))
                .frame(height: 1)

            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(theme.inspectorBackground(for: colorScheme))
    }
}

struct WorkspaceDetailView: View {
    @Environment(AppModel.self) private var model
    let workspace: Workspace
    let activity: WorkspaceActivitySummary
    let onOpen: () -> Void
    let onStop: (() -> Void)?
    let onRename: () -> Void
    let onDuplicate: () -> Void
    let onSaveTemplate: () -> Void
    let onDelete: () -> Void

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                ConsoleDetailHeader(
                    symbol: "rectangle.3.group",
                    title: workspace.name,
                    subtitle: workspace.updatedAt.formatted(date: .abbreviated, time: .shortened)
                ) {
                    Button("Open", action: onOpen)
                        .buttonStyle(.borderedProminent)
                }

                Divider()

                ConsoleDetailSection(title: "Background activity") {
                    if activity.isActive {
                        Label(
                            activity.needsAttention ? "Active with warnings" : "Running in background",
                            systemImage: activity.needsAttention
                                ? "exclamationmark.triangle.fill" : "circle.fill"
                        )
                        .font(.caption.weight(.medium))
                        .foregroundStyle(activity.needsAttention ? Color.orange : Color.green)
                    } else {
                        Label("Not running", systemImage: "circle")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    ConsoleDetailField(
                        label: "Terminals",
                        value: "\(activity.runningTerminalCount) active / \(activity.terminalCount) saved"
                    )
                    ConsoleDetailField(
                        label: "SSH",
                        value: "\(activity.runningSSHCount) active / \(activity.sshCount) saved"
                    )
                    ConsoleDetailField(
                        label: "Agents",
                        value: "\(activity.runningAgentCount) active"
                    )
                    ConsoleDetailField(
                        label: "Forwards",
                        value: "\(activity.runningForwardCount) running / \(activity.forwardCount) saved"
                    )
                    ConsoleDetailField(
                        label: "Recordings",
                        value: "\(activity.recordingCount) active"
                    )
                }

                ConsoleDetailSection(title: "Layout") {
                    ConsoleDetailField(label: "Tabs", value: "\(workspace.tabs.count)")
                    ConsoleDetailField(label: "Panes", value: "\(workspace.allTerminalIDs.count)")
                    ConsoleDetailField(
                        label: "Restore",
                        value: workspace.restorePolicy.consoleLabel
                    )
                    VStack(spacing: 0) {
                        ForEach(workspace.tabs) { tab in
                            HStack {
                                Image(systemName: "rectangle")
                                    .foregroundStyle(.secondary)
                                Text(tab.title)
                                    .font(.caption)
                                    .lineLimit(1)
                                Spacer()
                                Text("\(tab.paneTree.terminalIDs.count)")
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                            .frame(height: 28)
                        }
                    }
                }

                if !activity.failureMessages.isEmpty {
                    ConsoleDetailSection(title: "Needs attention") {
                        ForEach(activity.failureMessages, id: \.self) { message in
                            Label(message, systemImage: "exclamationmark.triangle")
                                .font(.caption)
                                .foregroundStyle(.orange)
                        }
                    }
                }

                Divider()
                if let onStop {
                    Button("Stop workspace", role: .destructive, action: onStop)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                Button("Rename", action: onRename)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button("Duplicate", action: onDuplicate)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button("Save as template", action: onSaveTemplate)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button("Delete workspace", role: .destructive, action: onDelete)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(18)
        }
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.22))
    }
}

struct TemplateDetailView: View {
    let template: Workspace
    let onCreate: () -> Void
    let onCreateAndOpen: () -> Void
    let onRename: () -> Void
    let onDuplicate: () -> Void
    let onDelete: () -> Void

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                ConsoleDetailHeader(
                    symbol: "square.on.square",
                    title: template.name,
                    subtitle: String(localized: "Reusable workspace layout")
                ) {
                    Button("Create workspace", action: onCreate)
                        .buttonStyle(.borderedProminent)
                }

                Divider()

                ConsoleDetailSection(title: "Saved layout") {
                    ConsoleDetailField(label: "Tabs", value: "\(template.tabs.count)")
                    ConsoleDetailField(label: "Panes", value: "\(template.allTerminalIDs.count)")
                    ConsoleDetailField(label: "SSH", value: "\(sshCount)")
                    ConsoleDetailField(
                        label: "Updated",
                        value: template.updatedAt.formatted(date: .abbreviated, time: .shortened)
                    )
                    VStack(spacing: 0) {
                        ForEach(template.tabs) { tab in
                            HStack {
                                Image(systemName: "rectangle")
                                    .foregroundStyle(.secondary)
                                Text(tab.title)
                                    .font(.caption)
                                    .lineLimit(1)
                                Spacer()
                                Text("\(tab.paneTree.terminalIDs.count)")
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                            .frame(height: 28)
                        }
                    }
                }

                Text("New workspaces receive independent IDs. SSH sessions and port forwards remain stopped until opened.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                Button("Create and open", action: onCreateAndOpen)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button("Rename", action: onRename)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button("Duplicate", action: onDuplicate)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button("Delete template", role: .destructive, action: onDelete)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(18)
        }
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.22))
    }

    private var sshCount: Int {
        template.tabs.flatMap(\.paneTree.terminalSessions).count {
            if case .ssh = $0.kind { return true }
            return false
        }
    }
}

struct SSHPrivateKeyDetailView: View {
    let key: SSHPrivateKeyReference
    let inspection: SSHPrivateKeyInspection?
    let references: [HostProfile]
    let onEdit: () -> Void
    let onRefresh: () -> Void
    let onReveal: () -> Void
    let onCopyFingerprint: () -> Void
    let onSelectConnection: (HostProfile) -> Void
    let onDelete: () -> Void

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                ConsoleDetailHeader(
                    symbol: inspection?.health.isUsable == false
                        ? "exclamationmark.triangle.fill" : "key.horizontal",
                    title: key.name,
                    subtitle: inspection?.health.consoleDescription
                        ?? String(localized: "Checking…")
                ) {
                    Button("Edit", action: onEdit)
                        .buttonStyle(.borderedProminent)
                    Button(action: onRefresh) {
                        Image(systemName: "arrow.clockwise")
                    }
                    .buttonStyle(.bordered)
                    .help("Refresh status")
                }

                Divider()

                ConsoleDetailSection(title: "Public metadata") {
                    ConsoleDetailField(
                        label: "Algorithm",
                        value: inspection?.algorithm ?? key.algorithm ?? String(localized: "Unknown")
                    )
                    ConsoleDetailField(
                        label: "Fingerprint",
                        value: inspection?.fingerprint ?? key.fingerprint ?? String(localized: "Unavailable"),
                        monospaced: true
                    )
                    Button("Copy fingerprint", action: onCopyFingerprint)
                        .controlSize(.small)
                        .disabled((inspection?.fingerprint ?? key.fingerprint) == nil)
                }

                ConsoleDetailSection(title: "Private key file") {
                    ConsoleDetailField(
                        label: "Storage",
                        value: SSHManagedPrivateKeyStore.owns(key)
                            ? String(localized: "SunShell managed storage")
                            : String(localized: "Referenced local file")
                    )
                    ConsoleDetailField(
                        label: "Path",
                        value: key.filePath,
                        monospaced: true
                    )
                    ConsoleDetailField(
                        label: "Status",
                        value: inspection?.health.consoleDescription
                            ?? String(localized: "Checking…"),
                        tint: inspection?.health.isUsable == false ? .orange : .secondary
                    )
                    Button("Reveal in Finder", action: onReveal)
                        .controlSize(.small)
                }

                ConsoleDetailSection(title: "Passphrase") {
                    ConsoleDetailField(
                        label: "Storage",
                        value: key.secretID == nil
                            ? String(localized: "Prompt when required")
                            : key.secretStorage.consoleLabel
                    )
                    Text("The passphrase is shared by every connection that references this key.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                ConsoleDetailSection(title: "Used by connections") {
                    if references.isEmpty {
                        Text("No connections reference this key.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(references) { host in
                            Button {
                                onSelectConnection(host)
                            } label: {
                                HStack {
                                    Image(systemName: "network")
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(host.name)
                                            .font(.caption.weight(.medium))
                                        Text(host.endpointDescription)
                                            .font(.caption2.monospaced())
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    Image(systemName: "chevron.right")
                                        .font(.caption2)
                                        .foregroundStyle(.tertiary)
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .frame(minHeight: 34)
                        }
                    }
                }

                Divider()
                Button("Remove key reference", role: .destructive, action: onDelete)
                    .disabled(!references.isEmpty)
                if !references.isEmpty {
                    Text("Remove this key from every connection before deleting its SunShell record.")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            }
            .padding(18)
        }
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.22))
    }
}

struct ConsoleTextPrompt: Identifiable {
    enum Kind {
        case createWorkspace
        case renameWorkspace(UUID)
        case createGroup
        case renameGroup(UUID)
        case saveTemplate(UUID)
        case renameTemplate(UUID)
    }

    let id = UUID()
    var kind: Kind
    var title: LocalizedStringKey
    var message: LocalizedStringKey
    var actionTitle: LocalizedStringKey
    var value: String

    static func createWorkspace() -> Self {
        .init(
            kind: .createWorkspace,
            title: "New workspace",
            message: "Create a disconnected workspace. Its terminals start only when opened.",
            actionTitle: "Create",
            value: String(localized: "Untitled workspace")
        )
    }

    static func renameWorkspace(_ workspace: Workspace) -> Self {
        .init(
            kind: .renameWorkspace(workspace.id),
            title: "Rename workspace",
            message: "Choose a unique workspace name.",
            actionTitle: "Rename",
            value: workspace.name
        )
    }

    static func createGroup() -> Self {
        .init(
            kind: .createGroup,
            title: "New connection group",
            message: "Groups provide one level of organization and may remain empty.",
            actionTitle: "Create",
            value: ""
        )
    }

    static func renameGroup(_ group: ConnectionGroup) -> Self {
        .init(
            kind: .renameGroup(group.id),
            title: "Rename group",
            message: "Choose a unique group name.",
            actionTitle: "Rename",
            value: group.name
        )
    }

    static func saveTemplate(_ workspace: Workspace) -> Self {
        .init(
            kind: .saveTemplate(workspace.id),
            title: "Save as template",
            message: "Capture tabs, panes, connections, notes, and stopped forward definitions.",
            actionTitle: "Save",
            value: workspace.name
        )
    }

    static func renameTemplate(_ template: Workspace) -> Self {
        .init(
            kind: .renameTemplate(template.id),
            title: "Rename template",
            message: "Choose a name for this reusable workspace layout.",
            actionTitle: "Rename",
            value: template.name
        )
    }
}

struct ConsoleTextPromptView: View {
    @Environment(\.dismiss) private var dismiss
    let prompt: ConsoleTextPrompt
    let onSubmit: (String) -> Void
    @State private var value: String
    @FocusState private var isFocused: Bool

    init(prompt: ConsoleTextPrompt, onSubmit: @escaping (String) -> Void) {
        self.prompt = prompt
        self.onSubmit = onSubmit
        _value = State(initialValue: prompt.value)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(prompt.title)
                .font(.title3.weight(.semibold))
            Text(prompt.message)
                .font(.callout)
                .foregroundStyle(.secondary)
            TextField("", text: $value)
                .textFieldStyle(.roundedBorder)
                .focused($isFocused)
                .onSubmit { submit() }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(prompt.actionTitle) { submit() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(SunShellSpacing.page)
        .frame(width: 420)
        .onAppear { isFocused = true }
    }

    private func submit() {
        onSubmit(value)
        dismiss()
    }
}

struct SSHPrivateKeyEditorView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var key: SSHPrivateKeyReference
    @State private var secret = ""
    @State private var rememberCredential: Bool
    @State private var saveInKeychain: Bool
    @State private var showFileImporter = false
    @State private var errorMessage: String?
    @State private var inspection: SSHPrivateKeyInspection?

    init(key: SSHPrivateKeyReference) {
        _key = State(initialValue: key)
        _rememberCredential = State(initialValue: key.secretID != nil)
        _saveInKeychain = State(initialValue: key.secretStorage == .keychain)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(key.name.isEmpty ? "Add SSH key" : "Edit SSH key")
                        .font(.title3.weight(.semibold))
                    Text(editorSubtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Cancel") { dismiss() }
                Button("Save") { save() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canSave)
            }
            .padding(18)
            Divider()

            Form {
                TextField("Name", text: $key.name)
                if isManagedKey {
                    LabeledContent("Private key file") {
                        Text(key.filePath)
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                    }
                } else {
                    HStack {
                        TextField("Private key file", text: $key.filePath)
                        Button("Choose…") { showFileImporter = true }
                    }
                }

                Section("File status") {
                    HStack {
                        if inspection == nil {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Image(systemName: inspection?.health.isUsable == true
                                  ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                                .foregroundStyle(inspection?.health.isUsable == true ? .green : .orange)
                        }
                        Text(inspection?.health.consoleDescription ?? String(localized: "Checking…"))
                        Spacer()
                        if let algorithm = inspection?.algorithm {
                            Text(algorithm)
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                        }
                    }
                    if let fingerprint = inspection?.fingerprint {
                        Text(fingerprint)
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                    }
                }

                SecureField(
                    key.secretID == nil
                        ? "Passphrase (optional)"
                        : "Passphrase (leave blank to keep current)",
                    text: $secret
                )
                Toggle("Remember passphrase", isOn: $rememberCredential)
                if rememberCredential {
                    Picker("Store in", selection: $saveInKeychain) {
                        Text("SunShell Vault").tag(false)
                        Text("macOS Keychain").tag(true)
                    }
                    .pickerStyle(.segmented)
                }

                if let errorMessage {
                    Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                }

                Section {
                    Text(editorFootnote)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)
            .padding(12)
        }
        .frame(width: 570, height: 500)
        .fileImporter(
            isPresented: $showFileImporter,
            allowedContentTypes: [.data],
            allowsMultipleSelection: false
        ) { result in
            if case .success(let urls) = result, let url = urls.first {
                key.filePath = url.path
                if key.name.isEmpty {
                    key.name = url.deletingPathExtension().lastPathComponent
                }
            }
        }
        .task(id: key.filePath) {
            inspection = nil
            guard !key.filePath.isEmpty else { return }
            inspection = await model.privateKeyInspections.inspection(
                filePath: key.filePath,
                force: true
            )
        }
        .onChange(of: secret) { _, value in
            if !value.isEmpty { rememberCredential = true }
        }
    }

    private var canSave: Bool {
        !key.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !key.filePath.isEmpty
            && inspection?.health.isUsable == true
    }

    private var isManagedKey: Bool {
        SSHManagedPrivateKeyStore.owns(key)
    }

    private var editorSubtitle: String {
        if isManagedKey {
            return String(localized: "This private key is stored in SunShell-managed local storage.")
        }
        return String(localized: "Only the file reference and public metadata are stored.")
    }

    private var editorFootnote: String {
        if isManagedKey {
            return String(
                localized: "Editing this record does not expose or rewrite the stored private key material."
            )
        }
        return String(
            localized: "SunShell never copies, exports, changes permissions, or deletes the referenced private key file."
        )
    }

    private func save() {
        do {
            try model.saveSSHPrivateKey(
                key,
                secret: secret,
                rememberCredential: rememberCredential,
                saveInKeychain: saveInKeychain
            )
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

struct SSHPrivateKeyManualImportView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var keyID = UUID()
    @State private var name = ""
    @State private var privateKeyText = ""
    @State private var secret = ""
    @State private var rememberCredential = false
    @State private var saveInKeychain = false
    @State private var inspection: SSHPrivateKeyInspection?
    @State private var errorMessage: String?

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Enter SSH private key")
                        .font(.title3.weight(.semibold))
                    Text("The key will be stored in SunShell-managed local storage with 0600 permissions.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Cancel") { dismiss() }
                Button("Import") { save() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canSave)
            }
            .padding(18)
            Divider()

            Form {
                TextField("Name", text: $name)

                Section("Private key") {
                    ZStack(alignment: .topLeading) {
                        TextEditor(text: $privateKeyText)
                            .font(.system(.body, design: .monospaced))
                            .frame(minHeight: 210)
                            .scrollContentBackground(.hidden)
                        if privateKeyText.isEmpty {
                            Text("Paste an OpenSSH or PEM private key")
                                .font(.body.monospaced())
                                .foregroundStyle(.tertiary)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 8)
                                .allowsHitTesting(false)
                        }
                    }
                    .padding(4)
                    .background(.background)
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                    .overlay {
                        RoundedRectangle(cornerRadius: 6)
                            .stroke(Color(nsColor: .separatorColor))
                    }
                }

                Section("Validation") {
                    HStack {
                        if inspection == nil, !privateKeyText.isEmpty {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Image(systemName: inspection?.health.isUsable == true
                                  ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                                .foregroundStyle(inspection?.health.isUsable == true ? .green : .orange)
                        }
                        Text(validationDescription)
                        Spacer()
                        if let algorithm = inspection?.algorithm {
                            Text(algorithm)
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                        }
                    }
                    if let fingerprint = inspection?.fingerprint {
                        Text(fingerprint)
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                    }
                }

                SecureField("Passphrase (optional)", text: $secret)
                Toggle("Remember passphrase", isOn: $rememberCredential)
                if rememberCredential {
                    Picker("Store in", selection: $saveInKeychain) {
                        Text("SunShell Vault").tag(false)
                        Text("macOS Keychain").tag(true)
                    }
                    .pickerStyle(.segmented)
                }

                if let errorMessage {
                    Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                }
            }
            .formStyle(.grouped)
            .padding(12)
        }
        .frame(width: 620, height: 650)
        .task(id: privateKeyText) {
            inspection = nil
            errorMessage = nil
            guard !privateKeyText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return
            }
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            let text = privateKeyText
            inspection = await Task.detached(priority: .utility) {
                SSHPrivateKeyInspector.inspect(privateKeyText: text)
            }.value
        }
        .onChange(of: secret) { _, value in
            if !value.isEmpty { rememberCredential = true }
        }
    }

    private var validationDescription: String {
        guard !privateKeyText.isEmpty else {
            return String(localized: "Paste a private key to validate it.")
        }
        return inspection?.health.consoleDescription ?? String(localized: "Checking…")
    }

    private var canSave: Bool {
        !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && inspection?.health.isUsable == true
    }

    private func save() {
        let reference = SSHPrivateKeyReference(
            id: keyID,
            name: name,
            filePath: SSHManagedPrivateKeyStore.destinationURL(for: keyID).path
        )
        do {
            _ = try SSHManagedPrivateKeyStore.importKey(privateKeyText, id: keyID)
            do {
                try model.saveSSHPrivateKey(
                    reference,
                    secret: secret,
                    rememberCredential: rememberCredential,
                    saveInKeychain: saveInKeychain
                )
            } catch {
                try? SSHManagedPrivateKeyStore.removeManagedKey(reference)
                throw error
            }
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

extension SSHPrivateKeyHealth {
    var consoleDescription: String {
        switch self {
        case .usable:
            String(localized: "Ready")
        case .missing:
            String(localized: "File is missing")
        case .unreadable:
            String(localized: "File is not readable")
        case .unsafePermissions(let permissions):
            String(
                localized: "Permissions \(String(permissions, radix: 8)) are too open"
            )
        case .invalid(let detail):
            detail
        }
    }
}

private extension WorkspaceActivitySummary {
    var summaryText: String {
        var parts: [String] = []
        if runningTerminalCount > 0 { parts.append("\(runningTerminalCount) terminals") }
        if runningSSHCount > 0 { parts.append("\(runningSSHCount) SSH") }
        if runningAgentCount > 0 { parts.append("\(runningAgentCount) Agents") }
        if runningForwardCount > 0 { parts.append("\(runningForwardCount) forwards") }
        if recordingCount > 0 { parts.append("\(recordingCount) recording") }
        return parts.isEmpty ? String(localized: "Not running") : parts.joined(separator: " · ")
    }
}

private extension HostProfile {
    var endpointDescription: String {
        if case .configAlias(let alias) = openSSHSource { return "ssh \(alias)" }
        return "\(username)@\(host):\(port)"
    }

    var sourceDescription: String {
        if case .configAlias(let alias) = openSSHSource {
            return "~/.ssh/config · \(alias)"
        }
        return String(localized: "Manual")
    }
}

private extension AuthenticationReference {
    var consoleLabel: String {
        switch kind {
        case .agent:
            String(localized: "SSH Agent")
        case .privateKey:
            String(localized: "Private key")
        case .password:
            String(localized: "Password")
        }
    }
}

private extension TransportEngine {
    var consoleLabel: String {
        switch self {
        case .openSSH:
            String(localized: "OpenSSH")
        case .citadel:
            String(localized: "Citadel")
        }
    }
}

private extension SecretStorage {
    var consoleLabel: String {
        switch self {
        case .sunShell:
            String(localized: "SunShell Vault")
        case .keychain:
            String(localized: "macOS Keychain")
        }
    }
}

private extension RestorePolicy {
    var consoleLabel: String {
        switch self {
        case .ask:
            String(localized: "Ask before restoring")
        case .always:
            String(localized: "Restore automatically")
        case .never:
            String(localized: "Never restore")
        }
    }
}

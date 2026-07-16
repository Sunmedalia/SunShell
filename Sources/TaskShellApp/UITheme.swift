import AppKit
import SwiftUI
import TaskShellCore

enum SunShellTheme {
    static let accentDark = Color(red: 0.341, green: 0.769, blue: 0.824) // #57C4D2
    static let accentLight = Color(red: 0.031, green: 0.498, blue: 0.573) // #087F92
    static let terminalBackground = Color(red: 0.031, green: 0.039, blue: 0.051)
    static let terminalHeader = Color(red: 0.055, green: 0.065, blue: 0.082)

    static func accent(for scheme: ColorScheme) -> Color {
        scheme == .dark ? accentDark : accentLight
    }

    static func sidebarBackground(for scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(red: 0.067, green: 0.094, blue: 0.129) // #111821
            : Color(red: 0.984, green: 0.988, blue: 0.996) // #FBFCFE
    }

    static func canvasBackground(for scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(red: 0.051, green: 0.071, blue: 0.098) // #0D1219
            : Color(red: 0.961, green: 0.969, blue: 0.980) // #F5F7FA
    }

    static func inspectorBackground(for scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(red: 0.067, green: 0.094, blue: 0.129)
            : Color(red: 0.984, green: 0.988, blue: 0.996)
    }

    static func selectionFill(for scheme: ColorScheme) -> Color {
        accent(for: scheme).opacity(scheme == .dark ? 0.14 : 0.11)
    }

    static func raisedFill(for scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(red: 0.094, green: 0.129, blue: 0.176) // #18212D
            : Color(red: 0.933, green: 0.949, blue: 0.965) // #EEF2F6
    }

    static func separator(for scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(red: 0.161, green: 0.208, blue: 0.267) // #293545
            : Color(red: 0.847, green: 0.871, blue: 0.910) // #D8DEE8
    }

    static func fieldFill(for scheme: ColorScheme) -> Color {
        scheme == .dark ? Color.black.opacity(0.18) : Color.white.opacity(0.86)
    }

    static func hoverFill(for scheme: ColorScheme) -> Color {
        scheme == .dark ? Color.white.opacity(0.065) : Color.black.opacity(0.045)
    }

    static func activeRail(for scheme: ColorScheme) -> Color { accent(for: scheme) }

    static func status(_ level: AppNoticeLevel) -> Color {
        switch level {
        case .info: .blue
        case .success: .green
        case .warning: .orange
        case .error: .red
        }
    }
}

enum LayoutMetrics {
    static let sidebarMinimum: CGFloat = 210
    static let sidebarIdeal: CGFloat = 248
    static let sidebarMaximum: CGFloat = 340
    static let inspectorMinimum: CGFloat = 280
    static let inspectorIdeal: CGFloat = 320
    static let inspectorMaximum: CGFloat = 460
    static let tabBarHeight: CGFloat = 38
    static let paneHeaderHeight: CGFloat = 31
    static let compactRowHeight: CGFloat = 32
    static let cornerRadius: CGFloat = 7
    static let controlHeight: CGFloat = 28
    static let sectionSpacing: CGFloat = 12
    static let formLabelWidth: CGFloat = 132
}

enum SunShellSurfaceLevel { case base, raised, field }

struct SunShellSurfaceStyle: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme
    let level: SunShellSurfaceLevel
    let radius: CGFloat

    func body(content: Content) -> some View {
        content
            .background(fill, in: RoundedRectangle(cornerRadius: radius, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .stroke(SunShellTheme.separator(for: colorScheme), lineWidth: 0.5)
            }
    }

    private var fill: Color {
        switch level {
        case .base: SunShellTheme.canvasBackground(for: colorScheme)
        case .raised: SunShellTheme.raisedFill(for: colorScheme)
        case .field: SunShellTheme.fieldFill(for: colorScheme)
        }
    }
}

extension View {
    func sunShellSurface(_ level: SunShellSurfaceLevel = .raised,
                         radius: CGFloat = LayoutMetrics.cornerRadius) -> some View {
        modifier(SunShellSurfaceStyle(level: level, radius: radius))
    }
}

struct TaskFocusRail: View {
    @Environment(\.colorScheme) private var colorScheme
    var active: Bool
    var color: Color?

    var body: some View {
        Rectangle().fill(color ?? SunShellTheme.activeRail(for: colorScheme))
            .frame(width: active ? 2 : 0)
            .opacity(active ? 1 : 0)
            .accessibilityHidden(true)
    }
}

struct SunShellSectionHeader<Accessory: View>: View {
    let title: LocalizedStringKey
    let symbol: String?
    @ViewBuilder let accessory: Accessory

    init(_ title: LocalizedStringKey, symbol: String? = nil,
         @ViewBuilder accessory: () -> Accessory) {
        self.title = title; self.symbol = symbol; self.accessory = accessory()
    }

    var body: some View {
        HStack(spacing: 7) {
            if let symbol { Image(systemName: symbol).foregroundStyle(.secondary) }
            Text(title).font(.system(size: 11, weight: .semibold))
            Spacer(); accessory
        }
        .frame(minHeight: 26)
    }
}

struct SunShellStatusBadge: View {
    @Environment(\.colorScheme) private var colorScheme
    let title: String
    let symbol: String
    let tint: Color

    var body: some View {
        Label(title, systemImage: symbol)
            .font(.system(size: 9, weight: .semibold))
            .foregroundStyle(tint)
            .padding(.horizontal, 7).frame(height: 20)
            .background(tint.opacity(colorScheme == .dark ? 0.13 : 0.10), in: Capsule())
    }
}

struct SunShellIconButton: View {
    @Environment(\.colorScheme) private var colorScheme
    @State private var hovering = false
    let symbol: String
    let help: LocalizedStringKey
    var tint: Color = .secondary
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 11, weight: .medium))
                .frame(width: 26, height: 24)
                .background(hovering ? SunShellTheme.hoverFill(for: colorScheme) : .clear,
                            in: RoundedRectangle(cornerRadius: 5))
        }
        .buttonStyle(.plain).foregroundStyle(tint).help(help)
        .onHover { hovering = $0 }
    }
}

struct AlignedFormRow<Content: View>: View {
    let label: LocalizedStringKey
    @ViewBuilder let content: Content

    init(_ label: LocalizedStringKey, @ViewBuilder content: () -> Content) {
        self.label = label; self.content = content()
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 14) {
            Text(label).foregroundStyle(.secondary)
                .frame(width: LayoutMetrics.formLabelWidth, alignment: .trailing)
            content.frame(maxWidth: .infinity, alignment: .leading)
        }
        .font(.system(size: 13))
    }
}

enum AppNoticeLevel: String, Sendable {
    case info, success, warning, error

    var symbol: String {
        switch self {
        case .info: "info.circle.fill"
        case .success: "checkmark.circle.fill"
        case .warning: "exclamationmark.triangle.fill"
        case .error: "xmark.octagon.fill"
        }
    }

    var tint: Color {
        switch self {
        case .info: .blue
        case .success: .green
        case .warning: .orange
        case .error: .red
        }
    }
}

struct AppNotice: Identifiable {
    let id = UUID()
    var message: String
    var level: AppNoticeLevel
    var actionTitle: String?
    var action: (() -> Void)?

    init(_ message: String, level: AppNoticeLevel = .error,
         actionTitle: String? = nil, action: (() -> Void)? = nil) {
        self.message = message
        self.level = level
        self.actionTitle = actionTitle
        self.action = action
    }
}

struct PaneStatusPresentation {
    var label: String
    var symbol: String
    var tint: Color
    var isTransient: Bool

    static func make(state: TerminalRuntimeState, session: TerminalSession,
                     selection: TransportSelection?) -> Self {
        switch state {
        case .running:
            if session.kind == .local {
                return .init(label: String(localized: "Local"), symbol: "terminal.fill", tint: .green, isTransient: false)
            }
            let label = selection?.engine == .citadel ? "Citadel" : "OpenSSH"
            return .init(label: label, symbol: "lock.shield.fill", tint: .green, isTransient: false)
        case .awaitingCredential:
            return .init(label: String(localized: "Credential"), symbol: "key.fill", tint: .orange, isTransient: true)
        case .awaitingHostTrust:
            return .init(label: String(localized: "Host key"), symbol: "checkmark.shield.fill", tint: .orange, isTransient: true)
        case .connecting:
            return .init(label: String(localized: "Connecting"), symbol: "arrow.triangle.2.circlepath", tint: .orange, isTransient: true)
        case .reconnecting(let attempt, _):
            return .init(label: String(localized: "Retry \(attempt)"), symbol: "arrow.clockwise", tint: .orange, isTransient: true)
        case .stalled:
            return .init(label: String(localized: "Stalled"), symbol: "exclamationmark.triangle.fill", tint: .orange, isTransient: false)
        case .exited:
            return .init(label: String(localized: "Exited"), symbol: "stop.circle.fill", tint: .secondary, isTransient: false)
        case .blocked:
            return .init(label: String(localized: "Blocked"), symbol: "hand.raised.fill", tint: .red, isTransient: false)
        case .failed:
            return .init(label: String(localized: "Failed"), symbol: "xmark.octagon.fill", tint: .red, isTransient: false)
        case .idle:
            return .init(label: String(localized: "Idle"), symbol: "circle", tint: .secondary, isTransient: false)
        }
    }
}

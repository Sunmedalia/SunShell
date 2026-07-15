import AppKit
import SwiftUI
import TaskShellCore

enum SunShellTheme {
    static let accentDark = Color(red: 0.22, green: 0.75, blue: 0.85)
    static let accentLight = Color(red: 0.03, green: 0.49, blue: 0.60)
    static let terminalBackground = Color(red: 0.031, green: 0.039, blue: 0.051)
    static let terminalHeader = Color(red: 0.055, green: 0.065, blue: 0.082)

    static func accent(for scheme: ColorScheme) -> Color {
        scheme == .dark ? accentDark : accentLight
    }

    static func sidebarBackground(for scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(red: 0.090, green: 0.102, blue: 0.125)
            : Color(nsColor: .underPageBackgroundColor)
    }

    static func canvasBackground(for scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(red: 0.067, green: 0.075, blue: 0.094)
            : Color(nsColor: .windowBackgroundColor)
    }

    static func inspectorBackground(for scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(red: 0.078, green: 0.090, blue: 0.110)
            : Color(nsColor: .controlBackgroundColor)
    }

    static func selectionFill(for scheme: ColorScheme) -> Color {
        accent(for: scheme).opacity(scheme == .dark ? 0.14 : 0.11)
    }

    static func raisedFill(for scheme: ColorScheme) -> Color {
        scheme == .dark ? Color.white.opacity(0.055) : Color.black.opacity(0.045)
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

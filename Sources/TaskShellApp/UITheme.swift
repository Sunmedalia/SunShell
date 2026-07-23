import AppKit
import Foundation
import Observation
import SwiftUI
import TaskShellCore

enum AppThemeID: String, CaseIterable, Codable, Sendable {
    case ocean
    case amethyst
    case pine
    case ember
    case sakura
    case graphite
}

enum AppAppearanceMode: String, CaseIterable, Codable, Sendable {
    case system
    case light
    case dark

    var preferredColorScheme: ColorScheme? {
        switch self {
        case .system: nil
        case .light: .light
        case .dark: .dark
        }
    }
}

struct InterfacePalette: Equatable, Sendable {
    let accent: String
    let canvas: String
    let sidebar: String
    let raised: String
    let separator: String
}

struct TerminalPaletteSpecification: Equatable, Sendable {
    let background: String
    let foreground: String
    let selection: String
    /// ANSI red, green, yellow, blue, magenta and cyan.
    let anchors: [String]

    func terminalTheme(name: String, accent: String, scheme: ColorScheme) -> TerminalTheme {
        let light = scheme == .light
        let neutral0 = ThemeColorMath.blend(background, foreground, amount: light ? 0.92 : 0.18)
        let neutral7 = ThemeColorMath.blend(background, foreground, amount: light ? 0.55 : 0.72)
        let neutral8 = ThemeColorMath.blend(background, foreground, amount: light ? 0.70 : 0.42)
        let bright = anchors.map { ThemeColorMath.blend($0, foreground, amount: 0.22) }
        let palette = [neutral0] + anchors + [neutral7, neutral8] + bright + [foreground]
        return TerminalTheme(
            name: name,
            foreground: ThemeColorMath.normalizedHex(foreground) ?? "#d1d5db",
            background: ThemeColorMath.normalizedHex(background) ?? "#080a0d",
            cursor: ThemeColorMath.normalizedHex(accent),
            selectionForeground: nil,
            selectionBackground: ThemeColorMath.normalizedHex(selection),
            palette: palette
        )
    }
}

struct AppThemeDefinition: Identifiable, Equatable, Sendable {
    let id: AppThemeID
    let nameKey: String
    let light: InterfacePalette
    let dark: InterfacePalette
    let terminalLight: TerminalPaletteSpecification
    let terminalDark: TerminalPaletteSpecification

    func interfacePalette(for scheme: ColorScheme) -> InterfacePalette {
        scheme == .dark ? dark : light
    }

    func terminalSpecification(for scheme: ColorScheme) -> TerminalPaletteSpecification {
        scheme == .dark ? terminalDark : terminalLight
    }
}

enum AppThemeRegistry {
    static let all: [AppThemeDefinition] = [
        definition(
            .ocean, "Ocean Current",
            light: ["#087F92", "#F5F7FA", "#FBFCFE", "#EEF2F6", "#D8DEE8"],
            dark: ["#57C4D2", "#0D1219", "#111821", "#18212D", "#293545"],
            terminalLight: ["#F7F9FC", "#243142", "#CFE8ED"],
            terminalDark: ["#080A0D", "#D1D5DB", "#164854"],
            lightAnchors: ["#B53B43", "#2F7D4D", "#986800", "#3168B3", "#8450A8", "#087D90"],
            darkAnchors: ["#F87171", "#4ADE80", "#FBBF24", "#60A5FA", "#C084FC", "#22D3EE"]
        ),
        definition(
            .amethyst, "Amethyst",
            light: ["#6D4BC3", "#F7F4FC", "#FCFBFF", "#F0EBF8", "#DCD4EB"],
            dark: ["#B59CFF", "#110E1C", "#181426", "#211B31", "#3A3150"],
            terminalLight: ["#FBF9FF", "#2D2638", "#E2D8F5"],
            terminalDark: ["#0F0C17", "#DDD6E8", "#3B2E55"],
            lightAnchors: ["#B3425A", "#3F7A52", "#8A6700", "#5366B4", "#7B4BA6", "#3A7780"],
            darkAnchors: ["#F07A91", "#79C58E", "#E8C66A", "#8EA2F5", "#C69AF4", "#74C4CD"]
        ),
        definition(
            .pine, "Pine",
            light: ["#147A5A", "#F3F8F5", "#FAFCFA", "#EAF2ED", "#D1E0D7"],
            dark: ["#53C99C", "#0B1512", "#101C18", "#172822", "#2B443A"],
            terminalLight: ["#F8FBF9", "#24352E", "#D3EADF"],
            terminalDark: ["#09130F", "#D5E3DC", "#1C4B3B"],
            lightAnchors: ["#AD4545", "#25704F", "#8A6800", "#356A9A", "#7A5591", "#147A6B"],
            darkAnchors: ["#F07C78", "#58C68C", "#E8C96B", "#7EB4E6", "#C49BDA", "#55C8B8"]
        ),
        definition(
            .ember, "Ember",
            light: ["#B85E16", "#FAF6F0", "#FFFDF9", "#F3ECE2", "#E3D5C3"],
            dark: ["#F2A65A", "#17110D", "#211812", "#2D2017", "#4A3626"],
            terminalLight: ["#FCF9F4", "#382C24", "#F1DEC5"],
            terminalDark: ["#140E0A", "#E7D9CB", "#57351E"],
            lightAnchors: ["#B74636", "#55723B", "#8C6500", "#526E9A", "#87506D", "#397673"],
            darkAnchors: ["#F08070", "#9EC56F", "#E9C06A", "#8FACD9", "#D394B1", "#78C4BD"]
        ),
        definition(
            .sakura, "Sakura Mist",
            light: ["#A63D68", "#FBF4F7", "#FFFBFD", "#F5E9EF", "#E6CFD9"],
            dark: ["#F08AB2", "#190E14", "#24141C", "#311B25", "#4C2D3A"],
            terminalLight: ["#FDF9FB", "#3A2730", "#F3D7E2"],
            terminalDark: ["#160C11", "#E8D7DE", "#57283B"],
            lightAnchors: ["#B23F55", "#4F765B", "#8B6700", "#596DA5", "#A63D68", "#3E777C"],
            darkAnchors: ["#F0778E", "#82C596", "#E7C36A", "#92A6E3", "#F08AB2", "#78C3CB"]
        ),
        definition(
            .graphite, "Graphite",
            light: ["#48637D", "#F5F5F5", "#FCFCFC", "#ECEEEF", "#D6D9DC"],
            dark: ["#A8C0D8", "#101214", "#17191B", "#22262A", "#3B4248"],
            terminalLight: ["#FAFAFA", "#252B31", "#DDE5EC"],
            terminalDark: ["#0E1012", "#D7DCE1", "#34424F"],
            lightAnchors: ["#A9444B", "#4C7356", "#806600", "#48637D", "#705A7D", "#3C7076"],
            darkAnchors: ["#EA7B82", "#8ABD96", "#D9C173", "#8FAFCB", "#B8A0C5", "#82BCC2"]
        )
    ]

    static let ocean = all[0]

    static func definition(for id: AppThemeID) -> AppThemeDefinition {
        all.first(where: { $0.id == id }) ?? ocean
    }

    private static func definition(
        _ id: AppThemeID,
        _ name: String,
        light: [String],
        dark: [String],
        terminalLight: [String],
        terminalDark: [String],
        lightAnchors: [String],
        darkAnchors: [String]
    ) -> AppThemeDefinition {
        AppThemeDefinition(
            id: id,
            nameKey: name,
            light: InterfacePalette(
                accent: light[0], canvas: light[1], sidebar: light[2], raised: light[3], separator: light[4]
            ),
            dark: InterfacePalette(
                accent: dark[0], canvas: dark[1], sidebar: dark[2], raised: dark[3], separator: dark[4]
            ),
            terminalLight: TerminalPaletteSpecification(
                background: terminalLight[0], foreground: terminalLight[1], selection: terminalLight[2],
                anchors: lightAnchors
            ),
            terminalDark: TerminalPaletteSpecification(
                background: terminalDark[0], foreground: terminalDark[1], selection: terminalDark[2],
                anchors: darkAnchors
            )
        )
    }
}

struct SunShellTheme: Equatable, Sendable {
    let definition: AppThemeDefinition
    let customAccentHex: String?

    init(definition: AppThemeDefinition = AppThemeRegistry.ocean, customAccentHex: String? = nil) {
        self.definition = definition
        self.customAccentHex = ThemeColorMath.normalizedHex(customAccentHex)
    }

    func accentHex(for scheme: ColorScheme) -> String {
        let palette = definition.interfacePalette(for: scheme)
        guard let customAccentHex else { return palette.accent }
        return ThemeColorMath.accessibleAccent(
            customAccentHex,
            backgrounds: [palette.canvas, palette.sidebar, palette.raised],
            scheme: scheme
        )
    }

    func accent(for scheme: ColorScheme) -> Color { color(accentHex(for: scheme)) }
    func sidebarBackground(for scheme: ColorScheme) -> Color { color(definition.interfacePalette(for: scheme).sidebar) }
    func canvasBackground(for scheme: ColorScheme) -> Color { color(definition.interfacePalette(for: scheme).canvas) }
    func inspectorBackground(for scheme: ColorScheme) -> Color { sidebarBackground(for: scheme) }
    func raisedFill(for scheme: ColorScheme) -> Color { color(definition.interfacePalette(for: scheme).raised) }
    func separator(for scheme: ColorScheme) -> Color { color(definition.interfacePalette(for: scheme).separator) }

    func selectionFill(for scheme: ColorScheme) -> Color {
        accent(for: scheme).opacity(scheme == .dark ? 0.14 : 0.11)
    }

    func fieldFill(for scheme: ColorScheme) -> Color {
        scheme == .dark ? Color.black.opacity(0.18) : Color.white.opacity(0.86)
    }

    func hoverFill(for scheme: ColorScheme) -> Color {
        scheme == .dark ? Color.white.opacity(0.065) : Color.black.opacity(0.045)
    }

    func activeRail(for scheme: ColorScheme) -> Color { accent(for: scheme) }
    func terminalBackground(for scheme: ColorScheme) -> Color {
        color(definition.terminalSpecification(for: scheme).background)
    }

    func terminalForeground(for scheme: ColorScheme) -> Color {
        color(definition.terminalSpecification(for: scheme).foreground)
    }

    func terminalTheme(for scheme: ColorScheme) -> TerminalTheme {
        let specification = definition.terminalSpecification(for: scheme)
        var result = specification.terminalTheme(
            name: "\(definition.nameKey) \(scheme == .dark ? "Dark" : "Light")",
            accent: accentHex(for: scheme),
            scheme: scheme
        )
        if customAccentHex != nil {
            result.selectionBackground = ThemeColorMath.blend(
                specification.background,
                accentHex(for: scheme),
                amount: 0.28
            )
        }
        return result
    }

    private func color(_ hex: String) -> Color {
        Color(nsColor: NSColor(terminalHex: hex) ?? .systemPink)
    }
}

@MainActor @Observable
final class AppearanceController {
    static let themeKey = "appearance.themeID"
    static let modeKey = "appearance.mode"
    static let customAccentKey = "appearance.customAccentHex"

    private let defaults: UserDefaults
    var themeID: AppThemeID { didSet { defaults.set(themeID.rawValue, forKey: Self.themeKey) } }
    var mode: AppAppearanceMode { didSet { defaults.set(mode.rawValue, forKey: Self.modeKey) } }
    private(set) var customAccentHex: String?

    var theme: SunShellTheme {
        SunShellTheme(definition: AppThemeRegistry.definition(for: themeID), customAccentHex: customAccentHex)
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        themeID = defaults.string(forKey: Self.themeKey).flatMap(AppThemeID.init(rawValue:)) ?? .ocean
        mode = defaults.string(forKey: Self.modeKey).flatMap(AppAppearanceMode.init(rawValue:)) ?? .system
        customAccentHex = ThemeColorMath.normalizedHex(defaults.string(forKey: Self.customAccentKey))
        defaults.set(themeID.rawValue, forKey: Self.themeKey)
        defaults.set(mode.rawValue, forKey: Self.modeKey)
        if let customAccentHex { defaults.set(customAccentHex, forKey: Self.customAccentKey) }
        else { defaults.removeObject(forKey: Self.customAccentKey) }
    }

    func selectTheme(_ id: AppThemeID) { themeID = id }

    func setCustomAccent(_ color: NSColor) {
        guard let converted = color.usingColorSpace(.sRGB) else { return }
        let red = Int((converted.redComponent * 255).rounded())
        let green = Int((converted.greenComponent * 255).rounded())
        let blue = Int((converted.blueComponent * 255).rounded())
        customAccentHex = String(format: "#%02X%02X%02X", red, green, blue)
        defaults.set(customAccentHex, forKey: Self.customAccentKey)
    }

    func resetCustomAccent() {
        customAccentHex = nil
        defaults.removeObject(forKey: Self.customAccentKey)
    }
}

enum ThemeColorMath {
    static func normalizedHex(_ value: String?) -> String? {
        guard var value else { return nil }
        value = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.hasPrefix("#") { value.removeFirst() }
        guard value.count == 6, Int(value, radix: 16) != nil else { return nil }
        return "#\(value.uppercased())"
    }

    static func blend(_ first: String, _ second: String, amount: Double) -> String {
        guard let left = rgb(first), let right = rgb(second) else { return normalizedHex(first) ?? "#000000" }
        let amount = min(1, max(0, amount))
        return hex(RGB(
            red: left.red + (right.red - left.red) * amount,
            green: left.green + (right.green - left.green) * amount,
            blue: left.blue + (right.blue - left.blue) * amount
        ))
    }

    static func contrastRatio(_ first: String, _ second: String) -> Double {
        guard let left = rgb(first), let right = rgb(second) else { return 1 }
        let lighter = max(left.relativeLuminance, right.relativeLuminance)
        let darker = min(left.relativeLuminance, right.relativeLuminance)
        return (lighter + 0.05) / (darker + 0.05)
    }

    static func accessibleAccent(_ accent: String, backgrounds: [String], scheme: ColorScheme) -> String {
        guard let base = rgb(accent) else { return normalizedHex(accent) ?? "#087F92" }
        let hsl = base.hsl
        for step in 0...100 {
            let progress = Double(step) / 100
            let lightness = scheme == .dark
                ? hsl.lightness + (1 - hsl.lightness) * progress
                : hsl.lightness * (1 - progress)
            let candidate = hex(RGB(hue: hsl.hue, saturation: hsl.saturation, lightness: lightness))
            if backgrounds.allSatisfy({ contrastRatio(candidate, $0) >= 4.5 }) { return candidate }
        }
        return scheme == .dark ? "#FFFFFF" : "#000000"
    }

    private struct HSL {
        let hue: Double
        let saturation: Double
        let lightness: Double
    }

    private struct RGB {
        let red: Double
        let green: Double
        let blue: Double

        init(red: Double, green: Double, blue: Double) {
            self.red = red; self.green = green; self.blue = blue
        }

        init(hue: Double, saturation: Double, lightness: Double) {
            let chroma = (1 - abs(2 * lightness - 1)) * saturation
            let position = hue * 6
            let intermediate = chroma * (1 - abs(position.truncatingRemainder(dividingBy: 2) - 1))
            let components: (Double, Double, Double) = switch position {
            case 0..<1: (chroma, intermediate, 0)
            case 1..<2: (intermediate, chroma, 0)
            case 2..<3: (0, chroma, intermediate)
            case 3..<4: (0, intermediate, chroma)
            case 4..<5: (intermediate, 0, chroma)
            default: (chroma, 0, intermediate)
            }
            let match = lightness - chroma / 2
            red = components.0 + match; green = components.1 + match; blue = components.2 + match
        }

        var hsl: HSL {
            let maximum = max(red, green, blue)
            let minimum = min(red, green, blue)
            let delta = maximum - minimum
            let lightness = (maximum + minimum) / 2
            let saturation = delta == 0 ? 0 : delta / (1 - abs(2 * lightness - 1))
            let hue: Double
            if delta == 0 { hue = 0 }
            else if maximum == red { hue = ((green - blue) / delta).truncatingRemainder(dividingBy: 6) / 6 }
            else if maximum == green { hue = ((blue - red) / delta + 2) / 6 }
            else { hue = ((red - green) / delta + 4) / 6 }
            return HSL(hue: hue < 0 ? hue + 1 : hue, saturation: saturation, lightness: lightness)
        }

        var relativeLuminance: Double {
            func component(_ value: Double) -> Double {
                value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
            }
            return 0.2126 * component(red) + 0.7152 * component(green) + 0.0722 * component(blue)
        }
    }

    private static func rgb(_ value: String) -> RGB? {
        guard let normalized = normalizedHex(value), let raw = Int(normalized.dropFirst(), radix: 16) else { return nil }
        return RGB(
            red: Double((raw >> 16) & 255) / 255,
            green: Double((raw >> 8) & 255) / 255,
            blue: Double(raw & 255) / 255
        )
    }

    private static func hex(_ value: RGB) -> String {
        let red = Int((min(1, max(0, value.red)) * 255).rounded())
        let green = Int((min(1, max(0, value.green)) * 255).rounded())
        let blue = Int((min(1, max(0, value.blue)) * 255).rounded())
        return String(format: "#%02X%02X%02X", red, green, blue)
    }
}

private struct SunShellThemeEnvironmentKey: EnvironmentKey {
    static let defaultValue = SunShellTheme()
}

extension EnvironmentValues {
    var sunShellTheme: SunShellTheme {
        get { self[SunShellThemeEnvironmentKey.self] }
        set { self[SunShellThemeEnvironmentKey.self] = newValue }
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
    static let tabItemHeight: CGFloat = 28
    static let paneHeaderHeight: CGFloat = 26
    static let compactRowHeight: CGFloat = 32
    static let cornerRadius: CGFloat = 7
    static let terminalCanvasInset: CGFloat = 8
    static let terminalCanvasCornerRadius: CGFloat = 8
    static let terminalPaneSpacing: CGFloat = 8
    static let terminalSplitRuleThickness: CGFloat = 1
    static let controlHeight: CGFloat = 28
    static let sectionSpacing: CGFloat = 12
    static let formLabelWidth: CGFloat = 132
}

enum SunShellSurfaceLevel { case base, raised, field }

struct SunShellSurfaceStyle: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.sunShellTheme) private var theme
    let level: SunShellSurfaceLevel
    let radius: CGFloat

    func body(content: Content) -> some View {
        content
            .background(fill, in: RoundedRectangle(cornerRadius: radius, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .stroke(theme.separator(for: colorScheme), lineWidth: 0.5)
            }
    }

    private var fill: Color {
        switch level {
        case .base: theme.canvasBackground(for: colorScheme)
        case .raised: theme.raisedFill(for: colorScheme)
        case .field: theme.fieldFill(for: colorScheme)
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
    @Environment(\.sunShellTheme) private var theme
    var active: Bool
    var color: Color?

    var body: some View {
        Rectangle().fill(color ?? theme.activeRail(for: colorScheme))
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
    @Environment(\.sunShellTheme) private var theme
    @State private var hovering = false
    let symbol: String
    let help: LocalizedStringKey
    var tint: Color = .secondary
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 11, weight: .medium))
                .frame(width: 26, height: 24)
                .background(hovering ? theme.hoverFill(for: colorScheme) : .clear,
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
                return .init(label: String(localized: "Local"), symbol: "terminal.fill", tint: .green,
                             isTransient: false)
            }
            let label = selection?.engine == .citadel ? "Citadel" : "OpenSSH"
            return .init(label: label, symbol: "lock.shield.fill", tint: .green, isTransient: false)
        case .awaitingCredential:
            return .init(label: String(localized: "Credential"), symbol: "key.fill", tint: .orange,
                         isTransient: true)
        case .awaitingHostTrust:
            return .init(label: String(localized: "Host key"), symbol: "checkmark.shield.fill", tint: .orange,
                         isTransient: true)
        case .connecting:
            return .init(label: String(localized: "Connecting"), symbol: "arrow.triangle.2.circlepath",
                         tint: .orange, isTransient: true)
        case .reconnecting(let attempt, _):
            return .init(label: String(localized: "Retry \(attempt)"), symbol: "arrow.clockwise", tint: .orange,
                         isTransient: true)
        case .stalled:
            return .init(label: String(localized: "Stalled"), symbol: "exclamationmark.triangle.fill",
                         tint: .orange, isTransient: false)
        case .exited:
            return .init(label: String(localized: "Exited"), symbol: "stop.circle.fill", tint: .secondary,
                         isTransient: false)
        case .blocked:
            return .init(label: String(localized: "Blocked"), symbol: "hand.raised.fill", tint: .red,
                         isTransient: false)
        case .failed:
            return .init(label: String(localized: "Failed"), symbol: "xmark.octagon.fill", tint: .red,
                         isTransient: false)
        case .idle:
            return .init(label: String(localized: "Idle"), symbol: "circle", tint: .secondary,
                         isTransient: false)
        }
    }
}

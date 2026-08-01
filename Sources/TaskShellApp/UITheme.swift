import AppKit
import Foundation
import Observation
import os
import SwiftUI
import TaskShellCore

enum AppThemeID: String, CaseIterable, Codable, Sendable {
    case ocean
    case amethyst
    case pine
    case ember
    case sakura
    case graphite
    case nord
    case solarized
    case dracula
    case tokyoNight
    case custom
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

enum TerminalBackgroundImageMode: String, CaseIterable, Codable, Sendable {
    case fill
    case fit
    case stretch
}

struct InterfacePalette: Codable, Equatable, Sendable {
    let accent: String
    let canvas: String
    let sidebar: String
    let raised: String
    let separator: String
}

struct TerminalPaletteSpecification: Codable, Equatable, Sendable {
    let background: String
    let foreground: String
    let selection: String
    /// ANSI red, green, yellow, blue, magenta and cyan.
    let anchors: [String]
    let enforcesMinimumContrast: Bool

    private enum CodingKeys: String, CodingKey {
        case background
        case foreground
        case selection
        case anchors
        case enforcesMinimumContrast
    }

    init(
        background: String,
        foreground: String,
        selection: String,
        anchors: [String],
        enforcesMinimumContrast: Bool = true
    ) {
        self.background = background
        self.foreground = foreground
        self.selection = selection
        self.anchors = anchors
        self.enforcesMinimumContrast = enforcesMinimumContrast
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        background = try values.decode(String.self, forKey: .background)
        foreground = try values.decode(String.self, forKey: .foreground)
        selection = try values.decode(String.self, forKey: .selection)
        anchors = try values.decode([String].self, forKey: .anchors)
        enforcesMinimumContrast = try values.decodeIfPresent(
            Bool.self,
            forKey: .enforcesMinimumContrast
        ) ?? true
    }

    func terminalTheme(name: String, accent: String, scheme: ColorScheme) -> TerminalTheme {
        let light = scheme == .light
        let resolvedForeground = resolvedColor(foreground, minimum: 7)
        let resolvedAnchors = anchors.map { resolvedColor($0, minimum: 4.5) }
        let neutral0 = ThemeColorMath.blend(
            background,
            resolvedForeground,
            amount: light ? 0.92 : 0.18
        )
        let neutral7 = ThemeColorMath.blend(
            background,
            resolvedForeground,
            amount: light ? 0.55 : 0.72
        )
        let neutral8 = ThemeColorMath.blend(
            background,
            resolvedForeground,
            amount: light ? 0.70 : 0.42
        )
        let bright = resolvedAnchors.map {
            let generated = ThemeColorMath.blend($0, resolvedForeground, amount: 0.22)
            return enforcesMinimumContrast
                ? ThemeColorMath.colorWithMinimumContrast(
                    generated,
                    against: background,
                    minimum: 4.5
                )
                : generated
        }
        let resolvedSelection = enforcesMinimumContrast
            ? ThemeColorMath.colorWithMinimumContrast(
                selection,
                against: resolvedForeground,
                minimum: 4.5
            )
            : ThemeColorMath.normalizedHex(selection) ?? "#335577"
        let resolvedCursor = resolvedColor(accent, minimum: 3)
        let palette = [neutral0] + resolvedAnchors
            + [neutral7, neutral8] + bright + [resolvedForeground]
        return TerminalTheme(
            name: name,
            foreground: resolvedForeground,
            background: ThemeColorMath.normalizedHex(background) ?? "#080a0d",
            cursor: resolvedCursor,
            selectionForeground: nil,
            selectionBackground: resolvedSelection,
            palette: palette
        )
    }

    private func resolvedColor(_ value: String, minimum: Double) -> String {
        if enforcesMinimumContrast {
            return ThemeColorMath.colorWithMinimumContrast(
                value,
                against: background,
                minimum: minimum
            )
        }
        return ThemeColorMath.normalizedHex(value) ?? "#000000"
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

struct CustomThemeConfiguration: Codable, Equatable, Sendable {
    struct Variant: Codable, Equatable, Sendable {
        var accent: String
        var canvas: String
        var sidebar: String
        var raised: String
        var separator: String
        var terminalBackground: String
        var terminalForeground: String
        var terminalSelection: String
        var ansiAnchors: [String]

        fileprivate func normalized(fallback: Variant) -> Variant {
            Variant(
                accent: normalizedColor(accent, fallback: fallback.accent),
                canvas: normalizedColor(canvas, fallback: fallback.canvas),
                sidebar: normalizedColor(sidebar, fallback: fallback.sidebar),
                raised: normalizedColor(raised, fallback: fallback.raised),
                separator: normalizedColor(separator, fallback: fallback.separator),
                terminalBackground: normalizedColor(
                    terminalBackground,
                    fallback: fallback.terminalBackground
                ),
                terminalForeground: normalizedColor(
                    terminalForeground,
                    fallback: fallback.terminalForeground
                ),
                terminalSelection: normalizedColor(
                    terminalSelection,
                    fallback: fallback.terminalSelection
                ),
                ansiAnchors: (0..<6).map { index in
                    guard ansiAnchors.indices.contains(index) else {
                        return fallback.ansiAnchors[index]
                    }
                    return normalizedColor(ansiAnchors[index], fallback: fallback.ansiAnchors[index])
                }
            )
        }

        private func normalizedColor(_ value: String, fallback: String) -> String {
            ThemeColorMath.normalizedHex(value) ?? fallback
        }
    }

    var name: String
    var light: Variant
    var dark: Variant

    static let `default` = CustomThemeConfiguration(
        name: "Custom Theme",
        light: Variant(
            accent: "#2563A6",
            canvas: "#F2F5FA",
            sidebar: "#FAFCFF",
            raised: "#E7EDF6",
            separator: "#CED7E5",
            terminalBackground: "#F8FAFD",
            terminalForeground: "#26354A",
            terminalSelection: "#CCDCF2",
            ansiAnchors: ["#A83E4D", "#397048", "#806200", "#35659B", "#775098", "#267179"]
        ),
        dark: Variant(
            accent: "#70B7FF",
            canvas: "#101722",
            sidebar: "#151E2B",
            raised: "#1D2938",
            separator: "#33445A",
            terminalBackground: "#0B111A",
            terminalForeground: "#D8E2F0",
            terminalSelection: "#24476B",
            ansiAnchors: ["#F47D8A", "#78C98B", "#E6C869", "#7DB5F0", "#C89BE8", "#6BC8CF"]
        )
    )

    func normalized() -> CustomThemeConfiguration {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return CustomThemeConfiguration(
            name: String((trimmedName.isEmpty ? Self.default.name : trimmedName).prefix(48)),
            light: light.normalized(fallback: Self.default.light),
            dark: dark.normalized(fallback: Self.default.dark)
        )
    }

    var definition: AppThemeDefinition {
        AppThemeDefinition(
            id: .custom,
            nameKey: name,
            light: InterfacePalette(
                accent: light.accent,
                canvas: light.canvas,
                sidebar: light.sidebar,
                raised: light.raised,
                separator: light.separator
            ),
            dark: InterfacePalette(
                accent: dark.accent,
                canvas: dark.canvas,
                sidebar: dark.sidebar,
                raised: dark.raised,
                separator: dark.separator
            ),
            terminalLight: TerminalPaletteSpecification(
                background: light.terminalBackground,
                foreground: light.terminalForeground,
                selection: light.terminalSelection,
                anchors: light.ansiAnchors,
                enforcesMinimumContrast: false
            ),
            terminalDark: TerminalPaletteSpecification(
                background: dark.terminalBackground,
                foreground: dark.terminalForeground,
                selection: dark.terminalSelection,
                anchors: dark.ansiAnchors,
                enforcesMinimumContrast: false
            )
        )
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
        ),
        definition(
            .nord, "Nord Frost",
            light: ["#3B5E8C", "#ECEFF4", "#F7F9FC", "#E1E6ED", "#C5CDD8"],
            dark: ["#8FBCFF", "#242933", "#2E3440", "#394150", "#4C566A"],
            terminalLight: ["#F4F6FA", "#2E3440", "#D6E1F0"],
            terminalDark: ["#20242D", "#E5E9F0", "#3B4C66"],
            lightAnchors: ["#98384A", "#3C6B45", "#745B00", "#3B5E8C", "#6B4F8A", "#2F6F73"],
            darkAnchors: ["#FF8A94", "#A3D977", "#F2D37C", "#91B7FF", "#D4A6FF", "#79D9DC"]
        ),
        definition(
            .solarized, "Solarized",
            light: ["#1D6F86", "#F5EFD9", "#FDF8E7", "#EAE2C9", "#D3CAB1"],
            dark: ["#67D2E4", "#002B36", "#073642", "#0C4452", "#285763"],
            terminalLight: ["#FDF6E3", "#40565E", "#D9E2D6"],
            terminalDark: ["#00252E", "#D3DFDC", "#155260"],
            lightAnchors: ["#A23C32", "#4F6F00", "#7A5C00", "#386A9C", "#76508C", "#1C6F70"],
            darkAnchors: ["#FF7B70", "#9DD35F", "#E6C76A", "#7DB9E8", "#D59BE8", "#63CED0"]
        ),
        definition(
            .dracula, "Dracula",
            light: ["#6C45A0", "#F7F3FA", "#FEFBFF", "#ECE4F2", "#D7CBE1"],
            dark: ["#BD93F9", "#282A36", "#303341", "#3A3D4D", "#55596C"],
            terminalLight: ["#FAF8FC", "#342E3D", "#E4D7F0"],
            terminalDark: ["#22232E", "#F8F8F2", "#514469"],
            lightAnchors: ["#A83D55", "#3F7049", "#806000", "#46649B", "#744891", "#267078"],
            darkAnchors: ["#FF707A", "#70E08B", "#F1D875", "#8BCDF3", "#D5A6FF", "#74E3E6"]
        ),
        definition(
            .tokyoNight, "Tokyo Night",
            light: ["#34548A", "#F0F3FA", "#FAFBFF", "#E4E9F4", "#CBD3E3"],
            dark: ["#7AA2F7", "#1A1B26", "#202334", "#292D42", "#414868"],
            terminalLight: ["#F4F6FB", "#273248", "#D4DEF2"],
            terminalDark: ["#161722", "#C0CAF5", "#30446C"],
            lightAnchors: ["#A23D4D", "#3E704B", "#7A6000", "#34548A", "#765092", "#266D78"],
            darkAnchors: ["#F7768E", "#9ECE6A", "#E0C46C", "#7AA2F7", "#BB9AF7", "#7DCFFF"]
        )
    ]

    static let ocean = all[0]

    static func definition(for id: AppThemeID) -> AppThemeDefinition {
        if id == .custom { return CustomThemeConfiguration.default.definition }
        return all.first(where: { $0.id == id }) ?? ocean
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
    // Resolved once at construction; the contrast search must never run per
    // `accent(for:)` call — list-row selection and drag frames read it.
    private let accentHexLight: String
    private let accentHexDark: String

    init(definition: AppThemeDefinition = AppThemeRegistry.ocean, customAccentHex: String? = nil) {
        self.definition = definition
        let normalized = ThemeColorMath.normalizedHex(customAccentHex)
        self.customAccentHex = normalized
        accentHexLight = Self.resolveAccentHex(definition: definition, customAccentHex: normalized, scheme: .light)
        accentHexDark = Self.resolveAccentHex(definition: definition, customAccentHex: normalized, scheme: .dark)
    }

    func accentHex(for scheme: ColorScheme) -> String {
        scheme == .dark ? accentHexDark : accentHexLight
    }

    private static func resolveAccentHex(
        definition: AppThemeDefinition, customAccentHex: String?, scheme: ColorScheme
    ) -> String {
        let palette = definition.interfacePalette(for: scheme)
        let requestedAccent = customAccentHex ?? palette.accent
        guard customAccentHex != nil || definition.id == .custom else { return requestedAccent }
        return ThemeColorMath.accessibleAccent(
            requestedAccent,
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
        accent(for: scheme).opacity(scheme == .dark ? 0.16 : 0.10)
    }

    func selectionHoverFill(for scheme: ColorScheme) -> Color {
        accent(for: scheme).opacity(scheme == .dark ? 0.20 : 0.13)
    }

    func selectionPressedFill(for scheme: ColorScheme) -> Color {
        accent(for: scheme).opacity(scheme == .dark ? 0.24 : 0.16)
    }

    func fieldFill(for scheme: ColorScheme) -> Color {
        scheme == .dark ? Color.black.opacity(0.20) : Color.white.opacity(0.90)
    }

    func hoverFill(for scheme: ColorScheme) -> Color {
        scheme == .dark ? Color.white.opacity(0.07) : Color.black.opacity(0.045)
    }

    func pressedFill(for scheme: ColorScheme) -> Color {
        scheme == .dark ? Color.white.opacity(0.11) : Color.black.opacity(0.075)
    }

    func panelFill(for scheme: ColorScheme) -> Color {
        sidebarBackground(for: scheme)
    }

    func selectedBorder(for scheme: ColorScheme) -> Color {
        accent(for: scheme).opacity(scheme == .dark ? 0.72 : 0.62)
    }

    func focusRing(for scheme: ColorScheme) -> Color {
        accent(for: scheme).opacity(0.82)
    }

    func mutedSeparator(for scheme: ColorScheme) -> Color {
        separator(for: scheme).opacity(scheme == .dark ? 0.68 : 0.76)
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
        ThemeColorCache.color(hex)
    }
}

/// Hex parsing plus NSColor/Color construction showed up on every surface of
/// every body pass; theme palettes are a small closed set, so cache them.
enum ThemeColorCache {
    private static let cache = OSAllocatedUnfairLock<[String: Color]>(initialState: [:])

    static func color(_ hex: String) -> Color {
        if let cached = cache.withLock({ $0[hex] }) { return cached }
        let resolved = Color(nsColor: NSColor(terminalHex: hex) ?? .systemPink)
        cache.withLock { store in
            if store.count > 1_024 { store.removeAll(keepingCapacity: true) }
            store[hex] = resolved
        }
        return resolved
    }
}

@MainActor @Observable
final class AppearanceController {
    static let themeKey = "appearance.themeID"
    static let modeKey = "appearance.mode"
    static let customAccentKey = "appearance.customAccentHex"
    static let customThemeKey = "appearance.customTheme"
    static let backgroundOpacityKey = "terminalBackgroundOpacity"
    static let backgroundImagePathKey = "terminalBackgroundImagePath"
    static let backgroundImageOpacityKey = "terminalBackgroundImageOpacity"
    static let backgroundImageModeKey = "terminalBackgroundImageMode"
    static let backgroundBlurEnabledKey = "terminalBackgroundBlurEnabled"
    /// Legacy continuous-strength preference, migrated once to the boolean
    /// public-AppKit-only backdrop setting.
    static let backgroundBlurKey = "terminalBackgroundBlur"
    static let minimumBackgroundOpacity = 0.2

    private let defaults: UserDefaults
    var themeID: AppThemeID {
        didSet {
            defaults.set(themeID.rawValue, forKey: Self.themeKey)
            rebuildTheme()
        }
    }
    var mode: AppAppearanceMode { didSet { defaults.set(mode.rawValue, forKey: Self.modeKey) } }
    private(set) var customAccentHex: String? { didSet { rebuildTheme() } }
    private(set) var customThemeConfiguration: CustomThemeConfiguration { didSet { rebuildTheme() } }
    private(set) var backgroundOpacity: Double
    private(set) var backgroundImagePath: String?
    private(set) var backgroundImageOpacity: Double
    private(set) var backgroundImageMode: TerminalBackgroundImageMode
    /// Fixed-strength, behind-window system backdrop. It intentionally has no
    /// continuous intensity: fading an effect view also fades/composites its
    /// descendants and made terminal glyphs appear soft.
    private(set) var backgroundBlurEnabled: Bool

    // Stored, not computed: theme values are read by essentially every view,
    // and rebuilding (with the accent contrast search) per access was a
    // measurable body-pass cost. All mutations funnel through the didSets.
    private(set) var theme = SunShellTheme()
    private(set) var themeDefinitions: [AppThemeDefinition] = AppThemeRegistry.all
    /// Fires after any theme- or opacity-affecting mutation so dependents
    /// (e.g. the stored terminal appearance profile) stay in sync.
    @ObservationIgnored var onAppearanceChanged: (() -> Void)?

    private func rebuildTheme() {
        let definition = themeID == .custom
            ? customThemeConfiguration.definition
            : AppThemeRegistry.definition(for: themeID)
        theme = SunShellTheme(definition: definition, customAccentHex: customAccentHex)
        themeDefinitions = AppThemeRegistry.all + [customThemeConfiguration.definition]
        onAppearanceChanged?()
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        themeID = defaults.string(forKey: Self.themeKey).flatMap(AppThemeID.init(rawValue:)) ?? .ocean
        mode = defaults.string(forKey: Self.modeKey).flatMap(AppAppearanceMode.init(rawValue:)) ?? .system
        customAccentHex = ThemeColorMath.normalizedHex(defaults.string(forKey: Self.customAccentKey))
        customThemeConfiguration = Self.loadCustomTheme(from: defaults)
        backgroundOpacity = Self.normalizedBackgroundOpacity(
            defaults.object(forKey: Self.backgroundOpacityKey) as? Double ?? 1
        )
        backgroundImagePath = Self.validBackgroundImagePath(
            defaults.string(forKey: Self.backgroundImagePathKey)
        )
        backgroundImageOpacity = Self.normalizedImageOpacity(
            defaults.object(forKey: Self.backgroundImageOpacityKey) as? Double ?? 1
        )
        backgroundImageMode = defaults.string(forKey: Self.backgroundImageModeKey)
            .flatMap(TerminalBackgroundImageMode.init(rawValue:)) ?? .fill
        if defaults.object(forKey: Self.backgroundBlurEnabledKey) != nil {
            backgroundBlurEnabled = defaults.bool(forKey: Self.backgroundBlurEnabledKey)
        } else {
            backgroundBlurEnabled = Self.migratedBackgroundBlurEnabled(
                defaults.object(forKey: Self.backgroundBlurKey)
            )
        }
        defaults.set(themeID.rawValue, forKey: Self.themeKey)
        defaults.set(mode.rawValue, forKey: Self.modeKey)
        if let customAccentHex { defaults.set(customAccentHex, forKey: Self.customAccentKey) }
        else { defaults.removeObject(forKey: Self.customAccentKey) }
        persistCustomTheme()
        defaults.set(backgroundOpacity, forKey: Self.backgroundOpacityKey)
        if let backgroundImagePath {
            defaults.set(backgroundImagePath, forKey: Self.backgroundImagePathKey)
        } else {
            defaults.removeObject(forKey: Self.backgroundImagePathKey)
        }
        defaults.set(backgroundImageOpacity, forKey: Self.backgroundImageOpacityKey)
        defaults.set(backgroundImageMode.rawValue, forKey: Self.backgroundImageModeKey)
        defaults.set(backgroundBlurEnabled, forKey: Self.backgroundBlurEnabledKey)
        defaults.removeObject(forKey: Self.backgroundBlurKey)
        // Property observers do not fire during init assignments.
        rebuildTheme()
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

    func setCustomTheme(_ configuration: CustomThemeConfiguration, select: Bool = true) {
        customThemeConfiguration = configuration.normalized()
        persistCustomTheme()
        if select { selectTheme(.custom) }
    }

    func resetCustomTheme(select: Bool = true) {
        setCustomTheme(.default, select: select)
    }

    func setBackgroundOpacity(_ opacity: Double) {
        backgroundOpacity = Self.normalizedBackgroundOpacity(opacity)
        defaults.set(backgroundOpacity, forKey: Self.backgroundOpacityKey)
        onAppearanceChanged?()
    }

    func setBackgroundImage(_ sourceURL: URL) throws {
        let isAccessing = sourceURL.startAccessingSecurityScopedResource()
        defer {
            if isAccessing { sourceURL.stopAccessingSecurityScopedResource() }
        }
        guard NSImage(contentsOf: sourceURL) != nil else {
            throw TerminalBackgroundImageError.invalidImage
        }

        let fileManager = FileManager.default
        let directory = try Self.backgroundImageDirectory(fileManager: fileManager)
        let pathExtension = sourceURL.pathExtension.isEmpty ? "image" : sourceURL.pathExtension.lowercased()
        let destination = directory.appendingPathComponent(
            "terminal-background-\(UUID().uuidString).\(pathExtension)",
            isDirectory: false
        )
        if sourceURL.standardizedFileURL != destination.standardizedFileURL {
            let temporary = directory.appendingPathComponent(
                ".terminal-background-\(UUID().uuidString).\(pathExtension)",
                isDirectory: false
            )
            try fileManager.copyItem(at: sourceURL, to: temporary)
            do {
                if fileManager.fileExists(atPath: destination.path) {
                    try fileManager.removeItem(at: destination)
                }
                try fileManager.moveItem(at: temporary, to: destination)
            } catch {
                try? fileManager.removeItem(at: temporary)
                throw error
            }
        }

        if let previousPath = backgroundImagePath, previousPath != destination.path {
            Self.removeManagedBackgroundImage(atPath: previousPath, fileManager: fileManager)
        }
        backgroundImagePath = destination.path
        defaults.set(destination.path, forKey: Self.backgroundImagePathKey)
    }

    func removeBackgroundImage() {
        if let backgroundImagePath {
            Self.removeManagedBackgroundImage(atPath: backgroundImagePath, fileManager: .default)
        }
        backgroundImagePath = nil
        defaults.removeObject(forKey: Self.backgroundImagePathKey)
    }

    func setBackgroundImageOpacity(_ opacity: Double) {
        backgroundImageOpacity = Self.normalizedImageOpacity(opacity)
        defaults.set(backgroundImageOpacity, forKey: Self.backgroundImageOpacityKey)
    }

    func setBackgroundImageMode(_ mode: TerminalBackgroundImageMode) {
        backgroundImageMode = mode
        defaults.set(mode.rawValue, forKey: Self.backgroundImageModeKey)
    }

    func setBackgroundBlurEnabled(_ enabled: Bool) {
        backgroundBlurEnabled = enabled
        defaults.set(enabled, forKey: Self.backgroundBlurEnabledKey)
    }

    private static func loadCustomTheme(from defaults: UserDefaults) -> CustomThemeConfiguration {
        guard let data = defaults.data(forKey: customThemeKey),
              let decoded = try? JSONDecoder().decode(CustomThemeConfiguration.self, from: data) else {
            return .default
        }
        return decoded.normalized()
    }

    private static func normalizedBackgroundOpacity(_ opacity: Double) -> Double {
        guard opacity.isFinite else { return 1 }
        return min(1, max(minimumBackgroundOpacity, opacity))
    }

    private static func normalizedImageOpacity(_ opacity: Double) -> Double {
        guard opacity.isFinite else { return 1 }
        return min(1, max(0.1, opacity))
    }

    private static func migratedBackgroundBlurEnabled(_ legacyValue: Any?) -> Bool {
        guard let number = legacyValue as? NSNumber else { return false }
        let value = number.doubleValue
        return value.isFinite && value > 0
    }

    /// Existence check only: decoding the image here ran synchronously during
    /// app launch. Full validation happens on the async load; an unreadable
    /// file simply renders no background image.
    private static func validBackgroundImagePath(_ path: String?) -> String? {
        guard let path, FileManager.default.fileExists(atPath: path) else { return nil }
        return path
    }

    private static func backgroundImageDirectory(fileManager: FileManager) throws -> URL {
        guard let root = fileManager.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first else {
            throw TerminalBackgroundImageError.storageUnavailable
        }
        let directory = root
            .appendingPathComponent("SunShell", isDirectory: true)
            .appendingPathComponent("Appearance", isDirectory: true)
        try fileManager.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        return directory
    }

    private static func removeManagedBackgroundImage(atPath path: String, fileManager: FileManager) {
        guard let directory = try? backgroundImageDirectory(fileManager: fileManager),
              URL(fileURLWithPath: path).deletingLastPathComponent().standardizedFileURL
                == directory.standardizedFileURL else { return }
        try? fileManager.removeItem(atPath: path)
    }

    private func persistCustomTheme() {
        guard let data = try? JSONEncoder().encode(customThemeConfiguration) else { return }
        defaults.set(data, forKey: Self.customThemeKey)
    }
}

private enum TerminalBackgroundImageError: LocalizedError {
    case invalidImage
    case storageUnavailable

    var errorDescription: String? {
        switch self {
        case .invalidImage:
            String(localized: "The selected file is not a supported image.")
        case .storageUnavailable:
            String(localized: "The background image storage folder is unavailable.")
        }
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

    /// Preserves a theme color when it already meets the requested contrast.
    /// Otherwise, searches both lightness directions and returns the closest
    /// same-hue result. This keeps named terminal palettes recognizable while
    /// repairing colors that become unreadable against a light or dark canvas.
    static func colorWithMinimumContrast(
        _ color: String,
        against background: String,
        minimum: Double
    ) -> String {
        guard let normalized = normalizedHex(color),
              let base = rgb(normalized),
              rgb(background) != nil else {
            return normalizedHex(color) ?? "#000000"
        }
        guard contrastRatio(normalized, background) < minimum else {
            return normalized
        }

        let hsl = base.hsl
        var best: (distance: Double, value: String)?
        for step in 0...200 {
            let progress = Double(step) / 200
            for lightness in [
                hsl.lightness * (1 - progress),
                hsl.lightness + (1 - hsl.lightness) * progress
            ] {
                let candidate = hex(RGB(
                    hue: hsl.hue,
                    saturation: hsl.saturation,
                    lightness: lightness
                ))
                guard contrastRatio(candidate, background) >= minimum else {
                    continue
                }
                let distance = abs(lightness - hsl.lightness)
                if let current = best {
                    if distance < current.distance {
                        best = (distance, candidate)
                    }
                } else {
                    best = (distance, candidate)
                }
            }
            if best != nil { break }
        }
        return best?.value ?? (
            contrastRatio("#FFFFFF", background) >= contrastRatio("#000000", background)
                ? "#FFFFFF" : "#000000"
        )
    }

    /// The contrast search costs ~100 candidate conversions; memoize it so
    /// repeated theme construction (settings previews, custom accents) stays
    /// off the hot path. Inputs are tiny hex strings, so the cache is bounded
    /// in practice; it is cleared wholesale if it ever grows unexpectedly.
    private static let accentCache = OSAllocatedUnfairLock<[String: String]>(initialState: [:])

    static func accessibleAccent(_ accent: String, backgrounds: [String], scheme: ColorScheme) -> String {
        let cacheKey = "\(accent)|\(backgrounds.joined(separator: ","))|\(scheme == .dark ? "d" : "l")"
        if let cached = accentCache.withLock({ $0[cacheKey] }) { return cached }
        let result = computeAccessibleAccent(accent, backgrounds: backgrounds, scheme: scheme)
        accentCache.withLock { cache in
            if cache.count > 512 { cache.removeAll(keepingCapacity: true) }
            cache[cacheKey] = result
        }
        return result
    }

    private static func computeAccessibleAccent(
        _ accent: String, backgrounds: [String], scheme: ColorScheme
    ) -> String {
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
    static let sidebarMinimum: CGFloat = 220
    static let sidebarIdeal: CGFloat = 252
    static let sidebarMaximum: CGFloat = 340
    static let inspectorMinimum: CGFloat = 300
    static let inspectorIdeal: CGFloat = 336
    static let inspectorMaximum: CGFloat = 480
    static let consoleNavigationWidth: CGFloat = 224
    static let consoleInspectorWidth: CGFloat = 368
    static let readableContentMaximum: CGFloat = 1_120
    static let pageHeaderHeight: CGFloat = 64
    static let filterBarHeight: CGFloat = 44
    static let tabBarHeight: CGFloat = 38
    static let tabItemHeight: CGFloat = 28
    static let paneHeaderHeight: CGFloat = 30
    static let navigationRowHeight: CGFloat = 34
    static let compactRowHeight: CGFloat = 44
    static let standardControlHeight: CGFloat = 32
    static let iconButtonSize: CGFloat = 28
    static let compactIconButtonSize: CGFloat = 24
    static let cornerRadius: CGFloat = 7
    static let cardCornerRadius: CGFloat = 9
    static let prominentCornerRadius: CGFloat = 11
    static let terminalCanvasInset: CGFloat = 8
    static let terminalCanvasCornerRadius: CGFloat = 8
    static let terminalPaneSpacing: CGFloat = 8
    static let terminalSplitRuleThickness: CGFloat = 1
    static let controlHeight: CGFloat = standardControlHeight
    static let sectionSpacing: CGFloat = 12
    static let formLabelWidth: CGFloat = 132
}

enum SunShellSpacing {
    static let xSmall: CGFloat = 4
    static let small: CGFloat = 6
    static let regular: CGFloat = 8
    static let medium: CGFloat = 12
    static let large: CGFloat = 16
    static let xLarge: CGFloat = 20
    static let page: CGFloat = 24
}

enum SunShellMotionTokens {
    static let hoverIn = 0.14
    static let hoverOut = 0.12
    static let press = 0.08
    static let selection = 0.13
    static let rowPressedScale = 0.995
    static let iconPressedScale = 0.98
}

enum SunShellInteractiveState: Equatable {
    case normal
    case hovered
    case pressed
    case selected
    case selectedHovered
    case focused
    case disabled
}

enum SunShellInteractiveRole {
    case sidebar
    case row
    case card
    case control
    case icon

    var cornerRadius: CGFloat {
        switch self {
        case .sidebar: 7
        case .row: 6
        case .card: LayoutMetrics.cornerRadius
        case .control: LayoutMetrics.cornerRadius
        case .icon: 6
        }
    }
}

struct SunShellInteractiveButtonStyle: ButtonStyle {
    var role: SunShellInteractiveRole = .control
    var selected = false

    func makeBody(configuration: Configuration) -> some View {
        SunShellInteractiveButtonBody(
            configuration: configuration,
            role: role,
            selected: selected
        )
    }
}

private struct SunShellInteractiveButtonBody: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.isFocused) private var isFocused
    @Environment(\.sunShellTheme) private var theme
    @State private var hovering = false
    @State private var cursorIsPushed = false
    let configuration: ButtonStyle.Configuration
    let role: SunShellInteractiveRole
    let selected: Bool

    var body: some View {
        configuration.label
            .contentShape(Rectangle())
            .background(fill, in: shape)
            .overlay { border }
            .brightness(iconBrightness)
            .opacity(isEnabled ? 1 : 0.62)
            .scaleEffect(pressedScale)
            .animation(colorAnimation, value: state)
            .animation(pressAnimation, value: configuration.isPressed)
            .onHover(perform: updateHover)
            .onChange(of: isEnabled) { _, enabled in
                if !enabled { clearPointerCursor() }
            }
            .onDisappear(perform: clearPointerCursor)
    }

    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: role.cornerRadius, style: .continuous)
    }

    private var state: SunShellInteractiveState {
        guard isEnabled else { return .disabled }
        if configuration.isPressed { return .pressed }
        if isFocused { return .focused }
        if selected { return hovering ? .selectedHovered : .selected }
        return hovering ? .hovered : .normal
    }

    private var fill: Color {
        switch state {
        case .pressed:
            return selected
                ? theme.selectionPressedFill(for: colorScheme)
                : theme.pressedFill(for: colorScheme)
        case .selected:
            return theme.selectionFill(for: colorScheme)
        case .selectedHovered, .focused:
            return selected
                ? theme.selectionHoverFill(for: colorScheme)
                : theme.hoverFill(for: colorScheme)
        case .hovered:
            return theme.hoverFill(for: colorScheme)
        case .normal, .disabled:
            return .clear
        }
    }

    @ViewBuilder private var border: some View {
        if selected || isFocused {
            shape.stroke(
                isFocused ? theme.focusRing(for: colorScheme) : theme.selectedBorder(for: colorScheme),
                lineWidth: isFocused ? 1 : 0.75
            )
            .allowsHitTesting(false)
        } else if hovering && isEnabled {
            shape.stroke(theme.separator(for: colorScheme).opacity(0.7), lineWidth: 0.5)
                .allowsHitTesting(false)
        }
    }

    private var iconBrightness: Double {
        guard role == .icon, hovering, isEnabled else { return 0 }
        return colorScheme == .dark ? 0.10 : -0.04
    }

    private var pressedScale: CGFloat {
        guard configuration.isPressed, !reduceMotion else { return 1 }
        return role == .icon
            ? SunShellMotionTokens.iconPressedScale
            : SunShellMotionTokens.rowPressedScale
    }

    private var colorAnimation: Animation? {
        .easeOut(duration: hovering ? SunShellMotionTokens.hoverIn : SunShellMotionTokens.hoverOut)
    }

    private var pressAnimation: Animation? {
        reduceMotion ? nil : .easeOut(duration: SunShellMotionTokens.press)
    }

    private func updateHover(_ hovering: Bool) {
        self.hovering = hovering && isEnabled
        if hovering && isEnabled && !cursorIsPushed {
            NSCursor.pointingHand.push()
            cursorIsPushed = true
        } else if (!hovering || !isEnabled) && cursorIsPushed {
            NSCursor.pop()
            cursorIsPushed = false
        }
    }

    private func clearPointerCursor() {
        guard cursorIsPushed else { return }
        NSCursor.pop()
        cursorIsPushed = false
    }
}

private struct SunShellInteractiveRowModifier: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.isFocused) private var isFocused
    @Environment(\.sunShellTheme) private var theme
    @GestureState private var pressing = false
    @State private var hovering = false
    @State private var cursorIsPushed = false
    let selected: Bool
    let cornerRadius: CGFloat

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        content
            .contentShape(Rectangle())
            .background(fill, in: shape)
            .overlay {
                if selected || isFocused {
                    shape.stroke(
                        isFocused
                            ? theme.focusRing(for: colorScheme)
                            : theme.selectedBorder(for: colorScheme),
                        lineWidth: isFocused ? 1 : 0.75
                    )
                    .allowsHitTesting(false)
                } else if hovering && isEnabled {
                    shape.stroke(theme.separator(for: colorScheme).opacity(0.7), lineWidth: 0.5)
                        .allowsHitTesting(false)
                }
            }
            .scaleEffect(pressing && !reduceMotion ? SunShellMotionTokens.rowPressedScale : 1)
            .animation(
                .easeOut(duration: hovering
                    ? SunShellMotionTokens.hoverIn : SunShellMotionTokens.hoverOut),
                value: hovering
            )
            .animation(
                reduceMotion ? nil : .easeOut(duration: SunShellMotionTokens.press),
                value: pressing
            )
            .onHover(perform: updateHover)
            .simultaneousGesture(
                DragGesture(minimumDistance: 0)
                    .updating($pressing) { _, state, _ in state = isEnabled }
            )
            .onChange(of: isEnabled) { _, enabled in
                if !enabled { clearPointerCursor() }
            }
            .onDisappear(perform: clearPointerCursor)
    }

    private var fill: Color {
        guard isEnabled else { return .clear }
        if pressing {
            return selected
                ? theme.selectionPressedFill(for: colorScheme)
                : theme.pressedFill(for: colorScheme)
        }
        if selected {
            return hovering
                ? theme.selectionHoverFill(for: colorScheme)
                : theme.selectionFill(for: colorScheme)
        }
        return hovering ? theme.hoverFill(for: colorScheme) : .clear
    }

    private func updateHover(_ hovering: Bool) {
        self.hovering = hovering && isEnabled
        if hovering && isEnabled && !cursorIsPushed {
            NSCursor.pointingHand.push()
            cursorIsPushed = true
        } else if (!hovering || !isEnabled) && cursorIsPushed {
            NSCursor.pop()
            cursorIsPushed = false
        }
    }

    private func clearPointerCursor() {
        guard cursorIsPushed else { return }
        NSCursor.pop()
        cursorIsPushed = false
    }
}

extension View {
    func sunShellInteractiveRow(
        selected: Bool = false,
        cornerRadius: CGFloat = SunShellInteractiveRole.row.cornerRadius
    ) -> some View {
        modifier(SunShellInteractiveRowModifier(selected: selected, cornerRadius: cornerRadius))
    }
}

private struct SunShellCursorModifier: ViewModifier {
    @State private var cursorIsPushed = false
    let cursor: NSCursor
    let enabled: Bool

    func body(content: Content) -> some View {
        content
            .onHover(perform: updateHover)
            .onChange(of: enabled) { _, enabled in
                if !enabled { clearCursor() }
            }
            .onDisappear(perform: clearCursor)
    }

    private func updateHover(_ hovering: Bool) {
        if hovering && enabled && !cursorIsPushed {
            cursor.push()
            cursorIsPushed = true
        } else if (!hovering || !enabled) && cursorIsPushed {
            NSCursor.pop()
            cursorIsPushed = false
        }
    }

    private func clearCursor() {
        guard cursorIsPushed else { return }
        NSCursor.pop()
        cursorIsPushed = false
    }
}

extension View {
    func sunShellCursor(_ cursor: NSCursor, enabled: Bool = true) -> some View {
        modifier(SunShellCursorModifier(cursor: cursor, enabled: enabled))
    }
}

private struct SunShellSearchSurfaceModifier: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.sunShellTheme) private var theme
    @State private var hovering = false
    let focused: Bool

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(
            cornerRadius: LayoutMetrics.cornerRadius,
            style: .continuous
        )
        content
            .background(theme.fieldFill(for: colorScheme), in: shape)
            .overlay {
                shape.stroke(
                    focused
                        ? theme.focusRing(for: colorScheme)
                        : hovering
                        ? theme.separator(for: colorScheme).opacity(0.9)
                        : theme.separator(for: colorScheme),
                    lineWidth: focused ? 1 : 0.5
                )
                .allowsHitTesting(false)
            }
            .animation(
                reduceMotion ? nil : .easeOut(duration: hovering
                    ? SunShellMotionTokens.hoverIn : SunShellMotionTokens.hoverOut),
                value: hovering
            )
            .animation(
                reduceMotion ? nil : .easeOut(duration: SunShellMotionTokens.selection),
                value: focused
            )
            .onHover { hovering = $0 }
    }
}

extension View {
    func sunShellSearchSurface(focused: Bool) -> some View {
        modifier(SunShellSearchSurfaceModifier(focused: focused))
    }
}

enum SunShellSurfaceLevel { case base, panel, raised, field, selected }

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
        case .panel: theme.panelFill(for: colorScheme)
        case .raised: theme.raisedFill(for: colorScheme)
        case .field: theme.fieldFill(for: colorScheme)
        case .selected: theme.selectionFill(for: colorScheme)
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
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(tint)
            .padding(.horizontal, 7).frame(height: 20)
            .background(tint.opacity(colorScheme == .dark ? 0.13 : 0.10), in: Capsule())
    }
}

struct SunShellIconButton: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.sunShellTheme) private var theme
    let symbol: String
    let help: LocalizedStringKey
    var tint: Color = .secondary
    var selected = false
    var prominent = false
    var size = LayoutMetrics.iconButtonSize
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: size <= LayoutMetrics.compactIconButtonSize ? 10 : 11,
                              weight: .medium))
                .frame(width: size, height: size)
        }
        .buttonStyle(SunShellInteractiveButtonStyle(role: .icon, selected: selected || prominent))
        .foregroundStyle(prominent ? Color.white : tint)
        .background(prominent ? theme.accent(for: colorScheme) : .clear,
                    in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        .help(help)
        .accessibilityLabel(help)
    }
}

struct SunShellIconMenu<Content: View>: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.sunShellTheme) private var theme
    let symbol: String
    let help: LocalizedStringKey
    var tint: Color = .secondary
    var selected = false
    var prominent = false
    var size = LayoutMetrics.iconButtonSize
    @ViewBuilder let content: Content

    init(
        symbol: String,
        help: LocalizedStringKey,
        tint: Color = .secondary,
        selected: Bool = false,
        prominent: Bool = false,
        size: CGFloat = LayoutMetrics.iconButtonSize,
        @ViewBuilder content: () -> Content
    ) {
        self.symbol = symbol
        self.help = help
        self.tint = tint
        self.selected = selected
        self.prominent = prominent
        self.size = size
        self.content = content()
    }

    var body: some View {
        Menu {
            content
        } label: {
            Image(systemName: symbol)
                .font(.system(size: size <= LayoutMetrics.compactIconButtonSize ? 10 : 11,
                              weight: .medium))
                .frame(width: size, height: size)
        }
        .menuStyle(.borderlessButton)
        .buttonStyle(SunShellInteractiveButtonStyle(role: .icon, selected: selected || prominent))
        .menuIndicator(.hidden)
        .fixedSize()
        .foregroundStyle(prominent ? Color.white : tint)
        .background(prominent ? theme.accent(for: colorScheme) : .clear,
                    in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        .help(help)
        .accessibilityLabel(help)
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

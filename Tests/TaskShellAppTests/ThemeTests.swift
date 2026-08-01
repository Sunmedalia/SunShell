import AppKit
import Foundation
import SwiftUI
import Testing
@testable import TaskShellApp
import TaskShellCore

@Test func themeRegistryContainsTenCompleteAccessibleThemes() {
    #expect(AppThemeRegistry.all.count == 10)
    #expect(Set(AppThemeRegistry.all.map(\.id)).count == 10)

    for definition in AppThemeRegistry.all {
        let theme = SunShellTheme(definition: definition)
        for scheme in [ColorScheme.light, .dark] {
            let interface = definition.interfacePalette(for: scheme)
            let interfaceColors = [
                interface.accent, interface.canvas, interface.sidebar, interface.raised, interface.separator
            ]
            #expect(interfaceColors.allSatisfy { ThemeColorMath.normalizedHex($0) != nil })
            #expect(ThemeColorMath.contrastRatio(interface.accent, interface.canvas) >= 3)

            let terminal = theme.terminalTheme(for: scheme)
            #expect(terminal.palette.count == 16)
            #expect(terminal.palette.allSatisfy { ThemeColorMath.normalizedHex($0) != nil })
            #expect(ThemeColorMath.contrastRatio(terminal.foreground, terminal.background) >= 7)
            if let cursor = terminal.cursor {
                #expect(ThemeColorMath.contrastRatio(cursor, terminal.background) >= 3)
            } else {
                Issue.record("Preset terminal theme is missing a cursor color")
            }
            if let selectionBackground = terminal.selectionBackground {
                #expect(
                    ThemeColorMath.contrastRatio(
                        selectionBackground,
                        terminal.foreground
                    ) >= 4.5
                )
            }
            for index in Array(1...6) + Array(9...14) {
                #expect(ThemeColorMath.contrastRatio(terminal.palette[index], terminal.background) >= 4.5)
            }
        }
    }
}

@Test func customTerminalColorsRemainUserControlled() {
    var custom = CustomThemeConfiguration.default
    custom.light.terminalBackground = "#FFFFFF"
    custom.light.terminalForeground = "#EEEEEE"
    custom.light.terminalSelection = "#DDDDDD"
    custom.light.ansiAnchors = Array(repeating: "#EEEEEE", count: 6)

    let terminal = SunShellTheme(definition: custom.definition).terminalTheme(for: .light)

    #expect(terminal.background == "#FFFFFF")
    #expect(terminal.foreground == "#EEEEEE")
    #expect(terminal.selectionBackground == "#DDDDDD")
    #expect(terminal.palette[1] == "#EEEEEE")
}

@Test func contrastRepairPreservesHueAndMeetsTheRequestedRatio() {
    let repaired = ThemeColorMath.colorWithMinimumContrast(
        "#334455",
        against: "#202832",
        minimum: 7
    )

    #expect(ThemeColorMath.contrastRatio(repaired, "#202832") >= 7)
    #expect(ThemeColorMath.normalizedHex(repaired) != nil)
}

@Test func themeRegistryKeepsSpecifiedTerminalSurfaces() {
    let expected: [AppThemeID: (light: [String], dark: [String])] = [
        .ocean: (["#F7F9FC", "#243142", "#CFE8ED"], ["#080A0D", "#D1D5DB", "#164854"]),
        .amethyst: (["#FBF9FF", "#2D2638", "#E2D8F5"], ["#0F0C17", "#DDD6E8", "#3B2E55"]),
        .pine: (["#F8FBF9", "#24352E", "#D3EADF"], ["#09130F", "#D5E3DC", "#1C4B3B"]),
        .ember: (["#FCF9F4", "#382C24", "#F1DEC5"], ["#140E0A", "#E7D9CB", "#57351E"]),
        .sakura: (["#FDF9FB", "#3A2730", "#F3D7E2"], ["#160C11", "#E8D7DE", "#57283B"]),
        .graphite: (["#FAFAFA", "#252B31", "#DDE5EC"], ["#0E1012", "#D7DCE1", "#34424F"]),
        .nord: (["#F4F6FA", "#2E3440", "#D6E1F0"], ["#20242D", "#E5E9F0", "#3B4C66"]),
        .solarized: (["#FDF6E3", "#40565E", "#D9E2D6"], ["#00252E", "#D3DFDC", "#155260"]),
        .dracula: (["#FAF8FC", "#342E3D", "#E4D7F0"], ["#22232E", "#F8F8F2", "#514469"]),
        .tokyoNight: (["#F4F6FB", "#273248", "#D4DEF2"], ["#161722", "#C0CAF5", "#30446C"])
    ]

    for definition in AppThemeRegistry.all {
        guard let colors = expected[definition.id] else {
            Issue.record("Missing expected terminal colors for \(definition.id)")
            continue
        }
        #expect([
            definition.terminalLight.background,
            definition.terminalLight.foreground,
            definition.terminalLight.selection
        ] == colors.light)
        #expect([
            definition.terminalDark.background,
            definition.terminalDark.foreground,
            definition.terminalDark.selection
        ] == colors.dark)
    }
}

@MainActor
@Test func appearancePreferencesPersistAndRepairInvalidValues() throws {
    let suite = "ThemeTests.preferences.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set("missing", forKey: AppearanceController.themeKey)
    defaults.set("automatic", forKey: AppearanceController.modeKey)
    defaults.set("not-a-color", forKey: AppearanceController.customAccentKey)

    let repaired = AppearanceController(defaults: defaults)
    #expect(repaired.themeID == .ocean)
    #expect(repaired.mode == .system)
    #expect(repaired.customAccentHex == nil)
    #expect(defaults.string(forKey: AppearanceController.themeKey) == AppThemeID.ocean.rawValue)

    repaired.selectTheme(.pine)
    repaired.mode = .dark
    repaired.setCustomAccent(NSColor(srgbRed: 0.74, green: 0.12, blue: 0.48, alpha: 1))

    let restored = AppearanceController(defaults: defaults)
    #expect(restored.themeID == .pine)
    #expect(restored.mode == .dark)
    #expect(restored.customAccentHex == "#BD1F7A")
    for scheme in [ColorScheme.light, .dark] {
        let palette = restored.theme.definition.interfacePalette(for: scheme)
        let accent = restored.theme.accentHex(for: scheme)
        #expect([palette.canvas, palette.sidebar, palette.raised].allSatisfy {
            ThemeColorMath.contrastRatio(accent, $0) >= 4.5
        })
        let preset = SunShellTheme(definition: restored.theme.definition).terminalTheme(for: scheme)
        let customized = restored.theme.terminalTheme(for: scheme)
        #expect(customized.background == preset.background)
        #expect(customized.foreground == preset.foreground)
        #expect(customized.palette == preset.palette)
        #expect(customized.cursor != preset.cursor)
        #expect(customized.selectionBackground != preset.selectionBackground)
    }
}

@MainActor
@Test func customThemeAndBackgroundOpacityPersistAndRepairValues() throws {
    let suite = "ThemeTests.custom.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set(4.0, forKey: AppearanceController.backgroundOpacityKey)

    let repaired = AppearanceController(defaults: defaults)
    #expect(repaired.backgroundOpacity == 1)
    #expect(repaired.customThemeConfiguration == .default)

    var custom = CustomThemeConfiguration.default
    custom.name = "  Midnight Lab  "
    custom.dark.terminalBackground = "#010203"
    custom.light.accent = "bad-color"
    custom.dark.accent = custom.dark.canvas
    custom.dark.ansiAnchors = ["#112233"]
    repaired.setCustomTheme(custom)
    repaired.setBackgroundOpacity(0.63)

    let restored = AppearanceController(defaults: defaults)
    #expect(restored.themeID == .custom)
    #expect(restored.backgroundOpacity == 0.63)
    #expect(restored.customThemeConfiguration.name == "Midnight Lab")
    #expect(restored.customThemeConfiguration.light.accent == CustomThemeConfiguration.default.light.accent)
    #expect(restored.customThemeConfiguration.dark.terminalBackground == "#010203")
    #expect(restored.customThemeConfiguration.dark.ansiAnchors.count == 6)
    #expect(restored.theme.definition.id == .custom)
    #expect(restored.theme.definition.nameKey == "Midnight Lab")
    for scheme in [ColorScheme.light, .dark] {
        let palette = restored.theme.definition.interfacePalette(for: scheme)
        #expect([palette.canvas, palette.sidebar, palette.raised].allSatisfy {
            ThemeColorMath.contrastRatio(restored.theme.accentHex(for: scheme), $0) >= 4.5
        })
    }

    restored.setBackgroundOpacity(0)
    #expect(restored.backgroundOpacity == AppearanceController.minimumBackgroundOpacity)
}

@MainActor
@Test func backgroundBlurMigratesToBooleanPreferenceAndPersists() throws {
    let suite = "ThemeTests.blur.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set(0.4, forKey: AppearanceController.backgroundBlurKey)

    let migrated = AppearanceController(defaults: defaults)
    #expect(migrated.backgroundBlurEnabled)
    #expect(defaults.bool(forKey: AppearanceController.backgroundBlurEnabledKey))
    #expect(defaults.object(forKey: AppearanceController.backgroundBlurKey) == nil)

    // Default (no stored value) stays off — no visual change for existing users.
    let freshSuite = "ThemeTests.blur.fresh.\(UUID().uuidString)"
    let freshDefaults = try #require(UserDefaults(suiteName: freshSuite))
    defer { freshDefaults.removePersistentDomain(forName: freshSuite) }
    #expect(!AppearanceController(defaults: freshDefaults).backgroundBlurEnabled)

    migrated.setBackgroundBlurEnabled(false)
    let restored = AppearanceController(defaults: defaults)
    #expect(!restored.backgroundBlurEnabled)

    // Once present, the new key wins over any stale legacy value.
    defaults.set(1.0, forKey: AppearanceController.backgroundBlurKey)
    #expect(!AppearanceController(defaults: defaults).backgroundBlurEnabled)

    let disabledSuite = "ThemeTests.blur.disabled.\(UUID().uuidString)"
    let disabledDefaults = try #require(UserDefaults(suiteName: disabledSuite))
    defer { disabledDefaults.removePersistentDomain(forName: disabledSuite) }
    disabledDefaults.set(-1.0, forKey: AppearanceController.backgroundBlurKey)
    #expect(!AppearanceController(defaults: disabledDefaults).backgroundBlurEnabled)
}

@MainActor
@Test func backgroundImagePreferencesPersistAndRepairValues() throws {
    let suite = "ThemeTests.backgroundImage.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let imageURL = FileManager.default.temporaryDirectory
        .appendingPathComponent("sunshell-background-\(UUID().uuidString).png")
    defer { try? FileManager.default.removeItem(at: imageURL) }

    let image = NSImage(size: NSSize(width: 2, height: 2))
    image.lockFocus()
    NSColor.systemBlue.setFill()
    NSRect(x: 0, y: 0, width: 2, height: 2).fill()
    image.unlockFocus()
    let tiff = try #require(image.tiffRepresentation)
    let bitmap = try #require(NSBitmapImageRep(data: tiff))
    let png = try #require(bitmap.representation(using: .png, properties: [:]))
    try png.write(to: imageURL, options: .atomic)

    defaults.set(imageURL.path, forKey: AppearanceController.backgroundImagePathKey)
    defaults.set(0.05, forKey: AppearanceController.backgroundImageOpacityKey)
    defaults.set("missing", forKey: AppearanceController.backgroundImageModeKey)
    let repaired = AppearanceController(defaults: defaults)

    #expect(repaired.backgroundImagePath == imageURL.path)
    #expect(repaired.backgroundImageOpacity == 0.1)
    #expect(repaired.backgroundImageMode == .fill)

    repaired.setBackgroundImageOpacity(0.65)
    repaired.setBackgroundImageMode(.fit)
    let restored = AppearanceController(defaults: defaults)
    #expect(restored.backgroundImageOpacity == 0.65)
    #expect(restored.backgroundImageMode == .fit)

    restored.removeBackgroundImage()
    #expect(restored.backgroundImagePath == nil)
    #expect(FileManager.default.fileExists(atPath: imageURL.path))
}

@MainActor
@Test func legacyTerminalMigrationImportsFontAndCleansPreferences() throws {
    let suite = "ThemeTests.legacyImport.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let snapshot = Data("""
    {"configuration":{"fontFamily":"SF Mono","fontSize":15},"importedAt":0,"source":"legacy"}
    """.utf8)
    defaults.set(snapshot, forKey: LegacyTerminalSettingsMigration.snapshotKey)
    defaults.set(true, forKey: LegacyTerminalSettingsMigration.followKey)
    defaults.set("legacy", forKey: LegacyTerminalSettingsMigration.terminalColorSourceKey)

    LegacyTerminalSettingsMigration.migrate(defaults: defaults)

    #expect(defaults.string(forKey: LegacyTerminalSettingsMigration.fontNameKey) == "SF Mono")
    #expect(defaults.double(forKey: LegacyTerminalSettingsMigration.fontSizeKey) == 15)
    #expect(defaults.object(forKey: LegacyTerminalSettingsMigration.snapshotKey) == nil)
    #expect(defaults.object(forKey: LegacyTerminalSettingsMigration.followKey) == nil)
    #expect(defaults.object(forKey: LegacyTerminalSettingsMigration.terminalColorSourceKey) == nil)
}

@MainActor
@Test func legacyTerminalMigrationPreservesLocalFontPreferences() throws {
    let suite = "ThemeTests.legacyPreserve.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let snapshot = Data("""
    {"configuration":{"fontFamily":"Imported Font","fontSize":18}}
    """.utf8)
    defaults.set(snapshot, forKey: LegacyTerminalSettingsMigration.snapshotKey)
    defaults.set("Menlo", forKey: LegacyTerminalSettingsMigration.fontNameKey)
    defaults.set(12.0, forKey: LegacyTerminalSettingsMigration.fontSizeKey)

    LegacyTerminalSettingsMigration.migrate(defaults: defaults)

    #expect(defaults.string(forKey: LegacyTerminalSettingsMigration.fontNameKey) == "Menlo")
    #expect(defaults.double(forKey: LegacyTerminalSettingsMigration.fontSizeKey) == 12)
    #expect(defaults.object(forKey: LegacyTerminalSettingsMigration.snapshotKey) == nil)
}

@MainActor
@Test func legacyTerminalMigrationDiscardsCorruptSnapshot() throws {
    let suite = "ThemeTests.legacyCorrupt.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set(Data([0x01]), forKey: LegacyTerminalSettingsMigration.snapshotKey)
    defaults.set(true, forKey: LegacyTerminalSettingsMigration.followKey)

    LegacyTerminalSettingsMigration.migrate(defaults: defaults)

    #expect(defaults.object(forKey: LegacyTerminalSettingsMigration.fontNameKey) == nil)
    #expect(defaults.object(forKey: LegacyTerminalSettingsMigration.fontSizeKey) == nil)
    #expect(defaults.object(forKey: LegacyTerminalSettingsMigration.snapshotKey) == nil)
    #expect(defaults.object(forKey: LegacyTerminalSettingsMigration.followKey) == nil)
}

@MainActor
@Test func terminalAppearanceAlwaysUsesSelectedSunShellTheme() throws {
    let suite = "ThemeTests.composition.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set("Menlo", forKey: LegacyTerminalSettingsMigration.fontNameKey)
    defaults.set(15.0, forKey: LegacyTerminalSettingsMigration.fontSizeKey)
    defaults.set(true, forKey: "terminalFontThicken")
    let appearance = AppearanceController(defaults: defaults)
    appearance.selectTheme(.ember)
    let model = AppModel(appearance: appearance, terminalDefaults: defaults)

    let ember = model.terminalAppearanceProfile
    #expect(ember.fontFamily == "Menlo")
    #expect(ember.fontSize == 15)
    #expect(ember.fontThicken)
    #expect(ember.backgroundOpacity == 1)
    #expect(ember.lightTheme == appearance.theme.terminalTheme(for: .light))
    #expect(ember.darkTheme == appearance.theme.terminalTheme(for: .dark))

    appearance.selectTheme(.pine)
    let pine = model.terminalAppearanceProfile
    #expect(pine.lightTheme == appearance.theme.terminalTheme(for: .light))
    #expect(pine.darkTheme == appearance.theme.terminalTheme(for: .dark))
    #expect(pine.lightTheme.background != ember.lightTheme.background)
    #expect(pine.darkTheme.background != ember.darkTheme.background)
    #expect(pine.lightTheme.palette != ember.lightTheme.palette)
    #expect(pine.darkTheme.cursor != ember.darkTheme.cursor)
    #expect(pine.darkTheme.selectionBackground != ember.darkTheme.selectionBackground)

    appearance.setBackgroundOpacity(0.55)
    #expect(model.terminalAppearanceProfile.backgroundOpacity == 0.55)
}

@MainActor
@Test func applyingThemesUpdatesRecordingTerminalInPlace() {
    let controller = RecordingPlaybackController()
    let originalView = controller.terminalView
    var lightProfile = TerminalAppearanceProfile.default
    lightProfile.lightTheme = SunShellTheme(
        definition: AppThemeRegistry.definition(for: .amethyst)
    ).terminalTheme(for: .light)
    var darkProfile = lightProfile
    darkProfile.darkTheme = SunShellTheme(
        definition: AppThemeRegistry.definition(for: .graphite)
    ).terminalTheme(for: .dark)

    controller.applyAppearance(lightProfile, isDark: false)
    let lightBackground = controller.terminalView.nativeBackgroundColor
    controller.applyAppearance(darkProfile, isDark: true)

    #expect(controller.terminalView === originalView)
    #expect(controller.terminalView.nativeBackgroundColor != lightBackground)
}

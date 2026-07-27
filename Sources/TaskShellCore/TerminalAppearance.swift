import Foundation

public struct TerminalTheme: Codable, Equatable, Sendable {
    public var name: String
    public var foreground: String
    public var background: String
    public var cursor: String?
    public var selectionForeground: String?
    public var selectionBackground: String?
    public var palette: [String]

    public init(
        name: String = "SunShell",
        foreground: String = "#d1d5db",
        background: String = "#080a0d",
        cursor: String? = nil,
        selectionForeground: String? = nil,
        selectionBackground: String? = nil,
        palette: [String] = []
    ) {
        self.name = name
        self.foreground = foreground
        self.background = background
        self.cursor = cursor
        self.selectionForeground = selectionForeground
        self.selectionBackground = selectionBackground
        self.palette = palette
    }
}

public struct TerminalAppearanceProfile: Codable, Equatable, Sendable {
    public var fontFamily: String
    public var fontSize: Double
    public var fontThicken: Bool
    public var lightTheme: TerminalTheme
    public var darkTheme: TerminalTheme
    public var backgroundOpacity: Double
    /// Legacy Codable field retained for archive and source compatibility.
    /// Window backdrop blur is no longer driven by terminal renderer profiles.
    public var backgroundBlur: Double
    public var scrollbackLines: Int
    public var cursorStyle: String
    public var cursorBlink: Bool
    public var mouseHideWhileTyping: Bool
    public var copyOnSelect: Bool
    public var trimTrailingSpaces: Bool
    public var optionAsAlt: Bool
    public var paddingX: Double
    public var paddingY: Double

    public init(
        fontFamily: String = "Menlo",
        fontSize: Double = 13,
        fontThicken: Bool = false,
        lightTheme: TerminalTheme = TerminalTheme(),
        darkTheme: TerminalTheme = TerminalTheme(),
        backgroundOpacity: Double = 1,
        backgroundBlur: Double = 0,
        scrollbackLines: Int = 7_812,
        cursorStyle: String = "block",
        cursorBlink: Bool = false,
        mouseHideWhileTyping: Bool = false,
        copyOnSelect: Bool = false,
        trimTrailingSpaces: Bool = false,
        optionAsAlt: Bool = true,
        paddingX: Double = 4,
        paddingY: Double = 4
    ) {
        self.fontFamily = fontFamily
        self.fontSize = fontSize
        self.fontThicken = fontThicken
        self.lightTheme = lightTheme
        self.darkTheme = darkTheme
        self.backgroundOpacity = backgroundOpacity
        self.backgroundBlur = backgroundBlur
        self.scrollbackLines = scrollbackLines
        self.cursorStyle = cursorStyle
        self.cursorBlink = cursorBlink
        self.mouseHideWhileTyping = mouseHideWhileTyping
        self.copyOnSelect = copyOnSelect
        self.trimTrailingSpaces = trimTrailingSpaces
        self.optionAsAlt = optionAsAlt
        self.paddingX = paddingX
        self.paddingY = paddingY
    }

    public static let `default` = TerminalAppearanceProfile()
}

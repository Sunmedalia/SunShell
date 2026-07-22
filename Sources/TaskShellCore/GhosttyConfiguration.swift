import Foundation
import CoreGraphics

public struct TerminalTheme: Codable, Equatable, Sendable {
    public var name: String
    public var foreground: String
    public var background: String
    public var cursor: String?
    public var selectionForeground: String?
    public var selectionBackground: String?
    public var palette: [String]
    public init(name: String = "SunShell", foreground: String = "#d1d5db", background: String = "#080a0d",
                cursor: String? = nil, selectionForeground: String? = nil,
                selectionBackground: String? = nil, palette: [String] = []) {
        self.name = name; self.foreground = foreground; self.background = background; self.cursor = cursor
        self.selectionForeground = selectionForeground; self.selectionBackground = selectionBackground; self.palette = palette
    }
}

public struct GhosttyConfiguration: Codable, Equatable, Sendable {
    public var fontFamily = "Menlo"
    public var fontSize = 13.0
    public var fontThicken = false
    public var fontFeatures: [String] = []
    public var lightTheme = TerminalTheme()
    public var darkTheme = TerminalTheme()
    public var backgroundOpacity = 1.0
    public var backgroundBlur = 0.0
    public var scrollbackBytes = 10_000_000
    public var cursorStyle = "block"
    public var cursorBlink = false
    public var mouseHideWhileTyping = false
    public var copyOnSelect = false
    public var trimTrailingSpaces = false
    public var optionAsAlt = true
    public var paddingX = 4.0
    public var paddingY = 4.0
    public var unsupportedKeys: [String] = []
    /// Ghostty configures scrollback in bytes while SwiftTerm uses rows. A
    /// typical 80-column SwiftTerm row stores at least 16 bytes per cell, so a
    /// byte-aware estimate avoids allocating tens or hundreds of MB per pane.
    public var scrollbackLines: Int {
        let estimatedBytesPerLine = 80 * 16
        return min(50_000, max(1_000, scrollbackBytes / estimatedBytesPerLine))
    }
}

public struct GhosttyConfigSnapshot: Codable, Equatable, Sendable {
    public var configuration: GhosttyConfiguration
    public var importedAt: Date
    public var source: String
    public var ghosttyVersion: String?
    public init(configuration: GhosttyConfiguration, importedAt: Date = .now,
                source: String, ghosttyVersion: String? = nil) {
        self.configuration = configuration; self.importedAt = importedAt
        self.source = source; self.ghosttyVersion = ghosttyVersion
    }
}

public struct TerminalAppearanceProfile: Codable, Equatable, Sendable {
    public var fontFamily: String
    public var fontSize: Double
    public var fontThicken: Bool
    public var lightTheme: TerminalTheme
    public var darkTheme: TerminalTheme
    public var backgroundOpacity: Double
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

    public init(_ config: GhosttyConfiguration) {
        fontFamily = config.fontFamily; fontSize = config.fontSize; fontThicken = config.fontThicken
        lightTheme = config.lightTheme; darkTheme = config.darkTheme
        backgroundOpacity = config.backgroundOpacity; backgroundBlur = config.backgroundBlur
        scrollbackLines = config.scrollbackLines; cursorStyle = config.cursorStyle; cursorBlink = config.cursorBlink
        mouseHideWhileTyping = config.mouseHideWhileTyping; copyOnSelect = config.copyOnSelect
        trimTrailingSpaces = config.trimTrailingSpaces; optionAsAlt = config.optionAsAlt
        paddingX = config.paddingX; paddingY = config.paddingY
    }

    public static let `default` = TerminalAppearanceProfile(GhosttyConfiguration())
}

public enum PaneDirection: String, CaseIterable, Codable, Sendable { case left, right, up, down }

public enum GhosttyConfigParser {
    public static func parse(_ text: String, lightThemeText: String? = nil,
                             darkThemeText: String? = nil) -> GhosttyConfiguration {
        let values = fields(text)
        var result = GhosttyConfiguration()
        result.fontFamily = first(values, "font-family") ?? result.fontFamily
        result.fontSize = min(96, max(6, number(values, "font-size") ?? result.fontSize))
        result.fontThicken = bool(values, "font-thicken") ?? false
        result.fontFeatures = values["font-feature"] ?? []
        result.backgroundOpacity = min(1, max(0, number(values, "background-opacity") ?? 1))
        result.backgroundBlur = min(100, max(0, number(values, "background-blur") ?? 0))
        let scrollback = min(1_000_000_000, max(0, number(values, "scrollback-limit") ?? 10_000_000))
        result.scrollbackBytes = Int(scrollback)
        result.cursorStyle = first(values, "cursor-style") ?? "block"
        result.cursorBlink = bool(values, "cursor-style-blink") ?? false
        result.mouseHideWhileTyping = bool(values, "mouse-hide-while-typing") ?? false
        result.copyOnSelect = first(values, "copy-on-select") == "clipboard"
        result.trimTrailingSpaces = bool(values, "clipboard-trim-trailing-spaces") ?? false
        result.optionAsAlt = bool(values, "macos-option-as-alt") ?? true
        result.paddingX = min(100, max(0, number(values, "window-padding-x") ?? 4))
        result.paddingY = min(100, max(0, number(values, "window-padding-y") ?? 4))
        let theme = first(values, "theme") ?? ""
        let names = themeNames(theme)
        result.lightTheme = parseTheme(lightThemeText ?? text, name: names.light ?? "Ghostty Light", fallback: result.lightTheme)
        result.darkTheme = parseTheme(darkThemeText ?? text, name: names.dark ?? "Ghostty Dark", fallback: result.lightTheme)
        if !result.fontFeatures.isEmpty { result.unsupportedKeys.append("font-feature") }
        return result
    }

    public static func fields(_ text: String) -> [String: [String]] {
        var output: [String: [String]] = [:]
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = stripComment(String(raw)).trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, let equals = line.firstIndex(of: "=") else { continue }
            let key = line[..<equals].trimmingCharacters(in: .whitespaces)
            var value = line[line.index(after: equals)...].trimmingCharacters(in: .whitespaces)
            if value.count >= 2, value.first == "\"", value.last == "\"" { value.removeFirst(); value.removeLast() }
            output[key, default: []].append(value)
        }
        return output
    }

    private static func parseTheme(_ text: String, name: String, fallback: TerminalTheme) -> TerminalTheme {
        let values = fields(text)
        var palette = Array(repeating: "", count: 16)
        for item in values["palette"] ?? [] {
            let parts = item.split(separator: "=", maxSplits: 1).map(String.init)
            if parts.count == 2, let index = Int(parts[0]), palette.indices.contains(index) { palette[index] = parts[1] }
        }
        if palette.contains("") { palette = fallback.palette }
        return TerminalTheme(name: name, foreground: first(values, "foreground") ?? fallback.foreground,
                             background: first(values, "background") ?? fallback.background,
                             cursor: first(values, "cursor-color"), selectionForeground: first(values, "selection-foreground"),
                             selectionBackground: first(values, "selection-background"), palette: palette)
    }

    private static func themeNames(_ value: String) -> (light: String?, dark: String?) {
        var light: String?, dark: String?
        for item in value.split(separator: ",") {
            if item.hasPrefix("light:") { light = String(item.dropFirst(6)) }
            else if item.hasPrefix("dark:") { dark = String(item.dropFirst(5)) }
        }
        return (light, dark)
    }
    private static func first(_ values: [String: [String]], _ key: String) -> String? { values[key]?.last }
    private static func number(_ values: [String: [String]], _ key: String) -> Double? {
        guard let value = first(values, key).flatMap(Double.init), value.isFinite else { return nil }
        return value
    }
    private static func bool(_ values: [String: [String]], _ key: String) -> Bool? {
        first(values, key).map { ["true", "yes", "1"].contains($0.lowercased()) }
    }
    private static func stripComment(_ line: String) -> String {
        var quoted = false
        for index in line.indices {
            if line[index] == "\"" { quoted.toggle() }
            if line[index] == "#", !quoted {
                let prefix = line[..<index].trimmingCharacters(in: .whitespaces)
                let token = line[line.index(after: index)...].prefix { !$0.isWhitespace }
                let isHexColor = prefix.hasSuffix("=") && (token.count == 6 || token.count == 8)
                    && token.allSatisfy { $0.isHexDigit }
                if !isHexColor { return String(line[..<index]) }
            }
        }
        return line
    }
}

public extension PaneNode {
    func updatingSplit(id target: UUID, ratio: Double) -> PaneNode {
        switch self {
        case .terminal: return self
        case .split(let id, let axis, let oldRatio, let first, let second):
            return .split(id: id, axis: axis, ratio: id == target ? min(0.9, max(0.1, ratio)) : oldRatio,
                          first: first.updatingSplit(id: target, ratio: ratio),
                          second: second.updatingSplit(id: target, ratio: ratio))
        }
    }
    func equalizingSplits() -> PaneNode {
        switch self {
        case .terminal: return self
        case .split(let id, let axis, _, let first, let second):
            return .split(id: id, axis: axis, ratio: 0.5,
                          first: first.equalizingSplits(), second: second.equalizingSplits())
        }
    }
    func terminalRects(in rect: CGRect = CGRect(x: 0, y: 0, width: 1, height: 1)) -> [UUID: CGRect] {
        switch self {
        case .terminal(let session): return [session.id: rect]
        case .split(_, let axis, let ratio, let first, let second):
            let firstRect: CGRect, secondRect: CGRect
            if axis == .horizontal {
                firstRect = CGRect(x: rect.minX, y: rect.minY, width: rect.width * ratio, height: rect.height)
                secondRect = CGRect(x: firstRect.maxX, y: rect.minY, width: rect.width * (1 - ratio), height: rect.height)
            } else {
                firstRect = CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: rect.height * ratio)
                secondRect = CGRect(x: rect.minX, y: firstRect.maxY, width: rect.width, height: rect.height * (1 - ratio))
            }
            return first.terminalRects(in: firstRect).merging(second.terminalRects(in: secondRect)) { $1 }
        }
    }
    func neighbor(of id: UUID, direction: PaneDirection) -> UUID? {
        let rects = terminalRects(); guard let source = rects[id] else { return nil }
        return rects.filter { $0.key != id }.compactMap { candidate -> (UUID, Double)? in
            let dx = candidate.value.midX - source.midX, dy = candidate.value.midY - source.midY
            let valid = switch direction { case .left: dx < 0; case .right: dx > 0; case .up: dy < 0; case .down: dy > 0 }
            guard valid else { return nil }
            let primary = direction == .left || direction == .right ? abs(dx) : abs(dy)
            let secondary = direction == .left || direction == .right ? abs(dy) : abs(dx)
            return (candidate.key, primary + secondary * 2)
        }.min { $0.1 < $1.1 }?.0
    }
}

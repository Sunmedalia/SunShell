import AppKit
import Foundation
import TaskShellCore

enum GhosttyImportError: LocalizedError {
    case unavailable, timedOut, failed(String)
    var errorDescription: String? {
        switch self {
        case .unavailable: "Ghostty is not installed."
        case .timedOut: "Ghostty configuration import timed out."
        case .failed(let value): "Ghostty configuration import failed: \(value)"
        }
    }
}

enum GhosttyConfigImporter {
    static func load() async throws -> GhosttyConfigSnapshot {
        try await Task.detached(priority: .utility) { try loadSynchronously() }.value
    }

    private static func loadSynchronously() throws -> GhosttyConfigSnapshot {
        guard let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.mitchellh.ghostty") else {
            throw GhosttyImportError.unavailable
        }
        let executable = appURL.appending(path: "Contents/MacOS/ghostty")
        let configText = try run(executable, arguments: ["+show-config"])
        let versionOutput = try? run(executable, arguments: ["+version"])
        let version = versionOutput?.split(separator: "\n").first.map(String.init)
        let fields = GhosttyConfigParser.fields(configText)
        let names = themeNames(fields["theme"]?.last ?? "")
        let themeRoot = appURL.appending(path: "Contents/Resources/ghostty/themes")
        let light = names.light.flatMap { try? String(contentsOf: themeRoot.appending(path: $0), encoding: .utf8) }
        let dark = names.dark.flatMap { try? String(contentsOf: themeRoot.appending(path: $0), encoding: .utf8) }
        return GhosttyConfigSnapshot(configuration: GhosttyConfigParser.parse(configText, lightThemeText: light, darkThemeText: dark),
                                     source: appURL.path, ghosttyVersion: version)
    }

    private static func run(_ executable: URL, arguments: [String]) throws -> String {
        let process = Process(); let output = Pipe(); let error = Pipe()
        process.executableURL = executable; process.arguments = arguments
        process.standardOutput = output; process.standardError = error
        try process.run()
        let deadline = Date().addingTimeInterval(3)
        while process.isRunning, Date() < deadline { Thread.sleep(forTimeInterval: 0.01) }
        if process.isRunning { process.terminate(); throw GhosttyImportError.timedOut }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        guard data.count <= 2_000_000 else { throw GhosttyImportError.failed("output is too large") }
        guard process.terminationStatus == 0 else {
            throw GhosttyImportError.failed(String(decoding: error.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self))
        }
        return String(decoding: data, as: UTF8.self)
    }

    private static func themeNames(_ value: String) -> (light: String?, dark: String?) {
        var light: String?, dark: String?
        for item in value.split(separator: ",") {
            if item.hasPrefix("light:") { light = String(item.dropFirst(6)) }
            else if item.hasPrefix("dark:") { dark = String(item.dropFirst(5)) }
        }
        return (light, dark)
    }
}

enum AppearanceSnapshotStore {
    private static let key = "ghosttyConfigSnapshotV1"
    static func load() -> GhosttyConfigSnapshot? {
        guard let data = UserDefaults.standard.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(GhosttyConfigSnapshot.self, from: data)
    }
    static func save(_ value: GhosttyConfigSnapshot) {
        if let data = try? JSONEncoder().encode(value) { UserDefaults.standard.set(data, forKey: key) }
    }
}

extension NSColor {
    convenience init?(terminalHex value: String, alpha: Double = 1) {
        let hex = value.trimmingCharacters(in: CharacterSet(charactersIn: "#"))
        guard hex.count == 6, let raw = Int(hex, radix: 16) else { return nil }
        self.init(srgbRed: CGFloat((raw >> 16) & 255) / 255,
                  green: CGFloat((raw >> 8) & 255) / 255,
                  blue: CGFloat(raw & 255) / 255, alpha: alpha)
    }
}

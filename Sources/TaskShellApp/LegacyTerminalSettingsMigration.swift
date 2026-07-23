import Foundation

/// One-time compatibility bridge for preferences written by older releases.
/// Active terminal appearance never reads these legacy keys after migration.
enum LegacyTerminalSettingsMigration {
    static let snapshotKey = "ghosttyConfigSnapshotV1"
    static let followKey = "followGhostty"
    static let terminalColorSourceKey = "appearance.terminalColorSource"
    static let fontNameKey = "terminalFontName"
    static let fontSizeKey = "terminalFontSize"

    private struct Snapshot: Decodable {
        let configuration: Configuration
    }

    private struct Configuration: Decodable {
        let fontFamily: String?
        let fontSize: Double?
    }

    static func migrate(defaults: UserDefaults = .standard) {
        defer {
            defaults.removeObject(forKey: snapshotKey)
            defaults.removeObject(forKey: followKey)
            defaults.removeObject(forKey: terminalColorSourceKey)
        }

        guard let data = defaults.data(forKey: snapshotKey),
              let snapshot = try? JSONDecoder().decode(Snapshot.self, from: data) else { return }

        if defaults.object(forKey: fontNameKey) == nil,
           let importedName = snapshot.configuration.fontFamily?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !importedName.isEmpty {
            defaults.set(importedName, forKey: fontNameKey)
        }

        if defaults.object(forKey: fontSizeKey) == nil,
           let importedSize = snapshot.configuration.fontSize,
           importedSize.isFinite,
           (6...96).contains(importedSize) {
            defaults.set(importedSize, forKey: fontSizeKey)
        }
    }
}

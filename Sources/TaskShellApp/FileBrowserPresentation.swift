import SwiftUI

enum FileBrowserSort: String, CaseIterable {
    case name, modified, size
}

enum FileBrowserFilter {
    static func includes(
        name: String,
        isHidden: Bool,
        showsHiddenFiles: Bool,
        searchText: String
    ) -> Bool {
        (showsHiddenFiles || !isHidden)
            && (searchText.isEmpty || name.localizedCaseInsensitiveContains(searchText))
    }
}

enum FileBrowserTextEditing {
    private static let extensions: Set<String> = [
        "bash", "c", "cc", "cfg", "conf", "config", "cpp", "css", "csv",
        "env", "fish", "go", "h", "hpp", "html", "ini", "java", "js", "json",
        "jsx", "kt", "kts", "log", "lua", "m", "md", "mm", "php", "pl", "plist",
        "properties", "py", "r", "rb", "rs", "sh", "sql", "swift", "toml", "ts",
        "tsx", "txt", "xml", "yaml", "yml", "zsh"
    ]
    private static let extensionlessNames: Set<String> = [
        "brewfile", "changelog", "cmakelists.txt", "dockerfile", "gemfile",
        "justfile", "license", "makefile", "podfile", "procfile", "rakefile", "readme"
    ]
    private static let binaryDotfiles: Set<String> = [".ds_store"]

    static func supports(_ name: String) -> Bool {
        let normalizedName = name.lowercased()
        let fileExtension = (name as NSString).pathExtension.lowercased()
        if extensions.contains(fileExtension) { return true }
        if extensionlessNames.contains(normalizedName) { return true }
        return normalizedName.hasPrefix(".") && !binaryDotfiles.contains(normalizedName)
    }
}

struct FileBrowserRowClick<ID: Hashable>: Equatable {
    var id: ID
    var uptime: TimeInterval
}

enum FileBrowserInteraction {
    static func selectionAfterClick<ID: Hashable>(
        _ id: ID,
        orderedIDs: [ID],
        currentIDs: Set<ID>,
        anchorID: ID?,
        togglesSelection: Bool,
        extendsRange: Bool
    ) -> (ids: Set<ID>, anchorID: ID?) {
        if extendsRange {
            let resolvedAnchorID = anchorID.flatMap {
                orderedIDs.contains($0) ? $0 : nil
            } ?? orderedIDs.first(where: currentIDs.contains) ?? id
            guard let anchorIndex = orderedIDs.firstIndex(of: resolvedAnchorID),
                  let clickedIndex = orderedIDs.firstIndex(of: id) else {
                return ([id], id)
            }
            let bounds = min(anchorIndex, clickedIndex)...max(anchorIndex, clickedIndex)
            let rangeIDs = Set(orderedIDs[bounds])
            return (
                togglesSelection ? currentIDs.union(rangeIDs) : rangeIDs,
                resolvedAnchorID
            )
        }
        if togglesSelection {
            var updatedIDs = currentIDs
            if !updatedIDs.insert(id).inserted { updatedIDs.remove(id) }
            return (updatedIDs, id)
        }
        return ([id], id)
    }

    static func registersDoubleClick<ID: Hashable>(
        _ id: ID,
        previous: FileBrowserRowClick<ID>?,
        uptime: TimeInterval,
        interval: TimeInterval
    ) -> Bool {
        guard let previous, previous.id == id else { return false }
        return uptime - previous.uptime <= interval
    }
}

struct FileBrowserRow: View {
    @Environment(\.sunShellTheme) private var theme
    @Environment(\.colorScheme) private var colorScheme
    let icon: String
    let name: String
    let leadingDetail: String
    let trailingDetail: String
    let isDirectory: Bool

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: icon)
                .foregroundStyle(isDirectory ? theme.accent(for: colorScheme) : .secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(name).lineLimit(1)
                HStack(spacing: 6) {
                    Text(leadingDetail)
                    Spacer()
                    Text(trailingDetail)
                }
                .font(.caption2).foregroundStyle(.tertiary)
            }
        }
    }
}

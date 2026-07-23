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

import Foundation

/// Pure link-opening policy: web/mail schemes open directly, everything else
/// (file, ssh, custom handlers) requires explicit confirmation. Remote hosts
/// can print arbitrary link escapes, so an unknown scheme must never be one
/// click from launching its handler.
enum TerminalLinkPolicy {
    enum Decision: Equatable {
        case open(URL)
        case confirm(URL)
        case reject
    }

    private static let directSchemes: Set<String> = ["http", "https", "mailto"]

    static func decision(for link: String) -> Decision {
        guard let url = URL(string: link), let scheme = url.scheme?.lowercased() else {
            return .reject
        }
        return directSchemes.contains(scheme) ? .open(url) : .confirm(url)
    }
}

/// Pure paste-guard policy: multi-line or oversized pastes need confirmation
/// because a newline in pasted text executes immediately in most shells.
enum TerminalPastePolicy {
    static let warningByteThreshold = 100 * 1_024

    struct Assessment: Equatable {
        var needsConfirmation: Bool
        var lineCount: Int
        var byteCount: Int
    }

    static func assess(_ text: String, warningEnabled: Bool) -> Assessment {
        let byteCount = text.utf8.count
        var lineCount = 1
        var isMultiline = false
        for character in text where character.isNewline {
            lineCount += 1
            isMultiline = true
        }
        let needsConfirmation = warningEnabled
            && (isMultiline || byteCount > warningByteThreshold)
        return Assessment(
            needsConfirmation: needsConfirmation,
            lineCount: lineCount,
            byteCount: byteCount
        )
    }

    /// "Paste as one line": newlines collapse to single spaces so nothing
    /// executes; the shell receives one editable command line.
    static func flattenedToOneLine(_ text: String) -> String {
        text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }
}

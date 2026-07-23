import Foundation
import SwiftUI

struct AgentMarkdownListItem: Equatable, Sendable {
    var ordinal: Int?
    var content: String
}

enum AgentMarkdownBlock: Equatable, Sendable {
    case heading(level: Int, content: String)
    case paragraph(String)
    case list(ordered: Bool, items: [AgentMarkdownListItem])
    case quote(String)
    case divider
    case code(language: String?, content: String)
}

/// A deliberately small, linear-time Markdown parser for remote Agent output.
///
/// Foundation handles inline emphasis and links. This parser only establishes
/// block structure, which keeps streamed and even temporarily incomplete
/// Markdown readable without embedding HTML or a web view.
enum AgentMarkdownParser {
    static func blocks(from source: String) -> [AgentMarkdownBlock] {
        guard !source.isEmpty else { return [] }
        let normalized = source.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let lines = normalized.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var blocks: [AgentMarkdownBlock] = []
        blocks.reserveCapacity(min(lines.count, 64))
        var index = 0

        while index < lines.count {
            let line = lines[index]
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty {
                index += 1
                continue
            }

            if let fence = fenceStart(in: trimmed) {
                let parsed = parseCodeBlock(lines: lines, start: index, fence: fence)
                blocks.append(parsed.block)
                index = parsed.nextIndex
                continue
            }
            if let heading = heading(in: trimmed) {
                blocks.append(heading)
                index += 1
                continue
            }
            if isDivider(trimmed) {
                blocks.append(.divider)
                index += 1
                continue
            }
            if quoteContent(in: trimmed) != nil {
                let parsed = parseQuote(lines: lines, start: index)
                blocks.append(.quote(parsed.content))
                index = parsed.nextIndex
                continue
            }
            if listItem(in: trimmed) != nil {
                let parsed = parseList(lines: lines, start: index)
                blocks.append(.list(ordered: parsed.ordered, items: parsed.items))
                index = parsed.nextIndex
                continue
            }

            let parsed = parseParagraph(lines: lines, start: index)
            blocks.append(.paragraph(parsed.content))
            index = parsed.nextIndex
        }
        return blocks
    }

    static func inline(_ source: String) -> AttributedString {
        let options = AttributedString.MarkdownParsingOptions(
            interpretedSyntax: .inlineOnlyPreservingWhitespace,
            failurePolicy: .returnPartiallyParsedIfPossible
        )
        var result = (try? AttributedString(markdown: source, options: options)) ?? AttributedString(source)
        let unsafeLinkRanges = result.runs.compactMap { run -> Range<AttributedString.Index>? in
            guard let link = run.link, !isSafeLink(link) else { return nil }
            return run.range
        }
        for range in unsafeLinkRanges {
            result[range].link = nil
        }
        return result
    }

    private struct Fence {
        var marker: Character
        var count: Int
        var language: String?
    }

    private static func fenceStart(in line: String) -> Fence? {
        guard let marker = line.first, marker == "`" || marker == "~" else { return nil }
        let count = line.prefix { $0 == marker }.count
        guard count >= 3 else { return nil }
        let infoStart = line.index(line.startIndex, offsetBy: count)
        let info = line[infoStart...].trimmingCharacters(in: .whitespaces)
        return Fence(marker: marker, count: count, language: info.isEmpty ? nil : info)
    }

    private static func parseCodeBlock(
        lines: [String],
        start: Int,
        fence: Fence
    ) -> (block: AgentMarkdownBlock, nextIndex: Int) {
        var content: [String] = []
        var index = start + 1
        while index < lines.count {
            let trimmed = lines[index].trimmingCharacters(in: .whitespaces)
            if closesFence(trimmed, fence: fence) {
                return (.code(language: fence.language, content: content.joined(separator: "\n")), index + 1)
            }
            content.append(lines[index])
            index += 1
        }
        // A partial stream often ends before the closing fence. Rendering the
        // available body as code avoids a distracting plain-text flash.
        return (.code(language: fence.language, content: content.joined(separator: "\n")), index)
    }

    private static func closesFence(_ line: String, fence: Fence) -> Bool {
        guard line.first == fence.marker else { return false }
        let count = line.prefix { $0 == fence.marker }.count
        guard count >= fence.count else { return false }
        let suffixStart = line.index(line.startIndex, offsetBy: count)
        return line[suffixStart...].trimmingCharacters(in: .whitespaces).isEmpty
    }

    private static func heading(in line: String) -> AgentMarkdownBlock? {
        let level = line.prefix { $0 == "#" }.count
        guard (1...6).contains(level), line.count > level else { return nil }
        let separator = line.index(line.startIndex, offsetBy: level)
        guard line[separator].isWhitespace else { return nil }
        let contentStart = line.index(after: separator)
        let content = line[contentStart...].trimmingCharacters(in: .whitespaces)
        guard !content.isEmpty else { return nil }
        return .heading(level: level, content: content)
    }

    private static func isDivider(_ line: String) -> Bool {
        let compact = line.filter { !$0.isWhitespace }
        guard compact.count >= 3, let marker = compact.first,
              marker == "-" || marker == "*" || marker == "_" else { return false }
        return compact.allSatisfy { $0 == marker }
    }

    private static func quoteContent(in line: String) -> String? {
        guard line.first == ">" else { return nil }
        var content = line.dropFirst()
        if content.first == " " { content = content.dropFirst() }
        return String(content)
    }

    private static func parseQuote(lines: [String], start: Int) -> (content: String, nextIndex: Int) {
        var content: [String] = []
        var index = start
        while index < lines.count {
            let trimmed = lines[index].trimmingCharacters(in: .whitespaces)
            guard let value = quoteContent(in: trimmed) else { break }
            content.append(value)
            index += 1
        }
        return (content.joined(separator: "\n"), index)
    }

    private static func listItem(in line: String) -> AgentMarkdownListItem? {
        guard !line.isEmpty else { return nil }
        if line.count >= 2, let marker = line.first, marker == "-" || marker == "*" || marker == "+" {
            let separator = line.index(after: line.startIndex)
            guard line[separator].isWhitespace else { return nil }
            let content = line[line.index(after: separator)...].trimmingCharacters(in: .whitespaces)
            return AgentMarkdownListItem(ordinal: nil, content: content)
        }

        var digitEnd = line.startIndex
        while digitEnd < line.endIndex, line[digitEnd].isNumber {
            digitEnd = line.index(after: digitEnd)
        }
        guard digitEnd != line.startIndex, digitEnd < line.endIndex,
              line[digitEnd] == "." || line[digitEnd] == ")" else { return nil }
        let separator = line.index(after: digitEnd)
        guard separator < line.endIndex, line[separator].isWhitespace,
              let ordinal = Int(line[line.startIndex..<digitEnd]) else { return nil }
        let content = line[line.index(after: separator)...].trimmingCharacters(in: .whitespaces)
        return AgentMarkdownListItem(ordinal: ordinal, content: content)
    }

    private static func parseList(
        lines: [String],
        start: Int
    ) -> (ordered: Bool, items: [AgentMarkdownListItem], nextIndex: Int) {
        let firstLine = lines[start].trimmingCharacters(in: .whitespaces)
        guard let first = listItem(in: firstLine) else {
            return (false, [], start + 1)
        }
        let ordered = first.ordinal != nil
        var items: [AgentMarkdownListItem] = []
        var index = start
        while index < lines.count {
            let trimmed = lines[index].trimmingCharacters(in: .whitespaces)
            guard let item = listItem(in: trimmed), (item.ordinal != nil) == ordered else { break }
            items.append(item)
            index += 1
        }
        return (ordered, items, index)
    }

    private static func parseParagraph(lines: [String], start: Int) -> (content: String, nextIndex: Int) {
        var content: [String] = []
        var index = start
        while index < lines.count {
            let trimmed = lines[index].trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty { break }
            if index != start, beginsBlock(trimmed) { break }
            content.append(trimmed)
            index += 1
        }
        return (content.joined(separator: " "), index)
    }

    private static func beginsBlock(_ line: String) -> Bool {
        fenceStart(in: line) != nil
            || heading(in: line) != nil
            || isDivider(line)
            || quoteContent(in: line) != nil
            || listItem(in: line) != nil
    }

    private static func isSafeLink(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased() else { return false }
        return scheme == "https" || scheme == "http" || scheme == "mailto"
    }
}

struct AgentMarkdownView: View {
    @Environment(\.sunShellTheme) private var theme
    @Environment(\.colorScheme) private var colorScheme
    let source: String

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                blockView(block)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .textSelection(.enabled)
    }

    private var blocks: [AgentMarkdownBlock] {
        AgentMarkdownParser.blocks(from: source)
    }

    @ViewBuilder
    private func blockView(_ block: AgentMarkdownBlock) -> some View {
        switch block {
        case .heading(let level, let content):
            Text(AgentMarkdownParser.inline(content))
                .font(headingFont(level))
                .foregroundStyle(.primary)
                .padding(.top, level <= 2 ? 2 : 0)
        case .paragraph(let content):
            Text(AgentMarkdownParser.inline(content))
                .font(.system(size: 11.5))
                .foregroundStyle(.primary)
        case .list(let ordered, let items):
            VStack(alignment: .leading, spacing: 4) {
                ForEach(Array(items.enumerated()), id: \.offset) { index, item in
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(listMarker(ordered: ordered, item: item, index: index))
                            .font(.system(size: 10, weight: .semibold, design: .rounded))
                            .foregroundStyle(.secondary)
                            .frame(width: ordered ? 20 : 10, alignment: .trailing)
                        Text(AgentMarkdownParser.inline(item.content))
                            .font(.system(size: 11.5))
                            .foregroundStyle(.primary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
        case .quote(let content):
            HStack(alignment: .top, spacing: 7) {
                Capsule()
                    .fill(theme.accent(for: colorScheme).opacity(0.55))
                    .frame(width: 2)
                Text(AgentMarkdownParser.inline(content))
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .italic()
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.vertical, 2)
        case .divider:
            Rectangle()
                .fill(theme.separator(for: colorScheme))
                .frame(height: 0.5)
                .padding(.vertical, 3)
        case .code(let language, let content):
            VStack(alignment: .leading, spacing: 4) {
                if let language {
                    Text(language.uppercased())
                        .font(.system(size: 8.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(.tertiary)
                }
                ScrollView(.horizontal, showsIndicators: false) {
                    Text(content)
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: true, vertical: false)
                }
            }
            .padding(7)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(theme.fieldFill(for: colorScheme), in: RoundedRectangle(cornerRadius: 5))
        }
    }

    private func headingFont(_ level: Int) -> Font {
        switch level {
        case 1: .system(size: 15, weight: .bold)
        case 2: .system(size: 13.5, weight: .bold)
        case 3: .system(size: 12.5, weight: .semibold)
        default: .system(size: 11.5, weight: .semibold)
        }
    }

    private func listMarker(ordered: Bool, item: AgentMarkdownListItem, index: Int) -> String {
        ordered ? "\(item.ordinal ?? index + 1)." : "•"
    }
}

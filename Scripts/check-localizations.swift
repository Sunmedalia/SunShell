#!/usr/bin/env swift

import Foundation

struct LocalizationEntry {
    var key: String
    var value: String
    var line: Int
}

enum LocalizationCheck {
    static let entryPattern = expression(
        pattern: #"^"((?:\\.|[^"\\])*)"\s*=\s*"((?:\\.|[^"\\])*)";\s*$"#
    )
    static let placeholderPattern = expression(
        pattern: #"%(\d+\$)?[-+#0 ']*((\d+|\*)?(\.(\d+|\*))?)?(hh|ll|[hlLzjtq])?[@diuoxXfFeEgGaAcCsSp]"#
    )

    private static func expression(pattern: String) -> NSRegularExpression {
        do {
            return try NSRegularExpression(pattern: pattern)
        } catch {
            preconditionFailure("Invalid localization checker expression: \(error)")
        }
    }

    static func parse(_ url: URL) throws -> [LocalizationEntry] {
        let content = try String(contentsOf: url, encoding: .utf8)
        var entries: [LocalizationEntry] = []
        for (offset, rawLine) in content.split(
            separator: "\n",
            omittingEmptySubsequences: false
        ).enumerated() {
            let line = String(rawLine)
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty,
                  !trimmed.hasPrefix("//"),
                  !trimmed.hasPrefix("/*"),
                  !trimmed.hasPrefix("*"),
                  trimmed != "*/" else {
                continue
            }
            let range = NSRange(trimmed.startIndex..., in: trimmed)
            guard let match = entryPattern.firstMatch(in: trimmed, range: range),
                  let keyRange = Range(match.range(at: 1), in: trimmed),
                  let valueRange = Range(match.range(at: 2), in: trimmed) else {
                throw NSError(
                    domain: "LocalizationCheck",
                    code: 1,
                    userInfo: [
                        NSLocalizedDescriptionKey:
                            "\(url.path):\(offset + 1): malformed .strings entry"
                    ]
                )
            }
            entries.append(
                LocalizationEntry(
                    key: String(trimmed[keyRange]),
                    value: String(trimmed[valueRange]),
                    line: offset + 1
                )
            )
        }
        return entries
    }

    static func placeholders(in value: String) -> [String] {
        let range = NSRange(value.startIndex..., in: value)
        return placeholderPattern.matches(in: value, range: range).compactMap {
            guard let matchRange = Range($0.range, in: value) else { return nil }
            return String(value[matchRange])
                .replacingOccurrences(
                    of: #"%\d+\$"#,
                    with: "%",
                    options: .regularExpression
                )
        }.sorted()
    }
}

let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
let resources = root.appending(path: "Sources/TaskShellApp/Resources")
let files = [
    "en": resources.appending(path: "en.lproj/Localizable.strings"),
    "zh-Hans": resources.appending(path: "zh-Hans.lproj/Localizable.strings")
]

do {
    var parsed: [String: [LocalizationEntry]] = [:]
    var failed = false
    for (locale, url) in files {
        let entries = try LocalizationCheck.parse(url)
        parsed[locale] = entries
        let grouped = Dictionary(grouping: entries, by: \.key)
        for (key, duplicates) in grouped where duplicates.count > 1 {
            let lines = duplicates.map { String($0.line) }.joined(separator: ", ")
            FileHandle.standardError.write(
                Data("\(url.path): duplicate key \"\(key)\" on lines \(lines)\n".utf8)
            )
            failed = true
        }
    }

    guard let english = parsed["en"], let chinese = parsed["zh-Hans"] else {
        throw NSError(
            domain: "LocalizationCheck",
            code: 2,
            userInfo: [NSLocalizedDescriptionKey: "Missing required localization"]
        )
    }
    let englishByKey = Dictionary(
        english.map { ($0.key, $0) },
        uniquingKeysWith: { first, _ in first }
    )
    let chineseByKey = Dictionary(
        chinese.map { ($0.key, $0) },
        uniquingKeysWith: { first, _ in first }
    )
    for key in Set(englishByKey.keys).subtracting(chineseByKey.keys).sorted() {
        FileHandle.standardError.write(Data("zh-Hans is missing key \"\(key)\"\n".utf8))
        failed = true
    }
    for key in Set(chineseByKey.keys).subtracting(englishByKey.keys).sorted() {
        FileHandle.standardError.write(Data("en is missing key \"\(key)\"\n".utf8))
        failed = true
    }
    for key in Set(englishByKey.keys).intersection(chineseByKey.keys).sorted() {
        guard let source = englishByKey[key], let translation = chineseByKey[key] else {
            continue
        }
        let expected = LocalizationCheck.placeholders(in: source.key)
        let englishValue = LocalizationCheck.placeholders(in: source.value)
        let actual = LocalizationCheck.placeholders(in: translation.value)
        if expected != englishValue {
            FileHandle.standardError.write(
                Data(
                    "Placeholder mismatch for English \"\(key)\": "
                        .appending("expected \(expected), found \(englishValue)\n").utf8
                )
            )
            failed = true
        }
        if expected != actual {
            FileHandle.standardError.write(
                Data(
                    "Placeholder mismatch for \"\(key)\": "
                        .appending("expected \(expected), found \(actual)\n").utf8
                )
            )
            failed = true
        }
    }
    if failed { exit(1) }
    print("Localization check passed (\(english.count) keys, en/zh-Hans).")
} catch {
    FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8))
    exit(1)
}

import Foundation
#if canImport(Darwin)
import Darwin
#endif

public enum OpenSSHConfigImporter {
    public static func load(url: URL = FileManager.default.homeDirectoryForCurrentUser.appending(path: ".ssh/config"),
                            defaultUsername: String = NSUserName()) throws -> [HostProfile] {
        var visited = Set<URL>()
        let text = try expandedText(at: url.standardizedFileURL, visited: &visited)
        return parse(text, defaultUsername: defaultUsername)
    }

    public static func parse(_ text: String, defaultUsername: String = NSUserName()) -> [HostProfile] {
        var records: [(String, [String: String])] = []
        var aliases: [String] = []
        var fields: [String: String] = [:]
        func flush() {
            for alias in aliases where !alias.contains("*") && !alias.contains("?") && !alias.hasPrefix("!") {
                records.append((alias, fields))
            }
        }
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !line.hasPrefix("#") else { continue }
            let parts = line.split(maxSplits: 1, whereSeparator: \.isWhitespace).map(String.init)
            guard parts.count == 2 else { continue }
            let key = parts[0].lowercased(), value = parts[1].trimmingCharacters(in: .whitespaces)
            if key == "host" {
                flush(); aliases = value.split(whereSeparator: \.isWhitespace).map(String.init); fields = [:]
            } else if key == "match" {
                flush(); aliases = []; fields = [:]
            } else if key != "include", !aliases.isEmpty, fields[key] == nil {
                // OpenSSH uses the first obtained value for most keywords.
                fields[key] = value
            }
        }
        flush()
        return records.map { alias, record in
            HostProfile(name: alias, host: record["hostname"] ?? alias, port: Int(record["port"] ?? "22") ?? 22,
                        username: record["user"] ?? defaultUsername,
                        authentication: .init(kind: record["identityfile"] == nil ? .agent : .privateKey,
                                              privateKeyPath: expandTilde(record["identityfile"])),
                        tags: ["ssh-config"], engine: .openSSH, openSSHSource: .configAlias(alias))
        }
    }

    private static func expandedText(at url: URL, visited: inout Set<URL>) throws -> String {
        guard visited.insert(url).inserted else { return "" }
        let text = try String(contentsOf: url, encoding: .utf8)
        var output: [String] = []
        for raw in text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            let line = String(raw), trimmed = line.trimmingCharacters(in: .whitespaces)
            let parts = trimmed.split(maxSplits: 1, whereSeparator: \.isWhitespace).map(String.init)
            guard parts.count == 2, parts[0].lowercased() == "include" else { output.append(line); continue }
            for pattern in parts[1].split(whereSeparator: \.isWhitespace).map(String.init) {
                let expanded = expandTilde(pattern) ?? pattern
                let absolute = expanded.hasPrefix("/") ? expanded : url.deletingLastPathComponent().appending(path: expanded).path
                for included in globPaths(absolute) {
                    if let contents = try? expandedText(at: URL(fileURLWithPath: included).standardizedFileURL, visited: &visited) {
                        output.append(contents)
                    }
                }
            }
        }
        return output.joined(separator: "\n")
    }

    private static func expandTilde(_ value: String?) -> String? {
        guard let value else { return nil }
        if value == "~" { return FileManager.default.homeDirectoryForCurrentUser.path }
        if value.hasPrefix("~/") { return FileManager.default.homeDirectoryForCurrentUser.appending(path: String(value.dropFirst(2))).path }
        return value
    }

    private static func globPaths(_ pattern: String) -> [String] {
        #if canImport(Darwin)
        var result = glob_t(); defer { globfree(&result) }
        guard glob(pattern, GLOB_TILDE, nil, &result) == 0, let paths = result.gl_pathv else { return [] }
        return (0..<Int(result.gl_pathc)).compactMap { paths[$0].map { String(cString: $0) } }
        #else
        return FileManager.default.fileExists(atPath: pattern) ? [pattern] : []
        #endif
    }
}

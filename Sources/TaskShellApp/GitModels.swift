import Foundation
import TaskShellCore

enum GitChangeArea: String, Hashable, Sendable {
    case staged
    case workingTree
}

enum GitFileChangeKind: String, Hashable, Sendable {
    case added
    case modified
    case deleted
    case renamed
    case copied
    case typeChanged
    case untracked
    case conflicted
    case unknown
}

struct GitFileStatus: Identifiable, Hashable, Sendable {
    var path: String
    var originalPath: String?
    var indexCode: Character
    var workTreeCode: Character
    var kind: GitFileChangeKind
    var isUntracked: Bool
    var isConflicted: Bool

    var id: String {
        [
            String(indexCode),
            String(workTreeCode),
            path,
            originalPath ?? ""
        ].joined(separator: "\u{0}")
    }

    var hasStagedChanges: Bool {
        !isUntracked && !isConflicted && indexCode != "."
    }

    var hasWorkingTreeChanges: Bool {
        isUntracked || isConflicted || workTreeCode != "."
    }
}

struct GitBranchSummary: Hashable, Sendable {
    var oid: String?
    var name: String?
    var upstream: String?
    var ahead: Int
    var behind: Int
}

struct GitStatusSnapshot: Equatable, Sendable {
    let branch: GitBranchSummary
    let files: [GitFileStatus]
    let conflicts: [GitFileStatus]
    let staged: [GitFileStatus]
    let workingTree: [GitFileStatus]
    let untracked: [GitFileStatus]

    init(
        branch: GitBranchSummary = GitBranchSummary(ahead: 0, behind: 0),
        files: [GitFileStatus] = []
    ) {
        self.branch = branch
        self.files = files
        conflicts = files.filter(\.isConflicted)
        staged = files.filter(\.hasStagedChanges)
        workingTree = files.filter {
            $0.hasWorkingTreeChanges && !$0.isUntracked && !$0.isConflicted
        }
        untracked = files.filter(\.isUntracked)
    }

    var changeCount: Int {
        files.count
    }

    static func == (lhs: GitStatusSnapshot, rhs: GitStatusSnapshot) -> Bool {
        lhs.branch == rhs.branch && lhs.files == rhs.files
    }
}

struct GitCommit: Identifiable, Hashable, Sendable {
    var id: String { hash }
    var hash: String
    var authorName: String
    var authoredAt: Date?
    var subject: String

    var shortHash: String {
        String(hash.prefix(8))
    }
}

struct GitBranch: Identifiable, Hashable, Sendable {
    var id: String { fullName }
    var fullName: String
    var shortName: String
    var oid: String
    var upstream: String?
    var ahead: Int
    var behind: Int
    var isCurrent: Bool
    var isRemote: Bool
    var subject: String
    var worktreePath: String?
}

struct GitBranchCollection: Equatable, Sendable {
    let all: [GitBranch]
    let local: [GitBranch]
    let remote: [GitBranch]

    init(_ branches: [GitBranch] = []) {
        all = branches
        local = branches.filter { !$0.isRemote }
        remote = branches.filter(\.isRemote)
    }
}

struct GitDiffLine: Identifiable, Hashable, Sendable {
    enum Kind: Hashable, Sendable {
        case metadata
        case hunk
        case context
        case addition
        case deletion
    }

    var id: Int
    var text: String
    var kind: Kind
}

struct GitDiffHunk: Identifiable, Hashable, Sendable {
    var id: Int
    var header: String
    var patch: String
    var lines: [GitDiffLine]
    var sourceRevision: UInt64
}

struct GitDiffDocument: Equatable, Sendable {
    var patch: String
    var lines: [GitDiffLine]
    var hunks: [GitDiffHunk]
    var isBinary: Bool
    var isTruncated: Bool
    var supportsHunkOperations: Bool

    static let empty = GitDiffDocument(
        patch: "",
        lines: [],
        hunks: [],
        isBinary: false,
        isTruncated: false,
        supportsHunkOperations: false
    )
}

struct GitChangeSelection: Hashable, Sendable {
    var file: GitFileStatus
    var area: GitChangeArea
}

enum GitInspectorSection: String, CaseIterable, Identifiable, Sendable {
    case changes
    case history
    case branches

    var id: String { rawValue }
}

struct GitRefreshScope: OptionSet, Sendable {
    let rawValue: Int

    static let status = GitRefreshScope(rawValue: 1 << 0)
    static let references = GitRefreshScope(rawValue: 1 << 1)
    static let remotes = GitRefreshScope(rawValue: 1 << 2)
    static let history = GitRefreshScope(rawValue: 1 << 3)
    static let selectedDiff = GitRefreshScope(rawValue: 1 << 4)
}

enum GitRepositoryTransport: Hashable, Sendable {
    case local
    case remote(host: HostProfile, jumpHosts: [HostProfile])
}

struct GitTerminalContext: Hashable, Sendable {
    var sessionID: UUID
    var directory: String
    var transport: GitRepositoryTransport
}

struct GitRepository: Identifiable, Hashable, Sendable {
    var id: String {
        switch transport {
        case .local:
            "local:\(root)"
        case .remote(let host, _):
            "remote:\(host.id.uuidString):\(root)"
        }
    }

    var sessionID: UUID
    var root: String
    var gitDirectory: String
    var commonGitDirectory: String = ""
    var transport: GitRepositoryTransport

    var isRemote: Bool {
        if case .remote = transport { return true }
        return false
    }
}

enum GitParsingError: LocalizedError, Equatable {
    case malformedStatusRecord(String)
    case malformedRepositoryProbe
    case malformedMonitorRecord
    case malformedSnapshot

    var errorDescription: String? {
        switch self {
        case .malformedStatusRecord:
            String(localized: "Git returned a status record SunShell could not parse.")
        case .malformedRepositoryProbe:
            String(localized: "Git did not return a valid repository path.")
        case .malformedMonitorRecord:
            String(localized: "Git returned an invalid repository monitor record.")
        case .malformedSnapshot:
            String(localized: "Git returned an invalid repository snapshot.")
        }
    }
}

enum GitRemoteMonitorRecord: Equatable, Sendable {
    struct Fingerprint: Equatable, Sendable {
        var status: String
        var references: String
        var remotes: String
    }

    case unchanged(Fingerprint)
    case changed(Fingerprint, status: GitStatusSnapshot)

    static func parse(_ line: String) throws -> GitRemoteMonitorRecord {
        if line.hasPrefix("SAME ") {
            let values = line.dropFirst("SAME ".count).split(
                separator: " ",
                omittingEmptySubsequences: false
            )
            guard values.count == 1 || values.count == 3,
                  !values[0].isEmpty else {
                throw GitParsingError.malformedMonitorRecord
            }
            return .unchanged(
                Fingerprint(
                    status: String(values[0]),
                    references: values.count == 3 ? String(values[1]) : "",
                    remotes: values.count == 3 ? String(values[2]) : ""
                )
            )
        }
        let fields = line.split(
            separator: " ",
            maxSplits: 5,
            omittingEmptySubsequences: false
        )
        let legacy = fields.count == 4
        guard (legacy || fields.count == 6), fields[0] == "CHANGE",
              let expectedBytes = Int(fields[legacy ? 2 : 4]),
              let data = Data(base64Encoded: String(fields[legacy ? 3 : 5])),
              data.count == expectedBytes else {
            throw GitParsingError.malformedMonitorRecord
        }
        return .changed(
            Fingerprint(
                status: String(fields[1]),
                references: legacy ? "" : String(fields[2]),
                remotes: legacy ? "" : String(fields[3])
            ),
            status: try GitOutputParser.status(data)
        )
    }
}

enum GitOutputParser {
    static func status(_ data: Data) throws -> GitStatusSnapshot {
        let records = data.split(separator: 0, omittingEmptySubsequences: true)
        var branch = GitBranchSummary(ahead: 0, behind: 0)
        var files: [GitFileStatus] = []
        var index = 0
        while index < records.count {
            let record = String(decoding: records[index], as: UTF8.self)
            index += 1
            if record.hasPrefix("# ") {
                parseBranchHeader(record, into: &branch)
                continue
            }
            if record.hasPrefix("1 ") {
                files.append(try parseOrdinary(record))
                continue
            }
            if record.hasPrefix("2 ") {
                guard index < records.count else {
                    throw GitParsingError.malformedStatusRecord(record)
                }
                let originalPath = String(decoding: records[index], as: UTF8.self)
                index += 1
                files.append(try parseRename(record, originalPath: originalPath))
                continue
            }
            if record.hasPrefix("u ") {
                files.append(try parseConflict(record))
                continue
            }
            if record.hasPrefix("? ") {
                let path = String(record.dropFirst(2))
                files.append(
                    GitFileStatus(
                        path: path,
                        indexCode: "?",
                        workTreeCode: "?",
                        kind: .untracked,
                        isUntracked: true,
                        isConflicted: false
                    )
                )
                continue
            }
            // Ignored files (`!`) are not requested by the inspector.
            if record.hasPrefix("! ") { continue }
            throw GitParsingError.malformedStatusRecord(record)
        }
        files.sort {
            $0.path.localizedStandardCompare($1.path) == .orderedAscending
        }
        return GitStatusSnapshot(branch: branch, files: files)
    }

    static func log(_ data: Data) -> [GitCommit] {
        let fields = data.split(separator: 0, omittingEmptySubsequences: false)
        let fieldCount = 4
        var commits: [GitCommit] = []
        var index = 0
        let formatter = ISO8601DateFormatter()
        while index + fieldCount <= fields.count {
            var values = (0..<fieldCount).map {
                String(decoding: fields[index + $0], as: UTF8.self)
            }
            index += fieldCount
            values[0] = values[0].trimmingCharacters(in: .newlines)
            guard !values[0].isEmpty else { continue }
            commits.append(
                GitCommit(
                    hash: values[0],
                    authorName: values[1],
                    authoredAt: formatter.date(from: values[2]),
                    subject: values[3]
                )
            )
        }
        return commits
    }

    static func branches(_ data: Data) -> [GitBranch] {
        let fields = data.split(separator: 0, omittingEmptySubsequences: false)
        let fieldCount = 8
        var branches: [GitBranch] = []
        var index = 0
        while index + fieldCount <= fields.count {
            var values = (0..<fieldCount).map {
                String(decoding: fields[index + $0], as: UTF8.self)
            }
            index += fieldCount
            values[0] = values[0].trimmingCharacters(in: .newlines)
            let fullName = values[0]
            guard fullName.hasPrefix("refs/heads/") || fullName.hasPrefix("refs/remotes/"),
                  !fullName.hasSuffix("/HEAD") else {
                continue
            }
            let tracking = parseTracking(values[4])
            branches.append(
                GitBranch(
                    fullName: fullName,
                    shortName: values[1],
                    oid: values[2],
                    upstream: values[3].isEmpty ? nil : values[3],
                    ahead: tracking.ahead,
                    behind: tracking.behind,
                    isCurrent: values[5] == "*",
                    isRemote: fullName.hasPrefix("refs/remotes/"),
                    subject: values[6],
                    worktreePath: values[7].isEmpty ? nil : values[7]
                )
            )
        }
        return branches.sorted {
            if $0.isCurrent != $1.isCurrent { return $0.isCurrent }
            if $0.isRemote != $1.isRemote { return !$0.isRemote }
            return $0.shortName.localizedStandardCompare($1.shortName) == .orderedAscending
        }
    }

    static func diff(
        _ patch: String,
        truncated: Bool = false,
        maximumLineCount: Int? = nil,
        includeHunks: Bool = true,
        includeLines: Bool = true,
        sourceRevision: UInt64 = 0,
        structurallySafeForHunks: Bool = true
    ) -> GitDiffDocument {
        guard !patch.isEmpty else { return .empty }
        let allLines = patch.split(
            separator: "\n",
            omittingEmptySubsequences: false
        ).map(String.init)
        let lineLimit = maximumLineCount.map { max(1, $0) }
        let linesWereTruncated = lineLimit.map { allLines.count > $0 } ?? false
        let rawLines = Array(allLines.prefix(lineLimit ?? allLines.count))
        let visiblePatch = linesWereTruncated
            ? rawLines.joined(separator: "\n") + "\n"
            : patch
        var lines: [GitDiffLine] = []
        var hunks: [GitDiffHunk] = []
        var fileHeader: [String] = []
        var currentHunk: [String] = []
        var currentHeader = ""

        func kind(for line: String) -> GitDiffLine.Kind {
            if line.hasPrefix("@@") { return .hunk }
            if line.hasPrefix("+"), !line.hasPrefix("+++") { return .addition }
            if line.hasPrefix("-"), !line.hasPrefix("---") { return .deletion }
            if line.hasPrefix(" ") || line == "\\ No newline at end of file" { return .context }
            return .metadata
        }

        func makeLines(_ values: [String], start: Int) -> [GitDiffLine] {
            values.enumerated().map {
                GitDiffLine(id: start + $0.offset, text: $0.element, kind: kind(for: $0.element))
            }
        }

        func finishHunk() {
            guard includeHunks, !currentHunk.isEmpty else { return }
            let patchLines = fileHeader + currentHunk
            let value = patchLines.joined(separator: "\n") + "\n"
            hunks.append(
                GitDiffHunk(
                    id: hunks.count,
                    header: currentHeader,
                    patch: value,
                    lines: makeLines(currentHunk, start: lines.count + hunks.count * 100_000),
                    sourceRevision: sourceRevision
                )
            )
            currentHunk = []
        }

        for (offset, line) in rawLines.enumerated() {
            if includeLines {
                lines.append(GitDiffLine(id: offset, text: line, kind: kind(for: line)))
            }
            if line.hasPrefix("@@") {
                finishHunk()
                currentHeader = line
                currentHunk = [line]
            } else if currentHunk.isEmpty {
                fileHeader.append(line)
            } else {
                currentHunk.append(line)
            }
        }
        if includeHunks { finishHunk() }
        let binary = visiblePatch.contains("GIT binary patch")
            || visiblePatch.contains("Binary files ")
            || visiblePatch.contains("Binary file ")
        return GitDiffDocument(
            patch: visiblePatch,
            lines: lines,
            hunks: binary || !includeHunks || !structurallySafeForHunks ? [] : hunks,
            isBinary: binary,
            isTruncated: truncated || linesWereTruncated,
            supportsHunkOperations: !binary
                && includeHunks
                && structurallySafeForHunks
                && !truncated
                && !linesWereTruncated
        )
    }

    private static func parseBranchHeader(_ record: String, into branch: inout GitBranchSummary) {
        if record.hasPrefix("# branch.oid ") {
            let value = String(record.dropFirst("# branch.oid ".count))
            branch.oid = value == "(initial)" ? nil : value
        } else if record.hasPrefix("# branch.head ") {
            let value = String(record.dropFirst("# branch.head ".count))
            branch.name = value == "(detached)" ? nil : value
        } else if record.hasPrefix("# branch.upstream ") {
            branch.upstream = String(record.dropFirst("# branch.upstream ".count))
        } else if record.hasPrefix("# branch.ab ") {
            let values = record.split(separator: " ")
            for value in values {
                if value.hasPrefix("+") { branch.ahead = Int(value.dropFirst()) ?? 0 }
                if value.hasPrefix("-") { branch.behind = Int(value.dropFirst()) ?? 0 }
            }
        }
    }

    private static func parseOrdinary(_ record: String) throws -> GitFileStatus {
        let fields = record.split(separator: " ", maxSplits: 8, omittingEmptySubsequences: false)
        guard fields.count == 9 else { throw GitParsingError.malformedStatusRecord(record) }
        return try makeFile(xy: String(fields[1]), path: String(fields[8]), originalPath: nil)
    }

    private static func parseRename(_ record: String, originalPath: String) throws -> GitFileStatus {
        let fields = record.split(separator: " ", maxSplits: 9, omittingEmptySubsequences: false)
        guard fields.count == 10 else { throw GitParsingError.malformedStatusRecord(record) }
        return try makeFile(
            xy: String(fields[1]),
            path: String(fields[9]),
            originalPath: originalPath
        )
    }

    private static func parseConflict(_ record: String) throws -> GitFileStatus {
        let fields = record.split(separator: " ", maxSplits: 10, omittingEmptySubsequences: false)
        guard fields.count == 11 else { throw GitParsingError.malformedStatusRecord(record) }
        var file = try makeFile(
            xy: String(fields[1]),
            path: String(fields[10]),
            originalPath: nil
        )
        file.kind = .conflicted
        file.isConflicted = true
        return file
    }

    private static func makeFile(xy: String, path: String,
                                 originalPath: String?) throws -> GitFileStatus {
        guard xy.count == 2, let indexCode = xy.first, let workTreeCode = xy.last else {
            throw GitParsingError.malformedStatusRecord(path)
        }
        let conflicted = indexCode == "U" || workTreeCode == "U"
            || ["AA", "DD", "AU", "UA", "DU", "UD"].contains(xy)
        let kind = conflicted
            ? GitFileChangeKind.conflicted
            : changeKind(indexCode == "." ? workTreeCode : indexCode)
        return GitFileStatus(
            path: path,
            originalPath: originalPath,
            indexCode: indexCode,
            workTreeCode: workTreeCode,
            kind: kind,
            isUntracked: false,
            isConflicted: conflicted
        )
    }

    private static func changeKind(_ code: Character) -> GitFileChangeKind {
        switch code {
        case "A": .added
        case "M": .modified
        case "D": .deleted
        case "R": .renamed
        case "C": .copied
        case "T": .typeChanged
        case "U": .conflicted
        default: .unknown
        }
    }

    private static func parseTracking(_ value: String) -> (ahead: Int, behind: Int) {
        var ahead = 0
        var behind = 0
        if value.contains("ahead"), let range = value.range(of: "ahead ") {
            ahead = Int(value[range.upperBound...].prefix { $0.isNumber }) ?? 0
        }
        if value.contains("behind"), let range = value.range(of: "behind ") {
            behind = Int(value[range.upperBound...].prefix { $0.isNumber }) ?? 0
        }
        return (ahead, behind)
    }
}

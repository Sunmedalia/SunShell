import Foundation

public enum RecordingState: Equatable, Sendable {
    case inactive
    case recording(startedAt: Date, fileURL: URL)
    case finishing
    case failed(String)
}

public struct RecordingMetadata: Identifiable, Codable, Hashable, Sendable {
    public var id: UUID
    public var sessionID: UUID?
    public var title: String
    public var fileURL: URL
    public var startedAt: Date
    public var duration: TimeInterval
    public var byteCount: Int64
    public var wasRecovered: Bool

    public init(id: UUID = UUID(), sessionID: UUID? = nil, title: String, fileURL: URL,
                startedAt: Date, duration: TimeInterval = 0, byteCount: Int64 = 0,
                wasRecovered: Bool = false) {
        self.id = id; self.sessionID = sessionID; self.title = title; self.fileURL = fileURL
        self.startedAt = startedAt; self.duration = duration; self.byteCount = byteCount
        self.wasRecovered = wasRecovered
    }
}

public struct AsciicastHeader: Codable, Equatable, Sendable {
    public var version: Int
    public var width: Int
    public var height: Int
    public var timestamp: TimeInterval
    public var env: [String: String]

    public init(version: Int = 2, width: Int, height: Int, timestamp: TimeInterval,
                env: [String: String]) {
        self.version = version; self.width = width; self.height = height
        self.timestamp = timestamp; self.env = env
    }
}

public struct AsciicastEvent: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable { case output = "o", input = "i", resize = "r", marker = "m" }
    public var time: TimeInterval
    public var kind: Kind
    public var data: String

    public init(time: TimeInterval, kind: Kind, data: String) {
        self.time = time; self.kind = kind; self.data = data
    }

    public init(from decoder: Decoder) throws {
        var container = try decoder.unkeyedContainer()
        time = try container.decode(TimeInterval.self)
        kind = try container.decode(Kind.self)
        data = try container.decode(String.self)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.unkeyedContainer()
        try container.encode(time); try container.encode(kind); try container.encode(data)
    }
}

public struct AsciicastDocument: Equatable, Sendable {
    public var header: AsciicastHeader
    public var events: [AsciicastEvent]
    public init(header: AsciicastHeader, events: [AsciicastEvent]) {
        self.header = header; self.events = events
    }

    public static func read(from url: URL) throws -> AsciicastDocument {
        let bytes = try Data(contentsOf: url)
        let lines = bytes.split(separator: 0x0A, omittingEmptySubsequences: true)
        guard let first = lines.first else { throw RecordingError.invalidCast(String(localized: "The recording is empty.")) }
        let decoder = JSONDecoder()
        let header: AsciicastHeader
        do { header = try decoder.decode(AsciicastHeader.self, from: Data(first)) }
        catch { throw RecordingError.invalidCast(String(localized: "The recording header is invalid.")) }
        guard header.version == 2 else { throw RecordingError.unsupportedVersion(header.version) }
        var events: [AsciicastEvent] = []
        events.reserveCapacity(max(0, lines.count - 1))
        for line in lines.dropFirst() {
            do { events.append(try decoder.decode(AsciicastEvent.self, from: Data(line))) }
            catch { throw RecordingError.invalidCast(String(localized: "The recording contains a malformed event.")) }
        }
        guard zip(events, events.dropFirst()).allSatisfy({ $0.time <= $1.time }) else {
            throw RecordingError.invalidCast(String(localized: "Recording timestamps are not monotonic."))
        }
        return AsciicastDocument(header: header, events: events)
    }
}

public enum RecordingError: LocalizedError, Equatable, Sendable {
    case alreadyRecording
    case notRecording
    case activeRecordings
    case invalidCast(String)
    case unsupportedVersion(Int)
    case invalidName
    case fileMissing

    public var errorDescription: String? {
        switch self {
        case .alreadyRecording: String(localized: "This terminal is already being recorded.")
        case .notRecording: String(localized: "This terminal is not being recorded.")
        case .activeRecordings: String(localized: "Stop active recordings before changing the recording folder.")
        case .invalidCast(let message): message
        case .unsupportedVersion(let version): String(localized: "Asciinema cast version is not supported.") + " \(version)"
        case .invalidName: String(localized: "The recording name is invalid.")
        case .fileMissing: String(localized: "The recording file no longer exists.")
        }
    }
}

/// Incrementally decodes terminal UTF-8 without replacing a scalar merely because it spans PTY chunks.
public struct UTF8StreamDecoder: Sendable {
    private var pending: [UInt8] = []
    public init() {}

    public mutating func decode(_ data: Data) -> String {
        pending.append(contentsOf: data)
        let split = completePrefixLength(in: pending)
        guard split > 0 else { return "" }
        let prefix = pending.prefix(split)
        pending.removeFirst(split)
        return String(decoding: prefix, as: UTF8.self)
    }

    public mutating func finish() -> String {
        defer { pending.removeAll(keepingCapacity: false) }
        return String(decoding: pending, as: UTF8.self)
    }

    private func completePrefixLength(in data: [UInt8]) -> Int {
        guard let last = data.last else { return 0 }
        if last < 0x80 { return data.count }
        var continuationCount = 0
        var index = data.count - 1
        while continuationCount < 3, data[index] & 0xC0 == 0x80 {
            continuationCount += 1
            if index == 0 { return data.count }
            index -= 1
        }
        let lead = data[index]
        let expected: Int
        switch lead {
        case 0xC2...0xDF: expected = 2
        case 0xE0...0xEF: expected = 3
        case 0xF0...0xF4: expected = 4
        default: return data.count
        }
        let available = data.count - index
        return available < expected ? index : data.count
    }
}

public actor RecordingCatalog {
    public static var defaultDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appending(path: "Movies", directoryHint: .isDirectory)
            .appending(path: "SunShell Recordings", directoryHint: .isDirectory)
    }

    public private(set) var directory: URL
    private var entries: [RecordingMetadata] = []
    private let fileManager: FileManager

    public init(directory: URL = RecordingCatalog.defaultDirectory, fileManager: FileManager = .default) {
        self.directory = directory; self.fileManager = fileManager
    }

    public func setDirectory(_ url: URL) throws {
        directory = url; entries = []
        try ensureDirectory(); try loadIndex()
    }

    public func recordings() throws -> [RecordingMetadata] {
        try ensureDirectory()
        if entries.isEmpty { try loadIndex() }
        return entries.sorted { $0.startedAt > $1.startedAt }
    }

    public func upsert(_ metadata: RecordingMetadata) throws {
        try ensureDirectory()
        if let index = entries.firstIndex(where: { $0.id == metadata.id }) { entries[index] = metadata }
        else { entries.append(metadata) }
        try saveIndex()
    }

    public func remove(_ id: UUID, deleteFile: Bool = true) throws {
        guard let entry = entries.first(where: { $0.id == id }) else { return }
        if deleteFile, fileManager.fileExists(atPath: entry.fileURL.path) { try fileManager.removeItem(at: entry.fileURL) }
        entries.removeAll { $0.id == id }; try saveIndex()
    }

    public func rename(_ id: UUID, title: String) throws -> RecordingMetadata {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let index = entries.firstIndex(where: { $0.id == id }) else {
            throw RecordingError.invalidName
        }
        let old = entries[index]
        guard fileManager.fileExists(atPath: old.fileURL.path) else { throw RecordingError.fileMissing }
        let destination = uniqueURL(baseName: Self.safeFileComponent(trimmed), extension: "cast")
        try fileManager.moveItem(at: old.fileURL, to: destination)
        entries[index].title = trimmed; entries[index].fileURL = destination
        try saveIndex(); return entries[index]
    }

    public func importCast(at source: URL) throws -> RecordingMetadata {
        let document = try AsciicastDocument.read(from: source)
        try ensureDirectory()
        let title = source.deletingPathExtension().lastPathComponent
        let destination = uniqueURL(baseName: Self.safeFileComponent(title), extension: "cast")
        if source.standardizedFileURL != destination.standardizedFileURL { try fileManager.copyItem(at: source, to: destination) }
        let attributes = try fileManager.attributesOfItem(atPath: destination.path)
        let metadata = RecordingMetadata(title: title, fileURL: destination,
                                         startedAt: Date(timeIntervalSince1970: document.header.timestamp),
                                         duration: document.events.last?.time ?? 0,
                                         byteCount: (attributes[.size] as? NSNumber)?.int64Value ?? 0)
        entries.append(metadata); try saveIndex(); return metadata
    }

    public func recoverPartials() throws -> [RecordingMetadata] {
        try ensureDirectory()
        if entries.isEmpty { try loadIndex() }
        let urls = try fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "partial" && $0.deletingPathExtension().pathExtension == "cast" }
        var recovered: [RecordingMetadata] = []
        for partial in urls {
            guard let metadata = try recover(partial) else { continue }
            entries.removeAll { $0.fileURL == metadata.fileURL || $0.fileURL == partial }
            entries.append(metadata); recovered.append(metadata)
        }
        if !recovered.isEmpty { try saveIndex() }
        return recovered
    }

    func ensureDirectory() throws {
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true,
                                        attributes: [.posixPermissions: 0o700])
    }

    func uniqueRecordingURLs(title: String, date: Date) -> (partial: URL, final: URL) {
        let formatter = DateFormatter(); formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH.mm.ss"
        let base = "\(formatter.string(from: date)) — \(Self.safeFileComponent(title))"
        let final = uniqueURL(baseName: base, extension: "cast")
        return (final.appendingPathExtension("partial"), final)
    }

    private func recover(_ partial: URL) throws -> RecordingMetadata? {
        var data = try Data(contentsOf: partial)
        guard let newline = data.lastIndex(of: 0x0A) else { return nil }
        data = data.prefix(through: newline)
        try data.write(to: partial, options: .atomic)
        let document: AsciicastDocument
        do { document = try AsciicastDocument.read(from: partial) } catch { return nil }
        var final = partial.deletingPathExtension()
        if fileManager.fileExists(atPath: final.path) {
            final = uniqueURL(baseName: final.deletingPathExtension().lastPathComponent, extension: "cast")
        }
        try fileManager.moveItem(at: partial, to: final)
        let attributes = try fileManager.attributesOfItem(atPath: final.path)
        return RecordingMetadata(title: final.deletingPathExtension().lastPathComponent, fileURL: final,
                                 startedAt: Date(timeIntervalSince1970: document.header.timestamp),
                                 duration: document.events.last?.time ?? 0,
                                 byteCount: (attributes[.size] as? NSNumber)?.int64Value ?? 0,
                                 wasRecovered: true)
    }

    private func loadIndex() throws {
        let url = indexURL
        guard fileManager.fileExists(atPath: url.path) else { entries = []; return }
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        entries = (try? decoder.decode([RecordingMetadata].self, from: Data(contentsOf: url))) ?? []
    }

    private func saveIndex() throws {
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601; encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(entries).write(to: indexURL, options: [.atomic, .completeFileProtection])
    }

    private var indexURL: URL { directory.appending(path: ".sunshell-recordings.json") }

    private func uniqueURL(baseName: String, extension fileExtension: String) -> URL {
        var candidate = directory.appending(path: baseName).appendingPathExtension(fileExtension)
        var suffix = 2
        while fileManager.fileExists(atPath: candidate.path) {
            candidate = directory.appending(path: "\(baseName) \(suffix)").appendingPathExtension(fileExtension)
            suffix += 1
        }
        return candidate
    }

    public static func safeFileComponent(_ value: String) -> String {
        let forbidden = CharacterSet(charactersIn: "/:\\\n\r\t\0")
        let cleaned = value.components(separatedBy: forbidden).joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return String((cleaned.isEmpty ? "Terminal" : cleaned).prefix(80))
    }
}

/// One terminal event on its way to a recording file.
public enum RecordedTerminalEvent: Sendable, Equatable {
    case output(Data)
    case resize(columns: Int, rows: Int)
}

public actor TerminalRecordingService {
    private struct ActiveRecording {
        var id: UUID
        var sessionID: UUID
        var title: String
        var startedAt: Date
        var startInstant: ContinuousClock.Instant
        var lastEventTime: TimeInterval
        var partialURL: URL
        var finalURL: URL
        var handle: FileHandle
        var decoder: UTF8StreamDecoder
        var bytesSinceSync: Int
        var lastSyncInstant: ContinuousClock.Instant
    }

    public let catalog: RecordingCatalog
    private let clock = ContinuousClock()
    private var active: [UUID: ActiveRecording] = [:]
    private var states: [UUID: RecordingState] = [:]
    private let encoder = JSONEncoder()

    public init(directory: URL = RecordingCatalog.defaultDirectory) {
        catalog = RecordingCatalog(directory: directory)
    }

    public func state(for sessionID: UUID) -> RecordingState { states[sessionID] ?? .inactive }
    public func activeSessionIDs() -> Set<UUID> { Set(active.keys) }

    public func setDirectory(_ directory: URL) async throws {
        guard active.isEmpty else { throw RecordingError.activeRecordings }
        try await catalog.setDirectory(directory)
    }

    @discardableResult
    public func start(sessionID: UUID, title: String, columns: Int, rows: Int,
                      shell: String) async throws -> RecordingMetadata {
        guard active[sessionID] == nil else { throw RecordingError.alreadyRecording }
        try await catalog.ensureDirectory()
        let startedAt = Date(); let urls = await catalog.uniqueRecordingURLs(title: title, date: startedAt)
        FileManager.default.createFile(atPath: urls.partial.path, contents: nil,
                                       attributes: [.posixPermissions: 0o600])
        let handle = try FileHandle(forWritingTo: urls.partial)
        let header = AsciicastHeader(width: max(columns, 2), height: max(rows, 2),
                                     timestamp: startedAt.timeIntervalSince1970,
                                     env: ["TERM": "xterm-256color", "SHELL": URL(fileURLWithPath: shell).lastPathComponent])
        do { try writeLine(encoder.encode(header), to: handle) }
        catch { try? handle.close(); try? FileManager.default.removeItem(at: urls.partial); throw error }
        let now = clock.now; let id = UUID()
        active[sessionID] = ActiveRecording(id: id, sessionID: sessionID, title: title, startedAt: startedAt,
                                            startInstant: now, lastEventTime: 0,
                                            partialURL: urls.partial, finalURL: urls.final, handle: handle,
                                            decoder: UTF8StreamDecoder(), bytesSinceSync: 0, lastSyncInstant: now)
        states[sessionID] = .recording(startedAt: startedAt, fileURL: urls.partial)
        return RecordingMetadata(id: id, sessionID: sessionID, title: title, fileURL: urls.partial, startedAt: startedAt)
    }

    /// Applies `events` in order and returns the failure message if the writer
    /// stopped part-way, so callers never have to poll `state(for:)` between
    /// events. Batching keeps a flooding terminal to one actor hop per batch
    /// instead of two per event.
    public func record(_ events: [RecordedTerminalEvent], sessionID: UUID) -> String? {
        for event in events {
            switch event {
            case .output(let data): recordOutput(sessionID: sessionID, data: data)
            case .resize(let columns, let rows):
                recordResize(sessionID: sessionID, columns: columns, rows: rows)
            }
            if case .failed(let message) = states[sessionID] ?? .inactive { return message }
        }
        return nil
    }

    public func recordOutput(sessionID: UUID, data: Data) {
        guard var recording = active[sessionID], !data.isEmpty else { return }
        let text = recording.decoder.decode(data)
        guard !text.isEmpty else { active[sessionID] = recording; return }
        do {
            try append(kind: .output, data: text, to: &recording)
            active[sessionID] = recording
        } catch { fail(sessionID: sessionID, recording: recording, error: error) }
    }

    public func recordResize(sessionID: UUID, columns: Int, rows: Int) {
        guard var recording = active[sessionID] else { return }
        do {
            try append(kind: .resize, data: "\(max(columns, 2))x\(max(rows, 2))", to: &recording)
            active[sessionID] = recording
        } catch { fail(sessionID: sessionID, recording: recording, error: error) }
    }

    @discardableResult
    public func stop(sessionID: UUID) async throws -> RecordingMetadata? {
        guard var recording = active.removeValue(forKey: sessionID) else {
            states[sessionID] = .inactive; return nil
        }
        states[sessionID] = .finishing
        do {
            let trailing = recording.decoder.finish()
            if !trailing.isEmpty { try append(kind: .output, data: trailing, to: &recording) }
            try recording.handle.synchronize(); try recording.handle.close()
            if FileManager.default.fileExists(atPath: recording.finalURL.path) {
                try FileManager.default.removeItem(at: recording.finalURL)
            }
            try FileManager.default.moveItem(at: recording.partialURL, to: recording.finalURL)
            let attributes = try FileManager.default.attributesOfItem(atPath: recording.finalURL.path)
            let metadata = RecordingMetadata(id: recording.id, sessionID: sessionID, title: recording.title,
                                             fileURL: recording.finalURL, startedAt: recording.startedAt,
                                             duration: recording.lastEventTime,
                                             byteCount: (attributes[.size] as? NSNumber)?.int64Value ?? 0)
            try await catalog.upsert(metadata); states[sessionID] = .inactive
            return metadata
        } catch {
            try? recording.handle.close(); states[sessionID] = .failed(error.localizedDescription); throw error
        }
    }

    public func stopAll() async -> [RecordingMetadata] {
        var completed: [RecordingMetadata] = []
        for id in Array(active.keys) {
            if let metadata = try? await stop(sessionID: id) { completed.append(metadata) }
        }
        return completed
    }

    private func append(kind: AsciicastEvent.Kind, data: String, to recording: inout ActiveRecording) throws {
        let elapsed = max(recording.lastEventTime, durationSeconds(from: recording.startInstant, to: clock.now))
        recording.lastEventTime = elapsed
        let encoded = try encoder.encode(AsciicastEvent(time: elapsed, kind: kind, data: data))
        try writeLine(encoded, to: recording.handle)
        recording.bytesSinceSync += encoded.count + 1
        let sinceSync = durationSeconds(from: recording.lastSyncInstant, to: clock.now)
        // Keep crash recovery bounded to roughly one second without forcing an
        // fsync for every 64 KiB during high-throughput terminal output.
        if recording.bytesSinceSync >= 1_048_576 || sinceSync >= 1 {
            try recording.handle.synchronize(); recording.bytesSinceSync = 0; recording.lastSyncInstant = clock.now
        }
    }

    private func writeLine(_ data: Data, to handle: FileHandle) throws {
        var line = data
        line.append(0x0A)
        try handle.write(contentsOf: line)
    }

    private func durationSeconds(from start: ContinuousClock.Instant, to end: ContinuousClock.Instant) -> TimeInterval {
        let duration = start.duration(to: end)
        return TimeInterval(duration.components.seconds) + TimeInterval(duration.components.attoseconds) / 1e18
    }

    private func fail(sessionID: UUID, recording: ActiveRecording, error: Error) {
        active.removeValue(forKey: sessionID); try? recording.handle.close()
        states[sessionID] = .failed(error.localizedDescription)
    }
}

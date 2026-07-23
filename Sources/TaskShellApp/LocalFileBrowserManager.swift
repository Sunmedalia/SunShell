import Darwin
import Foundation
import Observation

enum LocalFileKind: String, Sendable {
    case directory
    case symbolicLink
    case file
    case other
}

struct LocalFileEntry: Identifiable, Equatable, Sendable {
    var id: String { url.path }
    let url: URL
    let name: String
    let kind: LocalFileKind
    let isDirectory: Bool
    let size: Int64
    let modifiedAt: Date?
    let isHidden: Bool
}

struct LocalFileBrowserState: Equatable {
    var currentURL: URL?
    var entries: [LocalFileEntry] = []
    var backHistory: [URL] = []
    var forwardHistory: [URL] = []
    var selection: Set<String> = []
    var isFollowingTerminal = true
    var isLoading = false
    var error: String?

    var canGoBack: Bool { !backHistory.isEmpty }
    var canGoForward: Bool { !forwardHistory.isEmpty }
}

enum LocalFileBrowserError: LocalizedError, Equatable {
    case invalidName
    case destinationExists(String)
    case invalidMove
    case notDirectory(String)

    var errorDescription: String? {
        switch self {
        case .invalidName:
            String(localized: "The file name is invalid.")
        case .destinationExists(let name):
            String(localized: "An item named \(name) already exists.")
        case .invalidMove:
            String(localized: "A folder cannot be moved into itself or one of its subfolders.")
        case .notDirectory(let path):
            String(localized: "The folder is unavailable: \(path)")
        }
    }
}

enum LocalCopyConflictPolicy: Equatable, Sendable {
    case replace
    case keepBoth
}

protocol LocalFileSystem: Sendable {
    func entries(at directory: URL) throws -> [LocalFileEntry]
    func createDirectory(at url: URL) throws
    func moveItem(at source: URL, to destination: URL) throws
    func copyItem(at source: URL, to destination: URL) throws
    func removeItem(at url: URL) throws
    func trashItem(at url: URL) throws
    func itemExists(at url: URL) -> Bool
}

struct SystemLocalFileSystem: LocalFileSystem {
    func entries(at directory: URL) throws -> [LocalFileEntry] {
        let manager = FileManager.default
        let keys: Set<URLResourceKey> = [
            .isDirectoryKey,
            .isRegularFileKey,
            .isSymbolicLinkKey,
            .fileSizeKey,
            .contentModificationDateKey,
            .isHiddenKey
        ]
        let urls = try manager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: Array(keys),
            options: []
        )
        return try urls.map { url in
            let values = try url.resourceValues(forKeys: keys)
            let kind: LocalFileKind
            if values.isSymbolicLink == true { kind = .symbolicLink }
            else if values.isDirectory == true { kind = .directory }
            else if values.isRegularFile == true { kind = .file }
            else { kind = .other }
            let symbolicLinkTargetsDirectory = values.isSymbolicLink == true
                && (try? url.resolvingSymlinksInPath().resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
            return LocalFileEntry(
                url: url.standardizedFileURL,
                name: url.lastPathComponent,
                kind: kind,
                isDirectory: values.isDirectory == true || symbolicLinkTargetsDirectory,
                size: Int64(values.fileSize ?? 0),
                modifiedAt: values.contentModificationDate,
                isHidden: values.isHidden == true || url.lastPathComponent.hasPrefix(".")
            )
        }
    }

    func createDirectory(at url: URL) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
    }

    func moveItem(at source: URL, to destination: URL) throws {
        try FileManager.default.moveItem(at: source, to: destination)
    }

    func copyItem(at source: URL, to destination: URL) throws {
        try FileManager.default.copyItem(at: source, to: destination)
    }

    func removeItem(at url: URL) throws { try FileManager.default.removeItem(at: url) }

    func trashItem(at url: URL) throws {
        _ = try FileManager.default.trashItem(at: url, resultingItemURL: nil)
    }

    func itemExists(at url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }
}

@MainActor @Observable
final class LocalFileBrowserManager {
    private(set) var browsers: [UUID: LocalFileBrowserState] = [:]
    private let fileSystem: any LocalFileSystem
    private var navigationTokens: [UUID: UUID] = [:]
    private var activeSessionID: UUID?
    private var watcher: LocalDirectoryWatcher?
    private var refreshTask: Task<Void, Never>?

    init(fileSystem: any LocalFileSystem = SystemLocalFileSystem()) {
        self.fileSystem = fileSystem
    }

    func state(for sessionID: UUID) -> LocalFileBrowserState {
        browsers[sessionID] ?? .init()
    }

    func activate(sessionID: UUID, terminalDirectory: String?) async {
        await activate(
            sessionID: sessionID,
            terminalDirectories: terminalDirectory.map { [$0] } ?? []
        )
    }

    func activate(sessionID: UUID, terminalDirectories: [String]) async {
        activeSessionID = sessionID
        let existing = state(for: sessionID)
        if existing.isFollowingTerminal, !terminalDirectories.isEmpty {
            for path in terminalDirectories {
                guard let terminalURL = Self.directoryURL(path) else { continue }
                switch await load(terminalURL, sessionID: sessionID, history: .automatic) {
                case .success, .superseded:
                    return
                case .failed:
                    continue
                }
            }
        } else if let currentURL = existing.currentURL {
            await load(currentURL, sessionID: sessionID, history: .refresh)
            return
        }
        await load(FileManager.default.homeDirectoryForCurrentUser, sessionID: sessionID, history: .automatic)
    }

    func deactivate(sessionID: UUID) {
        guard activeSessionID == sessionID else { return }
        activeSessionID = nil
        stopWatching()
    }

    func synchronizeTerminalDirectory(_ path: String?, sessionID: UUID) async {
        guard state(for: sessionID).isFollowingTerminal,
              let target = Self.directoryURL(path),
              target != state(for: sessionID).currentURL else { return }
        await load(target, sessionID: sessionID, history: .automatic)
    }

    func resumeFollowing(sessionID: UUID, terminalDirectory: String?) async {
        await resumeFollowing(
            sessionID: sessionID,
            terminalDirectories: terminalDirectory.map { [$0] } ?? []
        )
    }

    func resumeFollowing(sessionID: UUID, terminalDirectories: [String]) async {
        var state = state(for: sessionID)
        state.isFollowingTerminal = true
        browsers[sessionID] = state
        for path in terminalDirectories {
            guard let target = Self.directoryURL(path) else { continue }
            switch await load(target, sessionID: sessionID, history: .automatic) {
            case .success, .superseded:
                return
            case .failed:
                continue
            }
        }
        await load(FileManager.default.homeDirectoryForCurrentUser, sessionID: sessionID, history: .automatic)
    }

    func navigate(to url: URL, sessionID: UUID) async {
        await load(url, sessionID: sessionID, history: .manual)
    }

    func navigate(to path: String, sessionID: UUID) async {
        guard let url = Self.directoryURL(path) else {
            setError(LocalFileBrowserError.notDirectory(path).localizedDescription, sessionID: sessionID)
            return
        }
        await navigate(to: url, sessionID: sessionID)
    }

    func goBack(sessionID: UUID) async {
        let previous = state(for: sessionID)
        guard let target = previous.backHistory.last else { return }
        await load(target, sessionID: sessionID, history: .back)
    }

    func goForward(sessionID: UUID) async {
        let previous = state(for: sessionID)
        guard let target = previous.forwardHistory.last else { return }
        await load(target, sessionID: sessionID, history: .forward)
    }

    func goParent(sessionID: UUID) async {
        guard let current = state(for: sessionID).currentURL else { return }
        let parent = current.deletingLastPathComponent()
        guard parent.path != current.path else { return }
        await navigate(to: parent, sessionID: sessionID)
    }

    func goHome(sessionID: UUID) async {
        await navigate(to: FileManager.default.homeDirectoryForCurrentUser, sessionID: sessionID)
    }

    func refresh(sessionID: UUID) async {
        guard let current = state(for: sessionID).currentURL else { return }
        await load(current, sessionID: sessionID, history: .refresh)
    }

    func setSelection(_ selection: Set<String>, sessionID: UUID) {
        var state = state(for: sessionID)
        state.selection = selection
        browsers[sessionID] = state
    }

    func createDirectory(name: String, sessionID: UUID) async throws {
        let name = try Self.validatedName(name)
        guard let directory = state(for: sessionID).currentURL else {
            throw LocalFileBrowserError.notDirectory("")
        }
        let target = directory.appending(path: name, directoryHint: .isDirectory)
        guard !fileSystem.itemExists(at: target) else {
            throw LocalFileBrowserError.destinationExists(name)
        }
        try await LocalFileWorker.createDirectory(target, fileSystem: fileSystem)
        await refresh(sessionID: sessionID)
    }

    func rename(_ entry: LocalFileEntry, to requestedName: String, sessionID: UUID) async throws {
        let name = try Self.validatedName(requestedName)
        guard let directory = state(for: sessionID).currentURL else {
            throw LocalFileBrowserError.notDirectory("")
        }
        let destination = directory.appending(path: name)
        guard destination.standardizedFileURL != entry.url.standardizedFileURL else { return }
        guard !fileSystem.itemExists(at: destination) else {
            throw LocalFileBrowserError.destinationExists(name)
        }
        try await LocalFileWorker.move([(entry.url, destination)], fileSystem: fileSystem)
        await refresh(sessionID: sessionID)
    }

    func move(_ entries: [LocalFileEntry], into directory: URL, sessionID: UUID) async throws {
        let destinations = try entries.map { entry -> (URL, URL) in
            let source = entry.url.standardizedFileURL
            let destination = directory.appending(path: entry.name).standardizedFileURL
            if entry.isDirectory,
               destination.path == source.path || destination.path.hasPrefix(source.path + "/") {
                throw LocalFileBrowserError.invalidMove
            }
            guard !fileSystem.itemExists(at: destination) else {
                throw LocalFileBrowserError.destinationExists(entry.name)
            }
            return (source, destination)
        }
        try await LocalFileWorker.move(destinations, fileSystem: fileSystem)
        await refresh(sessionID: sessionID)
    }

    func conflicts(copying urls: [URL], sessionID: UUID) -> [URL] {
        guard let directory = state(for: sessionID).currentURL else { return [] }
        return urls.filter { fileSystem.itemExists(at: directory.appending(path: $0.lastPathComponent)) }
    }

    func copy(_ urls: [URL], policy: LocalCopyConflictPolicy, sessionID: UUID) async throws {
        guard let directory = state(for: sessionID).currentURL else {
            throw LocalFileBrowserError.notDirectory("")
        }
        try await LocalFileWorker.copy(
            urls,
            into: directory,
            policy: policy,
            fileSystem: fileSystem
        )
        await refresh(sessionID: sessionID)
    }

    func moveToTrash(_ entries: [LocalFileEntry], sessionID: UUID) async throws {
        try await LocalFileWorker.trash(entries.map(\.url), fileSystem: fileSystem)
        await refresh(sessionID: sessionID)
    }

    static func validatedName(_ value: String) throws -> String {
        let name = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name != ".", name != "..",
              !name.contains("/"), !name.unicodeScalars.contains("\0") else {
            throw LocalFileBrowserError.invalidName
        }
        return name
    }

    private enum NavigationHistory: Equatable {
        case automatic
        case manual
        case back
        case forward
        case refresh
    }

    private enum LoadResult {
        case success
        case failed
        case superseded
    }

    @discardableResult
    private func load(
        _ requestedURL: URL,
        sessionID: UUID,
        history: NavigationHistory
    ) async -> LoadResult {
        let url = requestedURL.standardizedFileURL
        let token = UUID()
        navigationTokens[sessionID] = token
        var loading = state(for: sessionID)
        loading.isLoading = true
        loading.error = nil
        if history == .manual || history == .back || history == .forward {
            loading.isFollowingTerminal = false
        }
        browsers[sessionID] = loading

        let fileSystem = fileSystem
        do {
            let entries = try await LocalFileWorker.entries(url, fileSystem: fileSystem)
            guard navigationTokens[sessionID] == token else { return .superseded }
            var updated = state(for: sessionID)
            let previousURL = updated.currentURL
            switch history {
            case .manual:
                if let previousURL, previousURL != url {
                    updated.backHistory.append(previousURL)
                    updated.backHistory = Array(updated.backHistory.suffix(50))
                    updated.forwardHistory.removeAll()
                }
            case .back:
                _ = updated.backHistory.popLast()
                if let previousURL { updated.forwardHistory.append(previousURL) }
            case .forward:
                _ = updated.forwardHistory.popLast()
                if let previousURL { updated.backHistory.append(previousURL) }
            case .automatic, .refresh:
                break
            }
            updated.currentURL = url
            updated.entries = entries
            updated.selection.formIntersection(Set(entries.map(\.id)))
            updated.isLoading = false
            updated.error = nil
            browsers[sessionID] = updated
            if activeSessionID == sessionID { startWatching(url, sessionID: sessionID) }
            return .success
        } catch {
            guard navigationTokens[sessionID] == token else { return .superseded }
            var failed = state(for: sessionID)
            failed.isLoading = false
            failed.error = error.localizedDescription
            browsers[sessionID] = failed
            if activeSessionID == sessionID, failed.currentURL == nil { stopWatching() }
            return .failed
        }
    }

    private func setError(_ message: String, sessionID: UUID) {
        var state = state(for: sessionID)
        state.error = message
        state.isLoading = false
        browsers[sessionID] = state
    }

    private func startWatching(_ url: URL, sessionID: UUID) {
        watcher?.cancel()
        watcher = LocalDirectoryWatcher(url: url) { [weak self] in
            Task { @MainActor [weak self] in self?.scheduleWatcherRefresh(sessionID: sessionID) }
        }
    }

    private func scheduleWatcherRefresh(sessionID: UUID) {
        refreshTask?.cancel()
        refreshTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(220))
            guard !Task.isCancelled, let self, self.activeSessionID == sessionID else { return }
            await self.refresh(sessionID: sessionID)
        }
    }

    private func stopWatching() {
        refreshTask?.cancel()
        refreshTask = nil
        watcher?.cancel()
        watcher = nil
    }

    private static func directoryURL(_ path: String?) -> URL? {
        guard var path = path?.trimmingCharacters(in: .whitespacesAndNewlines), !path.isEmpty else { return nil }
        if path == "~" { path = FileManager.default.homeDirectoryForCurrentUser.path }
        else if path.hasPrefix("~/") {
            path = FileManager.default.homeDirectoryForCurrentUser
                .appending(path: String(path.dropFirst(2))).path
        }
        return URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
    }

}

private final class LocalDirectoryWatcher: @unchecked Sendable {
    private let descriptor: Int32
    private let source: DispatchSourceFileSystemObject

    init?(url: URL, onChange: @escaping @Sendable () -> Void) {
        descriptor = open(url.path, O_EVTONLY)
        guard descriptor >= 0 else { return nil }
        source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: descriptor,
            eventMask: [.write, .delete, .rename, .attrib, .extend, .link, .revoke],
            queue: DispatchQueue.global(qos: .utility)
        )
        source.setEventHandler(handler: onChange)
        source.setCancelHandler { [descriptor] in close(descriptor) }
        source.resume()
    }

    func cancel() { source.cancel() }

    deinit { source.cancel() }
}

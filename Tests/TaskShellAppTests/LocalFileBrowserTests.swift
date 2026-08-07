import Foundation
import Testing
@testable import TaskShellApp
import TaskShellCore

@Test func fileBrowserRecognizesFilesThatCanOpenInATerminalEditor() {
    #expect(FileBrowserTextEditing.supports("notes.txt"))
    #expect(FileBrowserTextEditing.supports("Package.swift"))
    #expect(FileBrowserTextEditing.supports(".bashrc"))
    #expect(FileBrowserTextEditing.supports("Dockerfile"))
    #expect(!FileBrowserTextEditing.supports("archive.zip"))
    #expect(!FileBrowserTextEditing.supports("photo.png"))
    #expect(!FileBrowserTextEditing.supports(".DS_Store"))
}

@MainActor
@Test func fileEditorUsesADedicatedTransientSessionForEveryFile() throws {
    let model = AppModel()
    let source = TerminalSession(kind: .local, title: "Local shell")
    let first = try #require(model.makeFileEditorWindow(path: "/tmp/first.txt", sourceSession: source))
    let second = try #require(model.makeFileEditorWindow(path: "/tmp/second.txt", sourceSession: source))

    #expect(first != second)
    #expect(model.fileEditorWindows[first]?.session.kind == .local)
    #expect(model.fileEditorWindows[first]?.session.launchIntent == .textEditor(path: "/tmp/first.txt"))
    #expect(model.fileEditorWindows[second]?.title == "second.txt")

    model.closeFileEditorWindow(first)
    model.closeFileEditorWindow(second)
    #expect(model.fileEditorWindows.isEmpty)
}

@MainActor
@Test func localFileBrowserListsFilesAndPausesTerminalFollowing() async throws {
    let root = FileManager.default.temporaryDirectory
        .appending(path: "sunshell-local-browser-\(UUID().uuidString)", directoryHint: .isDirectory)
    let child = root.appending(path: "child", directoryHint: .isDirectory)
    let other = root.appending(path: "other", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: child, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
    try Data("hello".utf8).write(to: root.appending(path: "readme.txt"))
    try Data("hidden".utf8).write(to: root.appending(path: ".secret"))
    try FileManager.default.createSymbolicLink(
        at: root.appending(path: "child-link"),
        withDestinationURL: child
    )
    defer { try? FileManager.default.removeItem(at: root) }

    let manager = LocalFileBrowserManager()
    let sessionID = UUID()
    await manager.activate(sessionID: sessionID, terminalDirectory: root.path)

    let initial = manager.state(for: sessionID)
    #expect(initial.currentURL == root.standardizedFileURL)
    #expect(initial.entries.contains { $0.name == "readme.txt" && $0.kind == .file })
    #expect(initial.entries.contains { $0.name == ".secret" && $0.isHidden })
    #expect(initial.entries.contains { $0.name == "child" && $0.isDirectory })
    #expect(initial.entries.contains { $0.name == "child-link" && $0.kind == .symbolicLink })
    #expect(initial.entries.contains { $0.name == "child-link" && $0.isDirectory })
    #expect(initial.isFollowingTerminal)

    await manager.navigate(to: child, sessionID: sessionID)
    #expect(manager.state(for: sessionID).currentURL == child.standardizedFileURL)
    #expect(!manager.state(for: sessionID).isFollowingTerminal)
    #expect(manager.state(for: sessionID).canGoBack)

    await manager.synchronizeTerminalDirectory(other.path, sessionID: sessionID)
    #expect(manager.state(for: sessionID).currentURL == child.standardizedFileURL)

    await manager.goBack(sessionID: sessionID)
    #expect(manager.state(for: sessionID).currentURL == root.standardizedFileURL)
    await manager.goForward(sessionID: sessionID)
    #expect(manager.state(for: sessionID).currentURL == child.standardizedFileURL)

    await manager.resumeFollowing(sessionID: sessionID, terminalDirectory: other.path)
    #expect(manager.state(for: sessionID).currentURL == other.standardizedFileURL)
    #expect(manager.state(for: sessionID).isFollowingTerminal)

    let secondSessionID = UUID()
    await manager.activate(sessionID: secondSessionID, terminalDirectory: root.path)
    #expect(manager.state(for: secondSessionID).currentURL == root.standardizedFileURL)
    #expect(manager.state(for: sessionID).currentURL == other.standardizedFileURL)
    manager.deactivate(sessionID: secondSessionID)

    let fallbackSessionID = UUID()
    await manager.activate(
        sessionID: fallbackSessionID,
        terminalDirectories: [root.appending(path: "missing").path, root.path]
    )
    #expect(manager.state(for: fallbackSessionID).currentURL == root.standardizedFileURL)
    manager.deactivate(sessionID: fallbackSessionID)
}

@MainActor
@Test func localFileBrowserSafelyCreatesRenamesCopiesMovesAndTrashes() async throws {
    let root = FileManager.default.temporaryDirectory
        .appending(path: "sunshell-local-operations-\(UUID().uuidString)", directoryHint: .isDirectory)
    let imports = FileManager.default.temporaryDirectory
        .appending(path: "sunshell-local-imports-\(UUID().uuidString)", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: imports, withIntermediateDirectories: true)
    try Data("source".utf8).write(to: root.appending(path: "source.txt"))
    try Data("existing".utf8).write(to: root.appending(path: "report.txt"))
    let imported = imports.appending(path: "report.txt")
    try Data("imported".utf8).write(to: imported)
    defer {
        try? FileManager.default.removeItem(at: root)
        try? FileManager.default.removeItem(at: imports)
    }

    let fileSystem = RecordingLocalFileSystem()
    let manager = LocalFileBrowserManager(fileSystem: fileSystem)
    let sessionID = UUID()
    await manager.activate(sessionID: sessionID, terminalDirectory: root.path)

    try await manager.createDirectory(name: "target", sessionID: sessionID)
    #expect(FileManager.default.fileExists(atPath: root.appending(path: "target").path))

    let source = try #require(manager.state(for: sessionID).entries.first { $0.name == "source.txt" })
    try await manager.rename(source, to: "renamed.txt", sessionID: sessionID)
    #expect(FileManager.default.fileExists(atPath: root.appending(path: "renamed.txt").path))

    try await manager.copy([imported], policy: .keepBoth, sessionID: sessionID)
    let keptCopy = root.appending(path: "report copy.txt")
    #expect(FileManager.default.fileExists(atPath: keptCopy.path))

    try await manager.copy([imported], policy: .replace, sessionID: sessionID)
    #expect(try String(contentsOf: root.appending(path: "report.txt"), encoding: .utf8) == "imported")
    #expect(fileSystem.trashedURLs.first == root.appending(path: "report.txt"))

    let renamed = try #require(manager.state(for: sessionID).entries.first { $0.name == "renamed.txt" })
    try await manager.move(
        [renamed],
        into: root.appending(path: "target", directoryHint: .isDirectory),
        sessionID: sessionID
    )
    #expect(FileManager.default.fileExists(atPath: root.appending(path: "target/renamed.txt").path))

    let copyEntry = try #require(manager.state(for: sessionID).entries.first { $0.url == keptCopy })
    try await manager.moveToTrash([copyEntry], sessionID: sessionID)
    #expect(fileSystem.trashedURLs == [root.appending(path: "report.txt"), keptCopy])
    #expect(!FileManager.default.fileExists(atPath: keptCopy.path))

    #expect(throws: LocalFileBrowserError.invalidName) {
        try LocalFileBrowserManager.validatedName("../unsafe")
    }
    let target = try #require(manager.state(for: sessionID).entries.first { $0.name == "target" })
    await #expect(throws: LocalFileBrowserError.invalidMove) {
        try await manager.move(
            [target],
            into: target.url.appending(path: "descendant", directoryHint: .isDirectory),
            sessionID: sessionID
        )
    }
    manager.deactivate(sessionID: sessionID)
}

@MainActor
@Test func localFileBrowserRefreshesAfterExternalDirectoryChanges() async throws {
    let root = FileManager.default.temporaryDirectory
        .appending(path: "sunshell-local-watcher-\(UUID().uuidString)", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let manager = LocalFileBrowserManager()
    let sessionID = UUID()
    await manager.activate(sessionID: sessionID, terminalDirectory: root.path)

    try Data("new".utf8).write(to: root.appending(path: "created-externally.txt"))
    for _ in 0..<40 where !manager.state(for: sessionID).entries.contains(where: {
        $0.name == "created-externally.txt"
    }) {
        try await Task.sleep(for: .milliseconds(50))
    }

    #expect(manager.state(for: sessionID).entries.contains { $0.name == "created-externally.txt" })
    manager.deactivate(sessionID: sessionID)
}

@Test func sharedFileBrowserFilterHandlesHiddenAndSearchState() {
    #expect(FileBrowserFilter.includes(
        name: "README.md", isHidden: false, showsHiddenFiles: false, searchText: "read"
    ))
    #expect(!FileBrowserFilter.includes(
        name: ".env", isHidden: true, showsHiddenFiles: false, searchText: ""
    ))
    #expect(FileBrowserFilter.includes(
        name: ".env", isHidden: true, showsHiddenFiles: true, searchText: "env"
    ))
}

@Test func fileBrowserClickInteractionSupportsSelectionAndDoubleClick() {
    let ordered = ["one", "two", "three", "four"]
    let replaced = FileBrowserInteraction.selectionAfterClick(
        "two",
        orderedIDs: ordered,
        currentIDs: ["one"],
        anchorID: "one",
        togglesSelection: false,
        extendsRange: false
    )
    #expect(replaced.ids == ["two"])

    let ranged = FileBrowserInteraction.selectionAfterClick(
        "four",
        orderedIDs: ordered,
        currentIDs: replaced.ids,
        anchorID: replaced.anchorID,
        togglesSelection: false,
        extendsRange: true
    )
    #expect(ranged.ids == ["two", "three", "four"])

    let previous = FileBrowserRowClick(id: "two", uptime: 10)
    #expect(FileBrowserInteraction.registersDoubleClick(
        "two",
        previous: previous,
        uptime: 10.2,
        interval: 0.5
    ))
    #expect(!FileBrowserInteraction.registersDoubleClick(
        "three",
        previous: previous,
        uptime: 10.2,
        interval: 0.5
    ))
}

@MainActor
@Test func localFileBrowserDiscardsStaleDirectoryResults() async throws {
    let slow = URL(fileURLWithPath: "/virtual/slow", isDirectory: true)
    let fast = URL(fileURLWithPath: "/virtual/fast", isDirectory: true)
    let fileSystem = DelayedLocalFileSystem(slowURL: slow)
    let manager = LocalFileBrowserManager(fileSystem: fileSystem)
    let sessionID = UUID()

    let slowTask = Task {
        await manager.activate(sessionID: sessionID, terminalDirectory: slow.path)
    }
    try await Task.sleep(for: .milliseconds(20))
    await manager.navigate(to: fast, sessionID: sessionID)
    await slowTask.value

    let state = manager.state(for: sessionID)
    #expect(state.currentURL == fast)
    #expect(state.entries.map(\.name) == ["fast.txt"])
    manager.setSelection(["/virtual/fast/fast.txt", "/missing"], sessionID: sessionID)
    await manager.refresh(sessionID: sessionID)
    #expect(manager.state(for: sessionID).selection == ["/virtual/fast/fast.txt"])
    manager.deactivate(sessionID: sessionID)
}

private final class RecordingLocalFileSystem: LocalFileSystem, @unchecked Sendable {
    private let base = SystemLocalFileSystem()
    private let lock = NSLock()
    private var recordedTrash: [URL] = []

    var trashedURLs: [URL] { lock.withLock { recordedTrash } }

    func entries(at directory: URL) throws -> [LocalFileEntry] { try base.entries(at: directory) }
    func createDirectory(at url: URL) throws { try base.createDirectory(at: url) }
    func moveItem(at source: URL, to destination: URL) throws {
        try base.moveItem(at: source, to: destination)
    }
    func copyItem(at source: URL, to destination: URL) throws {
        try base.copyItem(at: source, to: destination)
    }
    func removeItem(at url: URL) throws { try base.removeItem(at: url) }
    func trashItem(at url: URL) throws {
        lock.withLock { recordedTrash.append(url) }
        try base.removeItem(at: url)
    }
    func itemExists(at url: URL) -> Bool { base.itemExists(at: url) }
}

private struct DelayedLocalFileSystem: LocalFileSystem {
    let slowURL: URL

    func entries(at directory: URL) throws -> [LocalFileEntry] {
        if directory == slowURL { Thread.sleep(forTimeInterval: 0.15) }
        let name = directory == slowURL ? "slow.txt" : "fast.txt"
        return [LocalFileEntry(
            url: directory.appending(path: name),
            name: name,
            kind: .file,
            isDirectory: false,
            size: 1,
            modifiedAt: nil,
            isHidden: false
        )]
    }

    func createDirectory(at url: URL) throws {}
    func moveItem(at source: URL, to destination: URL) throws {}
    func copyItem(at source: URL, to destination: URL) throws {}
    func removeItem(at url: URL) throws {}
    func trashItem(at url: URL) throws {}
    func itemExists(at url: URL) -> Bool { false }
}

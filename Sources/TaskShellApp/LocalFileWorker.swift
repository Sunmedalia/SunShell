import Foundation

enum LocalFileWorker {
    static func entries(
        _ directory: URL,
        fileSystem: any LocalFileSystem
    ) async throws -> [LocalFileEntry] {
        try await Task.detached { try fileSystem.entries(at: directory) }.value
    }

    static func createDirectory(
        _ url: URL,
        fileSystem: any LocalFileSystem
    ) async throws {
        try await Task.detached { try fileSystem.createDirectory(at: url) }.value
    }

    static func move(
        _ operations: [(source: URL, destination: URL)],
        fileSystem: any LocalFileSystem
    ) async throws {
        try await Task.detached {
            for operation in operations {
                try fileSystem.moveItem(at: operation.source, to: operation.destination)
            }
        }.value
    }

    static func copy(
        _ urls: [URL],
        into directory: URL,
        policy: LocalCopyConflictPolicy,
        fileSystem: any LocalFileSystem
    ) async throws {
        try await Task.detached {
            for source in urls {
                let requested = directory.appending(path: source.lastPathComponent)
                let destination = policy == .keepBoth
                    ? availableCopyURL(requested, fileSystem: fileSystem)
                    : requested
                if policy == .replace, fileSystem.itemExists(at: destination) {
                    try replaceCopy(source, destination: destination, fileSystem: fileSystem)
                } else {
                    try fileSystem.copyItem(at: source, to: destination)
                }
            }
        }.value
    }

    static func trash(_ urls: [URL], fileSystem: any LocalFileSystem) async throws {
        try await Task.detached {
            for url in urls { try fileSystem.trashItem(at: url) }
        }.value
    }

    private static func replaceCopy(
        _ source: URL,
        destination: URL,
        fileSystem: any LocalFileSystem
    ) throws {
        let directory = destination.deletingLastPathComponent()
        let temporary = directory.appending(path: ".sunshell-copy-\(UUID().uuidString)")
        try fileSystem.copyItem(at: source, to: temporary)
        do {
            try fileSystem.trashItem(at: destination)
            try fileSystem.moveItem(at: temporary, to: destination)
        } catch {
            try? fileSystem.removeItem(at: temporary)
            throw error
        }
    }

    private static func availableCopyURL(
        _ requested: URL,
        fileSystem: any LocalFileSystem
    ) -> URL {
        guard fileSystem.itemExists(at: requested) else { return requested }
        let extensionName = requested.pathExtension
        let stem = extensionName.isEmpty
            ? requested.lastPathComponent
            : requested.deletingPathExtension().lastPathComponent
        for number in 1...10_000 {
            let suffix = number == 1 ? " copy" : " copy \(number)"
            var candidate = requested.deletingLastPathComponent().appending(path: stem + suffix)
            if !extensionName.isEmpty { candidate.appendPathExtension(extensionName) }
            if !fileSystem.itemExists(at: candidate) { return candidate }
        }
        var fallback = requested.deletingLastPathComponent()
            .appending(path: "\(stem) copy \(UUID().uuidString)")
        if !extensionName.isEmpty { fallback.appendPathExtension(extensionName) }
        return fallback
    }
}

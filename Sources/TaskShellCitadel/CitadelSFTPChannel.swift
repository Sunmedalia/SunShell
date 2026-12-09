@preconcurrency import Citadel
import Foundation
import NIOCore
import TaskShellCore

private final class CitadelSFTPCancellationController: @unchecked Sendable {
    private let lock = NSLock()
    private var activeTasks: [UUID: @Sendable () -> Void] = [:]

    func register(cancel: @escaping @Sendable () -> Void) -> UUID {
        let id = UUID()
        lock.lock()
        activeTasks[id] = cancel
        lock.unlock()
        return id
    }

    func unregister(_ id: UUID) {
        lock.lock()
        activeTasks.removeValue(forKey: id)
        lock.unlock()
    }

    func cancelAll() {
        lock.lock()
        let cancellers = Array(activeTasks.values)
        activeTasks.removeAll()
        lock.unlock()
        for cancel in cancellers {
            cancel()
        }
    }
}

private final class CitadelProgressAccumulator: @unchecked Sendable {
    private let lock = NSLock()
    private var bytes: Int64 = 0
    private let handler: (@Sendable (Int64) -> Void)?

    init(_ handler: (@Sendable (Int64) -> Void)?) {
        self.handler = handler
    }

    func advance(by delta: Int64) {
        guard delta > 0, let handler else { return }
        lock.lock()
        bytes += delta
        let total = bytes
        lock.unlock()
        handler(total)
    }
}

/// Native SFTP v3 channel multiplexed onto a pooled Citadel `SSHClient`.
///
/// Streams uploads and downloads in 32 KiB chunks directly against `FileHandle`
/// so large transfers keep O(1) memory and report live progress. Automatically
/// recycles the lightweight SFTP subchannel every 48 `list` calls to guard
/// against Citadel 0.12.1's unclosed `opendir` directory handle.
public actor CitadelSFTPChannel: SFTPChannel {
    /// OpenSSH `sftp-server` defaults to 100 open handles per subsystem session.
    /// Recycling at 48 leaves ample headroom for concurrent file transfers.
    internal static let maxListOperationsPerSubchannel = 48
    private static let downloadChunkLength: UInt32 = 32_768
    private static let uploadChunkLength = 32_000

    private let client: UncheckedSSHClient
    private var sftp: Citadel.SFTPClient?
    private var listOperationsSinceOpen = 0
    private var closed = false
    private let cancellation = CitadelSFTPCancellationController()

    internal static func open(client: UncheckedSSHClient) async throws -> CitadelSFTPChannel {
        let channel = CitadelSFTPChannel(client: client)
        _ = try await channel.ensureSubchannel(forceRecycle: false)
        return channel
    }

    private init(client: UncheckedSSHClient) {
        self.client = client
    }

    public var isActive: Bool {
        !closed && client.value.isConnected && (sftp?.isActive ?? false)
    }

    public func close() async {
        closed = true
        cancellation.cancelAll()
        let active = sftp
        sftp = nil
        if let active {
            try? await active.close()
        }
    }

    public func workingDirectory() async throws -> String {
        try await mapErrors {
            let subchannel = try await ensureSubchannel(forceRecycle: false)
            return try await subchannel.getRealPath(atPath: ".")
        }
    }

    public func list(path: String) async throws -> [RemoteFileEntry] {
        try await mapErrors {
            let shouldRecycle = listOperationsSinceOpen >= Self.maxListOperationsPerSubchannel
            let subchannel = try await ensureSubchannel(forceRecycle: shouldRecycle)
            let resolvedBase = path.hasPrefix("/") ? path : try await subchannel.getRealPath(atPath: path)
            listOperationsSinceOpen += 1
            let messages = try await subchannel.listDirectory(atPath: resolvedBase)
            return Self.buildEntries(from: messages, basePath: resolvedBase)
        }
    }

    public func initialDirectory(path: String?) async throws -> (
        path: String,
        homePath: String,
        entries: [RemoteFileEntry]
    ) {
        try await mapErrors {
            let home = try await workingDirectory()
            let requested = path.flatMap { $0.isEmpty ? nil : $0 }
            let target = requested ?? home
            let entries = try await list(path: target)
            return (target, home, entries)
        }
    }

    public func upload(localURL: URL, remotePath: String, recursive: Bool) async throws {
        try await upload(localURL: localURL, remotePath: remotePath, recursive: recursive, onProgress: nil)
    }

    public func upload(
        localURL: URL,
        remotePath: String,
        recursive: Bool,
        onProgress: (@Sendable (Int64) -> Void)?
    ) async throws {
        let subchannel = try await mapErrors { try await ensureSubchannel(forceRecycle: false) }
        let accumulator = CitadelProgressAccumulator(onProgress)
        try await runCancellableTransfer {
            try await Self.uploadItem(
                localURL: localURL,
                remotePath: remotePath,
                recursive: recursive,
                sftp: subchannel,
                progress: accumulator
            )
        }
    }

    public func download(remotePath: String, localURL: URL, recursive: Bool) async throws {
        try await download(remotePath: remotePath, localURL: localURL, recursive: recursive, onProgress: nil)
    }

    public func download(
        remotePath: String,
        localURL: URL,
        recursive: Bool,
        onProgress: (@Sendable (Int64) -> Void)?
    ) async throws {
        let subchannel = try await mapErrors { try await ensureSubchannel(forceRecycle: false) }
        let accumulator = CitadelProgressAccumulator(onProgress)
        try await runCancellableTransfer {
            if recursive {
                let isDirectory = try await Self.isRemoteDirectory(path: remotePath, sftp: subchannel)
                if isDirectory {
                    try await self.downloadDirectory(
                        remotePath: remotePath,
                        localURL: localURL,
                        progress: accumulator
                    )
                    return
                }
            }
            try await Self.downloadSingleFile(
                remotePath: remotePath,
                localURL: localURL,
                sftp: subchannel,
                progress: accumulator
            )
        }
    }

    public func rename(from: String, to: String) async throws {
        try await mapErrors {
            let subchannel = try await ensureSubchannel(forceRecycle: false)
            try await subchannel.rename(at: from, to: to)
        }
    }

    public func createDirectory(path: String) async throws {
        try await mapErrors {
            let subchannel = try await ensureSubchannel(forceRecycle: false)
            try await subchannel.createDirectory(atPath: path)
        }
    }

    public func changePermissions(path: String, mode: String) async throws {
        let validated = try SFTPPermissions.validate(mode)
        guard let numericMode = UInt32(validated, radix: 8) else {
            throw TaskShellCore.SFTPError.invalidPermissions
        }
        try await mapErrors {
            let subchannel = try await ensureSubchannel(forceRecycle: false)
            var attributes = SFTPFileAttributes()
            attributes.permissions = numericMode
            try await subchannel.setAttributes(at: path, to: attributes)
        }
    }

    public func changePermissions(paths: [String], mode: String) async throws {
        guard !paths.isEmpty else { return }
        let validated = try SFTPPermissions.validate(mode)
        guard let numericMode = UInt32(validated, radix: 8) else {
            throw TaskShellCore.SFTPError.invalidPermissions
        }
        try await mapErrors {
            let subchannel = try await ensureSubchannel(forceRecycle: false)
            var attributes = SFTPFileAttributes()
            attributes.permissions = numericMode
            for path in paths {
                try Task.checkCancellation()
                try await subchannel.setAttributes(at: path, to: attributes)
            }
        }
    }

    public func remove(path: String, recursive: Bool) async throws {
        try await mapErrors {
            if recursive {
                let entries = try await list(path: path)
                for entry in entries {
                    try Task.checkCancellation()
                    try await remove(path: entry.path, recursive: entry.kind == .directory)
                }
                let subchannel = try await ensureSubchannel(forceRecycle: false)
                try await subchannel.rmdir(at: path)
            } else {
                let subchannel = try await ensureSubchannel(forceRecycle: false)
                try await subchannel.remove(at: path)
            }
        }
    }

    public nonisolated func cancelCurrentOperation() async {
        cancellation.cancelAll()
    }

    // MARK: - Subchannel management

    private func ensureSubchannel(forceRecycle: Bool) async throws -> Citadel.SFTPClient {
        guard !closed else {
            throw TaskShellCore.SFTPError.cancelled
        }
        guard client.value.isConnected else {
            sftp = nil
            throw TaskShellCore.SFTPError.commandFailed("The SSH connection is closed.")
        }
        if !forceRecycle, let existing = sftp, existing.isActive {
            return existing
        }
        if let previous = sftp {
            sftp = nil
            try? await previous.close()
        }
        let opened = try await client.value.openSFTP()
        guard !closed else {
            try? await opened.close()
            throw TaskShellCore.SFTPError.cancelled
        }
        sftp = opened
        listOperationsSinceOpen = 0
        return opened
    }

    // MARK: - Cancellable transfer execution

    private func runCancellableTransfer(
        _ work: @escaping @Sendable () async throws -> Void
    ) async throws {
        let transferTask = Task {
            try await work()
        }
        let token = cancellation.register {
            transferTask.cancel()
        }
        defer { cancellation.unregister(token) }
        do {
            try await withTaskCancellationHandler {
                try await transferTask.value
            } onCancel: {
                transferTask.cancel()
            }
        } catch {
            throw Self.normalizeError(error)
        }
    }

    // MARK: - Streaming file & directory transfers

    private static func uploadItem(
        localURL: URL,
        remotePath: String,
        recursive: Bool,
        sftp: Citadel.SFTPClient,
        progress: CitadelProgressAccumulator
    ) async throws {
        try Task.checkCancellation()
        let resourceValues = try localURL.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        if recursive, resourceValues.isDirectory == true, resourceValues.isSymbolicLink != true {
            try await ensureRemoteDirectoryExists(remotePath, sftp: sftp)
            let children = try FileManager.default.contentsOfDirectory(
                at: localURL,
                includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey]
            )
            for child in children {
                try Task.checkCancellation()
                let childRemote = SFTPPathQuoting.join(directory: remotePath, name: child.lastPathComponent)
                try await uploadItem(
                    localURL: child,
                    remotePath: childRemote,
                    recursive: true,
                    sftp: sftp,
                    progress: progress
                )
            }
            return
        }
        try await uploadSingleFile(
            localURL: localURL,
            remotePath: remotePath,
            sftp: sftp,
            progress: progress
        )
    }

    private static func uploadSingleFile(
        localURL: URL,
        remotePath: String,
        sftp: Citadel.SFTPClient,
        progress: CitadelProgressAccumulator
    ) async throws {
        let localHandle = try FileHandle(forReadingFrom: localURL)
        defer { try? localHandle.close() }
        let remoteFile = try await sftp.openFile(
            filePath: remotePath,
            flags: [.write, .create, .truncate]
        )
        var offset: UInt64 = 0
        do {
            while true {
                try Task.checkCancellation()
                guard let chunk = try localHandle.read(upToCount: uploadChunkLength), !chunk.isEmpty else {
                    break
                }
                try await remoteFile.write(ByteBuffer(data: chunk), at: offset)
                offset += UInt64(chunk.count)
                progress.advance(by: Int64(chunk.count))
            }
            try await remoteFile.close()
        } catch {
            try? await remoteFile.close()
            throw error
        }
    }

    private func downloadDirectory(
        remotePath: String,
        localURL: URL,
        progress: CitadelProgressAccumulator
    ) async throws {
        try Task.checkCancellation()
        try FileManager.default.createDirectory(at: localURL, withIntermediateDirectories: true)
        let entries = try await list(path: remotePath)
        for entry in entries {
            try Task.checkCancellation()
            let destination = localURL.appending(path: entry.name)
            if entry.kind == .directory {
                try await downloadDirectory(
                    remotePath: entry.path,
                    localURL: destination,
                    progress: progress
                )
            } else if entry.kind == .file {
                let subchannel = try await ensureSubchannel(forceRecycle: false)
                try await Self.downloadSingleFile(
                    remotePath: entry.path,
                    localURL: destination,
                    sftp: subchannel,
                    progress: progress
                )
            }
        }
    }

    private static func downloadSingleFile(
        remotePath: String,
        localURL: URL,
        sftp: Citadel.SFTPClient,
        progress: CitadelProgressAccumulator
    ) async throws {
        let parentDirectory = localURL.deletingLastPathComponent()
        if !FileManager.default.fileExists(atPath: parentDirectory.path) {
            try FileManager.default.createDirectory(at: parentDirectory, withIntermediateDirectories: true)
        }
        guard FileManager.default.createFile(atPath: localURL.path, contents: nil) else {
            throw TaskShellCore.SFTPError.commandFailed(
                "Could not create local destination file at \(localURL.path)."
            )
        }
        let localHandle = try FileHandle(forWritingTo: localURL)
        defer { try? localHandle.close() }
        let remoteFile = try await sftp.openFile(filePath: remotePath, flags: .read)
        var offset: UInt64 = 0
        do {
            while true {
                try Task.checkCancellation()
                let buffer: ByteBuffer
                do {
                    buffer = try await remoteFile.read(from: offset, length: downloadChunkLength)
                } catch let status as SFTPMessage.Status where status.errorCode == .eof {
                    break
                }
                let count = buffer.readableBytes
                guard count > 0 else { break }
                try localHandle.write(contentsOf: Data(buffer.readableBytesView))
                offset += UInt64(count)
                progress.advance(by: Int64(count))
            }
            try await remoteFile.close()
        } catch {
            try? await remoteFile.close()
            throw error
        }
    }

    private static func ensureRemoteDirectoryExists(
        _ remotePath: String,
        sftp: Citadel.SFTPClient
    ) async throws {
        if let attributes = try? await sftp.getAttributes(at: remotePath),
           SFTPModeFormatter.kind(from: attributes.permissions, longname: "") == .directory {
            return
        }
        try await sftp.createDirectory(atPath: remotePath)
    }

    private static func isRemoteDirectory(
        path: String,
        sftp: Citadel.SFTPClient
    ) async throws -> Bool {
        let attributes = try await sftp.getAttributes(at: path)
        return SFTPModeFormatter.kind(from: attributes.permissions, longname: "") == .directory
    }

    // MARK: - Listing & error mapping

    private static func buildEntries(
        from messages: [SFTPMessage.Name],
        basePath: String
    ) -> [RemoteFileEntry] {
        var entries: [RemoteFileEntry] = []
        for message in messages {
            for component in message.components {
                let rawName = component.filename
                guard !rawName.isEmpty, rawName != ".", rawName != ".." else { continue }
                let name = (rawName as NSString).lastPathComponent
                guard !name.isEmpty, name != ".", name != ".." else { continue }
                let kind = SFTPModeFormatter.kind(
                    from: component.attributes.permissions,
                    longname: component.longname
                )
                let metadata = SFTPModeFormatter.parseLongname(component.longname)
                let permissions = SFTPModeFormatter.permissionsString(
                    from: component.attributes.permissions,
                    longname: component.longname,
                    kind: kind
                )
                let owner = !metadata.owner.isEmpty
                    ? metadata.owner
                    : (component.attributes.uidgid.map { String($0.userId) } ?? "")
                let group = !metadata.group.isEmpty
                    ? metadata.group
                    : (component.attributes.uidgid.map { String($0.groupId) } ?? "")
                let modifiedDescription: String
                if !metadata.modifiedDescription.isEmpty {
                    modifiedDescription = metadata.modifiedDescription
                } else if let date = component.attributes.accessModificationTime?.modificationTime {
                    modifiedDescription = SFTPModeFormatter.formatModifiedDate(date)
                } else {
                    modifiedDescription = ""
                }
                let fullPath = rawName.hasPrefix("/")
                    ? rawName
                    : SFTPPathQuoting.join(directory: basePath, name: name)
                entries.append(
                    RemoteFileEntry(
                        name: name,
                        path: fullPath,
                        kind: kind,
                        size: Int64(clamping: component.attributes.size ?? 0),
                        permissions: permissions,
                        owner: owner,
                        group: group,
                        modifiedDescription: modifiedDescription
                    )
                )
            }
        }
        return entries.sorted {
            if $0.kind == .directory && $1.kind != .directory { return true }
            if $0.kind != .directory && $1.kind == .directory { return false }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }

    private func mapErrors<T>(_ operation: () async throws -> T) async throws -> T {
        do {
            return try await operation()
        } catch {
            throw Self.normalizeError(error)
        }
    }

    private static func normalizeError(_ error: Error) -> Error {
        if let sftpError = error as? TaskShellCore.SFTPError {
            return sftpError
        }
        if error is CancellationError {
            return TaskShellCore.SFTPError.cancelled
        }
        if let status = error as? SFTPMessage.Status {
            let detail = status.message.trimmingCharacters(in: .whitespacesAndNewlines)
            return TaskShellCore.SFTPError.commandFailed(
                detail.isEmpty ? status.errorCode.debugDescription : detail
            )
        }
        if let citadelError = error as? Citadel.SFTPError {
            return TaskShellCore.SFTPError.commandFailed(String(describing: citadelError))
        }
        return TaskShellCore.SFTPError.commandFailed(error.localizedDescription)
    }
}

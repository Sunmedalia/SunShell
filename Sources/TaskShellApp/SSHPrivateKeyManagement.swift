import Foundation
import TaskShellCore

enum SSHPrivateKeyHealth: Equatable, Sendable {
    case usable
    case missing
    case unreadable
    case unsafePermissions(Int)
    case invalid(String)

    var isUsable: Bool {
        if case .usable = self { return true }
        return false
    }
}

struct SSHPrivateKeyInspection: Equatable, Sendable {
    var health: SSHPrivateKeyHealth
    var algorithm: String?
    var fingerprint: String?
}

enum SSHPrivateKeyInspector {
    static func inspect(filePath: String) -> SSHPrivateKeyInspection {
        // Process.waitUntilExit can service the caller's run loop. Doing that while
        // SwiftUI is updating re-enters AttributeGraph and aborts the application.
        if Thread.isMainThread {
            return DispatchQueue.global(qos: .userInitiated).sync {
                inspectOffMain(filePath: filePath)
            }
        }
        return inspectOffMain(filePath: filePath)
    }

    private static func inspectOffMain(filePath: String) -> SSHPrivateKeyInspection {
        let path = NSString(string: filePath).expandingTildeInPath
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory),
              !isDirectory.boolValue else {
            return .init(health: .missing)
        }
        guard FileManager.default.isReadableFile(atPath: path) else {
            return .init(health: .unreadable)
        }
        let resolvedPath = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        if let attributes = try? FileManager.default.attributesOfItem(atPath: resolvedPath) {
            guard attributes[.type] as? FileAttributeType == .typeRegular else {
                return .init(health: .invalid("The private key is not a regular file."))
            }
            if let size = attributes[.size] as? NSNumber,
               size.uint64Value > UInt64(SSHPrivateKeyLimits.maximumBytes) {
                return .init(health: .invalid("The private key is too large."))
            }
            if let permissions = (attributes[.posixPermissions] as? NSNumber)?.intValue,
               permissions & 0o077 != 0 {
                return .init(health: .unsafePermissions(permissions))
            }
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh-keygen")
        process.arguments = ["-lf", path]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        do {
            try process.run()
            process.waitUntilExit()
        } catch {
            return .init(health: .invalid(error.localizedDescription))
        }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        let detail = String(decoding: data.prefix(4_096), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard process.terminationStatus == 0 else {
            return .init(
                health: .invalid(detail.isEmpty ? "ssh-keygen could not read this key." : detail)
            )
        }
        let fields = detail.split(whereSeparator: \.isWhitespace)
        guard fields.count >= 2 else {
            return .init(health: .invalid("ssh-keygen returned an invalid fingerprint."))
        }
        let algorithm = fields.last.flatMap { value -> String? in
            let text = String(value)
            guard text.hasPrefix("("), text.hasSuffix(")"), text.count > 2 else { return nil }
            return String(text.dropFirst().dropLast())
        }
        return .init(
            health: .usable,
            algorithm: algorithm,
            fingerprint: String(fields[1])
        )
    }

    static func inspect(privateKeyText: String) -> SSHPrivateKeyInspection {
        do {
            let temporaryRoot = FileManager.default.temporaryDirectory
                .appending(path: "SunShell-Key-Inspection-\(UUID().uuidString)", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(
                at: temporaryRoot,
                withIntermediateDirectories: false,
                attributes: [.posixPermissions: 0o700]
            )
            defer { try? FileManager.default.removeItem(at: temporaryRoot) }
            let keyURL = temporaryRoot.appending(path: "private-key")
            try SSHManagedPrivateKeyStore.write(
                privateKeyText,
                to: keyURL,
                fileManager: .default
            )
            return inspect(filePath: keyURL.path)
        } catch {
            return .init(health: .invalid(error.localizedDescription))
        }
    }
}

enum SSHManagedPrivateKeyStore {
    static let maximumKeySize = SSHPrivateKeyLimits.maximumBytes

    static func rootDirectory(baseDirectory: URL? = nil) -> URL {
        if let baseDirectory {
            return baseDirectory.appending(path: "PrivateKeys", directoryHint: .isDirectory)
        }
        return FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        )[0].appending(path: "TaskShell/PrivateKeys", directoryHint: .isDirectory)
    }

    static func destinationURL(for id: UUID, baseDirectory: URL? = nil) -> URL {
        rootDirectory(baseDirectory: baseDirectory)
            .appending(path: "\(id.uuidString.lowercased()).key")
    }

    static func importKey(
        _ privateKeyText: String,
        id: UUID,
        baseDirectory: URL? = nil,
        fileManager: FileManager = .default
    ) throws -> URL {
        let root = rootDirectory(baseDirectory: baseDirectory)
        try fileManager.createDirectory(
            at: root,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try fileManager.setAttributes(
            [.posixPermissions: 0o700],
            ofItemAtPath: root.path
        )
        let destination = destinationURL(for: id, baseDirectory: baseDirectory)
        try write(privateKeyText, to: destination, fileManager: fileManager)
        return destination
    }

    static func owns(
        _ key: SSHPrivateKeyReference,
        baseDirectory: URL? = nil
    ) -> Bool {
        URL(fileURLWithPath: key.normalized().filePath).standardizedFileURL
            == destinationURL(for: key.id, baseDirectory: baseDirectory).standardizedFileURL
    }

    static func removeManagedKey(
        _ key: SSHPrivateKeyReference,
        baseDirectory: URL? = nil,
        fileManager: FileManager = .default
    ) throws {
        guard owns(key, baseDirectory: baseDirectory) else { return }
        let url = destinationURL(for: key.id, baseDirectory: baseDirectory)
        guard fileManager.fileExists(atPath: url.path) else { return }
        try fileManager.removeItem(at: url)
    }

    static func write(
        _ privateKeyText: String,
        to destination: URL,
        fileManager: FileManager
    ) throws {
        let normalized = privateKeyText
            .trimmingCharacters(in: .whitespacesAndNewlines)
            + "\n"
        guard !normalized.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw TaskShellError.processFailed(
                String(localized: "Enter a private key before continuing.")
            )
        }
        guard !normalized.utf8.contains(0) else {
            throw TaskShellError.processFailed(
                String(localized: "The private key contains unsupported data.")
            )
        }
        guard normalized.lengthOfBytes(using: .utf8) <= maximumKeySize else {
            throw TaskShellError.processFailed(
                String(localized: "The private key is too large.")
            )
        }
        guard fileManager.createFile(
            atPath: destination.path,
            contents: Data(normalized.utf8),
            attributes: [.posixPermissions: 0o600]
        ) else {
            throw TaskShellError.processFailed(
                String(localized: "SunShell could not store the private key.")
            )
        }
        try fileManager.setAttributes(
            [.posixPermissions: 0o600],
            ofItemAtPath: destination.path
        )
    }
}

actor SSHPrivateKeyInspectionService {
    private struct FileSignature: Equatable {
        var exists: Bool
        var modificationDate: Date? = nil
        var fileSize: UInt64? = nil
        var permissions: Int? = nil
    }

    private struct CacheEntry {
        var signature: FileSignature
        var inspection: SSHPrivateKeyInspection
    }

    private var cache: [String: CacheEntry] = [:]
    private(set) var executionCount = 0

    func inspection(
        for key: SSHPrivateKeyReference,
        force: Bool = false
    ) async -> SSHPrivateKeyInspection {
        await inspection(filePath: key.filePath, force: force)
    }

    func inspection(filePath: String, force: Bool = false) async -> SSHPrivateKeyInspection {
        let path = NSString(string: filePath).expandingTildeInPath
        let currentSignature = signature(for: path)
        if !force,
           let cached = cache[path],
           cached.signature == currentSignature {
            return cached.inspection
        }
        executionCount += 1
        let result = await Task.detached(priority: .utility) {
            SSHPrivateKeyInspector.inspect(filePath: path)
        }.value
        cache[path] = CacheEntry(signature: signature(for: path), inspection: result)
        return result
    }

    func invalidate(filePath: String? = nil) {
        guard let filePath else {
            cache.removeAll()
            return
        }
        cache[NSString(string: filePath).expandingTildeInPath] = nil
    }

    private func signature(for path: String) -> FileSignature {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: path) else {
            return .init(exists: false)
        }
        return .init(
            exists: true,
            modificationDate: attributes[.modificationDate] as? Date,
            fileSize: (attributes[.size] as? NSNumber)?.uint64Value,
            permissions: (attributes[.posixPermissions] as? NSNumber)?.intValue
        )
    }
}

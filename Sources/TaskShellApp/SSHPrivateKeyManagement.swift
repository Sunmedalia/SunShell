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
        let path = NSString(string: filePath).expandingTildeInPath
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory),
              !isDirectory.boolValue else {
            return .init(health: .missing)
        }
        guard FileManager.default.isReadableFile(atPath: path) else {
            return .init(health: .unreadable)
        }
        if let attributes = try? FileManager.default.attributesOfItem(atPath: path),
           let permissions = (attributes[.posixPermissions] as? NSNumber)?.intValue,
           permissions & 0o077 != 0 {
            return .init(health: .unsafePermissions(permissions))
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
}

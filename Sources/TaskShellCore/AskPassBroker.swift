import Darwin
import Foundation

public struct AskPassEnvironment: Sendable {
    public var socketPath: String
    public var token: String
    public init(socketPath: String, token: String) { self.socketPath = socketPath; self.token = token }
    public func variables(helperPath: String) -> [String: String] {
        [
            "SSH_ASKPASS": helperPath,
            "SSH_ASKPASS_REQUIRE": "force",
            "DISPLAY": "SunShell",
            "TASKSHELL_ASKPASS_SOCKET": socketPath,
            "TASKSHELL_ASKPASS_TOKEN": token
        ]
    }
}

public final class AskPassBroker: @unchecked Sendable {
    private let secretID: String
    private let secretStore: any SecretStoring
    private let queue = DispatchQueue(label: "dev.taskshell.askpass", qos: .userInitiated)
    private let lock = NSLock()
    private var socketFD: Int32 = -1
    private var directoryURL: URL?
    private var consumed = false

    public init(secretID: String, secretStore: any SecretStoring = ApplicationSecretStore()) {
        self.secretID = secretID; self.secretStore = secretStore
    }

    deinit { cancel() }

    public func start(timeout: TimeInterval = 90) throws -> AskPassEnvironment {
        // sockaddr_un.sun_path is only 104 bytes on macOS; /var/folders based
        // temporary paths can exceed that before the socket name is appended.
        let directory = URL(fileURLWithPath: "/tmp", isDirectory: true)
            .appending(path: "tsap-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let path = directory.appending(path: "broker.sock").path
        guard path.utf8.count < MemoryLayout.size(ofValue: sockaddr_un().sun_path) else {
            throw TaskShellError.processFailed("AskPass socket path is too long.")
        }
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw posixError("socket") }
        do {
            var address = sockaddr_un(); address.sun_family = sa_family_t(AF_UNIX)
            withUnsafeMutablePointer(to: &address.sun_path) { pointer in
                pointer.withMemoryRebound(to: CChar.self, capacity: path.utf8.count + 1) { destination in
                    _ = path.withCString { strncpy(destination, $0, path.utf8.count + 1) }
                }
            }
            let result = withUnsafePointer(to: &address) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            guard result == 0, Darwin.listen(fd, 1) == 0 else { throw posixError("bind/listen") }
            chmod(path, 0o600)
        } catch {
            Darwin.close(fd); try? FileManager.default.removeItem(at: directory); throw error
        }
        let token = UUID().uuidString + UUID().uuidString
        lock.withLock { socketFD = fd; directoryURL = directory; consumed = false }
        queue.async { [weak self] in self?.serve(expectedToken: token) }
        queue.asyncAfter(deadline: .now() + timeout) { [weak self] in self?.cancel() }
        return AskPassEnvironment(socketPath: path, token: token)
    }

    public func cancel() {
        let values: (Int32, URL?) = lock.withLock {
            let value = (socketFD, directoryURL); socketFD = -1; directoryURL = nil; return value
        }
        if values.0 >= 0 { Darwin.shutdown(values.0, SHUT_RDWR); Darwin.close(values.0) }
        if let url = values.1 { try? FileManager.default.removeItem(at: url) }
    }

    private func serve(expectedToken: String) {
        let fd = lock.withLock { socketFD }
        guard fd >= 0 else { return }
        while lock.withLock({ socketFD == fd && !consumed }) {
            let client = Darwin.accept(fd, nil, nil)
            guard client >= 0 else { break }
            var delivered = false
            autoreleasepool {
                defer { Darwin.close(client) }
                var bytes = [UInt8](repeating: 0, count: 512)
                let count = Darwin.read(client, &bytes, bytes.count)
                guard count > 0,
                      let token = String(bytes: bytes.prefix(Int(count)), encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
                      token == expectedToken,
                      lock.withLock({ if consumed { return false }; consumed = true; return true }),
                      let secret = try? secretStore.read(id: secretID) else { return }
                delivered = true
                secret.withUnsafeBytes { raw in
                    guard let base = raw.baseAddress else { return }
                    var sent = 0
                    while sent < raw.count {
                        let result = Darwin.write(client, base.advanced(by: sent), raw.count - sent)
                        if result <= 0 { break }; sent += result
                    }
                }
            }
            if delivered { cancel(); return }
        }
        cancel()
    }

    private func posixError(_ operation: String) -> Error {
        NSError(domain: NSPOSIXErrorDomain, code: Int(errno),
                userInfo: [NSLocalizedDescriptionKey: "AskPass \(operation) failed: \(String(cString: strerror(errno)))"])
    }
}

private extension NSLock {
    func withLock<T>(_ body: () throws -> T) rethrows -> T { lock(); defer { unlock() }; return try body() }
}

import Darwin
import Foundation
import TaskShellCore

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(1)
}

let environment = ProcessInfo.processInfo.environment
guard let socketPath = environment["TASKSHELL_ASKPASS_SOCKET"],
      let token = environment["TASKSHELL_ASKPASS_TOKEN"],
      socketPath.utf8.count < MemoryLayout.size(ofValue: sockaddr_un().sun_path) else {
    fail("SunShell AskPass is missing its one-time channel.")
}

let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
guard fd >= 0 else { fail("SunShell AskPass could not create a socket.") }
defer { Darwin.close(fd) }
var address = sockaddr_un(); address.sun_family = sa_family_t(AF_UNIX)
withUnsafeMutablePointer(to: &address.sun_path) { pointer in
    pointer.withMemoryRebound(to: CChar.self, capacity: socketPath.utf8.count + 1) { destination in
        _ = socketPath.withCString { strncpy(destination, $0, socketPath.utf8.count + 1) }
    }
}
let connected = withUnsafePointer(to: &address) { pointer in
    pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
    }
}
guard connected == 0 else { fail("SunShell AskPass channel is unavailable.") }
let prompt = CommandLine.arguments.dropFirst().first ?? ""
let request: Data
do {
    request = try JSONEncoder().encode(AskPassRequestEnvelope(token: token, prompt: prompt))
} catch {
    fail("SunShell AskPass could not encode its request.")
}
let wroteAll = request.withUnsafeBytes { raw -> Bool in
    guard let base = raw.baseAddress else { return false }
    var written = 0
    while written < raw.count {
        let count = Darwin.write(fd, base.advanced(by: written), raw.count - written)
        if count < 0, errno == EINTR { continue }
        if count <= 0 { return false }
        written += count
    }
    return true
}
guard wroteAll else { fail("SunShell AskPass request failed.") }
Darwin.shutdown(fd, SHUT_WR)
var response = Data(); var buffer = [UInt8](repeating: 0, count: 4096)
while true {
    let count = Darwin.read(fd, &buffer, buffer.count)
    if count < 0 { fail("SunShell AskPass response failed.") }
    if count == 0 { break }
    response.append(contentsOf: buffer.prefix(Int(count)))
}
guard !response.isEmpty else { fail("SunShell AskPass request was rejected.") }
response.append(0x0A)
FileHandle.standardOutput.write(response)

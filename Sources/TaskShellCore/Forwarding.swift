import Darwin
import Foundation

public enum ForwardValidationError: LocalizedError, Equatable, Sendable {
    case invalidName
    case invalidAddress(String)
    case invalidPort(Int)
    case missingTarget

    public var errorDescription: String? {
        switch self {
        case .invalidName: "A port forward needs a name."
        case .invalidAddress(let value): "Invalid forwarding address: \(value)"
        case .invalidPort(let value): "Invalid forwarding port: \(value)"
        case .missingTarget: "Local and remote forwards require a target host and port."
        }
    }
}

public struct OpenSSHForwardInvocation: Equatable, Sendable {
    public var executable: String
    public var arguments: [String]
    public var environment: [String: String]

    public init(executable: String = "/usr/bin/ssh", arguments: [String], environment: [String: String] = [:]) {
        self.executable = executable; self.arguments = arguments; self.environment = environment
    }

    public static func make(forward: PortForward, profile: HostProfile,
                            jumpHosts: [HostProfile] = []) throws -> Self {
        try validate(forward)
        let (profile, jumpHosts) = try OpenSSHArguments.normalizedChain(profile: profile, jumpHosts: jumpHosts)
        var arguments = [
            "-N", "-T",
            "-o", "ExitOnForwardFailure=yes",
            "-o", "ControlMaster=no",
            "-o", "ControlPath=none",
            "-o", "ConnectTimeout=\(profile.connectionTimeoutSeconds)",
            "-o", "ServerAliveInterval=\(profile.keepaliveSeconds)",
            "-o", "ServerAliveCountMax=3",
            "-o", "NumberOfPasswordPrompts=1"
        ]
        // Batch mode suppresses prompts for every hop, so a saved credential
        // anywhere in the chain has to keep the AskPass path open.
        if OpenSSHArguments.hasSavedCredential(profile: profile, jumpHosts: jumpHosts) {
            arguments += ["-o", "BatchMode=no"]
        } else {
            arguments += ["-o", "BatchMode=yes"]
        }
        arguments += OpenSSHArguments.hostKeyArguments(profile: profile)
        arguments += try OpenSSHProxy.arguments(for: profile)
        arguments += try OpenSSHArguments.jumpRouteArguments(profile: profile, jumpHosts: jumpHosts)
        switch forward.kind {
        case .local:
            arguments += ["-L", try specification(forward)]
        case .remote:
            arguments += ["-R", try specification(forward)]
        case .dynamic:
            arguments += ["-D", try specification(forward)]
        }
        arguments += try OpenSSHArguments.destinationArguments(profile: profile, portFlag: .ssh)
        return .init(arguments: arguments)
    }

    public static func validate(_ forward: PortForward) throws {
        guard !forward.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !forward.name.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            throw ForwardValidationError.invalidName
        }
        try validateEndpoint(forward.bindAddress)
        guard (1...65535).contains(forward.bindPort) else {
            throw ForwardValidationError.invalidPort(forward.bindPort)
        }
        guard forward.kind == .dynamic else {
            guard let host = forward.targetHost, !host.isEmpty, let port = forward.targetPort else {
                throw ForwardValidationError.missingTarget
            }
            try validateEndpoint(host)
            guard (1...65535).contains(port) else { throw ForwardValidationError.invalidPort(port) }
            return
        }
    }

    public static func isLoopback(_ address: String) -> Bool {
        let normalized = address.trimmingCharacters(in: CharacterSet(charactersIn: "[]")).lowercased()
        return normalized == "127.0.0.1" || normalized == "::1" || normalized == "localhost"
    }

    private static func specification(_ forward: PortForward) throws -> String {
        let bind = formatHost(forward.bindAddress)
        if forward.kind == .dynamic { return "\(bind):\(forward.bindPort)" }
        guard let targetHost = forward.targetHost, let targetPort = forward.targetPort else {
            throw ForwardValidationError.missingTarget
        }
        return "\(bind):\(forward.bindPort):\(formatHost(targetHost)):\(targetPort)"
    }

    private static func validateEndpoint(_ value: String) throws {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed == value,
              !trimmed.unicodeScalars.contains(where: {
                  CharacterSet.controlCharacters.contains($0) || CharacterSet.whitespacesAndNewlines.contains($0)
              }),
              !trimmed.contains(",") else {
            throw ForwardValidationError.invalidAddress(value)
        }
    }

    private static func formatHost(_ value: String) -> String {
        if value.hasPrefix("[") && value.hasSuffix("]") { return value }
        return value.contains(":") ? "[\(value)]" : value
    }
}

/// Pure RFC 1928 SOCKS5 framing used by Citadel dynamic forwarding (`-D`).
/// Kept in `TaskShellCore` so protocol edge cases are exhaustively tested without NIO.
public enum SOCKS5Protocol {
    public static let version: UInt8 = 0x05
    public static let noAuthenticationMethod: UInt8 = 0x00
    public static let noAcceptableMethod: UInt8 = 0xFF
    public static let connectCommand: UInt8 = 0x01

    public enum Status: UInt8, Equatable, Sendable {
        case succeeded = 0x00
        case generalFailure = 0x01
        case connectionNotAllowed = 0x02
        case networkUnreachable = 0x03
        case hostUnreachable = 0x04
        case connectionRefused = 0x05
        case commandNotSupported = 0x07
        case addressTypeNotSupported = 0x08
    }

    public struct Target: Equatable, Sendable {
        public var host: String
        public var port: Int

        public init(host: String, port: Int) {
            self.host = host
            self.port = port
        }
    }

    public enum ParseResult<Value: Equatable & Sendable>: Equatable, Sendable {
        case incomplete
        case complete(Value, consumedBytes: Int)
        case invalid(Status)
    }

    public static func parseGreeting(_ data: Data) -> ParseResult<[UInt8]> {
        guard data.count >= 2 else { return .incomplete }
        let bytes = Array(data)
        guard bytes[0] == version else { return .invalid(.generalFailure) }
        let methodCount = Int(bytes[1])
        let totalLength = 2 + methodCount
        guard bytes.count >= totalLength else { return .incomplete }
        let methods = methodCount > 0 ? Array(bytes[2..<totalLength]) : []
        return .complete(methods, consumedBytes: totalLength)
    }

    public static func selectNoAuthReply(methods: [UInt8]) -> (reply: Data, accepted: Bool) {
        if methods.contains(noAuthenticationMethod) {
            return (Data([version, noAuthenticationMethod]), true)
        }
        return (Data([version, noAcceptableMethod]), false)
    }

    public static func parseConnectRequest(_ data: Data) -> ParseResult<Target> {
        guard data.count >= 4 else { return .incomplete }
        let bytes = Array(data)
        guard bytes[0] == version else { return .invalid(.generalFailure) }
        guard bytes[1] == connectCommand else { return .invalid(.commandNotSupported) }
        guard bytes[2] == 0x00 else { return .invalid(.generalFailure) }

        let addressType = bytes[3]
        switch addressType {
        case 0x01: // IPv4
            let totalLength = 4 + 4 + 2
            guard bytes.count >= totalLength else { return .incomplete }
            let host = "\(bytes[4]).\(bytes[5]).\(bytes[6]).\(bytes[7])"
            let port = (Int(bytes[8]) << 8) | Int(bytes[9])
            guard (1...65535).contains(port) else { return .invalid(.generalFailure) }
            return .complete(Target(host: host, port: port), consumedBytes: totalLength)

        case 0x03: // Domain name
            guard bytes.count >= 5 else { return .incomplete }
            let domainLength = Int(bytes[4])
            guard domainLength > 0 else { return .invalid(.generalFailure) }
            let totalLength = 5 + domainLength + 2
            guard bytes.count >= totalLength else { return .incomplete }
            let domainBytes = bytes[5..<(5 + domainLength)]
            guard let host = String(bytes: domainBytes, encoding: .utf8),
                  !host.isEmpty,
                  !host.unicodeScalars.contains(where: {
                      $0.value == 0 || CharacterSet.whitespacesAndNewlines.contains($0)
                          || CharacterSet.controlCharacters.contains($0)
                  }) else {
                return .invalid(.generalFailure)
            }
            let portOffset = 5 + domainLength
            let port = (Int(bytes[portOffset]) << 8) | Int(bytes[portOffset + 1])
            guard (1...65535).contains(port) else { return .invalid(.generalFailure) }
            return .complete(Target(host: host, port: port), consumedBytes: totalLength)

        case 0x04: // IPv6
            let totalLength = 4 + 16 + 2
            guard bytes.count >= totalLength else { return .incomplete }
            var rawAddress = in6_addr()
            withUnsafeMutableBytes(of: &rawAddress) { destination in
                destination.copyBytes(from: bytes[4..<20])
            }
            var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
            guard inet_ntop(AF_INET6, &rawAddress, &buffer, socklen_t(INET6_ADDRSTRLEN)) != nil else {
                return .invalid(.generalFailure)
            }
            let length = buffer.firstIndex(of: 0) ?? buffer.count
            let host = String(
                decoding: buffer.prefix(length).map { UInt8(bitPattern: $0) },
                as: UTF8.self
            )
            let port = (Int(bytes[20]) << 8) | Int(bytes[21])
            guard (1...65535).contains(port) else { return .invalid(.generalFailure) }
            return .complete(Target(host: host, port: port), consumedBytes: totalLength)

        default:
            return .invalid(.addressTypeNotSupported)
        }
    }

    public static func encodeReply(
        status: Status,
        boundPort: Int = 0
    ) -> Data {
        let clampedPort = max(0, min(65535, boundPort))
        return Data([
            version,
            status.rawValue,
            0x00, // RSV
            0x01, // ATYP = IPv4
            0x00, 0x00, 0x00, 0x00, // BND.ADDR = 0.0.0.0
            UInt8((clampedPort >> 8) & 0xFF),
            UInt8(clampedPort & 0xFF)
        ])
    }
}

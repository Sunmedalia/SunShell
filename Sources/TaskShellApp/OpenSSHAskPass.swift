import Foundation
import TaskShellCore

/// Bridges OpenSSH's external AskPass helper into the same native credential
/// and host-key approval UI used by the managed SSH transport.
final class OpenSSHAskPassResponder: AskPassPromptResponding, @unchecked Sendable {
    private let target: HostProfile
    private let profiles: [HostProfile]
    private let credentialProvider: any SSHCredentialProviding
    private let hostKeyApprovalHandler: any HostKeyApprovalHandling
    private let storeResolver: CredentialStoreResolver
    private let lock = NSLock()
    private var credentialAttempts: [UUID: Int] = [:]

    init(target: HostProfile,
         jumpHosts: [HostProfile],
         credentialProvider: any SSHCredentialProviding,
         hostKeyApprovalHandler: any HostKeyApprovalHandling,
         storeResolver: @escaping CredentialStoreResolver = { credentialStore(for: $0) }) {
        self.target = target
        self.profiles = jumpHosts + [target]
        self.credentialProvider = credentialProvider
        self.hostKeyApprovalHandler = hostKeyApprovalHandler
        self.storeResolver = storeResolver
    }

    func response(to prompt: AskPassPrompt) async throws -> Data {
        switch prompt.kind {
        case .hostKeyConfirmation:
            let request = hostKeyRequest(from: prompt.message)
            let approval = await hostKeyApprovalHandler.approve(request)
            return Data((approval == .trust ? "yes" : "no").utf8)
        case .password:
            return try await credential(
                for: matchingProfile(in: prompt.message),
                purpose: .password,
                allowsPersistentStorage: true
            )
        case .privateKeyPassphrase:
            return try await credential(
                for: matchingProfile(in: prompt.message),
                purpose: .privateKeyPassphrase,
                allowsPersistentStorage: true
            )
        case .other:
            let profile = matchingProfile(in: prompt.message)
            let purpose: SSHCredentialPurpose = profile.authentication.kind == .privateKey
                ? .privateKeyPassphrase : .password
            return try await credential(
                for: profile,
                purpose: purpose,
                allowsPersistentStorage: false
            )
        }
    }

    private func credential(
        for profile: HostProfile,
        purpose: SSHCredentialPurpose,
        allowsPersistentStorage: Bool
    ) async throws -> Data {
        let attempt = lock.withLock {
            let next = credentialAttempts[profile.id, default: 0] + 1
            credentialAttempts[profile.id] = next
            return next
        }
        if attempt == 1,
           let id = profile.authentication.secretID,
           let saved = try storeResolver(profile.authentication.secretStorage).read(id: id) {
            return saved
        }

        // A saved value reaching a second AskPass request was rejected by the
        // server. Bypass its value while retaining the opaque ID so choosing
        // "remember" replaces that exact entry instead of orphaning it.
        return try await credentialProvider.credential(for: .init(
            profile: profile,
            purpose: purpose,
            allowsPersistentStorage: allowsPersistentStorage,
            isRetry: attempt > 1,
            usesStoredCredential: false
        ))
    }

    private func matchingProfile(in message: String) -> HostProfile {
        let value = message.lowercased()
        if let hostMatch = profiles.reversed().first(where: {
            value.contains($0.host.lowercased())
        }) {
            return hostMatch
        }
        return profiles.reversed().first {
            value.contains("\($0.username.lowercased())@")
        } ?? target
    }

    private func hostKeyRequest(from message: String) -> HostKeyApprovalRequest {
        let parsedHost = capture(
            pattern: #"(?i)authenticity of host '([^']+)'"#,
            group: 1,
            in: message
        )
        let host = normalizedHost(parsedHost) ?? target.host
        let profile = profiles.first {
            normalizedHost($0.host)?.caseInsensitiveCompare(host) == .orderedSame
        } ?? target
        let fingerprint = capture(
            pattern: #"SHA256:[A-Za-z0-9+/=]+"#,
            group: 0,
            in: message
        ) ?? String(localized: "Fingerprint unavailable")
        let keyType = capture(
            pattern: #"(?i)(ED25519|ECDSA|RSA|DSA) key fingerprint"#,
            group: 1,
            in: message
        ) ?? String(localized: "SSH host key")
        return HostKeyApprovalRequest(
            host: host,
            port: profile.port,
            keyType: keyType,
            fingerprint: fingerprint,
            isJumpHost: profile.id != target.id
        )
    }

    private func normalizedHost(_ value: String?) -> String? {
        guard var value = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty else { return nil }
        if let addressStart = value.range(of: " (") { value = String(value[..<addressStart.lowerBound]) }
        if value.hasPrefix("["), let bracket = value.firstIndex(of: "]") {
            value = String(value[value.index(after: value.startIndex)..<bracket])
        }
        return value
    }

    private func capture(pattern: String, group: Int, in value: String) -> String? {
        guard let expression = try? NSRegularExpression(pattern: pattern),
              let match = expression.firstMatch(
                in: value,
                range: NSRange(value.startIndex..., in: value)
              ),
              group < match.numberOfRanges,
              let range = Range(match.range(at: group), in: value) else { return nil }
        return String(value[range])
    }
}

private extension NSLock {
    func withLock<T>(_ body: () throws -> T) rethrows -> T {
        lock()
        defer { unlock() }
        return try body()
    }
}

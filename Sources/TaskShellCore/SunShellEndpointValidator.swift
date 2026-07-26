import Foundation

/// Shared endpoint validation for provider base URLs — used by both the
/// in-app AI assistant (`AIProviderProfile`) and remote Agent API profiles
/// (`AgentAPIProfile`), which previously implemented this with different
/// strictness. This adopts the stricter of the two: it additionally rejects
/// embedded user/password, query, and fragment components, and normalizes by
/// stripping trailing slashes.
public enum SunShellEndpointValidationError: LocalizedError, Equatable, Sendable {
    case invalidBaseURL
    case insecureBaseURL

    public var errorDescription: String? {
        switch self {
        case .invalidBaseURL:
            "Enter a valid API base URL without credentials, query parameters, or a fragment."
        case .insecureBaseURL:
            "Remote endpoints must use HTTPS. HTTP is allowed only for a loopback address."
        }
    }
}

public enum SunShellEndpointValidator {
    /// HTTPS is required except for a loopback host, where HTTP is permitted
    /// (e.g. a local Ollama server). Trailing slashes are stripped so two
    /// otherwise-identical URLs compare and persist identically.
    public static func validatedBaseURL(_ value: String) throws -> URL {
        let normalized = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var components = URLComponents(string: normalized),
              let scheme = components.scheme?.lowercased(),
              let host = components.host?.lowercased(),
              !host.isEmpty,
              components.user == nil,
              components.password == nil,
              components.query == nil,
              components.fragment == nil else {
            throw SunShellEndpointValidationError.invalidBaseURL
        }
        // URLComponents keeps brackets on an IPv6 literal host (e.g. "[::1]"),
        // so both the raw and bracketed forms are checked.
        let loopback = host == "localhost" || host == "::1" || host == "0:0:0:0:0:0:0:1"
            || host == "[::1]" || host == "[0:0:0:0:0:0:0:1]"
            || host == "127.0.0.1" || host.hasPrefix("127.")
        guard scheme == "https" || (scheme == "http" && loopback) else {
            throw SunShellEndpointValidationError.insecureBaseURL
        }
        while components.path.count > 1, components.path.hasSuffix("/") {
            components.path.removeLast()
        }
        guard let result = components.url else { throw SunShellEndpointValidationError.invalidBaseURL }
        return result
    }
}

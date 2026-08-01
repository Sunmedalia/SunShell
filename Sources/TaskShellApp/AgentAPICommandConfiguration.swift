import Foundation
import TaskShellCore

enum AgentAPICommandConfigurationError: LocalizedError, Equatable, Sendable {
    case backendMismatch
    case invalidProviderValue

    var errorDescription: String? {
        switch self {
        case .backendMismatch:
            "The selected API profile does not match this Agent backend."
        case .invalidProviderValue:
            "The selected API profile contains an unsupported control character."
        }
    }
}

enum AgentAPIWireProtocol: String, Sendable {
    case anthropicMessages
    case openAIResponses
}

enum AgentAPIRequestAuthentication: Sendable, Equatable {
    case anthropicAPIKey
    case bearerToken
}

struct AgentAPIRequestDescriptor: Sendable {
    var endpoint: URL
    var body: Data
    var authentication: AgentAPIRequestAuthentication
    var backend: AgentBackendKind
}

/// One immutable interpretation of an Agent API profile. Launch commands,
/// connection tests and UI summaries consume this value instead of rebuilding
/// backend-specific rules independently.
struct ResolvedAgentAPIConfiguration: Sendable {
    var profile: AgentAPIProfileSnapshot
    var wireProtocol: AgentAPIWireProtocol

    init(profile: AgentAPIProfileSnapshot) throws {
        guard profile.backend == .claudeCode || profile.backend == .codexCLI else {
            throw AgentAPICommandConfigurationError.backendMismatch
        }
        self.profile = profile
        wireProtocol = profile.backend == .claudeCode
            ? .anthropicMessages
            : .openAIResponses
    }

    var environment: [String: AgentEnvironmentValue] {
        var result: [String: AgentEnvironmentValue] = [:]
        switch profile.backend {
        case .claudeCode:
            result["ANTHROPIC_BASE_URL"] = .literal(profile.baseURL)
            if !profile.modelID.isEmpty {
                result["ANTHROPIC_MODEL"] = .literal(profile.modelID)
            }
            if let reference = profile.secretReference {
                let name = profile.authenticationMode == .apiKey
                    ? "ANTHROPIC_API_KEY"
                    : "ANTHROPIC_AUTH_TOKEN"
                result[name] = .secretReference(reference)
            }
        case .codexCLI:
            if let reference = profile.secretReference {
                // The SSH bootstrap maps this private transport name to the
                // OPENAI_API_KEY requested by the per-process Codex provider.
                result["SUNSHELL_CODEX_API_KEY"] = .secretReference(reference)
            }
        case .sunShellNative, .custom:
            break
        }
        return result
    }

    var globalArguments: [String] {
        get throws {
            guard profile.backend == .codexCLI else { return [] }
            let providerID = AgentAPICommandConfiguration.codexProviderID(profile)
            return [
                "-c", "model_provider=\(try Self.tomlString(providerID))",
                "-c", "model_providers.\(providerID).name=\(try Self.tomlString(profile.name))",
                "-c", "model_providers.\(providerID).base_url=\(try Self.tomlString(profile.baseURL))",
                "-c", "model_providers.\(providerID).env_key=\(try Self.tomlString("OPENAI_API_KEY"))",
                "-c", "model_providers.\(providerID).wire_api=\(try Self.tomlString("responses"))",
                "-c", "model_providers.\(providerID).requires_openai_auth=false"
            ]
        }
    }

    var authenticationSummary: String {
        switch profile.backend {
        case .claudeCode:
            profile.authenticationMode == .apiKey ? "API Key (x-api-key)" : "Bearer Token"
        case .codexCLI:
            "API Key (OPENAI_API_KEY)"
        case .sunShellNative, .custom:
            ""
        }
    }

    var clientSummary: String {
        switch profile.backend {
        case .claudeCode:
            "Claude Code"
        case .codexCLI:
            "Codex CLI"
        case .sunShellNative, .custom:
            ""
        }
    }

    var protocolSummary: String {
        switch wireProtocol {
        case .anthropicMessages:
            "Anthropic Messages"
        case .openAIResponses:
            "OpenAI Responses"
        }
    }

    private static func tomlString(_ value: String) throws -> String {
        guard !value.unicodeScalars.contains(where: {
            CharacterSet.controlCharacters.contains($0)
        }) else {
            throw AgentAPICommandConfigurationError.invalidProviderValue
        }
        return "\""
            + value.replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"")
            + "\""
    }
}

/// Converts a persisted, credential-free profile snapshot into one launch's
/// ephemeral CLI settings. Plaintext credentials are still resolved later by
/// the SSH process builder and never appear here.
enum AgentAPICommandConfiguration {
    static func environment(
        for configuration: AgentLaunchConfiguration
    ) throws -> [String: AgentEnvironmentValue] {
        var result = configuration.environment
        guard let profile = configuration.apiProfile else { return result }
        guard profile.backend == configuration.backend else {
            throw AgentAPICommandConfigurationError.backendMismatch
        }
        let resolved = try ResolvedAgentAPIConfiguration(profile: profile)
        result.merge(resolved.environment) { _, new in new }
        return result
    }

    static func codexGlobalArguments(
        for configuration: AgentLaunchConfiguration
    ) throws -> [String] {
        guard let profile = configuration.apiProfile else { return [] }
        guard profile.backend == .codexCLI, configuration.backend == .codexCLI else {
            throw AgentAPICommandConfigurationError.backendMismatch
        }
        return try ResolvedAgentAPIConfiguration(profile: profile).globalArguments
    }

    static func codexProviderID(_ profile: AgentAPIProfileSnapshot) -> String {
        "sunshell_" + profile.profileID.uuidString
            .replacingOccurrences(of: "-", with: "")
            .lowercased()
    }

    static func codexProviderID(
        for configuration: AgentLaunchConfiguration
    ) -> String? {
        guard let profile = configuration.apiProfile,
              profile.backend == .codexCLI,
              configuration.backend == .codexCLI else { return nil }
        return codexProviderID(profile)
    }
}

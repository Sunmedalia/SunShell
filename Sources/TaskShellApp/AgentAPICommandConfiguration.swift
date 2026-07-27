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
        switch profile.backend {
        case .sunShellNative:
            throw AgentAPICommandConfigurationError.backendMismatch
        case .claudeCode:
            result["ANTHROPIC_BASE_URL"] = .literal(profile.baseURL)
            if !profile.modelID.isEmpty {
                result["ANTHROPIC_MODEL"] = .literal(profile.modelID)
            }
            if let reference = profile.secretReference {
                result["ANTHROPIC_AUTH_TOKEN"] = .secretReference(reference)
            }
        case .codexCLI:
            if let reference = profile.secretReference {
                // The SSH bootstrap maps this private transport name to the
                // OPENAI_API_KEY requested by the per-process Codex provider.
                result["SUNSHELL_CODEX_API_KEY"] = .secretReference(reference)
            }
        case .custom:
            throw AgentAPICommandConfigurationError.backendMismatch
        }
        return result
    }

    static func codexGlobalArguments(
        for configuration: AgentLaunchConfiguration
    ) throws -> [String] {
        guard let profile = configuration.apiProfile else { return [] }
        guard profile.backend == .codexCLI, configuration.backend == .codexCLI else {
            throw AgentAPICommandConfigurationError.backendMismatch
        }
        let providerID = codexProviderID(profile)
        return [
            "-c", "model_provider=\(try tomlString(providerID))",
            "-c", "model_providers.\(providerID).name=\(try tomlString(profile.name))",
            "-c", "model_providers.\(providerID).base_url=\(try tomlString(profile.baseURL))",
            "-c", "model_providers.\(providerID).env_key=\(try tomlString("OPENAI_API_KEY"))",
            "-c", "model_providers.\(providerID).wire_api=\(try tomlString("responses"))",
            "-c", "model_providers.\(providerID).requires_openai_auth=false"
        ]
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

import Foundation
import Observation
import TaskShellCore

enum AgentAPIProfileError: LocalizedError, Equatable, Sendable {
    case invalidName
    case unsupportedBackend
    case invalidBaseURL
    case insecureBaseURL
    case missingModel
    case missingCredential
    case invalidCredential
    case responseTooLarge
    case service(status: Int, message: String)
    case invalidResponse

    var errorDescription: String? {
        switch self {
        case .invalidName:
            "Enter a name for this API profile."
        case .unsupportedBackend:
            "API profiles support Claude Code and Codex CLI only."
        case .invalidBaseURL:
            "Enter a valid API base URL without credentials, query parameters, or a fragment."
        case .insecureBaseURL:
            "Remote API profiles must use HTTPS. HTTP is allowed only for a loopback address."
        case .missingModel:
            "Enter the model identifier exposed by this provider."
        case .missingCredential:
            "Enter an API key or save one for this profile before testing it."
        case .invalidCredential:
            "The API key contains an unsupported line break or NUL character."
        case .responseTooLarge:
            "The API test returned more data than SunShell accepts."
        case .service(let status, let message):
            message.isEmpty
                ? "The API test failed with HTTP status \(status)."
                : "The API test failed with HTTP status \(status): \(message)"
        case .invalidResponse:
            "The API returned an invalid response."
        }
    }
}

struct AgentAPIConnectionTestResult: Equatable, Sendable {
    var elapsed: Duration
    var responseSummary: String
}

protocol AgentAPIConnectivityTesting: Sendable {
    func test(profile: AgentAPIProfile, apiKey: String) async throws -> AgentAPIConnectionTestResult
}

enum AgentAPIRequestFactory {
    static func make(profile: AgentAPIProfile, apiKey: String) throws -> URLRequest {
        let baseURL = try validatedBaseURL(profile.baseURL)
        let model = profile.modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !model.isEmpty else { throw AgentAPIProfileError.missingModel }
        guard !apiKey.isEmpty else { throw AgentAPIProfileError.missingCredential }
        guard !apiKey.unicodeScalars.contains(where: {
            $0.value == 0 || CharacterSet.newlines.contains($0)
        }) else {
            throw AgentAPIProfileError.invalidCredential
        }

        let endpoint: URL
        let body: [String: Any]
        switch profile.backend {
        case .sunShellNative:
            throw AgentAPIProfileError.unsupportedBackend
        case .claudeCode:
            endpoint = baseURL.appending(path: "v1/messages")
            body = [
                "model": model,
                "max_tokens": 16,
                "messages": [["role": "user", "content": "Reply with OK only."]]
            ]
        case .codexCLI:
            endpoint = baseURL.appending(path: "responses")
            body = [
                "model": model,
                "input": "Reply with OK only.",
                "max_output_tokens": 16,
                "store": false
            ]
        case .custom:
            throw AgentAPIProfileError.unsupportedBackend
        }

        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = 25
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        if profile.backend == .claudeCode {
            request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
        return request
    }

    static func validatedBaseURL(_ value: String) throws -> URL {
        do {
            return try SunShellEndpointValidator.validatedBaseURL(value)
        } catch SunShellEndpointValidationError.invalidBaseURL {
            throw AgentAPIProfileError.invalidBaseURL
        } catch SunShellEndpointValidationError.insecureBaseURL {
            throw AgentAPIProfileError.insecureBaseURL
        }
    }
}

struct URLSessionAgentAPIConnectivityTester: AgentAPIConnectivityTesting {
    static let maximumResponseBytes = 1_048_576
    var session: URLSession = .shared

    func test(profile: AgentAPIProfile, apiKey: String) async throws -> AgentAPIConnectionTestResult {
        let request = try AgentAPIRequestFactory.make(profile: profile, apiKey: apiKey)
        let clock = ContinuousClock()
        let started = clock.now
        let (data, response) = try await session.data(for: request)
        guard data.count <= Self.maximumResponseBytes else {
            throw AgentAPIProfileError.responseTooLarge
        }
        guard let http = response as? HTTPURLResponse else {
            throw AgentAPIProfileError.invalidResponse
        }
        guard (200..<300).contains(http.statusCode) else {
            let detail = Self.errorMessage(from: data)
            throw AgentAPIProfileError.service(
                status: http.statusCode,
                message: AgentSecretRedactor.redact(detail, secrets: [apiKey])
            )
        }
        return AgentAPIConnectionTestResult(
            elapsed: started.duration(to: clock.now),
            responseSummary: Self.responseSummary(from: data, backend: profile.backend)
        )
    }

    private static func errorMessage(from data: Data) -> String {
        let limited = data.prefix(2_048)
        if let object = try? JSONSerialization.jsonObject(with: limited) as? [String: Any],
           let error = object["error"] as? [String: Any],
           let message = error["message"] as? String {
            return String(message.prefix(512))
        }
        return String(decoding: limited, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func responseSummary(from data: Data, backend: AgentBackendKind) -> String {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return "Connected"
        }
        let value: String?
        switch backend {
        case .sunShellNative:
            value = nil
        case .claudeCode:
            value = (object["content"] as? [[String: Any]])?
                .first(where: { $0["type"] as? String == "text" })?["text"] as? String
        case .codexCLI:
            value = (object["output"] as? [[String: Any]] ?? [])
                .compactMap { $0["content"] as? [[String: Any]] }
                .flatMap { $0 }
                .first(where: { $0["type"] as? String == "output_text" })?["text"] as? String
        case .custom:
            value = nil
        }
        let cleaned = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return cleaned.isEmpty ? "Connected" : String(cleaned.prefix(80))
    }
}

@MainActor @Observable
final class AgentAPIProfileManager {
    private(set) var profiles: [AgentAPIProfile] = []
    private(set) var statusByProfileID: [UUID: String] = [:]
    private(set) var testingProfileID: UUID?
    private(set) var lastError: String?

    @ObservationIgnored private let store: AgentAPIProfileStore
    @ObservationIgnored private let storeResolver: CredentialStoreResolver
    @ObservationIgnored private let tester: any AgentAPIConnectivityTesting
    @ObservationIgnored private var didLoad = false
    @ObservationIgnored private var loadTask: Task<[AgentAPIProfile], Error>?

    init(
        store: AgentAPIProfileStore = AgentAPIProfileStore(),
        storeResolver: @escaping CredentialStoreResolver = { credentialStore(for: $0) },
        tester: any AgentAPIConnectivityTesting = URLSessionAgentAPIConnectivityTester()
    ) {
        self.store = store
        self.storeResolver = storeResolver
        self.tester = tester
    }

    func load() async {
        guard !didLoad else { return }
        let task: Task<[AgentAPIProfile], Error>
        if let loadTask {
            task = loadTask
        } else {
            let created = Task { try await store.load().profiles }
            loadTask = created
            task = created
        }
        do {
            profiles = try await task.value
            lastError = nil
        } catch {
            lastError = error.localizedDescription
        }
        loadTask = nil
        didLoad = true
    }

    func profile(id: UUID?) -> AgentAPIProfile? {
        guard let id else { return nil }
        return profiles.first { $0.id == id }
    }

    func profiles(for backend: AgentBackendKind) -> [AgentAPIProfile] {
        profiles.filter { $0.backend == backend }.sorted {
            if $0.isDefault != $1.isDefault { return $0.isDefault }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }

    func defaultProfile(for backend: AgentBackendKind) -> AgentAPIProfile? {
        profiles(for: backend).first(where: \.isDefault)
    }

    func hasCredential(_ profile: AgentAPIProfile) -> Bool {
        guard let reference = profile.secretReference else { return false }
        return (try? storeResolver(reference.storage).read(id: reference.id)) != nil
    }

    func saveProfile(
        _ input: AgentAPIProfile,
        apiKey: String?,
        storage: SecretStorage
    ) async throws {
        var profile = input
        profile.name = profile.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !profile.name.isEmpty else { throw AgentAPIProfileError.invalidName }
        guard profile.backend == .claudeCode || profile.backend == .codexCLI else {
            throw AgentAPIProfileError.unsupportedBackend
        }
        profile.baseURL = try AgentAPIRequestFactory.validatedBaseURL(profile.baseURL).absoluteString
        profile.modelID = profile.modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !profile.modelID.isEmpty else { throw AgentAPIProfileError.missingModel }

        let existing = profiles.first { $0.id == profile.id }
        let priorReference = profile.secretReference ?? existing?.secretReference
        if let apiKey, !apiKey.isEmpty {
            _ = try AgentAPIRequestFactory.make(profile: profile, apiKey: apiKey)
            let identifier = priorReference?.id ?? "agent.api.\(profile.id.uuidString.lowercased())"
            var secretData = Data(apiKey.utf8)
            defer { secretData.resetBytes(in: secretData.indices) }
            try storeResolver(storage).write(secretData, id: identifier)
            try? storeResolver(opposite(storage)).delete(id: identifier)
            profile.secretReference = AgentSecretReference(id: identifier, storage: storage)
        } else if let priorReference {
            if priorReference.storage != storage {
                guard var secretData = try storeResolver(priorReference.storage).read(id: priorReference.id) else {
                    throw AgentAPIProfileError.missingCredential
                }
                defer { secretData.resetBytes(in: secretData.indices) }
                try storeResolver(storage).write(secretData, id: priorReference.id)
                try? storeResolver(priorReference.storage).delete(id: priorReference.id)
            }
            profile.secretReference = AgentSecretReference(id: priorReference.id, storage: storage)
        }

        if profile.isDefault {
            for index in profiles.indices where profiles[index].backend == profile.backend {
                profiles[index].isDefault = false
            }
        }
        profile.updatedAt = .now
        if let index = profiles.firstIndex(where: { $0.id == profile.id }) {
            profiles[index] = profile
        } else {
            profiles.append(profile)
        }
        if !profiles.contains(where: { $0.backend == profile.backend && $0.isDefault }),
           let index = profiles.firstIndex(where: { $0.backend == profile.backend }) {
            profiles[index].isDefault = true
        }
        try await store.save(AgentAPIProfileArchive(profiles: profiles))
        statusByProfileID[profile.id] = nil
        lastError = nil
    }

    func deleteProfile(_ profileID: UUID) async {
        guard let profile = profiles.first(where: { $0.id == profileID }) else { return }
        if let reference = profile.secretReference {
            try? storeResolver(.sunShell).delete(id: reference.id)
            try? storeResolver(.keychain).delete(id: reference.id)
        }
        profiles.removeAll { $0.id == profileID }
        if !profiles.contains(where: { $0.backend == profile.backend && $0.isDefault }),
           let index = profiles.firstIndex(where: { $0.backend == profile.backend }) {
            profiles[index].isDefault = true
        }
        statusByProfileID[profileID] = nil
        do {
            try await store.save(AgentAPIProfileArchive(profiles: profiles))
            lastError = nil
        } catch {
            lastError = error.localizedDescription
        }
    }

    func test(profileID: UUID, apiKeyOverride: String? = nil) async {
        guard let profile = profile(id: profileID) else { return }
        await testDraft(profile, apiKeyOverride: apiKeyOverride)
    }

    /// Tests an in-memory draft directly — never looked up from `profiles`,
    /// never persisted, and never writes a credential. A blank `apiKeyOverride`
    /// falls back to the profile's own already-saved secret (if any) via
    /// `credential(profile:override:)`, which only reads, never writes.
    ///
    /// Also used to re-test an already-saved profile (called via
    /// `test(profileID:)` above): the result still lands in
    /// `statusByProfileID[profile.id]` either way, since the sidebar status
    /// badge and the editor's draft-test share one code path.
    func testDraft(_ profile: AgentAPIProfile, apiKeyOverride: String? = nil) async {
        testingProfileID = profile.id
        defer { testingProfileID = nil }
        do {
            let apiKey = try credential(profile: profile, override: apiKeyOverride)
            let result = try await tester.test(profile: profile, apiKey: apiKey)
            let elapsed = result.elapsed.formatted(
                .units(allowed: [.seconds, .milliseconds], width: .abbreviated)
            )
            statusByProfileID[profile.id] = "\(result.responseSummary) · \(elapsed)"
            lastError = nil
        } catch {
            let redacted = AgentSecretRedactor.redact(
                error.localizedDescription,
                secrets: [apiKeyOverride ?? ""]
            )
            statusByProfileID[profile.id] = "Connection failed · \(redacted)"
            lastError = redacted
        }
    }

    func credential(profile: AgentAPIProfile, override: String? = nil) throws -> String {
        if let override, !override.isEmpty {
            guard !override.unicodeScalars.contains(where: {
                $0.value == 0 || CharacterSet.newlines.contains($0)
            }) else {
                throw AgentAPIProfileError.invalidCredential
            }
            return override
        }
        guard let reference = profile.secretReference,
              var data = try storeResolver(reference.storage).read(id: reference.id) else {
            throw AgentAPIProfileError.missingCredential
        }
        defer { data.resetBytes(in: data.indices) }
        guard let value = String(data: data, encoding: .utf8), !value.isEmpty else {
            throw AgentAPIProfileError.missingCredential
        }
        return value
    }

    private func opposite(_ storage: SecretStorage) -> SecretStorage {
        storage == .sunShell ? .keychain : .sunShell
    }
}

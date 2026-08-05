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
    case unsafeRedirect
    case credentialRollbackFailed(saveError: String, rollbackError: String)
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
        case .unsafeRedirect:
            String(localized: "The API endpoint redirected to a different origin. SunShell blocked the request to protect its credential.")
        case .credentialRollbackFailed(let saveError, let rollbackError):
            "The API profile could not be saved (\(saveError)), and its credential rollback also failed (\(rollbackError)). Review the saved credential before retrying."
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
    static func descriptor(profile: AgentAPIProfile) throws -> AgentAPIRequestDescriptor {
        let baseURL = try validatedBaseURL(profile.baseURL)
        let model = profile.modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !model.isEmpty else { throw AgentAPIProfileError.missingModel }

        let endpoint: URL
        let body: [String: Any]
        let authentication: AgentAPIRequestAuthentication
        switch profile.backend {
        case .sunShellNative:
            throw AgentAPIProfileError.unsupportedBackend
        case .claudeCode:
            endpoint = baseURL.appending(path: "v1/messages")
            authentication = profile.authenticationMode == .apiKey
                ? .anthropicAPIKey
                : .bearerToken
            body = [
                "model": model,
                "max_tokens": 16,
                "messages": [["role": "user", "content": "Reply with OK only."]]
            ]
        case .codexCLI:
            endpoint = baseURL.appending(path: "responses")
            authentication = .bearerToken
            body = [
                "model": model,
                "input": "Reply with OK only.",
                "max_output_tokens": 16,
                "store": false
            ]
        case .custom:
            throw AgentAPIProfileError.unsupportedBackend
        }

        return AgentAPIRequestDescriptor(
            endpoint: endpoint,
            body: try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys]),
            authentication: authentication,
            backend: profile.backend
        )
    }

    static func make(profile: AgentAPIProfile, apiKey: String) throws -> URLRequest {
        let descriptor = try descriptor(profile: profile)
        try validateCredential(apiKey)

        var request = URLRequest(url: descriptor.endpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = 25
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        switch descriptor.authentication {
        case .anthropicAPIKey:
            request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        case .bearerToken:
            request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        }
        if profile.backend == .claudeCode {
            request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        }
        request.httpBody = descriptor.body
        return request
    }

    static func validateCredential(_ apiKey: String) throws {
        guard !apiKey.isEmpty else { throw AgentAPIProfileError.missingCredential }
        guard !apiKey.unicodeScalars.contains(where: {
            $0.value == 0 || CharacterSet.newlines.contains($0)
        }) else {
            throw AgentAPIProfileError.invalidCredential
        }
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
    var session: URLSession

    init(session: URLSession? = nil) {
        self.session = session ?? SecureProviderURLSession.make(
            requestTimeout: 25,
            resourceTimeout: 25
        )
    }

    func test(profile: AgentAPIProfile, apiKey: String) async throws -> AgentAPIConnectionTestResult {
        let request = try AgentAPIRequestFactory.make(profile: profile, apiKey: apiKey)
        let clock = ContinuousClock()
        let started = clock.now
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw AgentAPIProfileError.invalidResponse
        }
        if (300..<400).contains(http.statusCode),
           let location = http.value(forHTTPHeaderField: "Location"),
           let destination = URL(string: location, relativeTo: http.url)?.absoluteURL,
           !ProviderHTTPOrigin.redirectIsSameOrigin(from: http.url, to: destination) {
            throw AgentAPIProfileError.unsafeRedirect
        }
        let data: Data
        do {
            let reader = Task {
                try await ProviderResponseReader.data(
                    from: bytes,
                    maximumBytes: Self.maximumResponseBytes,
                    kind: .fullResponse
                )
            }
            data = try await withTaskCancellationHandler {
                try await reader.value
            } onCancel: {
                reader.cancel()
            }
        } catch is ProviderResponseLimitError {
            throw AgentAPIProfileError.responseTooLarge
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
            responseSummary: AgentSecretRedactor.redact(
                Self.responseSummary(from: data, backend: profile.backend),
                secrets: ProviderSecretValues.make(apiKey: apiKey)
            )
        )
    }

    static func errorMessage(from data: Data) -> String {
        let limited = data.prefix(2_048)
        if let object = try? JSONSerialization.jsonObject(with: limited) as? [String: Any],
           let error = object["error"] as? [String: Any],
           let message = error["message"] as? String {
            return String(message.prefix(512))
        }
        return String(decoding: limited, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func responseSummary(from data: Data, backend: AgentBackendKind) -> String {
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

protocol AgentAPIProfileStoring: Sendable {
    func load() async throws -> AgentAPIProfileArchive
    func save(_ archive: AgentAPIProfileArchive) async throws
}

extension AgentAPIProfileStore: AgentAPIProfileStoring {}

@MainActor @Observable
final class AgentAPIProfileManager {
    private(set) var profiles: [AgentAPIProfile] = []
    private(set) var statusByProfileID: [UUID: String] = [:]
    private(set) var testingProfileID: UUID?
    private(set) var lastError: String?

    @ObservationIgnored private let store: any AgentAPIProfileStoring
    @ObservationIgnored private let storeResolver: CredentialStoreResolver
    @ObservationIgnored private let tester: any AgentAPIConnectivityTesting
    @ObservationIgnored private var didLoad = false
    @ObservationIgnored private var loadTask: Task<AgentAPIProfileArchive, Error>?

    init(
        store: any AgentAPIProfileStoring = AgentAPIProfileStore(),
        storeResolver: @escaping CredentialStoreResolver = { credentialStore(for: $0) },
        tester: any AgentAPIConnectivityTesting = URLSessionAgentAPIConnectivityTester()
    ) {
        self.store = store
        self.storeResolver = storeResolver
        self.tester = tester
    }

    func load() async {
        guard !didLoad else { return }
        let task: Task<AgentAPIProfileArchive, Error>
        if let loadTask {
            task = loadTask
        } else {
            let created = Task { try await store.load() }
            loadTask = created
            task = created
        }
        do {
            let loaded = try await task.value
            let normalized = Self.normalizedDefaults(loaded)
            profiles = normalized.profiles
            if normalized != loaded {
                do {
                    try await store.save(normalized)
                    lastError = nil
                } catch {
                    lastError = error.localizedDescription
                }
            } else {
                lastError = nil
            }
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
        if profile.backend == .codexCLI {
            profile.authenticationMode = .apiKey
        }
        profile.baseURL = try AgentAPIRequestFactory.validatedBaseURL(profile.baseURL).absoluteString
        profile.modelID = profile.modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !profile.modelID.isEmpty else { throw AgentAPIProfileError.missingModel }

        let existing = profiles.first { $0.id == profile.id }
        let priorReference = existing?.secretReference ?? profile.secretReference
        var credentialMutation: CredentialMutation?
        if let apiKey, !apiKey.isEmpty {
            _ = try AgentAPIRequestFactory.make(profile: profile, apiKey: apiKey)
            let identifier = priorReference?.id ?? "agent.api.\(profile.id.uuidString.lowercased())"
            var secretData = Data(apiKey.utf8)
            defer { secretData.resetBytes(in: secretData.indices) }
            credentialMutation = try prepareCredentialMutation(
                data: secretData,
                identifier: identifier,
                storage: storage,
                priorReference: priorReference
            )
            profile.secretReference = AgentSecretReference(id: identifier, storage: storage)
        } else if let priorReference {
            if priorReference.storage != storage {
                guard var secretData = try storeResolver(priorReference.storage).read(id: priorReference.id) else {
                    throw AgentAPIProfileError.missingCredential
                }
                defer { secretData.resetBytes(in: secretData.indices) }
                credentialMutation = try prepareCredentialMutation(
                    data: secretData,
                    identifier: priorReference.id,
                    storage: storage,
                    priorReference: priorReference
                )
            }
            profile.secretReference = AgentSecretReference(id: priorReference.id, storage: storage)
        }

        profile.updatedAt = .now
        var candidate = profiles
        if profile.isDefault {
            for index in candidate.indices where candidate[index].backend == profile.backend {
                candidate[index].isDefault = false
            }
        }
        if let index = candidate.firstIndex(where: { $0.id == profile.id }) {
            candidate[index] = profile
        } else {
            candidate.append(profile)
        }
        let archive = Self.normalizedDefaults(AgentAPIProfileArchive(profiles: candidate))
        do {
            try await store.save(archive)
        } catch {
            if let rollbackError = rollbackCredentialMutation(&credentialMutation) {
                let transactionError = AgentAPIProfileError.credentialRollbackFailed(
                    saveError: error.localizedDescription,
                    rollbackError: rollbackError.localizedDescription
                )
                lastError = transactionError.localizedDescription
                throw transactionError
            }
            lastError = error.localizedDescription
            throw error
        }
        profiles = archive.profiles
        finishCredentialMutation(&credentialMutation)
        statusByProfileID[profile.id] = nil
        if credentialMutation?.cleanupError == nil {
            lastError = nil
        }
    }

    func setDefaultProfile(_ profileID: UUID) async throws {
        guard let profile = profiles.first(where: { $0.id == profileID }) else { return }
        var candidate = profiles
        for index in candidate.indices where candidate[index].backend == profile.backend {
            candidate[index].isDefault = candidate[index].id == profileID
        }
        let archive = AgentAPIProfileArchive(profiles: candidate)
        do {
            try await store.save(archive)
            profiles = candidate
            lastError = nil
        } catch {
            lastError = error.localizedDescription
            throw error
        }
    }

    @discardableResult
    func duplicateProfile(_ profileID: UUID) async throws -> AgentAPIProfile? {
        guard var copy = profiles.first(where: { $0.id == profileID }) else { return nil }
        copy.id = UUID()
        copy.name += " Copy"
        copy.secretReference = nil
        copy.isDefault = false
        copy.createdAt = .now
        copy.updatedAt = .now
        try await saveProfile(copy, apiKey: nil, storage: .sunShell)
        return profile(id: copy.id)
    }

    func deleteProfile(_ profileID: UUID) async throws {
        guard let profile = profiles.first(where: { $0.id == profileID }) else { return }
        let candidate = Self.normalizedDefaults(
            AgentAPIProfileArchive(profiles: profiles.filter { $0.id != profileID })
        )
        do {
            try await store.save(candidate)
        } catch {
            lastError = error.localizedDescription
            throw error
        }
        profiles = candidate.profiles
        statusByProfileID[profileID] = nil
        lastError = nil
        guard let reference = profile.secretReference,
              !profiles.contains(where: { $0.secretReference?.id == reference.id }) else {
            return
        }
        var cleanupError: Error?
        for storage in [SecretStorage.sunShell, .keychain] {
            do {
                try storeResolver(storage).delete(id: reference.id)
            } catch {
                cleanupError = cleanupError ?? error
            }
        }
        if let cleanupError {
            lastError = String(
                localized: "The API profile was deleted, but its unused credential could not be removed: \(cleanupError.localizedDescription)"
            )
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
        var redactionSecrets = ProviderSecretValues.make(apiKey: apiKeyOverride)
        do {
            let apiKey = try credential(profile: profile, override: apiKeyOverride)
            redactionSecrets = ProviderSecretValues.make(apiKey: apiKey)
            let result = try await tester.test(profile: profile, apiKey: apiKey)
            let elapsed = result.elapsed.formatted(
                .units(allowed: [.seconds, .milliseconds], width: .abbreviated)
            )
            let summary = AgentSecretRedactor.redact(
                result.responseSummary,
                secrets: redactionSecrets
            )
            statusByProfileID[profile.id] = "\(summary) · \(elapsed)"
            lastError = nil
        } catch {
            let redacted = AgentSecretRedactor.redact(
                error.localizedDescription,
                secrets: redactionSecrets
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

    private struct CredentialMutation {
        var identifier: String
        var targetStorage: SecretStorage
        var priorTargetData: Data?
        var obsoleteReference: AgentSecretReference?
        var cleanupError: Error?
    }

    private func prepareCredentialMutation(
        data: Data,
        identifier: String,
        storage: SecretStorage,
        priorReference: AgentSecretReference?
    ) throws -> CredentialMutation {
        let priorTargetData = try storeResolver(storage).read(id: identifier)
        do {
            try storeResolver(storage).write(data, id: identifier)
        } catch let writeError {
            do {
                if let priorTargetData {
                    try storeResolver(storage).write(priorTargetData, id: identifier)
                } else {
                    try storeResolver(storage).delete(id: identifier)
                }
            } catch let rollbackError {
                let transactionError = AgentAPIProfileError.credentialRollbackFailed(
                    saveError: writeError.localizedDescription,
                    rollbackError: rollbackError.localizedDescription
                )
                lastError = transactionError.localizedDescription
                throw transactionError
            }
            throw writeError
        }
        return CredentialMutation(
            identifier: identifier,
            targetStorage: storage,
            priorTargetData: priorTargetData,
            obsoleteReference: priorReference?.storage == storage ? nil : priorReference
        )
    }

    private func rollbackCredentialMutation(
        _ mutation: inout CredentialMutation?
    ) -> Error? {
        guard var value = mutation else { return nil }
        var rollbackError: Error?
        do {
            if let prior = value.priorTargetData {
                try storeResolver(value.targetStorage).write(prior, id: value.identifier)
            } else {
                try storeResolver(value.targetStorage).delete(id: value.identifier)
            }
        } catch {
            rollbackError = error
        }
        if var prior = value.priorTargetData {
            prior.resetBytes(in: prior.indices)
            value.priorTargetData = prior
        }
        mutation = value
        return rollbackError
    }

    private func finishCredentialMutation(_ mutation: inout CredentialMutation?) {
        guard var value = mutation else { return }
        if let obsolete = value.obsoleteReference {
            do {
                try storeResolver(obsolete.storage).delete(id: obsolete.id)
            } catch {
                value.cleanupError = error
                lastError = String(
                    localized: "The API profile was saved, but its previous credential could not be removed: \(error.localizedDescription)"
                )
            }
        }
        if var prior = value.priorTargetData {
            prior.resetBytes(in: prior.indices)
            value.priorTargetData = prior
        }
        mutation = value
    }

    private static func normalizedDefaults(
        _ archive: AgentAPIProfileArchive
    ) -> AgentAPIProfileArchive {
        var result = archive
        for backend in [AgentBackendKind.claudeCode, .codexCLI] {
            let indices = result.profiles.indices.filter { result.profiles[$0].backend == backend }
            guard let selected = indices.first(where: { result.profiles[$0].isDefault })
                    ?? indices.first else { continue }
            for index in indices {
                result.profiles[index].isDefault = index == selected
            }
        }
        result.schemaVersion = AgentAPIProfileArchive.currentSchemaVersion
        return result
    }
}

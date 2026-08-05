import Foundation
import TaskShellCore

struct RemoteAgentAPIConnectivityTester: Sendable {
    static let timeoutSeconds = 25
    static let maximumResponseBytes = URLSessionAgentAPIConnectivityTester.maximumResponseBytes
    // The remote helper wraps the bounded body in JSON. Escaping a 1 MiB body
    // can expand it substantially, so the SSH transport limit is deliberately
    // larger while the authoritative response limit remains 1 MiB remotely.
    static let maximumTransportOutputBytes = 8 * 1_024 * 1_024

    let runner: any RemoteAgentCommandRunning
    var secretStoreResolver: CredentialStoreResolver = { credentialStore(for: $0) }
    var requestTimeout: Duration = .seconds(timeoutSeconds)

    func test(profile: AgentAPIProfile) async throws -> AgentAPIConnectionTestResult {
        guard let secretReference = profile.secretReference,
              var secretData = try secretStoreResolver(secretReference.storage).read(
                id: secretReference.id
              ),
              let credential = String(data: secretData, encoding: .utf8) else {
            throw AgentAPIProfileError.missingCredential
        }
        defer { secretData.resetBytes(in: secretData.indices) }
        try AgentAPIRequestFactory.validateCredential(credential)
        let descriptor = try AgentAPIRequestFactory.descriptor(profile: profile)
        let configuration = try ResolvedAgentAPIConfiguration(profile: profile.snapshot)
        let environment = configuration.environment.filter { _, value in
            if case .secretReference = value { return true }
            return false
        }
        let command = RemoteAgentCommand(
            executable: "/bin/sh",
            arguments: [
                "-c", Self.remoteScript, "sunshell-agent-api-test",
                descriptor.endpoint.absoluteString,
                descriptor.body.base64EncodedString(),
                Self.authenticationArgument(descriptor.authentication)
            ],
            environment: environment
        )
        let clock = ContinuousClock()
        let started = clock.now
        let result = try await runWithTimeout(command)
        switch result.status {
        case 0:
            break
        case 69:
            throw RemoteAgentRuntimeError.capabilityUnavailable(
                "Node.js or Python 3 on the selected Target"
            )
        case 74:
            throw URLError(.timedOut)
        case 75:
            throw AgentAPIProfileError.responseTooLarge
        case 76:
            throw AgentAPIProfileError.unsafeRedirect
        default:
            throw RemoteAgentRuntimeError.remoteCommandFailed(
                status: result.status,
                message: AgentSecretRedactor.redact(
                    String(result.stderr.prefix(2_048)),
                    secrets: [credential]
                )
            )
        }
        guard let data = result.stdout.data(using: .utf8),
              let envelope = try? JSONDecoder().decode(RemoteResponse.self, from: data) else {
            throw AgentAPIProfileError.invalidResponse
        }
        let responseData = Data(envelope.body.utf8)
        guard (200..<300).contains(envelope.status) else {
            throw AgentAPIProfileError.service(
                status: envelope.status,
                message: AgentSecretRedactor.redact(
                    URLSessionAgentAPIConnectivityTester.errorMessage(from: responseData),
                    secrets: [credential]
                )
            )
        }
        return AgentAPIConnectionTestResult(
            elapsed: started.duration(to: clock.now),
            responseSummary: AgentSecretRedactor.redact(
                URLSessionAgentAPIConnectivityTester.responseSummary(
                    from: responseData,
                    backend: profile.backend
                ),
                secrets: [credential]
            )
        )
    }

    private struct RemoteResponse: Decodable {
        var status: Int
        var body: String
    }

    private func runWithTimeout(
        _ command: RemoteAgentCommand
    ) async throws -> RemoteAgentCommandResult {
        try await withThrowingTaskGroup(of: RemoteAgentCommandResult.self) { group in
            group.addTask {
                try await runner.run(command, workingDirectory: nil)
            }
            group.addTask {
                try await Task.sleep(for: requestTimeout)
                throw URLError(.timedOut)
            }
            guard let result = try await group.next() else {
                throw CancellationError()
            }
            group.cancelAll()
            return result
        }
    }

    private static func authenticationArgument(
        _ authentication: AgentAPIRequestAuthentication
    ) -> String {
        switch authentication {
        case .anthropicAPIKey:
            "anthropic-api-key"
        case .bearerToken:
            "bearer"
        }
    }

    // The remote helper reads the credential exclusively from its environment.
    // It is never interpolated into this script or any process argument.
    private static var remoteScript: String {
        #"""
    set -eu
    if command -v node >/dev/null 2>&1 \
       && node -e 'process.exit(typeof fetch === "function" ? 0 : 1)' >/dev/null 2>&1; then
      exec node -e '
    const endpoint = process.argv[1];
    const body = Buffer.from(process.argv[2], "base64");
    const mode = process.argv[3];
    const key = mode === "anthropic-api-key"
      ? process.env.ANTHROPIC_API_KEY
      : (process.env.OPENAI_API_KEY || process.env.ANTHROPIC_AUTH_TOKEN);
    if (!key) process.exit(78);
    const headers = {"content-type": "application/json"};
    if (mode === "anthropic-api-key") {
      headers["x-api-key"] = key;
      headers["anthropic-version"] = "2023-06-01";
    } else {
      headers.authorization = `Bearer ${key}`;
      if (process.env.ANTHROPIC_AUTH_TOKEN) headers["anthropic-version"] = "2023-06-01";
    }
    const controller = new AbortController();
    const timeout = setTimeout(
      () => controller.abort(),
      \#(timeoutSeconds * 1_000)
    );
    const initialOrigin = new URL(endpoint).origin;
    const request = async (url, redirects = 0, method = "POST", payload = body) => {
      const response = await fetch(url, {
        method, headers, body: payload, signal: controller.signal, redirect: "manual"
      });
      if ([301, 302, 303, 307, 308].includes(response.status)) {
        const location = response.headers.get("location");
        if (!location || redirects >= 10) return response;
        const destination = new URL(location, url);
        if (destination.origin !== initialOrigin || destination.username || destination.password) {
          process.exit(76);
        }
        const becomesGet = response.status === 303 ||
          ((response.status === 301 || response.status === 302) && method === "POST");
        if (response.body) await response.body.cancel();
        return request(
          destination.href,
          redirects + 1,
          becomesGet ? "GET" : method,
          becomesGet ? undefined : payload
        );
      }
      return response;
    };
    (async () => {
      try {
        const response = await request(endpoint);
        const chunks = [];
        let count = 0;
        if (response.body) {
          for await (const chunk of response.body) {
            count += chunk.length;
            if (count > \#(maximumResponseBytes)) {
              await response.body.cancel();
              process.exit(75);
            }
            chunks.push(chunk);
          }
        }
        process.stdout.write(JSON.stringify({
          status: response.status,
          body: Buffer.concat(chunks).toString("utf8")
        }));
      } catch (error) {
        process.exit(error && error.name === "AbortError" ? 74 : 70);
      } finally {
        clearTimeout(timeout);
      }
    })();
    ' "$@"
    fi
    if command -v python3 >/dev/null 2>&1; then
      exec python3 -c '
    import base64, json, os, signal, sys, urllib.error, urllib.parse, urllib.request
    endpoint, encoded_body, mode = sys.argv[1:4]
    key = os.environ.get("ANTHROPIC_API_KEY") if mode == "anthropic-api-key" else (
        os.environ.get("OPENAI_API_KEY") or os.environ.get("ANTHROPIC_AUTH_TOKEN")
    )
    if not key:
        raise SystemExit(78)
    headers = {"content-type": "application/json"}
    if mode == "anthropic-api-key":
        headers["x-api-key"] = key
        headers["anthropic-version"] = "2023-06-01"
    else:
        headers["authorization"] = "Bearer " + key
        if os.environ.get("ANTHROPIC_AUTH_TOKEN"):
            headers["anthropic-version"] = "2023-06-01"
    request = urllib.request.Request(
        endpoint, data=base64.b64decode(encoded_body), headers=headers, method="POST"
    )
    def origin(value):
        parsed = urllib.parse.urlsplit(value)
        port = parsed.port or (443 if parsed.scheme.lower() == "https" else 80)
        return parsed.scheme.lower(), (parsed.hostname or "").lower(), port
    initial_origin = origin(endpoint)
    class UnsafeRedirect(Exception):
        pass
    class SameOriginRedirectHandler(urllib.request.HTTPRedirectHandler):
        def redirect_request(self, req, fp, code, msg, response_headers, newurl):
            destination = urllib.parse.urljoin(req.full_url, newurl)
            try:
                parsed_destination = urllib.parse.urlsplit(destination)
                destination_origin = origin(destination)
            except (ValueError, UnicodeError):
                raise UnsafeRedirect()
            if (parsed_destination.username is not None or
                    parsed_destination.password is not None or
                    destination_origin != initial_origin):
                raise UnsafeRedirect()
            return super().redirect_request(req, fp, code, msg, response_headers, destination)
    opener = urllib.request.build_opener(SameOriginRedirectHandler())
    def timed_out(_signum, _frame):
        raise TimeoutError()
    signal.signal(signal.SIGALRM, timed_out)
    signal.alarm(\#(timeoutSeconds))
    try:
        response = opener.open(request, timeout=\#(timeoutSeconds))
    except urllib.error.HTTPError as error:
        response = error
    except TimeoutError:
        raise SystemExit(74)
    except UnsafeRedirect:
        raise SystemExit(76)
    try:
        body = response.read(\#(maximumResponseBytes + 1))
    except TimeoutError:
        raise SystemExit(74)
    finally:
        signal.alarm(0)
    if len(body) > \#(maximumResponseBytes):
        raise SystemExit(75)
    sys.stdout.write(json.dumps({
        "status": response.status,
        "body": body.decode("utf-8", errors="replace")
    }, separators=(",", ":")))
    ' "$@"
    fi
    exit 69
    """#
    }
}

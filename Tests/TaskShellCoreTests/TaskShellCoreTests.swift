import Foundation
import Testing
@testable import TaskShellCore
#if canImport(Darwin)
import Darwin
#endif

@Test func paneTreeCanSplitAndCollapse() {
    let initial = TerminalSession(title: "one")
    let second = TerminalSession(title: "two")
    let split = PaneNode.terminal(initial).splitting(terminalID: initial.id, axis: .horizontal, newSession: second)
    #expect(split.terminalIDs == [initial.id, second.id])
    #expect(split.removing(terminalID: initial.id)?.terminalIDs == [second.id])
}

@Test func shellQuotingDoesNotAllowCommandInjection() {
    #expect(ShellQuoting.directoryRestoreCommand("/tmp/a'b; rm -rf /") == "cd -- '/tmp/a'\\''b; rm -rf /'")
}

@Test func archiveRoundTripsWithoutSecrets() async throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    let store = WorkspaceStore(baseDirectory: directory)
    let passwordReference = AuthenticationReference(kind: .password, secretID: "keychain-only")
    let host = HostProfile(name: "prod", host: "prod.example", username: "dev", authentication: passwordReference)
    let archive = WorkspaceArchive(workspaces: [Workspace(name: "Deploy")], hosts: [host])
    try await store.save(archive)
    let restored = try await store.load()
    #expect(restored.hosts.first?.authentication.secretID == "keychain-only")
    let dataURL = await store.dataURL
    let raw = try String(contentsOf: dataURL, encoding: .utf8)
    #expect(!raw.contains("passwordValue"))
}

@Test func importsConcreteSSHHostsOnly() {
    let config = """
    Host web
      HostName 10.0.0.4
      User deploy
      Port 2202
      IdentityFile ~/.ssh/id_ed25519
    Host *.internal
      User admin
    """
    let hosts = OpenSSHConfigImporter.parse(config)
    #expect(hosts.count == 1)
    #expect(hosts[0].host == "10.0.0.4")
    #expect(hosts[0].port == 2202)
    #expect(hosts[0].engine == .openSSH)
}

@Test func importsMultipleAliasesAndIncludedFiles() throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    let includes = root.appending(path: "conf.d")
    try FileManager.default.createDirectory(at: includes, withIntermediateDirectories: true)
    try "Host api web\n  HostName shared.internal\n  User deploy\n".write(
        to: includes.appending(path: "services.conf"), atomically: true, encoding: .utf8)
    try "Include conf.d/*\nMatch host blocked\n  User ignored\n".write(
        to: root.appending(path: "config"), atomically: true, encoding: .utf8)
    let hosts = try OpenSSHConfigImporter.load(url: root.appending(path: "config"))
    #expect(hosts.map(\.name) == ["api", "web"])
    #expect(hosts.allSatisfy { $0.host == "shared.internal" && $0.username == "deploy" })
}

@Test func openSSHInvocationUsesSafeStructuredArguments() throws {
    let jump = HostProfile(name: "jump", host: "jump.example", username: "ops")
    let target = HostProfile(name: "db", host: "db.internal", port: 2222, username: "dba")
    let invocation = try OpenSSHInvocation.make(profile: target, jumpHosts: [jump])
    #expect(invocation.executable == "/usr/bin/ssh")
    #expect(invocation.arguments.contains("ops@jump.example:22"))
    #expect(invocation.arguments.last == "dba@db.internal")
}

@Test func resolvesNestedJumpHostsInDependencyOrder() throws {
    let gateway = HostProfile(name: "gateway", host: "gateway.example", username: "ops")
    let relay = HostProfile(name: "relay", host: "relay.internal", username: "ops", jumpHostIDs: [gateway.id])
    let target = HostProfile(name: "target", host: "db.internal", username: "dba", jumpHostIDs: [relay.id])
    let chain = try JumpHostResolver.resolve(for: target, hosts: [target, relay, gateway])
    #expect(chain.map(\.id) == [gateway.id, relay.id])
    let invocation = try OpenSSHInvocation.make(profile: target, jumpHosts: chain)
    #expect(invocation.arguments.contains("ops@gateway.example:22,ops@relay.internal:22"))
}

@Test func rejectsJumpHostCycles() throws {
    var first = HostProfile(name: "first", host: "first", username: "ops")
    let second = HostProfile(name: "second", host: "second", username: "ops", jumpHostIDs: [first.id])
    first.jumpHostIDs = [second.id]
    do {
        _ = try JumpHostResolver.resolve(for: first, hosts: [first, second])
        Issue.record("Expected a cycle error")
    } catch let error as JumpHostResolutionError {
        #expect(error == .cycle(first.id) || error == .cycle(second.id))
    }
}

@Test func configAliasInvocationDelegatesParsingToOpenSSH() throws {
    let host = HostProfile(name: "Production", host: "ignored", username: "ignored",
                           openSSHSource: .configAlias("prod-via-jump"))
    let invocation = try OpenSSHInvocation.make(profile: host)
    #expect(invocation.arguments == ["-tt", "prod-via-jump"])
    #expect(invocation.environment.isEmpty)
}

@Test func snippetExpansionRequiresValuesAndNeverAddsReturn() throws {
    let snippet = Snippet(name: "logs", commandTemplate: "tail -n {{lines}} {{path}}",
                          variables: [.init(name: "lines", defaultValue: "50"), .init(name: "path")])
    #expect(try snippet.expanded(values: ["path": "/var/log/system.log"]) == "tail -n 50 /var/log/system.log")
    do {
        _ = try snippet.expanded(values: [:])
        Issue.record("Expected a missing value error")
    } catch let error as SnippetExpansionError {
        #expect(error == .missingValue("path"))
    }
}

@Test func workspaceV1MigratesToTabbedSchemaV2() async throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    let store = WorkspaceStore(baseDirectory: directory)
    let original = Workspace(name: "Legacy", notesMarkdown: "keep me")
    let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
    let encoded = try encoder.encode(WorkspaceArchive(schemaVersion: 2, workspaces: [original]))
    var root = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
    var workspaces = try #require(root["workspaces"] as? [[String: Any]])
    var legacy = workspaces[0]
    let tabs = try #require(legacy.removeValue(forKey: "tabs") as? [[String: Any]])
    legacy.removeValue(forKey: "activeTabID")
    legacy["paneTree"] = tabs[0]["paneTree"]
    legacy["activePaneID"] = tabs[0]["activePaneID"]
    workspaces[0] = legacy; root["workspaces"] = workspaces; root["schemaVersion"] = 1
    let data = try JSONSerialization.data(withJSONObject: root)
    let dataURL = await store.dataURL
    try FileManager.default.createDirectory(at: dataURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    try data.write(to: dataURL)
    let migrated = try await store.load()
    #expect(migrated.schemaVersion == 2)
    #expect(migrated.workspaces[0].tabs.count == 1)
    #expect(migrated.workspaces[0].notesMarkdown == "keep me")
    #expect(migrated.workspaces[0].activeTab?.paneTree.terminalIDs == original.activeTab?.paneTree.terminalIDs)
}

#if canImport(Darwin)
private struct TestSecretStore: SecretStoring {
    let value: Data
    func write(_ data: Data, id: String) throws {}
    func read(id: String) throws -> Data? { value }
    func delete(id: String) throws {}
}

@Test func askPassBrokerUsesOneTimeProtectedSocket() throws {
    let secret = "correct horse battery staple"
    let broker = AskPassBroker(secretID: "test", secretStore: TestSecretStore(value: Data(secret.utf8)))
    let channel = try broker.start(timeout: 5)
    let permissions = try FileManager.default.attributesOfItem(atPath: channel.socketPath)[.posixPermissions] as? NSNumber
    #expect(permissions?.intValue == 0o600)
    let variables = channel.variables(helperPath: "/helper")
    #expect(!variables.values.contains(secret))
    #expect(try requestAskPass(path: channel.socketPath, token: "wrong-token").isEmpty)
    #expect(try requestAskPass(path: channel.socketPath, token: channel.token) == secret)
    for _ in 0..<50 where FileManager.default.fileExists(atPath: channel.socketPath) { usleep(10_000) }
    #expect(!FileManager.default.fileExists(atPath: channel.socketPath))
}

private func requestAskPass(path: String, token: String) throws -> String {
    let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { throw TaskShellError.processFailed("socket") }
    defer { Darwin.close(fd) }
    var address = sockaddr_un(); address.sun_family = sa_family_t(AF_UNIX)
    withUnsafeMutablePointer(to: &address.sun_path) { pointer in
        pointer.withMemoryRebound(to: CChar.self, capacity: path.utf8.count + 1) { destination in
            _ = path.withCString { strncpy(destination, $0, path.utf8.count + 1) }
        }
    }
    let result = withUnsafePointer(to: &address) { pointer in
        pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
    }
    guard result == 0 else { throw TaskShellError.processFailed("connect") }
    let request = Data((token + "\n").utf8)
    _ = request.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
    Darwin.shutdown(fd, SHUT_WR)
    var response = Data(); var buffer = [UInt8](repeating: 0, count: 1024)
    while true { let count = Darwin.read(fd, &buffer, buffer.count); if count <= 0 { break }; response.append(contentsOf: buffer.prefix(Int(count))) }
    return String(decoding: response, as: UTF8.self)
}
#endif

@Test func hostKeyStoreBlocksFingerprintChanges() async throws {
    let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    let store = HostKeyStore(url: url)
    let firstUse = try await store.check(host: "EXAMPLE.com", port: 22, fingerprint: "SHA256:one")
    #expect(firstUse == .firstUse)
    try await store.trust(host: "example.com", port: 22, fingerprint: "SHA256:one")
    let trusted = try await store.check(host: "example.com", port: 22, fingerprint: "SHA256:one")
    let changed = try await store.check(host: "example.com", port: 22, fingerprint: "SHA256:two")
    #expect(trusted == .trusted)
    #expect(changed == .changed(previousFingerprint: "SHA256:one"))
}

import AppKit
import Foundation
import Testing
@testable import TaskShellApp
import TaskShellCore

@MainActor
@Test func terminalFontSelectionUsesOnlyFixedPitchFamiliesAndStableFallbacks() {
    let available = ["JetBrains Mono", "Menlo", "SF Mono"]

    #expect(TerminalAppearance.preferredFontName(
        "  menlo  ",
        availableFontFamilies: available
    ) == "Menlo")
    #expect(TerminalAppearance.preferredFontName(
        "Helvetica",
        availableFontFamilies: available
    ) == "Menlo")
    #expect(TerminalAppearance.preferredFontName(
        nil,
        availableFontFamilies: ["SF Mono"]
    ) == "SF Mono")
    #expect(!TerminalAppearance.availableFontFamilies.isEmpty)
    #expect(TerminalAppearance.availableFontFamilies.allSatisfy { family in
        TerminalAppearance.font(name: family, size: 13).isFixedPitch
    })
}

@MainActor
@Test func terminalFontResolutionRejectsProportionalFontsAndClampsInvalidSizes() {
    let proportionalRequest = TerminalAppearance.font(name: "Helvetica", size: 0)
    let nonFiniteRequest = TerminalAppearance.font(name: "Menlo", size: .infinity)
    let regular = TerminalAppearance.font(name: "Menlo", size: 13)
    let thickened = TerminalAppearance.font(name: "Menlo", size: 13, thicken: true)

    #expect(proportionalRequest.isFixedPitch)
    #expect(proportionalRequest.pointSize == TerminalAppearance.minimumRenderedFontSize)
    #expect(nonFiniteRequest.pointSize == TerminalAppearance.defaultFontSize)
    #expect(NSFontManager.shared.weight(of: thickened) > NSFontManager.shared.weight(of: regular))
    #expect(thickened.isFixedPitch)
}

@MainActor
@Test func terminalContainerVisibilityDoesNotReattachItsSurface() {
    let container = RuntimeContainerView(frame: CGRect(x: 0, y: 0, width: 800, height: 600))
    let surface = NSView(frame: .zero)
    let sessionID = UUID()
    container.attach(surface, sessionID: sessionID)

    for index in 0..<20 {
        container.setContentVisible(index.isMultiple(of: 2))
    }
    container.attach(surface, sessionID: sessionID)

    #expect(container.terminalView === surface)
    #expect(surface.superview === container)
    #expect(container.wantsLayer)
    #expect(container.layer?.masksToBounds == true)
    #expect(container.alphaValue == 1)
    #expect(container.layer?.opacity == 1)
    #expect(container.layer?.allowsGroupOpacity == false)
    #expect(!container.allowsVibrancy)
    #expect(container.attachmentCount == 1)
    #expect(container.detachmentCount == 0)
}

@MainActor
@Test func interactiveResizeFreezesGridAndCommitsOnlyFinalSize() throws {
    let runtime = TerminalRuntime(
        sessionID: UUID(),
        title: "Live resize",
        managed: true,
        selection: nil,
        hostID: nil
    )
    let terminal = try #require(
        runtime.terminalView as? FocusableManagedTerminalView
    )
    let emulator = terminal.getTerminal()
    let container = RuntimeContainerView(
        frame: CGRect(x: 0, y: 0, width: 800, height: 600)
    )
    container.attach(terminal, sessionID: runtime.sessionID)
    let coordinator = TerminalInteractiveResizeCoordinator()
    container.setResizeCoordinator(coordinator)
    defer { container.setResizeCoordinator(nil) }
    let initialTerminalSize = terminal.frame.size
    let initialCommitCount = container.committedResizeCount
    var resizeCalls = 0
    terminal.resizeHandler = { _, _, _, _ in resizeCalls += 1 }

    let firstToken = coordinator.begin()
    for frame in [
        CGRect(x: 0, y: 0, width: 400, height: 600),
        CGRect(x: 0, y: 0, width: 800, height: 300),
        CGRect(x: 0, y: 0, width: 520, height: 420)
    ] {
        container.frame = frame
        container.layoutSubtreeIfNeeded()
        #expect(terminal.frame.size == initialTerminalSize)
        #expect(terminal.frame.maxY == container.bounds.maxY)
        #expect(runtime.terminalView === terminal)
        #expect(terminal.getTerminal() === emulator)
    }

    // A nested layout gesture cannot release the freeze early.
    let secondToken = coordinator.begin()
    coordinator.end(firstToken)
    #expect(coordinator.isActive)
    #expect(terminal.frame.size == initialTerminalSize)
    #expect(resizeCalls == 0)
    #expect(container.committedResizeCount == initialCommitCount)

    coordinator.end(secondToken)
    #expect(!coordinator.isActive)
    #expect(terminal.frame.size == CGSize(width: 520, height: 420))
    #expect(resizeCalls == 1)
    #expect(container.committedResizeCount == initialCommitCount + 1)
    #expect(container.attachmentCount == 1)
    #expect(container.detachmentCount == 0)
}

@MainActor
@Test func terminalBackdropUsesOneFullAlphaEffectOutsideTerminalContent() {
    let backdrop = TerminalWindowBackdropHostView(
        frame: CGRect(x: 0, y: 0, width: 800, height: 600)
    )
    backdrop.setEnabled(true)
    backdrop.layoutSubtreeIfNeeded()

    #expect(backdrop.subviews.count == 1)
    #expect(backdrop.subviews[0].frame == backdrop.bounds)
    #expect(backdrop.subviews[0].alphaValue == 1)
    #expect(backdrop.hitTest(CGPoint(x: 20, y: 20)) == nil)
    #expect(!backdrop.allowsVibrancy)

    backdrop.setEnabled(false)
    #expect(backdrop.subviews.isEmpty)
}

@MainActor
@Test func transparentWindowConfigurationNeverFadesItsContentTree() {
    let window = NSWindow(
        contentRect: CGRect(x: 0, y: 0, width: 320, height: 200),
        styleMask: [.borderless],
        backing: .buffered,
        defer: false
    )
    window.alphaValue = 0.4

    WindowTransparencyConfiguration.apply(to: window)

    #expect(window.alphaValue == 1)
    #expect(!window.isOpaque)
    #expect(window.backgroundColor.alphaComponent == 0)
}

@MainActor
@Test func backingScaleRefreshUpdatesTerminalLayerWithoutChangingItsGrid() {
    let view = FocusableManagedTerminalView(frame: CGRect(x: 0, y: 0, width: 800, height: 600))
    let initialColumns = view.getTerminal().cols
    let initialRows = view.getTerminal().rows

    #expect(TerminalAppearance.refreshBackingScale(for: view, scale: 1) == 1)
    #expect(view.layer?.contentsScale == 1)
    #expect(TerminalAppearance.refreshBackingScale(for: view, scale: 2) == 2)
    #expect(view.layer?.contentsScale == 2)
    #expect(view.metalScaleFactorOverride == 2)
    #expect(view.getTerminal().cols == initialColumns)
    #expect(view.getTerminal().rows == initialRows)
}

@MainActor
@Test func managedTerminalAdaptsMetalBufferingToAlternateScreen() {
    let terminal = FocusableManagedTerminalView(
        frame: CGRect(x: 0, y: 0, width: 800, height: 600)
    )
    var scheduledWork: [@MainActor () -> Void] = []
    terminal.pacer.schedule = { work in scheduledWork.append(work) }

    terminal.feedOutput(Data("\u{1B}[?1049h".utf8))
    switch terminal.metalBufferingMode {
    case .perFrameAggregated:
        break
    case .perRowPersistent:
        Issue.record("Alternate-screen terminal did not select aggregated Metal buffers")
    }

    terminal.feedOutput(Data("\u{1B}[?1049l".utf8))
    while !scheduledWork.isEmpty {
        let work = scheduledWork.removeFirst()
        work()
    }
    switch terminal.metalBufferingMode {
    case .perRowPersistent:
        break
    case .perFrameAggregated:
        Issue.record("Normal-screen terminal did not restore persistent row buffers")
    }
}

@MainActor
@Test func terminalChromeHidesTheFullHeightSwiftTermScroller() {
    let terminal = FocusableManagedTerminalView(frame: CGRect(x: 0, y: 0, width: 800, height: 600))
    let scrollers = terminal.subviews.compactMap { $0 as? NSScroller }
    #expect(!scrollers.isEmpty)

    TerminalChrome.hideScrollIndicators(in: terminal)

    for scroller in scrollers {
        #expect(scroller.isHidden)
    }
}

@MainActor
@Test func terminalThemeChangesPreserveViewEmulatorAndMount() {
    let runtime = TerminalRuntime(
        sessionID: UUID(),
        title: "Theme fixture",
        managed: true,
        selection: nil,
        hostID: nil
    )
    let view = runtime.terminalView
    let emulator = view.getTerminal()
    let container = RuntimeContainerView(frame: CGRect(x: 0, y: 0, width: 800, height: 600))
    container.attach(view, sessionID: runtime.sessionID)

    var ocean = TerminalAppearanceProfile.default
    ocean.lightTheme = SunShellTheme(
        definition: AppThemeRegistry.definition(for: .ocean)
    ).terminalTheme(for: .light)
    var ember = TerminalAppearanceProfile.default
    ember.darkTheme = SunShellTheme(
        definition: AppThemeRegistry.definition(for: .ember)
    ).terminalTheme(for: .dark)
    ember.backgroundOpacity = 0.45
    TerminalAppearance.apply(ocean, fontDelta: 0, dark: false, to: view)
    let originalBackground = view.nativeBackgroundColor
    TerminalAppearance.apply(ember, fontDelta: 0, dark: true, to: view)
    let expectedNativeOpacity: CGFloat =
        NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency ? 1 : 0

    #expect(runtime.terminalView === view)
    #expect(view.getTerminal() === emulator)
    #expect(view.superview === container)
    #expect(container.attachmentCount == 1)
    #expect(container.detachmentCount == 0)
    #expect(view.nativeBackgroundColor != originalBackground)
    #expect(view.fontSmoothing)
    #expect(abs(view.alphaValue - 1) < 0.001)
    #expect(abs(view.nativeForegroundColor.alphaComponent - 1) < 0.001)
    #expect(abs(view.caretColor.alphaComponent - 1) < 0.001)
    #expect(abs(view.selectedTextBackgroundColor.alphaComponent - 1) < 0.001)
    #expect(abs(view.nativeBackgroundColor.alphaComponent - expectedNativeOpacity) < 0.001)
    #expect(abs((view.layer?.opacity ?? -1) - 1) < 0.001)
    #expect(view.layer?.allowsGroupOpacity == false)
    #expect(abs((view.layer?.backgroundColor?.alpha ?? -1) - expectedNativeOpacity) < 0.001)
    #expect(!view.allowsVibrancy)
}

@MainActor
@Test func backgroundOpacityChangeKeepsTerminalContentFullyOpaqueAndSmoothed() {
    let view = FocusableManagedTerminalView(frame: CGRect(x: 0, y: 0, width: 800, height: 600))
    var opaque = TerminalAppearanceProfile.default
    opaque.backgroundOpacity = 1
    let first = TerminalAppearance.apply(opaque, fontDelta: 0, dark: true, to: view)
    let foreground = view.nativeForegroundColor
    let caret = view.caretColor
    let selection = view.selectedTextBackgroundColor
    let font = view.font

    var translucent = opaque
    translucent.backgroundOpacity = 0.85
    let second = TerminalAppearance.apply(
        translucent,
        fontDelta: 0,
        dark: true,
        to: view,
        previous: first
    )

    #expect(TerminalAppearance.changeSet(from: first, to: second) == [.nativeOpacity])
    #expect(view.font == font)
    #expect(view.fontSmoothing)
    #expect(view.alphaValue == 1)
    #expect(view.layer?.opacity == 1)
    #expect(view.nativeForegroundColor == foreground)
    #expect(view.nativeForegroundColor.alphaComponent == 1)
    #expect(view.caretColor == caret)
    #expect(view.caretColor.alphaComponent == 1)
    #expect(view.selectedTextBackgroundColor == selection)
    #expect(view.selectedTextBackgroundColor.alphaComponent == 1)
    #expect(view.nativeBackgroundColor.alphaComponent == 0)
}

@MainActor
@Test func backdropToggleDoesNotMutateTerminalTypographyOrContentAlpha() {
    let view = FocusableManagedTerminalView(frame: CGRect(x: 0, y: 0, width: 800, height: 600))
    TerminalAppearance.apply(.default, fontDelta: 0, dark: true, to: view)
    let font = view.font
    let foreground = view.nativeForegroundColor
    let backdrop = TerminalWindowBackdropHostView(frame: view.frame)

    backdrop.setEnabled(true)
    backdrop.setEnabled(false)

    #expect(view.font == font)
    #expect(view.fontSmoothing)
    #expect(view.alphaValue == 1)
    #expect(view.nativeForegroundColor == foreground)
    #expect(view.nativeForegroundColor.alphaComponent == 1)
}

@Test func terminalDirectoryNormalizerHandlesOSC7FileURLs() {
    #expect(TerminalDirectoryNormalizer.normalize("file://localhost/Users/demo/a%20b") == "/Users/demo/a b")
    #expect(TerminalDirectoryNormalizer.normalize("/tmp/project") == "/tmp/project")
    #expect(TerminalDirectoryNormalizer.normalize("https://example.com/path") == nil)
    #expect(TerminalDirectoryNormalizer.normalize("") == nil)
}

@Test func processExitStatusDecoderHandlesWaitpidStatuses() {
    #expect(ProcessExitStatusDecoder.decode(0) == 0)
    #expect(ProcessExitStatusDecoder.decode(7 << 8) == 7)
    #expect(ProcessExitStatusDecoder.decode(15) == 143)
    #expect(ProcessExitStatusDecoder.decode(nil) == nil)
}

@Test func openSSHFailureClassificationSeparatesHandshakeFromEstablishedSessionOutput() {
    #expect(OpenSSHRuntimeFailureClassifier.classify(
        output: "Permission denied (publickey).", exitStatus: 255, connectionWasStable: false
    ) == .authentication)
    #expect(OpenSSHRuntimeFailureClassifier.classify(
        output: "remote tool: Permission denied", exitStatus: 255, connectionWasStable: true
    ) == .transport)
}

@Test func remoteAgentBootstrapDiagnosticWinsOverConnectionClosedTrailer() throws {
    let failure = try #require(RemoteAgentTerminalFailureClassifier.classify(output: """
        SunShell: remote Agent executable is unavailable.
        Connection to 127.0.0.1 closed.
        """))

    #expect(failure.kind == .configuration)
    #expect(ReconnectPolicy(delays: [0]).decision(
        for: failure.kind,
        attempt: 0
    ) == .stop(.configuration))
}

@Test func remoteAgentTerminalSecretPayloadPreservesReferenceOrder() throws {
    let vault = PromptMemorySecretStore()
    let keychain = PromptMemorySecretStore()
    vault.write(Data("fixture-first-value".utf8), id: "first")
    keychain.write(Data("fixture-second-value".utf8), id: "second")
    let references = [
        AgentSecretReference(id: "first", storage: .sunShell),
        AgentSecretReference(id: "second", storage: .keychain)
    ]

    let payload = try RemoteAgentTerminalSecretPayload.make(
        references: references,
        storeResolver: { storage in storage == .sunShell ? vault : keychain }
    )

    #expect(payload == Data("fixture-first-value\nfixture-second-value\n".utf8))
}

@Test func remoteAgentTerminalSecretPayloadRejectsMissingAndControlBytes() {
    let store = PromptMemorySecretStore()
    let reference = AgentSecretReference(id: "credential", storage: .sunShell)
    #expect(throws: RemoteAgentTerminalSecretPayloadError.missingSecret) {
        try RemoteAgentTerminalSecretPayload.make(
            references: [reference],
            storeResolver: { _ in store }
        )
    }

    for invalid in [
        Data(),
        Data("line-one\nline-two".utf8),
        Data("carriage\rreturn".utf8),
        Data([0x66, 0x00, 0x6f])
    ] {
        store.write(invalid, id: reference.id)
        #expect(throws: RemoteAgentTerminalSecretPayloadError.invalidSecret) {
            try RemoteAgentTerminalSecretPayload.make(
                references: [reference],
                storeResolver: { _ in store }
            )
        }
    }
}

@MainActor
@Test func remoteAgentControlTitlesRequestSecretBeforeReleasingPrompt() {
    let runtime = TerminalRuntime(
        sessionID: UUID(),
        title: "Agent",
        managed: false,
        selection: nil,
        hostID: nil
    )
    let reference = AgentSecretReference(id: "fixture-reference", storage: .keychain)
    runtime.remoteAgentSecretReadinessTitle = "private-secret-ready"
    runtime.remoteAgentReadinessTitle = "private-agent-ready"
    runtime.remoteAgentSecretReferences = [reference]
    var requested: [AgentSecretReference] = []
    var readyCount = 0
    runtime.onRemoteAgentSecretRequested = { _, references in requested = references }
    runtime.onRemoteAgentReady = { _ in readyCount += 1 }

    #expect(!runtime.consumeRemoteAgentReadinessTitle("unrelated-title"))
    #expect(requested.isEmpty)
    #expect(readyCount == 0)
    #expect(runtime.consumeRemoteAgentReadinessTitle("private-secret-ready"))
    #expect(requested == [reference])
    #expect(readyCount == 0)
    #expect(runtime.state == .connecting(stage: "Providing Agent API credential"))
    #expect(!runtime.consumeRemoteAgentReadinessTitle("private-secret-ready"))

    #expect(runtime.consumeRemoteAgentReadinessTitle("private-agent-ready"))
    #expect(readyCount == 1)
    #expect(runtime.remoteAgentReady)
    #expect(runtime.remoteAgentSecretReferences.isEmpty)
    #expect(runtime.state == .running)
}

@MainActor
@Test func cancellingCredentialPromptRemovesOnlyItsWaiter() async {
    let coordinator = CredentialPromptCoordinator()
    let profile = HostProfile(name: "cancel", host: "example.com", username: "user",
                              authentication: .init(kind: .password))
    let task = Task {
        try await coordinator.credential(for: .init(profile: profile, purpose: .password))
    }
    for _ in 0..<100 where coordinator.pendingRequest == nil { await Task.yield() }
    #expect(coordinator.pendingRequest?.profile.id == profile.id)

    task.cancel()
    do {
        _ = try await task.value
        Issue.record("Expected the credential request to be cancelled")
    } catch is CancellationError {
        // Expected.
    } catch {
        Issue.record("Unexpected error: \(error)")
    }
    for _ in 0..<100 where coordinator.pendingRequest != nil { await Task.yield() }
    #expect(coordinator.pendingRequest == nil)
}

@MainActor
@Test func credentialPromptCanRememberOrUseAPasswordOnce() async throws {
    let local = PromptMemorySecretStore()
    let keychain = PromptMemorySecretStore()
    let coordinator = CredentialPromptCoordinator { storage in
        storage == .sunShell ? local : keychain
    }
    let profile = HostProfile(
        name: "password",
        host: "example.test",
        username: "user",
        authentication: .init(kind: .password)
    )
    var storedReference: (String, SecretStorage)?
    coordinator.onSecretStored = { _, id, storage in
        storedReference = (id, storage)
    }

    let rememberedTask = Task {
        try await coordinator.credential(for: .init(profile: profile, purpose: .password))
    }
    for _ in 0..<100 where coordinator.pendingRequest == nil { await Task.yield() }
    coordinator.secret = "remembered"
    coordinator.rememberCredential = true
    coordinator.saveInKeychain = true
    coordinator.submit()
    #expect(String(decoding: try await rememberedTask.value, as: UTF8.self) == "remembered")
    let reference = try #require(storedReference)
    #expect(reference.1 == .keychain)
    #expect(keychain.read(id: reference.0) == Data("remembered".utf8))

    storedReference = nil
    var oneTimeProfile = profile
    oneTimeProfile.id = UUID()
    let oneTimeTask = Task {
        try await coordinator.credential(for: .init(profile: oneTimeProfile, purpose: .password))
    }
    for _ in 0..<100 where coordinator.pendingRequest == nil { await Task.yield() }
    coordinator.secret = "one-time"
    coordinator.rememberCredential = false
    coordinator.submit()
    #expect(String(decoding: try await oneTimeTask.value, as: UTF8.self) == "one-time")
    #expect(storedReference == nil)
    #expect(local.read(id: "host.\(oneTimeProfile.id.uuidString)") == nil)
    #expect(keychain.read(id: "host.\(oneTimeProfile.id.uuidString)") == nil)
}

@MainActor
@Test func privateKeyCredentialPromptUsesTheSharedKeyOwner() async throws {
    let local = PromptMemorySecretStore()
    let keychain = PromptMemorySecretStore()
    let coordinator = CredentialPromptCoordinator { storage in
        storage == .sunShell ? local : keychain
    }
    let privateKeyID = UUID()
    let first = HostProfile(
        name: "first",
        host: "first.example",
        username: "deploy",
        authentication: .init(kind: .privateKey, privateKeyID: privateKeyID)
    )
    let second = HostProfile(
        name: "second",
        host: "second.example",
        username: "deploy",
        authentication: .init(kind: .privateKey, privateKeyID: privateKeyID)
    )
    var storedOwner: CredentialOwner?
    coordinator.onSecretStored = { owner, _, _ in storedOwner = owner }

    let firstTask = Task {
        try await coordinator.credential(
            for: .init(profile: first, purpose: .privateKeyPassphrase)
        )
    }
    let secondTask = Task {
        try await coordinator.credential(
            for: .init(profile: second, purpose: .privateKeyPassphrase)
        )
    }
    for _ in 0..<100 where coordinator.pendingRequest == nil { await Task.yield() }
    for _ in 0..<20 { await Task.yield() }
    coordinator.secret = "shared-passphrase"
    coordinator.rememberCredential = true
    coordinator.submit()

    #expect(try await firstTask.value == Data("shared-passphrase".utf8))
    #expect(try await secondTask.value == Data("shared-passphrase".utf8))
    #expect(storedOwner == .privateKey(privateKeyID))
    #expect(local.read(id: "ssh-key.\(privateKeyID.uuidString)")
        == Data("shared-passphrase".utf8))
}

@MainActor
@Test func openSSHAskPassShowsNativeRetryAndHostFingerprintPrompts() async throws {
    let local = PromptMemorySecretStore()
    let keychain = PromptMemorySecretStore()
    let coordinator = CredentialPromptCoordinator { storage in
        storage == .sunShell ? local : keychain
    }
    let approvals = RecordingHostKeyApprovalHandler()
    let host = HostProfile(
        name: "remote",
        host: "192.0.2.88",
        username: "root",
        authentication: .init(
            kind: .password,
            secretID: "host.remote",
            secretStorage: .sunShell
        )
    )
    local.write(Data("stale-password".utf8), id: "host.remote")
    let responder = OpenSSHAskPassResponder(
        target: host,
        jumpHosts: [],
        credentialProvider: coordinator,
        hostKeyApprovalHandler: approvals,
        storeResolver: { storage in storage == .sunShell ? local : keychain }
    )

    let first = try await responder.response(to: .init(
        message: "root@192.0.2.88's password:"
    ))
    #expect(first == Data("stale-password".utf8))
    #expect(coordinator.pendingRequest == nil)

    let retry = Task {
        try await responder.response(to: .init(
            message: "root@192.0.2.88's password:",
            attempt: 2
        ))
    }
    for _ in 0..<100 where coordinator.pendingRequest == nil { await Task.yield() }
    #expect(coordinator.pendingRequest?.isRetry == true)
    #expect(coordinator.pendingRequest?.usesStoredCredential == false)
    coordinator.secret = "updated-password"
    coordinator.rememberCredential = true
    coordinator.submit()
    #expect(try await retry.value == Data("updated-password".utf8))
    #expect(local.read(id: "host.remote") == Data("updated-password".utf8))

    let trust = try await responder.response(to: .init(message: """
        The authenticity of host '192.0.2.88 (192.0.2.88)' can't be established.
        ED25519 key fingerprint is SHA256:exampleHostKeyFingerprint000000000000000000.
        Are you sure you want to continue connecting (yes/no/[fingerprint])?
        """))
    #expect(trust == Data("yes".utf8))
    let request = await approvals.lastRequest
    #expect(request?.host == "192.0.2.88")
    #expect(request?.keyType == "ED25519")
    #expect(request?.fingerprint == "SHA256:exampleHostKeyFingerprint000000000000000000")
}

@MainActor
@Test func openSSHAskPassRoutesSavedCredentialsForEveryJumpHop() async throws {
    let local = PromptMemorySecretStore()
    let coordinator = CredentialPromptCoordinator { _ in local }
    let approvals = RecordingHostKeyApprovalHandler()
    let jump = HostProfile(
        name: "jump",
        host: "jump.example.test",
        username: "bastion",
        authentication: .init(
            kind: .password,
            secretID: "host.jump",
            secretStorage: .sunShell
        )
    )
    let target = HostProfile(
        name: "target",
        host: "target.example.test",
        username: "deploy",
        authentication: .init(
            kind: .password,
            secretID: "host.target",
            secretStorage: .sunShell
        )
    )
    local.write(Data("jump-password".utf8), id: "host.jump")
    local.write(Data("target-password".utf8), id: "host.target")
    let responder = OpenSSHAskPassResponder(
        target: target,
        jumpHosts: [jump],
        credentialProvider: coordinator,
        hostKeyApprovalHandler: approvals,
        storeResolver: { _ in local }
    )

    let jumpValue = try await responder.response(
        to: .init(message: "bastion@jump.example.test's password:")
    )
    let targetValue = try await responder.response(
        to: .init(message: "deploy@target.example.test's password:")
    )
    #expect(jumpValue == Data("jump-password".utf8))
    #expect(targetValue == Data("target-password".utf8))
    #expect(coordinator.pendingRequest == nil)
}

@Test func connectionTesterUsesTheRuntimeTransportSelectionPolicy() {
    let openSSH = HostProfile(
        name: "OpenSSH",
        host: "example.test",
        username: "user",
        engine: .openSSH
    )
    #expect(SSHConnectionTester.selection(for: openSSH).engine == .openSSH)

    let alias = HostProfile(
        name: "Alias",
        host: "ignored",
        username: "ignored",
        engine: .citadel,
        openSSHSource: .configAlias("production")
    )
    #expect(SSHConnectionTester.selection(for: alias).engine == .openSSH)

    let citadel = HostProfile(
        name: "Citadel",
        host: "example.test",
        username: "user",
        authentication: .init(kind: .password),
        engine: .citadel
    )
    if #available(macOS 15.0, *) {
        #expect(SSHConnectionTester.selection(for: citadel).engine == .citadel)
    } else {
        #expect(SSHConnectionTester.selection(for: citadel).engine == .openSSH)
    }
}

@Test func privateKeyEditorMovesAndRemovesTheSharedPassphrase() throws {
    let local = PromptMemorySecretStore()
    let keychain = PromptMemorySecretStore()
    let resolver: CredentialStoreResolver = { storage in
        storage == .sunShell ? local : keychain
    }
    var key = SSHPrivateKeyReference(name: "Deploy", filePath: "/tmp/id_deploy")

    key = try PrivateKeyCredentialPersistence.applying(
        to: key,
        existing: nil,
        secret: "passphrase",
        rememberCredential: true,
        targetStorage: .sunShell,
        storeResolver: resolver
    )
    let id = try #require(key.secretID)
    #expect(id == "ssh-key.\(key.id.uuidString)")
    #expect(local.read(id: id) == Data("passphrase".utf8))

    key = try PrivateKeyCredentialPersistence.applying(
        to: key,
        existing: key,
        secret: "",
        rememberCredential: true,
        targetStorage: .keychain,
        storeResolver: resolver
    )
    #expect(local.read(id: id) == nil)
    #expect(keychain.read(id: id) == Data("passphrase".utf8))

    key = try PrivateKeyCredentialPersistence.applying(
        to: key,
        existing: key,
        secret: nil,
        rememberCredential: false,
        targetStorage: .keychain,
        storeResolver: resolver
    )
    #expect(key.secretID == nil)
    #expect(keychain.read(id: id) == nil)
}

@Test func connectionEditorKeepsBlankSavedCredentialAndCanRemoveIt() throws {
    let local = PromptMemorySecretStore()
    let keychain = PromptMemorySecretStore()
    let resolver: CredentialStoreResolver = { storage in
        storage == .sunShell ? local : keychain
    }
    var existing = HostProfile(
        name: "saved",
        host: "example.test",
        username: "user",
        authentication: .init(
            kind: .password,
            secretID: "host.saved",
            secretStorage: .sunShell
        )
    )
    local.write(Data("persistent-password".utf8), id: "host.saved")

    existing = try HostCredentialPersistence.applying(
        to: existing,
        existing: existing,
        secret: "",
        rememberCredential: true,
        targetStorage: .keychain,
        storeResolver: resolver
    )
    #expect(existing.authentication.secretID == "host.saved")
    #expect(existing.authentication.secretStorage == .keychain)
    #expect(local.read(id: "host.saved") == nil)
    #expect(keychain.read(id: "host.saved") == Data("persistent-password".utf8))

    let removed = try HostCredentialPersistence.applying(
        to: existing,
        existing: existing,
        secret: nil,
        rememberCredential: false,
        targetStorage: .keychain,
        storeResolver: resolver
    )
    #expect(removed.authentication.secretID == nil)
    #expect(local.read(id: "host.saved") == nil)
    #expect(keychain.read(id: "host.saved") == nil)
}

@MainActor
@Test func cancellingHostKeyPromptRejectsAndRemovesItsWaiter() async {
    let store = HostKeyStore(url: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString))
    let coordinator = HostKeyApprovalCoordinator(hostKeyStore: store)
    let request = HostKeyApprovalRequest(host: "example.com", port: 22, keyType: "ssh-ed25519",
                                         fingerprint: "SHA256:first")
    let task = Task { await coordinator.approve(request) }
    for _ in 0..<100 where coordinator.pendingRequest == nil { await Task.yield() }
    #expect(coordinator.pendingRequest?.id == request.id)

    task.cancel()
    #expect(await task.value == .reject)
    for _ in 0..<100 where coordinator.pendingRequest != nil { await Task.yield() }
    #expect(coordinator.pendingRequest == nil)
}

@MainActor
@Test func completedKeyReplacementCannotRejectTheNextPrompt() async {
    let store = BlockingHostKeyStore()
    let coordinator = HostKeyApprovalCoordinator(hostKeyStore: store)
    let first = HostKeyApprovalRequest(host: "first.example", port: 22, keyType: "ssh-ed25519",
                                       fingerprint: "SHA256:new", previousFingerprint: "SHA256:old")
    let second = HostKeyApprovalRequest(host: "second.example", port: 22, keyType: "ssh-ed25519",
                                        fingerprint: "SHA256:second")
    let firstTask = Task { await coordinator.approve(first) }
    for _ in 0..<100 where coordinator.pendingRequest?.id != first.id { await Task.yield() }
    coordinator.replaceChangedKey()
    for _ in 0..<100 where !(await store.trustStarted) { await Task.yield() }
    coordinator.reject()
    #expect(await firstTask.value == .reject)

    let secondTask = Task { await coordinator.approve(second) }
    for _ in 0..<100 where coordinator.pendingRequest?.id != second.id { await Task.yield() }
    await store.releaseTrust()
    for _ in 0..<10 { await Task.yield() }
    #expect(coordinator.pendingRequest?.id == second.id)

    coordinator.reject()
    #expect(await secondTask.value == .reject)
}

private actor BlockingHostKeyStore: HostKeyStoring {
    private var continuation: CheckedContinuation<Void, Never>?
    private(set) var trustStarted = false

    func check(host: String, port: Int, fingerprint: String) -> HostKeyDecision { .firstUse }
    func trust(host: String, port: Int, fingerprint: String) async {
        trustStarted = true
        await withCheckedContinuation { continuation = $0 }
    }
    func releaseTrust() {
        continuation?.resume()
        continuation = nil
    }
    func remove(host: String, port: Int) {}
    func trustedRecords() -> [TrustedHostKeyRecord] { [] }
}

private actor RecordingHostKeyApprovalHandler: HostKeyApprovalHandling {
    private(set) var lastRequest: HostKeyApprovalRequest?

    func approve(_ request: HostKeyApprovalRequest) -> HostKeyApproval {
        lastRequest = request
        return .trust
    }
}

private final class PromptMemorySecretStore: SecretStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Data] = [:]

    func write(_ data: Data, id: String) {
        lock.withLock { values[id] = data }
    }

    func read(id: String) -> Data? {
        lock.withLock { values[id] }
    }

    func delete(id: String) {
        lock.withLock { values[id] = nil }
    }
}

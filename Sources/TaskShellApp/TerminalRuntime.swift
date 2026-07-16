import AppKit
import Observation
@preconcurrency import SwiftTerm
import TaskShellCitadel
import TaskShellCore

enum TerminalAppearance {
    static let defaultFontName = "Menlo"

    static func font(name: String? = nil, size: CGFloat, thicken: Bool = false) -> NSFont {
        let requested = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !requested.isEmpty,
           let familyFont = NSFontManager.shared.font(withFamily: requested, traits: [],
                                                       weight: thicken ? 7 : 5, size: size) { return familyFont }
        if !requested.isEmpty, let font = NSFont(name: requested, size: size) { return font }
        return NSFont(name: defaultFontName, size: size)
            ?? NSFont.monospacedSystemFont(ofSize: size, weight: .regular)
    }

    @MainActor static func applyTypography(to view: TerminalView, defaults: UserDefaults = .standard) {
        let storedSize = defaults.double(forKey: "terminalFontSize")
        let size = storedSize > 0 ? storedSize : 13
        view.font = font(name: defaults.string(forKey: "terminalFontName"), size: size)
        // Grayscale antialiasing stays sharp on Retina and avoids the heavy blurred
        // edges produced by CoreText font smoothing on a dark terminal background.
        view.fontSmoothing = false
    }

    @MainActor static func apply(_ profile: TerminalAppearanceProfile, fontDelta: Double, to view: TerminalView) {
        let dark = NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let theme = dark ? profile.darkTheme : profile.lightTheme
        view.font = font(name: profile.fontFamily, size: profile.fontSize + fontDelta, thicken: profile.fontThicken)
        view.fontSmoothing = false
        if let color = NSColor(terminalHex: theme.foreground) { view.nativeForegroundColor = color }
        let opacity = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency ? 1 : profile.backgroundOpacity
        if let color = NSColor(terminalHex: theme.background, alpha: opacity) { view.nativeBackgroundColor = color }
        if let color = NSColor(terminalHex: theme.cursor ?? theme.foreground) { view.caretColor = color }
        if let color = NSColor(terminalHex: theme.selectionBackground ?? "#5f5f87") { view.selectedTextBackgroundColor = color }
        let colors: [SwiftTerm.Color] = theme.palette.prefix(16).compactMap { value -> SwiftTerm.Color? in
            guard let rgb = rgb(value) else { return nil }
            return SwiftTerm.Color(red: UInt16(rgb.0) * 257, green: UInt16(rgb.1) * 257, blue: UInt16(rgb.2) * 257)
        }
        if colors.count == 16 { view.installColors(colors) }
        view.optionAsMetaKey = profile.optionAsAlt
        view.changeScrollback(profile.scrollbackLines)
        view.getTerminal().setCursorStyle(cursorStyle(profile))
        if let surface = view as? any FocusableTerminalSurface {
            surface.copyOnSelect = profile.copyOnSelect
            surface.hideMouseWhileTyping = profile.mouseHideWhileTyping
            surface.trimTrailingSpaces = profile.trimTrailingSpaces
        }
    }

    private static func rgb(_ value: String) -> (UInt8, UInt8, UInt8)? {
        let hex = value.trimmingCharacters(in: CharacterSet(charactersIn: "#"))
        guard hex.count == 6, let raw = Int(hex, radix: 16) else { return nil }
        return (UInt8((raw >> 16) & 255), UInt8((raw >> 8) & 255), UInt8(raw & 255))
    }
    private static func cursorStyle(_ profile: TerminalAppearanceProfile) -> CursorStyle {
        switch profile.cursorStyle.lowercased() {
        case "bar": profile.cursorBlink ? .blinkBar : .steadyBar
        case "underline": profile.cursorBlink ? .blinkUnderline : .steadyUnderline
        default: profile.cursorBlink ? .blinkBlock : .steadyBlock
        }
    }
}

enum MetalRuntimeSupport {
    static let isAvailable: Bool = {
        guard let root = Bundle.main.resourceURL,
              let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil) else { return false }
        return enumerator.compactMap { $0 as? URL }.contains { $0.pathExtension == "metallib" || $0.lastPathComponent == "Shaders.metal" }
    }()
}

enum TerminalRuntimeState: Equatable {
    case idle
    case awaitingCredential
    case awaitingHostTrust
    case connecting(stage: String)
    case reconnecting(attempt: Int, nextRetry: Date)
    case running
    case stalled(String)
    case exited(Int32?)
    case blocked(String)
    case failed(String)
}

@MainActor @Observable
final class TerminalRuntime {
    let sessionID: UUID
    let terminalView: TerminalView
    let transportSelection: TransportSelection?
    let hostID: UUID?
    var state: TerminalRuntimeState = .idle {
        didSet { if oldValue != state { onStateChanged?(sessionID, state) } }
    }
    var title: String
    var currentDirectory: String?
    var askPassBroker: AskPassBroker?
    var transport: (any SSHTransport)?
    var channel: (any PTYChannel)?
    var connectionTask: Task<Void, Never>?
    var retryTask: Task<Void, Never>?
    var stopping = false
    var reconnectCancelled = false
    var session: TerminalSession?
    var host: HostProfile?
    var jumpHosts: [HostProfile] = []
    var diagnosticTail = Data()
    var reconnectAttempt = 0
    var lastConnectedAt: Date?
    var lastDisconnectReason: String?
    var onActivate: ((UUID) -> Void)?
    var onTitle: ((UUID, String) -> Void)?
    var onDirectory: ((UUID, String?) -> Void)?
    var onStateChanged: ((UUID, TerminalRuntimeState) -> Void)?

    init(sessionID: UUID, title: String, managed: Bool, selection: TransportSelection?, hostID: UUID?) {
        self.sessionID = sessionID; self.title = title; transportSelection = selection; self.hostID = hostID
        if managed {
            let view = FocusableManagedTerminalView(frame: .zero); view.sessionID = sessionID; terminalView = view
        } else {
            let view = FocusableLocalProcessTerminalView(frame: .zero); view.sessionID = sessionID; terminalView = view
        }
    }
}

struct TerminalConnectionInfo: Equatable {
    var lastConnectedAt: Date?
    var lastDisconnectReason: String?
    var reconnectAttempt: Int
    var route: String
}

@MainActor private protocol FocusableTerminalSurface: AnyObject {
    var sessionID: UUID? { get set }
    var activationHandler: ((UUID) -> Void)? { get set }
    var prefersMetal: Bool { get set }
    var copyOnSelect: Bool { get set }
    var hideMouseWhileTyping: Bool { get set }
    var trimTrailingSpaces: Bool { get set }
}

final class FocusableLocalProcessTerminalView: LocalProcessTerminalView, FocusableTerminalSurface {
    var sessionID: UUID?
    var activationHandler: ((UUID) -> Void)?
    var prefersMetal = true
    var copyOnSelect = false
    var hideMouseWhileTyping = false
    var trimTrailingSpaces = false
    var outputHandler: ((Data) -> Void)?
    private var configuredRenderer = false

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil, !configuredRenderer else { return }
        configuredRenderer = true
        do { try setUseMetal(prefersMetal) } catch { try? setUseMetal(false) }
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        if let sessionID { activationHandler?(sessionID) }
        super.mouseDown(with: event)
    }
    override func mouseUp(with event: NSEvent) { super.mouseUp(with: event); if copyOnSelect { copy(self) } }
    override func copy(_ sender: Any) { super.copy(sender); if trimTrailingSpaces { trimClipboardLines() } }

    override func insertText(_ string: Any, replacementRange: NSRange) {
        if hideMouseWhileTyping { NSCursor.setHiddenUntilMouseMoves(true) }
        insertTextPreservingNewlines(string, replacementRange: replacementRange) { value, range in
            super.insertText(value, replacementRange: range)
        }
    }

    override func dataReceived(slice: ArraySlice<UInt8>) {
        outputHandler?(Data(slice))
        super.dataReceived(slice: slice)
    }
}

final class FocusableManagedTerminalView: TerminalView, FocusableTerminalSurface, @preconcurrency TerminalViewDelegate {
    var sessionID: UUID?
    var activationHandler: ((UUID) -> Void)?
    var prefersMetal = true
    var copyOnSelect = false
    var hideMouseWhileTyping = false
    var trimTrailingSpaces = false
    var sendHandler: ((Data) -> Void)?
    var resizeHandler: ((Int, Int, Int, Int) -> Void)?
    var titleHandler: ((String) -> Void)?
    var directoryHandler: ((String?) -> Void)?
    private var configuredRenderer = false

    override init(frame: CGRect) { super.init(frame: frame); terminalDelegate = self }
    required init?(coder: NSCoder) { super.init(coder: coder); terminalDelegate = self }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil, !configuredRenderer else { return }
        configuredRenderer = true
        do { try setUseMetal(prefersMetal) } catch { try? setUseMetal(false) }
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        if let sessionID { activationHandler?(sessionID) }
        super.mouseDown(with: event)
    }
    override func mouseUp(with event: NSEvent) { super.mouseUp(with: event); if copyOnSelect { copy(self) } }
    override func copy(_ sender: Any) { super.copy(sender); if trimTrailingSpaces { trimClipboardLines() } }

    override func insertText(_ string: Any, replacementRange: NSRange) {
        if hideMouseWhileTyping { NSCursor.setHiddenUntilMouseMoves(true) }
        insertTextPreservingNewlines(string, replacementRange: replacementRange) { value, range in
            super.insertText(value, replacementRange: range)
        }
    }

    func send(source: TerminalView, data: ArraySlice<UInt8>) { sendHandler?(Data(data)) }
    func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
        resizeHandler?(newCols, newRows, Int(bounds.width), Int(bounds.height))
    }
    func setTerminalTitle(source: TerminalView, title: String) { titleHandler?(title) }
    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) { directoryHandler?(directory) }
    func scrolled(source: TerminalView, position: Double) {}
    func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
    func sendProgrammatic(_ data: Data) { sendHandler?(data) }
}

private extension TerminalView {
    func trimClipboardLines() {
        let pasteboard = NSPasteboard.general
        guard let value = pasteboard.string(forType: .string) else { return }
        let trimmed = value.split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.replacingOccurrences(of: #"[ \t]+$"#, with: "", options: .regularExpression) }
            .joined(separator: "\n")
        pasteboard.clearContents(); pasteboard.setString(trimmed, forType: .string)
    }
    func insertTextPreservingNewlines(_ string: Any, replacementRange: NSRange,
                                      insert: (Any, NSRange) -> Void) {
        guard let text = string as? NSString,
              text.rangeOfCharacter(from: .newlines).location != NSNotFound else {
            insert(string, replacementRange); return
        }
        var buffer = ""
        for scalar in (text as String).unicodeScalars {
            if CharacterSet.newlines.contains(scalar) {
                if !buffer.isEmpty { insert(buffer as NSString, replacementRange); buffer = "" }
                doCommand(by: #selector(insertNewline(_:)))
            } else { buffer.unicodeScalars.append(scalar) }
        }
        if !buffer.isEmpty { insert(buffer as NSString, replacementRange) }
    }
}

@MainActor @Observable
final class TerminalRuntimeRegistry {
    private(set) var runtimes: [UUID: TerminalRuntime] = [:]
    private var cleanStartupSessions: Set<UUID>
    private var credentialProvider: (any SSHCredentialProviding)?
    private var hostKeyStore: (any HostKeyStoring)?
    private var approvalHandler: (any HostKeyApprovalHandling)?
    private var reconnectPolicy = ReconnectPolicy()
    private var appearanceProfile = TerminalAppearanceProfile.default
    private var fontSizeDelta = 0.0
    var onStateChanged: ((UUID, TerminalRuntimeState) -> Void)?
    var onOutput: ((UUID, Data) -> Void)?
    var onResize: ((UUID, Int, Int) -> Void)?
    var onWillStop: ((UUID) -> Void)?
    var onTitleChanged: ((UUID, String) -> Void)?
    var onDirectoryChanged: ((UUID, String?) -> Void)?

    init() {
        let saved = UserDefaults.standard.stringArray(forKey: "cleanStartupSessionIDs") ?? []
        cleanStartupSessions = Set(saved.compactMap(UUID.init(uuidString:)))
    }

    func applyAppearance(_ profile: TerminalAppearanceProfile) {
        appearanceProfile = profile
        for runtime in runtimes.values { TerminalAppearance.apply(profile, fontDelta: fontSizeDelta, to: runtime.terminalView) }
    }
    func changeFontSize(by delta: Double) {
        fontSizeDelta = min(10, max(-6, fontSizeDelta + delta)); applyAppearance(appearanceProfile)
    }
    func resetFontSize() { fontSizeDelta = 0; applyAppearance(appearanceProfile) }

    func configureManagedSSH(credentialProvider: any SSHCredentialProviding,
                             hostKeyStore: any HostKeyStoring,
                             approvalHandler: any HostKeyApprovalHandling,
                             reconnectPolicy: ReconnectPolicy = .init()) {
        self.credentialProvider = credentialProvider; self.hostKeyStore = hostKeyStore
        self.approvalHandler = approvalHandler; self.reconnectPolicy = reconnectPolicy
    }

    func runtime(for session: TerminalSession, host: HostProfile?, jumpHosts: [HostProfile] = []) -> TerminalRuntime {
        if let existing = runtimes[session.id] { return existing }
        let selection = host.map { TransportSelectionPolicy.select(profile: $0, isCitadelAvailable: Self.citadelAvailable) }
        let managed = selection?.engine == .citadel
        let runtime = TerminalRuntime(sessionID: session.id, title: session.title, managed: managed,
                                      selection: selection, hostID: host?.id)
        runtime.session = session; runtime.host = host; runtime.jumpHosts = jumpHosts
        runtime.onStateChanged = { [weak self] id, state in self?.onStateChanged?(id, state) }
        runtime.onTitle = { [weak self] id, title in self?.onTitleChanged?(id, title) }
        runtime.onDirectory = { [weak self] id, path in self?.onDirectoryChanged?(id, path) }
        configure(runtime.terminalView, runtime: runtime)
        runtimes[session.id] = runtime
        if managed { startManaged(runtime: runtime, session: session, host: host, jumpHosts: jumpHosts) }
        else { startProcess(runtime: runtime, session: session, host: host, jumpHosts: jumpHosts) }
        return runtime
    }

    func state(for sessionID: UUID) -> TerminalRuntimeState { runtimes[sessionID]?.state ?? .idle }
    func currentDirectory(for sessionID: UUID) -> String? { runtimes[sessionID]?.currentDirectory }
    func selection(for sessionID: UUID) -> TransportSelection? { runtimes[sessionID]?.transportSelection }
    func selectedText(for sessionID: UUID) -> String? { runtimes[sessionID]?.terminalView.getSelection() }
    func connectionInfo(for sessionID: UUID) -> TerminalConnectionInfo? {
        guard let runtime = runtimes[sessionID] else { return nil }
        return .init(lastConnectedAt: runtime.lastConnectedAt,
                     lastDisconnectReason: runtime.lastDisconnectReason,
                     reconnectAttempt: runtime.reconnectAttempt,
                     route: routeDescription(host: runtime.host, jumpHosts: runtime.jumpHosts))
    }
    func terminalDimensions(for sessionID: UUID) -> (columns: Int, rows: Int) {
        guard let terminal = runtimes[sessionID]?.terminalView.getTerminal() else { return (80, 24) }
        return (max(terminal.cols, 2), max(terminal.rows, 2))
    }
    func setManagedState(forHostID hostID: UUID, _ state: TerminalRuntimeState) {
        for runtime in runtimes.values where runtime.hostID == hostID && runtime.transportSelection?.engine == .citadel {
            runtime.state = state
        }
    }

    func focus(_ sessionID: UUID) {
        guard let view = runtimes[sessionID]?.terminalView else { return }
        view.window?.makeFirstResponder(view)
    }

    func retryNow(_ sessionID: UUID) {
        guard let runtime = runtimes[sessionID], case .reconnecting = runtime.state else { return }
        runtime.reconnectCancelled = false
        if runtime.transportSelection?.engine == .citadel {
            runtime.retryTask?.cancel()
        } else {
            runtime.retryTask?.cancel(); runtime.retryTask = nil
            guard let session = runtime.session else { return }
            startProcess(runtime: runtime, session: session, host: runtime.host, jumpHosts: runtime.jumpHosts)
        }
    }

    func cancelReconnect(_ sessionID: UUID) {
        guard let runtime = runtimes[sessionID], case .reconnecting = runtime.state else { return }
        runtime.reconnectCancelled = true; runtime.retryTask?.cancel(); runtime.retryTask = nil
        if runtime.transportSelection?.engine == .citadel { runtime.connectionTask?.cancel() }
        runtime.lastDisconnectReason = String(localized: "Automatic reconnect cancelled.")
        runtime.state = .failed(String(localized: "Automatic reconnect cancelled."))
    }

    func restart(session: TerminalSession, host: HostProfile?, jumpHosts: [HostProfile] = []) {
        stop(session.id); cleanStartupSessions.remove(session.id); persistCleanStartupSessions()
        _ = runtime(for: session, host: host, jumpHosts: jumpHosts)
    }

    func restartWithoutStartupFiles(session: TerminalSession, host: HostProfile?, jumpHosts: [HostProfile] = []) {
        stop(session.id); cleanStartupSessions.insert(session.id); persistCleanStartupSessions()
        _ = runtime(for: session, host: host, jumpHosts: jumpHosts)
    }

    func stop(_ sessionID: UUID) {
        guard let runtime = runtimes.removeValue(forKey: sessionID) else { return }
        onWillStop?(sessionID)
        runtime.stopping = true; runtime.connectionTask?.cancel(); runtime.retryTask?.cancel(); runtime.askPassBroker?.cancel()
        if let local = runtime.terminalView as? FocusableLocalProcessTerminalView { local.terminate() }
        let channel = runtime.channel, transport = runtime.transport
        Task { await channel?.close(); await transport?.disconnect() }
        runtime.terminalView.removeFromSuperview(); runtimeDelegateStorage.removeValue(forKey: sessionID)
    }

    func forget(_ sessionID: UUID) {
        stop(sessionID); cleanStartupSessions.remove(sessionID); persistCleanStartupSessions()
    }
    func stopAll(except sessionIDs: Set<UUID> = []) { for id in Set(runtimes.keys).subtracting(sessionIDs) { stop(id) } }

    @discardableResult func send(_ text: String, to sessionID: UUID) -> Bool {
        guard let runtime = runtimes[sessionID], runtime.state == .running else { return false }
        send(Data(text.utf8), runtime: runtime); return true
    }

    private static var citadelAvailable: Bool { if #available(macOS 15.0, *) { true } else { false } }
    private func persistCleanStartupSessions() {
        UserDefaults.standard.set(cleanStartupSessions.map(\.uuidString).sorted(), forKey: "cleanStartupSessionIDs")
    }

    private func configure(_ view: TerminalView, runtime: TerminalRuntime) {
        view.nativeForegroundColor = NSColor(calibratedWhite: 0.82, alpha: 1)
        view.nativeBackgroundColor = NSColor(calibratedRed: 0.025, green: 0.029, blue: 0.036, alpha: 1)
        view.caretColor = .systemCyan
        let defaults = UserDefaults.standard
        TerminalAppearance.apply(appearanceProfile, fontDelta: fontSizeDelta, to: view)
        view.getTerminal().setCursorStyle(.steadyBlock); view.linkReporting = .implicit
        let requestedMetal = defaults.object(forKey: "useMetal") == nil ? true : defaults.bool(forKey: "useMetal")
        if let surface = view as? any FocusableTerminalSurface {
            surface.activationHandler = { [weak runtime] id in runtime?.onActivate?(id) }
            surface.prefersMetal = requestedMetal && MetalRuntimeSupport.isAvailable
        }
        if let local = view as? FocusableLocalProcessTerminalView {
            local.outputHandler = { [weak self, weak runtime] data in
                guard let self, let runtime else { return }
                if runtime.hostID != nil { self.appendDiagnostic(data, runtime: runtime) }
                self.onOutput?(runtime.sessionID, data)
            }
            let delegate = RuntimeDelegate(runtime: runtime, resizeHandler: { [weak self] columns, rows in
                self?.onResize?(runtime.sessionID, columns, rows)
            }, terminationHandler: { [weak self, weak runtime] exitCode in
                guard let self, let runtime else { return }
                DispatchQueue.main.async { self.handleProcessTermination(runtime: runtime, exitCode: exitCode) }
            })
            runtimeDelegateStorage[runtime.sessionID] = delegate
            local.processDelegate = delegate
        } else if let managed = view as? FocusableManagedTerminalView {
            managed.titleHandler = { [weak runtime] title in
                guard let runtime else { return }; runtime.title = title; runtime.onTitle?(runtime.sessionID, title)
            }
            managed.directoryHandler = { [weak runtime] path in
                guard let runtime else { return }
                runtime.currentDirectory = path; runtime.onDirectory?(runtime.sessionID, path)
            }
        }
    }

    private var runtimeDelegateStorage: [UUID: RuntimeDelegate] = [:]

    private func startManaged(runtime: TerminalRuntime, session: TerminalSession,
                              host: HostProfile?, jumpHosts: [HostProfile]) {
        guard let host, let credentialProvider, let hostKeyStore, let approvalHandler,
              let view = runtime.terminalView as? FocusableManagedTerminalView else {
            runtime.state = .failed(String(localized: "Citadel is not configured for this connection.")); return
        }
        runtime.connectionTask = Task { [weak self, weak runtime] in
            guard let self, let runtime else { return }
            var attempt = 0
            while !Task.isCancelled, !runtime.stopping {
                let transport = CitadelTransport(credentialProvider: credentialProvider,
                                                 hostKeyStore: hostKeyStore, approvalHandler: approvalHandler)
                runtime.transport = transport
                do {
                    runtime.state = .connecting(stage: jumpHosts.isEmpty ? String(localized: "target") : String(localized: "jump chain"))
                    try await transport.connect(configuration: .init(profile: host, jumpHosts: jumpHosts))
                    let terminal = view.getTerminal()
                    let size = TerminalSize(columns: max(terminal.cols, 2), rows: max(terminal.rows, 2),
                                            pixelWidth: Int(view.bounds.width), pixelHeight: Int(view.bounds.height))
                    let channel = try await transport.openPTY(size: size, environment: managedEnvironment())
                    runtime.channel = channel
                    view.sendHandler = { data in Task { try? await channel.send(data) } }
                    view.resizeHandler = { columns, rows, width, height in
                        self.onResize?(runtime.sessionID, columns, rows)
                        Task { try? await channel.resize(.init(columns: columns, rows: rows, pixelWidth: width, pixelHeight: height)) }
                    }
                    runtime.state = .running; attempt = 0; runtime.reconnectAttempt = 0
                    runtime.lastConnectedAt = .now; runtime.lastDisconnectReason = nil
                    if let directory = session.directoryIntent {
                        let command = ShellQuoting.directoryRestoreCommand(directory)
                            + " || printf '%s\\n' 'SunShell could not restore the saved directory.' >&2\n"
                        try await channel.send(Data(command.utf8))
                    }
                    for try await data in channel.output {
                        guard !Task.isCancelled else { break }
                        self.onOutput?(runtime.sessionID, data)
                        view.feed(byteArray: Array(data)[...])
                    }
                    await channel.close(); await transport.disconnect()
                    guard !runtime.stopping else { return }
                    throw TaskShellError.processFailed("The SSH transport closed unexpectedly.")
                } catch is CancellationError {
                    await transport.disconnect()
                    if !Task.isCancelled, !runtime.stopping {
                        runtime.state = .failed(String(localized: "Connection cancelled."))
                    }
                    return
                } catch let error as TaskShellError {
                    await transport.disconnect()
                    if case .hostKeyChanged = error { runtime.state = .blocked(error.localizedDescription); return }
                    if case .authenticationFailed = error { runtime.state = .failed(error.localizedDescription); return }
                    let kind = failureKind(for: error)
                    guard autoReconnectEnabled,
                          case .retry(let seconds) = reconnectPolicy.decision(for: kind, attempt: attempt) else {
                        runtime.lastDisconnectReason = error.localizedDescription
                        runtime.state = .failed(error.localizedDescription); return
                    }
                    attempt += 1; runtime.reconnectAttempt = attempt
                    runtime.lastDisconnectReason = error.localizedDescription
                    runtime.state = .reconnecting(attempt: attempt, nextRetry: .now.addingTimeInterval(seconds))
                    await waitForRetry(runtime: runtime, seconds: seconds)
                    if runtime.reconnectCancelled { return }
                } catch {
                    await transport.disconnect()
                    guard autoReconnectEnabled,
                          case .retry(let seconds) = reconnectPolicy.decision(for: .transport, attempt: attempt) else {
                        runtime.lastDisconnectReason = error.localizedDescription
                        runtime.state = .failed(error.localizedDescription); return
                    }
                    attempt += 1; runtime.reconnectAttempt = attempt
                    runtime.lastDisconnectReason = error.localizedDescription
                    runtime.state = .reconnecting(attempt: attempt, nextRetry: .now.addingTimeInterval(seconds))
                    await waitForRetry(runtime: runtime, seconds: seconds)
                    if runtime.reconnectCancelled { return }
                }
            }
        }
    }

    private func startProcess(runtime: TerminalRuntime, session: TerminalSession,
                              host: HostProfile?, jumpHosts: [HostProfile]) {
        guard let view = runtime.terminalView as? FocusableLocalProcessTerminalView else { return }
        let launch: (String, [String], String?, String?, [String]?)
        let isSSH: Bool
        switch session.kind {
        case .ssh:
            isSSH = true
            guard let host else {
                runtime.state = .failed(String(localized: "The connection referenced by this SSH session no longer exists.")); return
            }
            var invocation: OpenSSHInvocation
            do { invocation = try OpenSSHInvocation.make(profile: host, jumpHosts: jumpHosts,
                                                          directoryIntent: session.directoryIntent) }
            catch { runtime.state = .failed(error.localizedDescription); return }
            runtime.askPassBroker?.cancel(); runtime.askPassBroker = nil
            if let secretID = host.authentication.secretID {
                do {
                    let broker = AskPassBroker(
                        secretID: secretID,
                        secretStore: credentialStore(for: host.authentication.secretStorage)
                    )
                    let askPass = try broker.start()
                    invocation.environment.merge(askPass.variables(helperPath: askPassHelperPath())) { _, new in new }
                    runtime.askPassBroker = broker
                } catch { runtime.state = .failed(error.localizedDescription); return }
            }
            launch = (invocation.executable, invocation.arguments, "ssh", nil, mergedEnvironment(invocation.environment))
        case .local:
            isSSH = false
            let shell = UserDefaults.standard.string(forKey: "defaultShell").flatMap { $0.isEmpty ? nil : $0 }
                ?? ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"
            let workingDirectory = session.directoryIntent ?? FileManager.default.homeDirectoryForCurrentUser.path
            let shellName = URL(fileURLWithPath: shell).lastPathComponent
            let cleanStartup = cleanStartupSessions.contains(session.id)
            let arguments: [String]
            if cleanStartup && shellName == "zsh" { arguments = ["-f", "-l"] }
            else if cleanStartup && shellName == "bash" { arguments = ["--noprofile", "--norc", "-l"] }
            else { arguments = ["-l"] }
            launch = (shell, arguments, "-" + shellName, workingDirectory, localTerminalEnvironment())
        }
        runtime.diagnosticTail.removeAll(keepingCapacity: true)
        runtime.reconnectCancelled = false
        runtime.state = .running
        view.startProcess(executable: launch.0, args: launch.1, environment: launch.4,
                          execName: launch.2, currentDirectory: launch.3)
        if isSSH {
            runtime.lastConnectedAt = .now
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak runtime] in
                guard let runtime, runtime.state == .running, !runtime.stopping else { return }
                runtime.reconnectAttempt = 0; runtime.lastDisconnectReason = nil
            }
        }
        if !isSSH, !cleanStartupSessions.contains(session.id) { scheduleStartupHealthCheck(runtime: runtime) }
    }

    private func handleProcessTermination(runtime: TerminalRuntime, exitCode: Int32?) {
        runtime.askPassBroker?.cancel(); runtime.askPassBroker = nil
        guard !runtime.stopping else { return }
        guard runtime.hostID != nil, let session = runtime.session else {
            if case .stalled = runtime.state { return }
            runtime.state = .exited(exitCode); return
        }
        if exitCode == 0 { runtime.state = .exited(exitCode); return }
        let output = String(decoding: runtime.diagnosticTail, as: UTF8.self)
        let kind = SSHFailureClassifier.classify(output: output, exitStatus: exitCode)
        let reason = diagnosticReason(kind: kind, output: output, exitCode: exitCode)
        runtime.lastDisconnectReason = reason
        let attempt = runtime.reconnectAttempt
        guard autoReconnectEnabled,
              case .retry(let seconds) = reconnectPolicy.decision(for: kind, attempt: attempt) else {
            runtime.state = .failed(reason); return
        }
        runtime.reconnectAttempt += 1
        runtime.state = .reconnecting(attempt: runtime.reconnectAttempt,
                                      nextRetry: .now.addingTimeInterval(seconds))
        runtime.retryTask?.cancel()
        runtime.retryTask = Task { @MainActor [weak self, weak runtime] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled, let self, let runtime, !runtime.stopping,
                  !runtime.reconnectCancelled else { return }
            runtime.retryTask = nil
            self.startProcess(runtime: runtime, session: session, host: runtime.host,
                              jumpHosts: runtime.jumpHosts)
        }
    }

    private func send(_ data: Data, runtime: TerminalRuntime) {
        if let local = runtime.terminalView as? FocusableLocalProcessTerminalView {
            local.send(source: local, data: Array(data)[...])
        } else if let managed = runtime.terminalView as? FocusableManagedTerminalView {
            managed.sendProgrammatic(data)
        }
    }

    private var autoReconnectEnabled: Bool {
        let defaults = UserDefaults.standard
        return defaults.object(forKey: "autoReconnectSSH") == nil || defaults.bool(forKey: "autoReconnectSSH")
    }

    private func waitForRetry(runtime: TerminalRuntime, seconds: TimeInterval) async {
        let delay = Task { do { try await Task.sleep(for: .seconds(seconds)) } catch {} }
        runtime.retryTask = delay
        await delay.value
        runtime.retryTask = nil
    }

    private func appendDiagnostic(_ data: Data, runtime: TerminalRuntime) {
        runtime.diagnosticTail.append(data)
        let limit = 16 * 1_024
        if runtime.diagnosticTail.count > limit {
            runtime.diagnosticTail.removeFirst(runtime.diagnosticTail.count - limit)
        }
    }

    private func failureKind(for error: TaskShellError) -> ConnectionFailureKind {
        switch error {
        case .authenticationFailed, .missingSecret: .authentication
        case .hostKeyChanged: .hostKey
        case .invalidPort, .unsupported: .configuration
        case .processFailed(let message): SSHFailureClassifier.classify(output: message)
        }
    }

    private func diagnosticReason(kind: ConnectionFailureKind, output: String, exitCode: Int32?) -> String {
        switch kind {
        case .dns: String(localized: "The host name could not be resolved.")
        case .timeout: String(localized: "The SSH connection timed out.")
        case .refused: String(localized: "The SSH connection was refused.")
        case .authentication: String(localized: "SSH authentication failed.")
        case .hostKey: String(localized: "SSH host key verification failed.")
        case .proxy: String(localized: "The configured proxy could not establish the connection.")
        case .configuration: String(localized: "The SSH configuration is invalid.")
        case .cancelled: String(localized: "Connection cancelled.")
        case .transport: String(localized: "The SSH transport disconnected unexpectedly.")
        case .unknown:
            if let exitCode { String(localized: "SSH exited with status \(exitCode).") }
            else { String(localized: "SSH exited unexpectedly.") }
        }
    }

    private func routeDescription(host: HostProfile?, jumpHosts: [HostProfile]) -> String {
        guard let host else { return String(localized: "Local") }
        if case .configAlias(let alias) = host.openSSHSource {
            return String(localized: "SSH config: \(alias)")
        }
        if host.proxy.isEnabled {
            return "\(host.proxy.kind.rawValue.uppercased()) · \(host.proxy.host):\(host.proxy.port)"
        }
        if !jumpHosts.isEmpty { return String(localized: "Jump chain (\(jumpHosts.count))") }
        return String(localized: "Direct")
    }

    private func scheduleStartupHealthCheck(runtime: TerminalRuntime) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak runtime] in
            guard let runtime, runtime.state == .running else { return }
            let visible = String(data: runtime.terminalView.getTerminal().getBufferAsData(), encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if visible.isEmpty { runtime.state = .stalled(String(localized: "Shell startup appears blocked by a startup file or protected path.")) }
        }
    }

    private func mergedEnvironment(_ overrides: [String: String]) -> [String]? {
        var result = ProcessInfo.processInfo.environment
        result.merge(managedEnvironment()) { _, new in new }
        result.merge(overrides) { _, new in new }
        if result["LANG"] == nil { result["LANG"] = "en_US.UTF-8" }
        return result.map { "\($0.key)=\($0.value)" }
    }

    private func managedEnvironment() -> [String: String] {
        ["TERM": "xterm-256color", "COLORTERM": "truecolor", "TERM_PROGRAM": "SunShell", "TERM_PROGRAM_VERSION": "1.0.2"]
    }

    private func localTerminalEnvironment() -> [String] {
        let inherited = ProcessInfo.processInfo.environment
        var environment: [String: String] = [:]
        for key in ["HOME", "USER", "LOGNAME", "SHELL", "TMPDIR", "SSH_AUTH_SOCK", "DISPLAY",
                    "LANG", "LC_ALL", "LC_CTYPE", "LC_COLLATE", "LC_MESSAGES", "LC_MONETARY",
                    "LC_NUMERIC", "LC_TIME"] {
            if let value = inherited[key], !value.isEmpty { environment[key] = value }
        }
        environment["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        environment.merge(managedEnvironment()) { _, new in new }
        if environment["LANG"] == nil { environment["LANG"] = "en_US.UTF-8" }
        return environment.map { "\($0.key)=\($0.value)" }
    }

    private func askPassHelperPath() -> String {
        let bundled = Bundle.main.bundleURL.appending(path: "Contents/Helpers/SunShellAskPass").path
        if FileManager.default.isExecutableFile(atPath: bundled) { return bundled }
        return Bundle.main.executableURL?.deletingLastPathComponent().appending(path: "SunShellAskPass").path ?? bundled
    }
}

@MainActor
private final class RuntimeDelegate: NSObject, @preconcurrency LocalProcessTerminalViewDelegate {
    weak var runtime: TerminalRuntime?
    let resizeHandler: (Int, Int) -> Void
    let terminationHandler: (Int32?) -> Void
    init(runtime: TerminalRuntime, resizeHandler: @escaping (Int, Int) -> Void,
         terminationHandler: @escaping (Int32?) -> Void) {
        self.runtime = runtime; self.resizeHandler = resizeHandler; self.terminationHandler = terminationHandler
    }
    func sizeChanged(source: LocalProcessTerminalView, newCols: Int, newRows: Int) {
        resizeHandler(newCols, newRows)
    }
    func setTerminalTitle(source: LocalProcessTerminalView, title: String) {
        guard let runtime else { return }; runtime.title = title; runtime.onTitle?(runtime.sessionID, title)
    }
    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {
        guard let runtime else { return }
        runtime.currentDirectory = directory; runtime.onDirectory?(runtime.sessionID, directory)
    }
    func processTerminated(source: TerminalView, exitCode: Int32?) {
        terminationHandler(exitCode)
    }
}

final class RuntimeContainerView: NSView {
    weak var terminalView: NSView?
    private(set) var sessionID: UUID?
    override func layout() { super.layout(); if let terminalView, terminalView.frame != bounds { terminalView.frame = bounds } }

    func attach(_ view: NSView, sessionID: UUID? = nil) {
        if terminalView !== view || self.sessionID != sessionID {
            detach()
            self.sessionID = sessionID
            terminalView = view
        }
        if view.superview !== self {
            view.removeFromSuperview()
            addSubview(view)
        }
        if view.frame != bounds { view.frame = bounds }
    }

    func detach() {
        if let terminalView, terminalView.superview === self { terminalView.removeFromSuperview() }
        terminalView = nil
        sessionID = nil
    }
}

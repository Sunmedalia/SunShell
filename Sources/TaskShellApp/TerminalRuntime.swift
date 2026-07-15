import AppKit
import Observation
@preconcurrency import SwiftTerm
import TaskShellCore

enum MetalRuntimeSupport {
    static let isAvailable: Bool = {
        guard let root = Bundle.main.resourceURL,
              let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil) else { return false }
        return enumerator.compactMap { $0 as? URL }.contains { $0.pathExtension == "metallib" }
    }()
}

enum TerminalRuntimeState: Equatable {
    case idle
    case running
    case stalled(String)
    case exited(Int32?)
    case failed(String)
}

@MainActor @Observable
final class TerminalRuntime {
    let sessionID: UUID
    let terminalView: FocusableLocalProcessTerminalView
    var state: TerminalRuntimeState = .idle {
        didSet { if oldValue != state { onStateChanged?(sessionID, state) } }
    }
    var title: String
    var currentDirectory: String?
    var askPassBroker: AskPassBroker?
    var onActivate: ((UUID) -> Void)?
    var onTitle: ((UUID, String) -> Void)?
    var onStateChanged: ((UUID, TerminalRuntimeState) -> Void)?

    init(sessionID: UUID, title: String) {
        self.sessionID = sessionID
        self.title = title
        terminalView = FocusableLocalProcessTerminalView(frame: .zero)
        terminalView.sessionID = sessionID
    }
}

final class FocusableLocalProcessTerminalView: LocalProcessTerminalView {
    var sessionID: UUID?
    var activationHandler: ((UUID) -> Void)?
    var prefersMetal = true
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

    override func insertText(_ string: Any, replacementRange: NSRange) {
        guard let text = string as? NSString,
              text.rangeOfCharacter(from: .newlines).location != NSNotFound else {
            super.insertText(string, replacementRange: replacementRange)
            return
        }
        var buffer = ""
        for scalar in (text as String).unicodeScalars {
            if CharacterSet.newlines.contains(scalar) {
                if !buffer.isEmpty { super.insertText(buffer as NSString, replacementRange: replacementRange); buffer = "" }
                doCommand(by: #selector(insertNewline(_:)))
            } else { buffer.unicodeScalars.append(scalar) }
        }
        if !buffer.isEmpty { super.insertText(buffer as NSString, replacementRange: replacementRange) }
    }
}

@MainActor @Observable
final class TerminalRuntimeRegistry {
    private(set) var runtimes: [UUID: TerminalRuntime] = [:]
    private var cleanStartupSessions: Set<UUID>
    var onStateChanged: ((UUID, TerminalRuntimeState) -> Void)?

    init() {
        let saved = UserDefaults.standard.stringArray(forKey: "cleanStartupSessionIDs") ?? []
        cleanStartupSessions = Set(saved.compactMap(UUID.init(uuidString:)))
    }

    func runtime(for session: TerminalSession, host: HostProfile?, jumpHosts: [HostProfile] = []) -> TerminalRuntime {
        if let existing = runtimes[session.id] { return existing }
        let runtime = TerminalRuntime(sessionID: session.id, title: session.title)
        runtime.onStateChanged = { [weak self] id, state in self?.onStateChanged?(id, state) }
        configure(runtime.terminalView, runtime: runtime)
        runtimes[session.id] = runtime
        start(runtime: runtime, session: session, host: host, jumpHosts: jumpHosts)
        return runtime
    }

    func state(for sessionID: UUID) -> TerminalRuntimeState {
        runtimes[sessionID]?.state ?? .idle
    }

    func currentDirectory(for sessionID: UUID) -> String? { runtimes[sessionID]?.currentDirectory }

    func focus(_ sessionID: UUID) {
        guard let view = runtimes[sessionID]?.terminalView else { return }
        view.window?.makeFirstResponder(view)
    }

    func restart(session: TerminalSession, host: HostProfile?, jumpHosts: [HostProfile] = []) {
        stop(session.id)
        cleanStartupSessions.remove(session.id)
        persistCleanStartupSessions()
        _ = runtime(for: session, host: host, jumpHosts: jumpHosts)
    }

    func restartWithoutStartupFiles(session: TerminalSession, host: HostProfile?, jumpHosts: [HostProfile] = []) {
        stop(session.id)
        cleanStartupSessions.insert(session.id)
        persistCleanStartupSessions()
        _ = runtime(for: session, host: host, jumpHosts: jumpHosts)
    }

    func stop(_ sessionID: UUID) {
        guard let runtime = runtimes.removeValue(forKey: sessionID) else { return }
        runtime.askPassBroker?.cancel()
        runtime.terminalView.terminate()
        runtime.terminalView.removeFromSuperview()
    }

    func forget(_ sessionID: UUID) {
        stop(sessionID)
        cleanStartupSessions.remove(sessionID)
        persistCleanStartupSessions()
    }

    func stopAll(except sessionIDs: Set<UUID> = []) {
        for id in Set(runtimes.keys).subtracting(sessionIDs) { stop(id) }
    }

    private func persistCleanStartupSessions() {
        UserDefaults.standard.set(cleanStartupSessions.map(\.uuidString).sorted(), forKey: "cleanStartupSessionIDs")
    }

    @discardableResult func send(_ text: String, to sessionID: UUID) -> Bool {
        guard let runtime = runtimes[sessionID], runtime.state == .running else { return false }
        let view = runtime.terminalView
        view.send(source: view, data: Array(text.utf8)[...])
        return true
    }

    private func configure(_ view: FocusableLocalProcessTerminalView, runtime: TerminalRuntime) {
        view.nativeForegroundColor = NSColor(calibratedWhite: 0.82, alpha: 1)
        view.nativeBackgroundColor = NSColor(calibratedRed: 0.025, green: 0.029, blue: 0.036, alpha: 1)
        view.caretColor = .systemCyan
        let defaults = UserDefaults.standard
        let size = defaults.double(forKey: "terminalFontSize")
        let fontSize = size > 0 ? size : 13
        let fontName = defaults.string(forKey: "terminalFontName") ?? "SF Mono"
        view.font = NSFont(name: fontName, size: fontSize) ?? NSFont.monospacedSystemFont(ofSize: fontSize, weight: .regular)
        view.getTerminal().setCursorStyle(.steadyBlock)
        view.linkReporting = .implicit
        let delegate = RuntimeDelegate(runtime: runtime)
        runtimeDelegateStorage[runtime.sessionID] = delegate
        view.processDelegate = delegate
        view.activationHandler = { [weak runtime] id in runtime?.onActivate?(id) }
        let requestedMetal = defaults.object(forKey: "useMetal") == nil ? true : defaults.bool(forKey: "useMetal")
        view.prefersMetal = requestedMetal && MetalRuntimeSupport.isAvailable
    }

    private var runtimeDelegateStorage: [UUID: RuntimeDelegate] = [:]

    private func start(runtime: TerminalRuntime, session: TerminalSession, host: HostProfile?, jumpHosts: [HostProfile]) {
        let launch: (String, [String], String?, String?, [String]?)
        let isSSH: Bool
        switch session.kind {
        case .ssh:
            isSSH = true
            guard let host else {
                runtime.state = .failed(String(localized: "The connection referenced by this SSH session no longer exists."))
                return
            }
            var invocation: OpenSSHInvocation
            do { invocation = try OpenSSHInvocation.make(profile: host, jumpHosts: jumpHosts) }
            catch { runtime.state = .failed(error.localizedDescription); return }
            if let secretID = host.authentication.secretID {
                do {
                    let broker = AskPassBroker(secretID: secretID)
                    let askPass = try broker.start()
                    invocation.environment.merge(askPass.variables(helperPath: askPassHelperPath())) { _, new in new }
                    runtime.askPassBroker = broker
                } catch {
                    runtime.state = .failed(error.localizedDescription)
                    return
                }
            }
            let environment = mergedEnvironment(invocation.environment)
            launch = (invocation.executable, invocation.arguments, "ssh", nil, environment)
        case .local:
            isSSH = false
            let shell = UserDefaults.standard.string(forKey: "defaultShell").flatMap { $0.isEmpty ? nil : $0 }
                ?? ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"
            // Apps launched through LaunchServices commonly inherit `/` as their working
            // directory.  Besides being surprising, prompt plug-ins can spend a long time
            // inspecting that directory before the first prompt is shown.  A terminal with
            // no explicit directory intent must start in the user's home directory, just as
            // Terminal.app does.
            let workingDirectory = session.directoryIntent
                ?? FileManager.default.homeDirectoryForCurrentUser.path
            let shellName = URL(fileURLWithPath: shell).lastPathComponent
            let cleanStartup = cleanStartupSessions.contains(session.id)
            let arguments: [String]
            if cleanStartup && shellName == "zsh" { arguments = ["-f", "-l"] }
            else if cleanStartup && shellName == "bash" { arguments = ["--noprofile", "--norc", "-l"] }
            else { arguments = ["-l"] }
            launch = (shell, arguments, "-" + shellName,
                      workingDirectory, localTerminalEnvironment())
        }
        runtime.state = .running
        runtime.terminalView.startProcess(executable: launch.0, args: launch.1, environment: launch.4,
                                          execName: launch.2, currentDirectory: launch.3)
        if !isSSH, !cleanStartupSessions.contains(session.id) {
            scheduleStartupHealthCheck(runtime: runtime)
        }
        if isSSH, let directory = session.directoryIntent {
            let command = ShellQuoting.directoryRestoreCommand(directory) + "\n"
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak runtime] in
                guard let runtime, runtime.state == .running else { return }
                runtime.terminalView.send(source: runtime.terminalView, data: Array(command.utf8)[...])
            }
        }
    }

    private func scheduleStartupHealthCheck(runtime: TerminalRuntime) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak runtime] in
            guard let runtime, runtime.state == .running else { return }
            let data = runtime.terminalView.getTerminal().getBufferAsData()
            let visible = String(data: data, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard visible.isEmpty else { return }
            runtime.state = .stalled(String(localized: "Shell startup appears blocked by a startup file or protected path."))
        }
    }

    private func mergedEnvironment(_ overrides: [String: String]) -> [String]? {
        guard !overrides.isEmpty else { return nil }
        var result = ProcessInfo.processInfo.environment
        result.merge(overrides) { _, new in new }
        return result.map { "\($0.key)=\($0.value)" }
    }

    /// SwiftTerm's small default environment deliberately omits PATH, TMPDIR,
    /// SSH_AUTH_SOCK and other values that interactive shell plug-ins rely on.
    /// Preserve the launch environment and only replace terminal capabilities.
    private func localTerminalEnvironment() -> [String] {
        let inherited = ProcessInfo.processInfo.environment
        var environment: [String: String] = [:]
        for key in ["HOME", "USER", "LOGNAME", "SHELL", "TMPDIR", "SSH_AUTH_SOCK", "DISPLAY",
                    "LANG", "LC_ALL", "LC_CTYPE", "LC_COLLATE", "LC_MESSAGES", "LC_MONETARY",
                    "LC_NUMERIC", "LC_TIME"] {
            if let value = inherited[key], !value.isEmpty { environment[key] = value }
        }
        // Do not inherit the host application's tool-internal PATH. Zsh builds its
        // command hash by opening every PATH directory during interactive startup;
        // stale mounts in an IDE/Codex PATH can therefore block the first prompt.
        // The user's login files can extend this conventional macOS baseline.
        environment["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        environment["TERM"] = "xterm-256color"
        environment["COLORTERM"] = "truecolor"
        environment["TERM_PROGRAM"] = "TaskShell"
        environment["TERM_PROGRAM_VERSION"] = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.6"
        if environment["LANG"] == nil { environment["LANG"] = "en_US.UTF-8" }
        return environment.map { "\($0.key)=\($0.value)" }
    }

    private func askPassHelperPath() -> String {
        let bundled = Bundle.main.bundleURL.appending(path: "Contents/Helpers/TaskShellAskPass").path
        if FileManager.default.isExecutableFile(atPath: bundled) { return bundled }
        let adjacent = Bundle.main.executableURL?.deletingLastPathComponent().appending(path: "TaskShellAskPass").path
        return adjacent ?? bundled
    }
}

@MainActor
private final class RuntimeDelegate: NSObject, @preconcurrency LocalProcessTerminalViewDelegate {
    weak var runtime: TerminalRuntime?
    init(runtime: TerminalRuntime) { self.runtime = runtime }
    func sizeChanged(source: LocalProcessTerminalView, newCols: Int, newRows: Int) {}
    func setTerminalTitle(source: LocalProcessTerminalView, title: String) {
        guard let runtime else { return }
        runtime.title = title
        runtime.onTitle?(runtime.sessionID, title)
    }
    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) { runtime?.currentDirectory = directory }
    func processTerminated(source: TerminalView, exitCode: Int32?) {
        if let runtime, case .stalled = runtime.state { return }
        runtime?.state = .exited(exitCode)
    }
}

final class RuntimeContainerView: NSView {
    weak var terminalView: NSView?
    override func layout() {
        super.layout()
        if let terminalView, terminalView.frame != bounds { terminalView.frame = bounds }
    }
    func attach(_ view: NSView) {
        if view.superview !== self { view.removeFromSuperview(); addSubview(view) }
        terminalView = view
        if view.frame != bounds { view.frame = bounds }
    }
}

import AppKit
#if canImport(MetalKit)
import MetalKit
#endif
import Observation
@preconcurrency import SwiftTerm
import TaskShellCitadel
import TaskShellCore

/// A paste awaiting user confirmation. `proceed(nil)` pastes the original
/// text through the normal bracketed-paste path; `proceed(text)` sends the
/// replacement (one-line collapse) instead.
struct PendingTerminalPaste: Identifiable {
    let id = UUID()
    let sessionID: UUID
    let text: String
    let lineCount: Int
    let byteCount: Int
    let proceed: (String?) -> Void
}

/// Snapshot of the appearance state last applied to a terminal view, used to
/// diff subsequent applies down to the groups that actually changed.
struct AppliedTerminalAppearance: Equatable {
    var profile: TerminalAppearanceProfile
    var fontDelta: Double
    var isDark: Bool
    /// Effective (accessibility-adjusted) opacity boundary, not the raw value.
    var nativeOpaque: Bool
}

enum TerminalAppearance {
    static let defaultFontName = "Menlo"
    static let defaultFontSize: CGFloat = 13
    static let minimumRenderedFontSize: CGFloat = 6
    static let maximumRenderedFontSize: CGFloat = 96

    /// Installed fixed-pitch families are cached once for the settings picker.
    /// Restricting the list prevents proportional fonts from breaking the
    /// terminal's one-glyph-per-cell layout.
    static let availableFontFamilies: [String] = {
        let manager = NSFontManager.shared
        var families = manager.availableFontFamilies.filter { family in
            manager.font(withFamily: family, traits: [], weight: 5, size: defaultFontSize)?.isFixedPitch == true
        }
        let systemFallback = NSFont.monospacedSystemFont(
            ofSize: defaultFontSize,
            weight: .regular
        ).familyName ?? defaultFontName
        if !families.contains(where: { $0.caseInsensitiveCompare(systemFallback) == .orderedSame }) {
            families.append(systemFallback)
        }
        return families.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }()

    static func preferredFontName(
        _ requested: String?,
        availableFontFamilies: [String]
    ) -> String {
        let trimmed = requested?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if let match = availableFontFamilies.first(where: {
            $0.caseInsensitiveCompare(trimmed) == .orderedSame
        }) {
            return match
        }
        if let fallback = availableFontFamilies.first(where: {
            $0.caseInsensitiveCompare(defaultFontName) == .orderedSame
        }) {
            return fallback
        }
        return availableFontFamilies.first ?? defaultFontName
    }

    static func normalizedFontName(_ requested: String?) -> String {
        let trimmed = requested?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !trimmed.isEmpty else { return defaultFontName }
        if let familyFont = fontForFamily(trimmed, size: defaultFontSize, thicken: false) {
            return familyFont.familyName ?? trimmed
        }
        if let namedFont = NSFont(name: trimmed, size: defaultFontSize), namedFont.isFixedPitch {
            return namedFont.familyName ?? trimmed
        }
        return defaultFontName
    }

    static func clampedFontSize(_ size: CGFloat) -> CGFloat {
        guard size.isFinite else { return defaultFontSize }
        return min(maximumRenderedFontSize, max(minimumRenderedFontSize, size))
    }

    static func font(name: String? = nil, size: CGFloat, thicken: Bool = false) -> NSFont {
        let requested = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let size = clampedFontSize(size)
        if !requested.isEmpty, let familyFont = fontForFamily(requested, size: size, thicken: thicken) {
            return familyFont
        }
        if !requested.isEmpty, let font = NSFont(name: requested, size: size), font.isFixedPitch {
            if thicken,
               let familyName = font.familyName,
               let familyFont = fontForFamily(familyName, size: size, thicken: true) {
                return familyFont
            }
            return font
        }
        return fontForFamily(defaultFontName, size: size, thicken: thicken)
            ?? NSFont.monospacedSystemFont(ofSize: size, weight: thicken ? .bold : .regular)
    }

    private static func fontForFamily(_ family: String, size: CGFloat, thicken: Bool) -> NSFont? {
        let manager = NSFontManager.shared
        guard let regular = manager.font(withFamily: family, traits: [], weight: 5, size: size) else {
            return nil
        }
        let font = thicken ? manager.convert(regular, toHaveTrait: .boldFontMask) : regular
        return font.isFixedPitch ? font : nil
    }

    @MainActor static func applyTypography(to view: TerminalView, defaults: UserDefaults = .standard) {
        let storedSize = defaults.double(forKey: "terminalFontSize")
        let size = storedSize > 0 ? storedSize : Double(defaultFontSize)
        view.font = font(
            name: defaults.string(forKey: "terminalFontName"),
            size: size,
            thicken: defaults.bool(forKey: "terminalFontThicken")
        )
        // Keep the standard CoreText stroke coverage. SwiftTerm documents
        // `false` as its thin-strokes mode, which looks washed out when those
        // lower-coverage edges are composited over a live translucent backdrop.
        view.fontSmoothing = true
    }

    /// Which parts of a terminal view an appearance transition must touch.
    /// Kept pure so the grouping logic is exhaustively unit-testable.
    struct ChangeSet: OptionSet {
        let rawValue: Int
        static let font = ChangeSet(rawValue: 1 << 0)
        static let colors = ChangeSet(rawValue: 1 << 1)
        static let nativeOpacity = ChangeSet(rawValue: 1 << 2)
        static let scrollback = ChangeSet(rawValue: 1 << 3)
        static let behavior = ChangeSet(rawValue: 1 << 4)
        static let all: ChangeSet = [.font, .colors, .nativeOpacity, .scrollback, .behavior]
        var touchesVisuals: Bool { !intersection([.font, .colors, .nativeOpacity]).isEmpty }
    }

    static func changeSet(from previous: AppliedTerminalAppearance?,
                          to next: AppliedTerminalAppearance) -> ChangeSet {
        guard let previous else { return .all }
        guard previous != next else { return [] }
        var changes: ChangeSet = []
        if previous.profile.fontFamily != next.profile.fontFamily
            || previous.profile.fontSize != next.profile.fontSize
            || previous.fontDelta != next.fontDelta
            || previous.profile.fontThicken != next.profile.fontThicken { changes.insert(.font) }
        let previousTheme = previous.isDark ? previous.profile.darkTheme : previous.profile.lightTheme
        let nextTheme = next.isDark ? next.profile.darkTheme : next.profile.lightTheme
        if previousTheme != nextTheme { changes.insert(.colors) }
        // Native alpha is binary (clear below 1, opaque at 1); mid-range
        // opacity ticks are SwiftUI-only and must not touch the view.
        if previous.nativeOpaque != next.nativeOpaque { changes.insert(.nativeOpacity) }
        if previous.profile.scrollbackLines != next.profile.scrollbackLines { changes.insert(.scrollback) }
        if previous.profile.optionAsAlt != next.profile.optionAsAlt
            || previous.profile.cursorStyle != next.profile.cursorStyle
            || previous.profile.cursorBlink != next.profile.cursorBlink
            || previous.profile.copyOnSelect != next.profile.copyOnSelect
            || previous.profile.mouseHideWhileTyping != next.profile.mouseHideWhileTyping
            || previous.profile.trimTrailingSpaces != next.profile.trimTrailingSpaces {
            changes.insert(.behavior)
        }
        return changes
    }

    /// Applies only what actually changed since `previous`. A nil `previous`
    /// applies everything. Updates colors in place on the existing view —
    /// never replaces the view or its emulator (ARCHITECTURE.md §14).
    @discardableResult
    @MainActor static func apply(_ profile: TerminalAppearanceProfile, fontDelta: Double,
                                 dark requestedDark: Bool? = nil, to view: TerminalView,
                                 previous: AppliedTerminalAppearance? = nil) -> AppliedTerminalAppearance {
        let dark = requestedDark
            ?? (NSApp?.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua)
        let opacity = effectiveBackgroundOpacity(profile.backgroundOpacity)
        let applied = AppliedTerminalAppearance(
            profile: profile, fontDelta: fontDelta, isDark: dark, nativeOpaque: opacity >= 1
        )
        let changes = changeSet(from: previous, to: applied)
        guard !changes.isEmpty else { return applied }
        let theme = dark ? profile.darkTheme : profile.lightTheme
        if changes.contains(.font) {
            view.font = font(name: profile.fontFamily, size: profile.fontSize + fontDelta,
                             thicken: profile.fontThicken)
            view.fontSmoothing = true
        }
        if changes.contains(.colors), let color = NSColor(terminalHex: theme.foreground) {
            view.nativeForegroundColor = color.withAlphaComponent(1)
        }
        if !changes.intersection([.colors, .nativeOpacity]).isEmpty {
            // SwiftUI owns the single translucent backing surface for live terminals
            // and recording playback. Keeping SwiftTerm's default cells clear avoids
            // compositing the configured opacity twice and lets the window show through.
            let nativeOpacity = opacity < 1 ? 0.0 : 1.0
            if let color = NSColor(terminalHex: theme.background, alpha: nativeOpacity) {
                view.nativeBackgroundColor = color
                refreshBackgroundCompositing(for: view)
            }
        }
        if changes.contains(.colors) {
            if let color = NSColor(terminalHex: theme.cursor ?? theme.foreground) { view.caretColor = color }
            if let color = NSColor(terminalHex: theme.selectionBackground ?? "#5f5f87") {
                view.selectedTextBackgroundColor = color
            }
            let colors: [SwiftTerm.Color] = theme.palette.prefix(16).compactMap { value -> SwiftTerm.Color? in
                guard let rgb = rgb(value) else { return nil }
                return SwiftTerm.Color(red: UInt16(rgb.0) * 257, green: UInt16(rgb.1) * 257, blue: UInt16(rgb.2) * 257)
            }
            if colors.count == 16 { view.installColors(colors) }
        }
        let terminal = view.getTerminal()
        if changes.contains(.behavior) {
            view.optionAsMetaKey = profile.optionAsAlt
            terminal.setCursorStyle(cursorStyle(profile))
            if let surface = view as? any FocusableTerminalSurface {
                surface.copyOnSelect = profile.copyOnSelect
                surface.hideMouseWhileTyping = profile.mouseHideWhileTyping
                surface.trimTrailingSpaces = profile.trimTrailingSpaces
            }
        }
        // changeScrollback reallocates the buffer; it must never run on an
        // unrelated appearance tick.
        if changes.contains(.scrollback) { view.changeScrollback(profile.scrollbackLines) }
        if previous == nil {
            terminal.options.kittyImageCacheLimitBytes = 32 * 1_024 * 1_024
        }
        if changes.touchesVisuals {
            view.needsDisplay = true
            terminal.updateFullScreen()
        }
        return applied
    }

    @MainActor static func effectiveBackgroundOpacity(_ configuredOpacity: Double) -> Double {
        NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency ? 1 : configuredOpacity
    }

    /// A backdrop is only useful when the terminal canvas is translucent.
    /// Reduce Transparency makes that canvas opaque and disables the effect.
    @MainActor static func effectiveBackgroundBlurEnabled(
        _ configured: Bool,
        backgroundOpacity: Double
    ) -> Bool {
        configured
            && !NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
            && effectiveBackgroundOpacity(backgroundOpacity) < 1
    }

    @MainActor static func refreshBackgroundCompositing(for view: TerminalView) {
        // Opacity belongs exclusively to the background surfaces. Never apply it
        // to SwiftTerm or its renderer: doing so fades glyph coverage as well.
        view.alphaValue = 1
        view.wantsLayer = true
        view.layer?.backgroundColor = view.nativeBackgroundColor.cgColor
        view.layer?.opacity = 1
        view.layer?.allowsGroupOpacity = false
        let isOpaque = view.nativeBackgroundColor.alphaComponent >= 0.999
        view.layer?.isOpaque = isOpaque
        applyBackingScale(to: view, scale: resolvedBackingScale(for: view))
        configureMetalLayer(in: view, isOpaque: isOpaque)
    }

    /// Refreshes both AppKit and Metal backing scale after a window crosses
    /// displays. The explicit full redraw prevents a still terminal from
    /// retaining a glyph atlas rasterized for the previous display scale.
    @discardableResult
    @MainActor static func refreshBackingScale(
        for view: TerminalView,
        scale requestedScale: CGFloat? = nil
    ) -> CGFloat {
        let scale = max(1, requestedScale ?? resolvedBackingScale(for: view))
        applyBackingScale(to: view, scale: scale)
        view.needsDisplay = true
        view.getTerminal().updateFullScreen()
        return scale
    }

    @MainActor private static func resolvedBackingScale(for view: NSView) -> CGFloat {
        view.window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 1
    }

    @MainActor private static func applyBackingScale(to view: TerminalView, scale: CGFloat) {
        view.layer?.contentsScale = scale
        #if canImport(MetalKit)
        view.metalScaleFactorOverride = scale
        #endif
        configureRendererScale(in: view, scale: scale)
    }

    @MainActor private static func configureRendererScale(in view: NSView, scale: CGFloat) {
        view.layer?.contentsScale = scale
        for subview in view.subviews {
            configureRendererScale(in: subview, scale: scale)
        }
    }

    @MainActor private static func configureMetalLayer(in view: NSView, isOpaque: Bool) {
        for subview in view.subviews {
            #if canImport(MetalKit)
            if subview is MTKView {
                subview.alphaValue = 1
                subview.layer?.opacity = 1
                subview.layer?.allowsGroupOpacity = false
                subview.layer?.isOpaque = isOpaque
            }
            #endif
            configureMetalLayer(in: subview, isOpaque: isOpaque)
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
        for case let url as URL in enumerator {
            if url.pathExtension == "metallib" { return true }
            #if DEBUG
            // Source compilation is useful for package development, but release
            // builds must never synchronously compile shaders while attaching the
            // first terminal view.
            if url.lastPathComponent == "Shaders.metal" { return true }
            #endif
        }
        return false
    }()

    /// The probe walks the bundle's resource tree; computing it lazily on the
    /// first pane mount stalls that mount, so warm it off the critical path.
    static func warmUp() {
        Task.detached(priority: .utility) { _ = MetalRuntimeSupport.isAvailable }
    }
}

enum RuntimeStartPriority: Int, Comparable {
    case restoreBackground
    case restoreForeground
    case interactive

    static func < (lhs: RuntimeStartPriority, rhs: RuntimeStartPriority) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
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

enum TerminalDirectoryNormalizer {
    static func normalize(_ value: String?) -> String? {
        guard let value, !value.isEmpty else { return nil }
        guard let url = URL(string: value), let scheme = url.scheme else { return value }
        guard scheme.caseInsensitiveCompare("file") == .orderedSame else { return nil }
        let path = url.path
        return path.isEmpty ? nil : path
    }
}

enum TerminalDirectoryTarget: Equatable, Hashable, Sendable {
    case local
    case ssh(UUID)
}

struct TerminalDirectoryIdentity: Equatable, Hashable, Sendable {
    var sessionID: UUID
    var target: TerminalDirectoryTarget
    var connectionGeneration: UUID
}

struct TerminalDirectorySnapshot: Equatable, Sendable {
    var identity: TerminalDirectoryIdentity
    var directory: String
}

struct TerminalRuntimeDirectoryState: Equatable, Sendable {
    var identity: TerminalDirectoryIdentity
    var confirmedDirectory: String?
}

enum ProcessExitStatusDecoder {
    /// SwiftTerm 1.14 reports waitpid's raw status rather than the shell exit
    /// code. Decode normal exits and use the conventional 128+signal form.
    static func decode(_ status: Int32?) -> Int32? {
        guard let status else { return nil }
        if status & 0x7f == 0 { return (status >> 8) & 0xff }
        let signal = status & 0x7f
        return signal == 0x7f ? status : 128 + signal
    }
}

enum OpenSSHRuntimeFailureClassifier {
    static func classify(output: String, exitStatus: Int32?, connectionWasStable: Bool) -> ConnectionFailureKind {
        if connectionWasStable, exitStatus == 255 { return .transport }
        return SSHFailureClassifier.classify(output: output, exitStatus: exitStatus)
    }
}

enum RemoteAgentTerminalSecretPayloadError: LocalizedError, Equatable {
    case missingSecret
    case invalidSecret

    var errorDescription: String? {
        switch self {
        case .missingSecret:
            String(localized: "The selected Agent API credential is unavailable.")
        case .invalidSecret:
            String(localized: "Agent API credentials must be 1–16384 bytes and cannot contain NUL or line breaks.")
        }
    }
}

/// Resolves opaque references only after the remote PTY has emitted its
/// nonce-bearing secret-ready OSC. The resulting bytes are ordered to match
/// the fixed remote `read` statements and are never converted to arguments.
enum RemoteAgentTerminalSecretPayload {
    static let maximumSecretBytes = 16 * 1_024

    static func make(
        references: [AgentSecretReference],
        storeResolver: CredentialStoreResolver = { credentialStore(for: $0) }
    ) throws -> Data {
        guard !references.isEmpty else {
            throw RemoteAgentTerminalSecretPayloadError.missingSecret
        }
        var payload = Data()
        for reference in references {
            guard let secret = try storeResolver(reference.storage).read(id: reference.id) else {
                throw RemoteAgentTerminalSecretPayloadError.missingSecret
            }
            guard !secret.isEmpty,
                  secret.count <= maximumSecretBytes,
                  !secret.contains(0),
                  !secret.contains(0x0A),
                  !secret.contains(0x0D) else {
                throw RemoteAgentTerminalSecretPayloadError.invalidSecret
            }
            payload.append(secret)
            payload.append(0x0A)
        }
        return payload
    }
}

@MainActor @Observable
final class TerminalRuntime {
    let sessionID: UUID
    let terminalView: TerminalView
    let transportSelection: TransportSelection?
    let hostID: UUID?
    var state: TerminalRuntimeState = .idle {
        didSet {
            if case .stalled = state { stalled = true } else { stalled = false }
            if oldValue != state { onStateChanged?(sessionID, state) }
        }
    }
    var title: String
    private(set) var currentDirectory: String?
    private(set) var connectionGeneration = UUID()
    private var currentDirectoryGeneration: UUID?
    private var hasActiveConnectionGeneration = false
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
    @ObservationIgnored var diagnosticTail = OutputTailBuffer(capacity: 16 * 1_024)
    @ObservationIgnored var recentOutputTail = OutputTailBuffer(capacity: 256 * 1_024)
    @ObservationIgnored var pendingManagedInput = Data()
    @ObservationIgnored var managedInputTask: Task<Void, Never>?
    @ObservationIgnored var pendingManagedResize: TerminalSize?
    @ObservationIgnored var managedResizeTask: Task<Void, Never>?
    @ObservationIgnored var managedIOGeneration: UInt = 0
    @ObservationIgnored var lastReportedSize: (columns: Int, rows: Int)?
    @ObservationIgnored var receivedOutput = false
    @ObservationIgnored var outputGate = TerminalOutputGate()
    /// Non-observed mirror of `state == .stalled`, so the per-chunk output
    /// handler can test it without registering an observation access.
    @ObservationIgnored private(set) var stalled = false
    @ObservationIgnored var processLaunchGeneration: UInt = 0
    @ObservationIgnored var captureDiagnostics = false
    @ObservationIgnored var connectionWasStable = false
    @ObservationIgnored var firstOutputAt: ContinuousClock.Instant?
    @ObservationIgnored var remoteAgentReadinessTitle: String?
    @ObservationIgnored var remoteAgentSecretReadinessTitle: String?
    @ObservationIgnored var remoteAgentSecretReferences: [AgentSecretReference] = []
    @ObservationIgnored var remoteAgentSecretInputFailed = false
    @ObservationIgnored var remoteAgentReady = false
    @ObservationIgnored var stabilityTask: Task<Void, Never>?
    @ObservationIgnored var appliedAppearance: AppliedTerminalAppearance?
    var reconnectAttempt = 0
    var lastConnectedAt: Date?
    var lastDisconnectReason: String?
    /// Scroll affordance state: false while the user is up in scrollback.
    var isAtBottom = true
    var onActivate: ((UUID) -> Void)?
    var onTitle: ((UUID, String) -> Void)?
    var onDirectory: ((TerminalDirectorySnapshot) -> Void)?
    var onStateChanged: ((UUID, TerminalRuntimeState) -> Void)?
    var onRemoteAgentSecretRequested: ((UUID, [AgentSecretReference]) -> Void)?
    var onRemoteAgentReady: ((UUID) -> Void)?

    init(sessionID: UUID, title: String, managed: Bool, selection: TransportSelection?, hostID: UUID?) {
        self.sessionID = sessionID; self.title = title; transportSelection = selection; self.hostID = hostID
        if managed {
            let view = FocusableManagedTerminalView(frame: .zero); view.sessionID = sessionID; terminalView = view
        } else {
            let view = FocusableLocalProcessTerminalView(frame: .zero); view.sessionID = sessionID; terminalView = view
        }
    }

    var directoryIdentity: TerminalDirectoryIdentity {
        TerminalDirectoryIdentity(
            sessionID: sessionID,
            target: hostID.map(TerminalDirectoryTarget.ssh) ?? .local,
            connectionGeneration: connectionGeneration
        )
    }

    var directoryState: TerminalRuntimeDirectoryState? {
        guard hasActiveConnectionGeneration else { return nil }
        return TerminalRuntimeDirectoryState(
            identity: directoryIdentity,
            confirmedDirectory: currentDirectoryGeneration == connectionGeneration ? currentDirectory : nil
        )
    }

    var confirmedDirectorySnapshot: TerminalDirectorySnapshot? {
        guard hasActiveConnectionGeneration,
              currentDirectoryGeneration == connectionGeneration,
              let currentDirectory else { return nil }
        return TerminalDirectorySnapshot(identity: directoryIdentity, directory: currentDirectory)
    }

    /// Starts a new underlying connection identity without persisting an empty
    /// directory. The previous connection's last-known CWD remains in the
    /// session archive, but it is no longer considered current for this runtime.
    func beginConnectionGeneration() {
        connectionGeneration = UUID()
        currentDirectory = nil
        currentDirectoryGeneration = nil
        hasActiveConnectionGeneration = true
    }

    @discardableResult
    func acceptCurrentDirectory(_ value: String?) -> TerminalDirectorySnapshot? {
        guard let directory = TerminalDirectoryNormalizer.normalize(value) else { return nil }
        guard currentDirectory != directory || currentDirectoryGeneration != connectionGeneration else { return nil }
        currentDirectory = directory
        currentDirectoryGeneration = connectionGeneration
        session?.directoryIntent = directory
        return TerminalDirectorySnapshot(identity: directoryIdentity, directory: directory)
    }

    /// Consume private bootstrap OSC titles before they can replace the
    /// user-facing tab title. Credentials are requested first, after the
    /// remote PTY has disabled echo. The final ready title is the only event
    /// that releases a queued initial prompt.
    func consumeRemoteAgentReadinessTitle(_ candidate: String) -> Bool {
        if candidate == remoteAgentSecretReadinessTitle {
            remoteAgentSecretReadinessTitle = nil
            state = .connecting(stage: String(localized: "Providing Agent API credential"))
            onRemoteAgentSecretRequested?(sessionID, remoteAgentSecretReferences)
            return true
        }
        guard candidate == remoteAgentReadinessTitle else { return false }
        remoteAgentReadinessTitle = nil
        remoteAgentSecretReadinessTitle = nil
        remoteAgentSecretReferences.removeAll(keepingCapacity: false)
        remoteAgentReady = true
        connectionWasStable = true
        captureDiagnostics = false
        diagnosticTail.removeAll()
        reconnectAttempt = 0
        lastDisconnectReason = nil
        state = .running
        onRemoteAgentReady?(sessionID)
        return true
    }
}

struct TerminalConnectionInfo: Equatable {
    var lastConnectedAt: Date?
    var lastDisconnectReason: String?
    var reconnectAttempt: Int
    var route: String
}

@MainActor enum TerminalChrome {
    /// SwiftTerm always creates an NSScroller even when its overlay style is
    /// expected to auto-hide. On some macOS appearance settings the empty
    /// track remains visible as a full-height strip, so remove that chrome
    /// while retaining wheel, trackpad and keyboard scrollback navigation.
    static func hideScrollIndicators(in view: NSView) {
        for subview in view.subviews {
            if let scroller = subview as? NSScroller {
                scroller.isHidden = true
            } else {
                hideScrollIndicators(in: subview)
            }
        }
    }
}

@MainActor private protocol FocusableTerminalSurface: AnyObject {
    var sessionID: UUID? { get set }
    var activationHandler: ((UUID) -> Void)? { get set }
    var prefersMetal: Bool { get set }
    func setMetalRenderingEnabled(_ enabled: Bool)
    var copyOnSelect: Bool { get set }
    var hideMouseWhileTyping: Bool { get set }
    var trimTrailingSpaces: Bool { get set }
    /// Hidden-but-mounted tabs keep feeding the emulator (scrollback stays
    /// exact) while skipping SwiftTerm's display/update timer path entirely.
    var displaySuppressed: Bool { get set }
    var bellHandler: (() -> Void)? { get set }
    var scrollHandler: ((Double) -> Void)? { get set }
    var linkOpenHandler: ((String) -> Void)? { get set }
    /// Returns true when the paste was intercepted for confirmation; the
    /// callback resumes it, optionally with replacement text (one-line paste).
    var pasteGuard: ((String, @escaping (String?) -> Void) -> Bool)? { get set }
}

/// Stands between the local view and SwiftTerm's delegate dispatch so the
/// link-opening policy can intercept `requestOpenLink`, whose default
/// implementation opens ANY scheme via NSWorkspace. Every other callback
/// forwards to the view's own (inherited) implementations.
@MainActor
private final class LocalTerminalPolicyDelegate: @preconcurrency TerminalViewDelegate {
    weak var owner: FocusableLocalProcessTerminalView?

    init(owner: FocusableLocalProcessTerminalView) { self.owner = owner }

    func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
        owner?.sizeChanged(source: source, newCols: newCols, newRows: newRows)
    }
    func setTerminalTitle(source: TerminalView, title: String) {
        owner?.setTerminalTitle(source: source, title: title)
    }
    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {
        owner?.hostCurrentDirectoryUpdate(source: source, directory: directory)
    }
    func send(source: TerminalView, data: ArraySlice<UInt8>) {
        owner?.send(source: source, data: data)
    }
    func scrolled(source: TerminalView, position: Double) {
        owner?.scrolled(source: source, position: position)
    }
    func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {
        owner?.linkOpenHandler?(link)
    }
    func bell(source: TerminalView) {
        owner?.bellHandler?()
    }
    func clipboardCopy(source: TerminalView, content: Data) {
        owner?.clipboardCopy(source: source, content: content)
    }
    func clipboardRead(source: TerminalView) -> Data? {
        owner?.clipboardRead(source: source)
    }
    func rangeChanged(source: TerminalView, startY: Int, endY: Int) {
        owner?.rangeChanged(source: source, startY: startY, endY: endY)
    }
}

@MainActor
private protocol SunShellLocalProcessTerminalDelegate: AnyObject {
    func sizeChanged(source: TerminalView, newCols: Int, newRows: Int)
    func setTerminalTitle(source: TerminalView, title: String)
    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?)
    func processTerminated(source: TerminalView, exitCode: Int32?)
}

final class FocusableLocalProcessTerminalView:
    TerminalView,
    FocusableTerminalSurface,
    @preconcurrency LocalProcessDelegate {
    var sessionID: UUID?
    var activationHandler: ((UUID) -> Void)?
    var prefersMetal = true
    var copyOnSelect = false
    var hideMouseWhileTyping = false
    var trimTrailingSpaces = false
    var displaySuppressed = false {
        didSet {
            guard oldValue != displaySuppressed, !displaySuppressed,
                  pendingRefreshOnUnhide else { return }
            pendingRefreshOnUnhide = false
            pacer.enqueueBarrier { [weak self] in
                self?.refreshAfterReattachment()
            }
        }
    }
    var bellHandler: (() -> Void)?
    var scrollHandler: ((Double) -> Void)?
    var linkOpenHandler: ((String) -> Void)?
    var pasteGuard: ((String, @escaping (String?) -> Void) -> Bool)?
    var outputHandler: ((ArraySlice<UInt8>) -> Void)?
    fileprivate weak var processDelegate: (any SunShellLocalProcessTerminalDelegate)?
    /// Keeps emulator parsing from monopolising the main thread under a flood.
    let pacer = TerminalOutputPacer()
    private let processDeliveryQueue = DispatchQueue(
        label: "com.sunshell.terminal.local-output",
        target: .main
    )
    private(set) lazy var process = LocalProcess(
        delegate: self,
        dispatchQueue: processDeliveryQueue
    )
    private var bypassPasteGuard = false
    private var pendingRefreshOnUnhide = false
    private var configuredRenderer = false
    private var hasAttachedToWindow = false
    private var refreshRequiredAfterDetach = false
    private var policyDelegate: LocalTerminalPolicyDelegate?
    private var processDeliveryPaused = false

    override var allowsVibrancy: Bool { false }

    override init(frame: CGRect) {
        super.init(frame: frame)
        installPolicyDelegate()
        pacer.feed = { [weak self] slice in self?.feedPaced(slice) }
        pacer.onBackpressureChanged = { [weak self] paused in
            self?.setProcessDeliveryPaused(paused)
        }
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        installPolicyDelegate()
        pacer.feed = { [weak self] slice in self?.feedPaced(slice) }
        pacer.onBackpressureChanged = { [weak self] paused in
            self?.setProcessDeliveryPaused(paused)
        }
    }

    deinit {
        // Dispatch queues must not be released while suspended. This also
        // unblocks a LocalProcess read that may be waiting in dispatchQueue.sync.
        if processDeliveryPaused {
            processDeliveryQueue.resume()
        }
    }

    private func installPolicyDelegate() {
        let proxy = LocalTerminalPolicyDelegate(owner: self)
        policyDelegate = proxy
        terminalDelegate = proxy
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil else {
            if hasAttachedToWindow { refreshRequiredAfterDetach = true }
            return
        }
        if !hasAttachedToWindow || refreshRequiredAfterDetach {
            refreshAfterReattachment()
            hasAttachedToWindow = true
            refreshRequiredAfterDetach = false
        }
        if !configuredRenderer {
            configuredRenderer = true
            applyMetalRendererPreference()
        }
        TerminalAppearance.refreshBackgroundCompositing(for: self)
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        TerminalAppearance.refreshBackingScale(for: self)
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        if let sessionID { activationHandler?(sessionID) }
        super.mouseDown(with: event)
    }
    // The selectionActive guard matters: SwiftTerm's copy unconditionally
    // clears the pasteboard, so a plain click must never reach it.
    override func mouseUp(with event: NSEvent) { super.mouseUp(with: event); if copyOnSelect, selectionActive { copy(self) } }
    override func copy(_ sender: Any) { super.copy(sender); if trimTrailingSpaces { trimClipboardLines() } }

    override func bell(source: Terminal) {
        if let bellHandler { bellHandler() } else { super.bell(source: source) }
    }

    func scrolled(source: TerminalView, position: Double) {
        scrollHandler?(position)
    }

    override func paste(_ sender: Any) {
        if !bypassPasteGuard,
           let pasteGuard,
           let text = NSPasteboard.general.string(forType: .string),
           pasteGuard(text, { [weak self] replacement in
               guard let self else { return }
               if let replacement {
                   self.send(txt: replacement)
               } else {
                   self.bypassPasteGuard = true
                   self.paste(sender)
                   self.bypassPasteGuard = false
               }
           }) {
            return
        }
        super.paste(sender)
    }

    override func insertText(_ string: Any, replacementRange: NSRange) {
        if hideMouseWhileTyping { NSCursor.setHiddenUntilMouseMoves(true) }
        insertTextPreservingNewlines(string, replacementRange: replacementRange) { value, range in
            super.insertText(value, replacementRange: range)
        }
    }

    func dataReceived(slice: ArraySlice<UInt8>) {
        // The output handler stays synchronous and ahead of the pacer:
        // recording and the first-output latch must see every chunk in order,
        // and immediately.
        outputHandler?(slice)
        pacer.accept(slice)
    }

    func processTerminated(_ source: LocalProcess, exitCode: Int32?) {
        processDelegate?.processTerminated(source: self, exitCode: exitCode)
    }

    func getWindowSize() -> winsize {
        let terminal = getTerminal()
        let pixels = convertToBacking(bounds).size
        return winsize(
            ws_row: UInt16(terminal.rows),
            ws_col: UInt16(terminal.cols),
            ws_xpixel: UInt16(clamping: Int(pixels.width)),
            ws_ypixel: UInt16(clamping: Int(pixels.height))
        )
    }

    func startProcess(
        executable: String = "/bin/bash",
        args: [String] = [],
        environment: [String]? = nil,
        execName: String? = nil,
        currentDirectory: String? = nil
    ) {
        setProcessDeliveryPaused(false)
        process.startProcess(
            executable: executable,
            args: args,
            environment: environment,
            execName: execName,
            currentDirectory: currentDirectory
        )
    }

    func terminate() {
        setProcessDeliveryPaused(false)
        process.terminate()
    }

    func setHostLogging(directory: String?) {
        process.setHostLogging(directory: directory)
    }

    func send(source: TerminalView, data: ArraySlice<UInt8>) {
        process.send(data: data)
    }

    func setMetalRenderingEnabled(_ enabled: Bool) {
        prefersMetal = enabled && MetalRuntimeSupport.isAvailable
        guard configuredRenderer else { return }
        applyMetalRendererPreference()
    }

    func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
        guard process.running else { return }
        PerformanceSignposts.event("PTYResize")
        var size = getWindowSize()
        _ = PseudoTerminalHelpers.setWinSize(
            masterPtyDescriptor: process.childfd,
            windowSize: &size
        )
        processDelegate?.sizeChanged(
            source: self,
            newCols: newCols,
            newRows: newRows
        )
    }

    func setTerminalTitle(source: TerminalView, title: String) {
        processDelegate?.setTerminalTitle(source: self, title: title)
    }

    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {
        processDelegate?.hostCurrentDirectoryUpdate(
            source: self,
            directory: directory
        )
    }

    func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}

    func clipboardCopy(source: TerminalView, content: Data) {
        guard let text = String(bytes: content, encoding: .utf8) else { return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.writeObjects([text as NSString])
    }

    func clipboardRead(source: TerminalView) -> Data? {
        NSPasteboard.general.string(forType: .string)?.data(using: .utf8)
    }

    private func feedPaced(_ slice: ArraySlice<UInt8>) {
        let signpost = PerformanceSignposts.begin("TerminalFeed")
        defer { PerformanceSignposts.end("TerminalFeed", signpost) }
        if window == nil || displaySuppressed {
            getTerminal().feed(buffer: slice)
            if displaySuppressed { pendingRefreshOnUnhide = true }
        } else {
            feed(byteArray: slice)
        }
        updateMetalBufferingMode()
    }

    private func refreshAfterReattachment() {
        PerformanceSignposts.event("TerminalRefresh")
        let terminal = getTerminal()
        terminal.refresh(startRow: 0, endRow: max(terminal.rows - 1, 0))
        needsDisplay = true
    }

    private func setProcessDeliveryPaused(_ paused: Bool) {
        guard processDeliveryPaused != paused else { return }
        processDeliveryPaused = paused
        if paused {
            processDeliveryQueue.suspend()
        } else {
            processDeliveryQueue.resume()
        }
    }

    private func applyMetalRendererPreference() {
        do {
            try setUseMetal(prefersMetal)
        } catch {
            prefersMetal = false
            try? setUseMetal(false)
        }
        TerminalChrome.hideScrollIndicators(in: self)
        TerminalAppearance.refreshBackgroundCompositing(for: self)
    }

    private func updateMetalBufferingMode() {
        metalBufferingMode = getTerminal().isCurrentBufferAlternate
            ? .perFrameAggregated
            : .perRowPersistent
    }
}

final class FocusableManagedTerminalView: TerminalView, FocusableTerminalSurface, @preconcurrency TerminalViewDelegate {
    var sessionID: UUID?
    var activationHandler: ((UUID) -> Void)?
    var prefersMetal = true
    var copyOnSelect = false
    var hideMouseWhileTyping = false
    var trimTrailingSpaces = false
    var displaySuppressed = false {
        didSet {
            guard oldValue != displaySuppressed, !displaySuppressed,
                  pendingRefreshOnUnhide else { return }
            pendingRefreshOnUnhide = false
            pacer.enqueueBarrier { [weak self] in
                self?.refreshAfterReattachment()
            }
        }
    }
    var bellHandler: (() -> Void)?
    var scrollHandler: ((Double) -> Void)?
    var linkOpenHandler: ((String) -> Void)?
    var pasteGuard: ((String, @escaping (String?) -> Void) -> Bool)?
    /// Keeps emulator parsing from monopolising the main thread under a flood.
    let pacer = TerminalOutputPacer()
    private var bypassPasteGuard = false
    private var pendingRefreshOnUnhide = false
    var sendHandler: ((Data) -> Void)?
    var resizeHandler: ((Int, Int, Int, Int) -> Void)?
    var titleHandler: ((String) -> Void)?
    var directoryHandler: ((String?) -> Void)?
    private var configuredRenderer = false
    private var hasAttachedToWindow = false
    private var refreshRequiredAfterDetach = false

    override var allowsVibrancy: Bool { false }

    override init(frame: CGRect) {
        super.init(frame: frame)
        terminalDelegate = self
        pacer.feed = { [weak self] slice in self?.feedPaced(slice) }
    }
    required init?(coder: NSCoder) {
        super.init(coder: coder)
        terminalDelegate = self
        pacer.feed = { [weak self] slice in self?.feedPaced(slice) }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil else {
            if hasAttachedToWindow { refreshRequiredAfterDetach = true }
            return
        }
        if !hasAttachedToWindow || refreshRequiredAfterDetach {
            refreshAfterReattachment()
            hasAttachedToWindow = true
            refreshRequiredAfterDetach = false
        }
        if !configuredRenderer {
            configuredRenderer = true
            applyMetalRendererPreference()
        }
        TerminalAppearance.refreshBackgroundCompositing(for: self)
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        TerminalAppearance.refreshBackingScale(for: self)
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        if let sessionID { activationHandler?(sessionID) }
        super.mouseDown(with: event)
    }
    override func mouseUp(with event: NSEvent) { super.mouseUp(with: event); if copyOnSelect, selectionActive { copy(self) } }
    override func copy(_ sender: Any) { super.copy(sender); if trimTrailingSpaces { trimClipboardLines() } }

    override func insertText(_ string: Any, replacementRange: NSRange) {
        if hideMouseWhileTyping { NSCursor.setHiddenUntilMouseMoves(true) }
        insertTextPreservingNewlines(string, replacementRange: replacementRange) { value, range in
            super.insertText(value, replacementRange: range)
        }
    }

    func send(source: TerminalView, data: ArraySlice<UInt8>) { sendHandler?(Data(data)) }
    func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
        PerformanceSignposts.event("PTYResize")
        let pixels = convertToBacking(bounds).size
        let terminal = source.getTerminal()
        resizeHandler?(max(terminal.cols, 2), max(terminal.rows, 2),
                       Int(pixels.width), Int(pixels.height))
    }
    func setTerminalTitle(source: TerminalView, title: String) { titleHandler?(title) }
    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) { directoryHandler?(directory) }
    func scrolled(source: TerminalView, position: Double) { scrollHandler?(position) }
    func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
    func bell(source: TerminalView) { bellHandler?() }
    func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {
        linkOpenHandler?(link)
    }
    /// OSC 52: mirrors the local view's behavior with a hard size cap so a
    /// remote burst cannot flood the pasteboard. Content is never logged.
    func clipboardCopy(source: TerminalView, content: Data) {
        guard content.count <= 1_024 * 1_024,
              let text = String(bytes: content, encoding: .utf8) else { return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }

    override func bell(source: Terminal) {
        if let bellHandler { bellHandler() } else { super.bell(source: source) }
    }

    override func paste(_ sender: Any) {
        if !bypassPasteGuard,
           let pasteGuard,
           let text = NSPasteboard.general.string(forType: .string),
           pasteGuard(text, { [weak self] replacement in
               guard let self else { return }
               if let replacement {
                   self.send(txt: replacement)
               } else {
                   self.bypassPasteGuard = true
                   self.paste(sender)
                   self.bypassPasteGuard = false
               }
           }) {
            return
        }
        super.paste(sender)
    }
    func sendProgrammatic(_ data: Data) { sendHandler?(data) }
    @discardableResult
    func feedOutput(_ data: Data) -> Bool {
        pacer.accept(data)
    }

    func setMetalRenderingEnabled(_ enabled: Bool) {
        prefersMetal = enabled && MetalRuntimeSupport.isAvailable
        guard configuredRenderer else { return }
        applyMetalRendererPreference()
    }

    private func feedPaced(_ slice: ArraySlice<UInt8>) {
        let signpost = PerformanceSignposts.begin("TerminalFeed")
        defer { PerformanceSignposts.end("TerminalFeed", signpost) }
        if window == nil || displaySuppressed {
            getTerminal().feed(buffer: slice)
            if displaySuppressed { pendingRefreshOnUnhide = true }
        } else {
            feed(byteArray: slice)
        }
        updateMetalBufferingMode()
    }

    private func refreshAfterReattachment() {
        PerformanceSignposts.event("TerminalRefresh")
        let terminal = getTerminal()
        terminal.refresh(startRow: 0, endRow: max(terminal.rows - 1, 0))
        needsDisplay = true
    }

    private func applyMetalRendererPreference() {
        do {
            try setUseMetal(prefersMetal)
        } catch {
            prefersMetal = false
            try? setUseMetal(false)
        }
        TerminalChrome.hideScrollIndicators(in: self)
        TerminalAppearance.refreshBackgroundCompositing(for: self)
    }

    private func updateMetalBufferingMode() {
        metalBufferingMode = getTerminal().isCurrentBufferAlternate
            ? .perFrameAggregated
            : .perRowPersistent
    }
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
    private struct PendingStart {
        var session: TerminalSession
        var host: HostProfile?
        var jumpHosts: [HostProfile]
        var priority: RuntimeStartPriority
        var order: UInt
    }

    private static let maximumConcurrentRestores = 3
    private(set) var runtimes: [UUID: TerminalRuntime] = [:]
    private(set) var activityGeneration: UInt64 = 0
    @ObservationIgnored let interactiveResizeCoordinator = TerminalInteractiveResizeCoordinator()
    // Startup bookkeeping is private and never read by a view, but as stored
    // properties of an @Observable class every mutation would still take the
    // registrar lock — on a path that runs for every PTY chunk.
    @ObservationIgnored private var pendingStarts: [UUID: PendingStart] = [:]
    @ObservationIgnored private var activeStarts: Set<UUID> = []
    @ObservationIgnored private var startupTimeoutTasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var nextStartOrder: UInt = 0
    @ObservationIgnored private var cleanStartupSessions: Set<UUID>
    private var credentialProvider: (any SSHCredentialProviding)?
    private var hostKeyStore: (any HostKeyStoring)?
    private var approvalHandler: (any HostKeyApprovalHandling)?
    private var citadelPool: CitadelConnectionPool?
    private let agentSecretStoreResolver: CredentialStoreResolver
    private var reconnectPolicy = ReconnectPolicy()
    private var appearanceProfile = TerminalAppearanceProfile.default
    private var usesDarkAppearance = false
    private var fontSizeDelta = 0.0
    var onStateChanged: ((UUID, TerminalRuntimeState) -> Void)?
    var onOutput: ((UUID, Data) -> Void)?
    var onResize: ((UUID, Int, Int) -> Void)?
    var onWillStop: ((UUID) -> Void)?
    var onTitleChanged: ((UUID, String) -> Void)?
    var onDirectoryChanged: ((TerminalDirectorySnapshot) -> Void)?
    var onRemoteAgentReady: ((UUID) -> Void)?
    /// Lets callers avoid copying every PTY chunk when nobody is consuming it.
    /// SSH diagnostics are captured independently of this predicate.
    var shouldCaptureOutput: ((UUID) -> Bool)?
    /// The recent-output tail exists for the on-demand AI attach; installs
    /// with no AI provider configured skip even the bounded ring memcpy.
    var recentOutputCaptureEnabled = true
    var onBell: ((UUID) -> Void)?
    var onLinkOpenRequested: ((UUID, String) -> Void)?
    var onPasteConfirmationNeeded: ((PendingTerminalPaste) -> Void)?

    init(
        agentSecretStoreResolver: @escaping CredentialStoreResolver = {
            credentialStore(for: $0)
        }
    ) {
        self.agentSecretStoreResolver = agentSecretStoreResolver
        let saved = UserDefaults.standard.stringArray(forKey: "cleanStartupSessionIDs") ?? []
        cleanStartupSessions = Set(saved.compactMap(UUID.init(uuidString:)))
    }

    func applyAppearance(_ profile: TerminalAppearanceProfile, isDark: Bool? = nil) {
        appearanceProfile = profile
        if let isDark { usesDarkAppearance = isDark }
        let signpost = PerformanceSignposts.begin("AppearanceApply")
        for runtime in runtimes.values {
            runtime.appliedAppearance = TerminalAppearance.apply(
                profile,
                fontDelta: fontSizeDelta,
                dark: usesDarkAppearance,
                to: runtime.terminalView,
                previous: runtime.appliedAppearance
            )
        }
        PerformanceSignposts.end("AppearanceApply", signpost)
    }
    func changeFontSize(by delta: Double) {
        fontSizeDelta = min(10, max(-6, fontSizeDelta + delta)); applyAppearance(appearanceProfile)
    }
    func resetFontSize() { fontSizeDelta = 0; applyAppearance(appearanceProfile) }

    func setMetalRenderingEnabled(_ enabled: Bool) {
        for runtime in runtimes.values {
            (runtime.terminalView as? any FocusableTerminalSurface)?
                .setMetalRenderingEnabled(enabled)
        }
    }

    func configureManagedSSH(pool: CitadelConnectionPool? = nil,
                             credentialProvider: any SSHCredentialProviding,
                             hostKeyStore: any HostKeyStoring,
                             approvalHandler: any HostKeyApprovalHandling,
                             reconnectPolicy: ReconnectPolicy = .init()) {
        self.citadelPool = pool
        self.credentialProvider = credentialProvider; self.hostKeyStore = hostKeyStore
        self.approvalHandler = approvalHandler; self.reconnectPolicy = reconnectPolicy
    }

    func existingRuntime(for sessionID: UUID) -> TerminalRuntime? { runtimes[sessionID] }

    func runtime(for session: TerminalSession, host: HostProfile?, jumpHosts: [HostProfile] = [],
                 priority: RuntimeStartPriority = .interactive) -> TerminalRuntime {
        if let existing = runtimes[session.id] {
            promotePendingStart(session.id, to: priority)
            return existing
        }
        let requiresOpenSSH = switch session.launchIntent {
        case .textEditor, .remoteAgent: true
        case .loginShell: false
        }
        let selection = host.map {
            requiresOpenSSH
                ? TransportSelection(engine: .openSSH, reason: .requested)
                : TransportSelectionPolicy.select(
                    profile: $0,
                    jumpHosts: jumpHosts,
                    capability: .pty,
                    isCitadelAvailable: Self.citadelAvailable
                )
        }
        let managed = selection?.engine == .citadel
        let runtime = TerminalRuntime(sessionID: session.id, title: session.title, managed: managed,
                                      selection: selection, hostID: host?.id)
        runtime.session = session; runtime.host = host; runtime.jumpHosts = jumpHosts
        runtime.onStateChanged = { [weak self] id, state in
            self?.handleRuntimeStateChange(id, state: state)
            self?.onStateChanged?(id, state)
        }
        runtime.onTitle = { [weak self] id, title in self?.onTitleChanged?(id, title) }
        runtime.onDirectory = { [weak self] snapshot in self?.onDirectoryChanged?(snapshot) }
        runtime.onRemoteAgentSecretRequested = { [weak self] id, references in
            self?.provideRemoteAgentSecrets(references, to: id)
        }
        runtime.onRemoteAgentReady = { [weak self] id in self?.onRemoteAgentReady?(id) }
        configure(runtime.terminalView, runtime: runtime)
        runtimes[session.id] = runtime
        activityGeneration &+= 1
        if host == nil {
            start(runtime: runtime, session: session, host: host, jumpHosts: jumpHosts)
        } else {
            nextStartOrder &+= 1
            pendingStarts[session.id] = PendingStart(
                session: session, host: host, jumpHosts: jumpHosts,
                priority: priority, order: nextStartOrder
            )
            runtime.state = .connecting(stage: String(localized: "Queued"))
            drainPendingStarts()
        }
        return runtime
    }

    func state(for sessionID: UUID) -> TerminalRuntimeState { runtimes[sessionID]?.state ?? .idle }
    func currentDirectory(for sessionID: UUID) -> String? {
        runtimes[sessionID]?.confirmedDirectorySnapshot?.directory
    }
    func directoryState(for sessionID: UUID) -> TerminalRuntimeDirectoryState? {
        runtimes[sessionID]?.directoryState
    }
    func selection(for sessionID: UUID) -> TransportSelection? { runtimes[sessionID]?.transportSelection }
    func selectedText(for sessionID: UUID) -> String? { runtimes[sessionID]?.terminalView.getSelection() }
    func recentOutput(for sessionID: UUID, maximumBytes: Int = 24 * 1024) -> String? {
        guard maximumBytes > 0, let tail = runtimes[sessionID]?.recentOutputTail else { return nil }
        guard !tail.isEmpty else { return nil }
        var value = String(decoding: tail.suffix(maximumBytes), as: UTF8.self)
        if tail.count > maximumBytes, let firstNewline = value.firstIndex(of: "\n") {
            value.removeSubrange(value.startIndex...firstNewline)
        }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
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
            switch runtime.state {
            case .idle, .awaitingCredential, .awaitingHostTrust, .connecting, .reconnecting:
                runtime.state = state
            case .running, .stalled, .exited, .blocked, .failed:
                break
            }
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
        _ = runtime(for: session, host: host, jumpHosts: jumpHosts, priority: .interactive)
    }

    func restartWithoutStartupFiles(session: TerminalSession, host: HostProfile?, jumpHosts: [HostProfile] = []) {
        stop(session.id); cleanStartupSessions.insert(session.id); persistCleanStartupSessions()
        _ = runtime(for: session, host: host, jumpHosts: jumpHosts, priority: .interactive)
    }

    func stop(_ sessionID: UUID) {
        guard let runtime = runtimes.removeValue(forKey: sessionID) else { return }
        activityGeneration &+= 1
        pendingStarts.removeValue(forKey: sessionID)
        activeStarts.remove(sessionID)
        startupTimeoutTasks.removeValue(forKey: sessionID)?.cancel()
        onWillStop?(sessionID)
        runtime.stopping = true; runtime.connectionTask?.cancel(); runtime.retryTask?.cancel(); runtime.askPassBroker?.cancel()
        runtime.stabilityTask?.cancel(); runtime.stabilityTask = nil
        resetManagedIO(runtime)
        if let local = runtime.terminalView as? FocusableLocalProcessTerminalView {
            local.outputHandler = nil
            if local.process.running { local.terminate() }
        }
        let channel = runtime.channel, transport = runtime.transport
        Task { await channel?.close(); await transport?.disconnect() }
        // Clear the hosting container's identity, or a restart's updateNSView
        // pass can early-return against the dead view and leave a blank pane.
        (runtime.terminalView.superview as? RuntimeContainerView)?.detach()
        runtime.terminalView.removeFromSuperview(); runtimeDelegateStorage.removeValue(forKey: sessionID)
        drainPendingStarts()
    }

    func forget(_ sessionID: UUID) {
        stop(sessionID); cleanStartupSessions.remove(sessionID); persistCleanStartupSessions()
    }
    func stopAll(except sessionIDs: Set<UUID> = []) { for id in Set(runtimes.keys).subtracting(sessionIDs) { stop(id) } }

    /// Stops the durable remote process, not merely the local SSH attachment.
    /// A separate non-interactive SSH control connection avoids injecting a
    /// command into whichever full-screen CLI currently owns the PTY.
    func stopRemoteAgent(session: TerminalSession, host: HostProfile,
                         jumpHosts: [HostProfile] = []) async throws {
        guard case .remoteAgent(let launch) = session.launchIntent else {
            throw TaskShellError.processFailed(String(localized: "This terminal is not a remote Agent."))
        }
        let command = try RemoteAgentTerminalBootstrap.stopCommand(for: launch)
        var invocation = try OpenSSHInvocation.makeRemoteCommand(
            profile: host, jumpHosts: jumpHosts, command: command, allocateTTY: false
        )
        let broker: AskPassBroker?
        if let value = askPassBroker(for: host, jumpHosts: jumpHosts) {
            prepareAuthenticationArguments(
                &invocation.arguments,
                for: host,
                jumpHosts: jumpHosts
            )
            let askPass = try value.start()
            askPass.prepareOpenSSH(arguments: &invocation.arguments)
            invocation.environment.merge(askPass.variables(helperPath: askPassHelperPath())) { _, new in new }
            broker = value
        } else {
            broker = nil
        }
        defer { broker?.cancel() }

        let process = Process()
        let errorPipe = Pipe()
        process.executableURL = URL(fileURLWithPath: invocation.executable)
        process.arguments = invocation.arguments
        process.environment = mergedEnvironmentDictionary(invocation.environment)
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = errorPipe
        let status: Int32 = try await withCheckedThrowingContinuation { continuation in
            process.terminationHandler = { finished in
                continuation.resume(returning: finished.terminationStatus)
            }
            do { try process.run() }
            catch {
                process.terminationHandler = nil
                continuation.resume(throwing: error)
            }
        }
        guard status == 0 else {
            let detail = String(decoding: errorPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            throw TaskShellError.processFailed(
                detail.isEmpty
                    ? String(localized: "Could not stop the remote Agent.")
                    : detail
            )
        }
    }

    @discardableResult func send(_ text: String, to sessionID: UUID) -> Bool {
        guard let runtime = runtimes[sessionID], runtime.state == .running else { return false }
        send(Data(text.utf8), runtime: runtime); return true
    }

    /// ⌘K semantics: the form feed asks the shell to repaint its prompt, and
    /// the local `ESC[3J` drops scrollback in the view's emulator only — the
    /// PTY never sees it, so remote state is untouched.
    func clearTerminal(_ sessionID: UUID, dropScrollback: Bool, repaintPrompt: Bool) {
        guard let runtime = runtimes[sessionID] else { return }
        // Locally injected sequences must land after everything already
        // buffered, otherwise the clear would jump ahead of pending output.
        let action: @MainActor @Sendable () -> Void = { [weak self, weak runtime] in
            guard let self, let runtime else { return }
            if repaintPrompt { _ = self.send("\u{0C}", to: sessionID) }
            if dropScrollback {
                runtime.terminalView.getTerminal().feed(text: "\u{1B}[3J")
            }
        }
        if let local = runtime.terminalView as? FocusableLocalProcessTerminalView {
            local.pacer.enqueueBarrier(action)
        } else if let managed = runtime.terminalView as? FocusableManagedTerminalView {
            managed.pacer.enqueueBarrier(action)
        } else {
            action()
        }
    }

    func isAtBottom(_ sessionID: UUID) -> Bool {
        runtimes[sessionID]?.isAtBottom ?? true
    }

    func scrollToBottom(_ sessionID: UUID) {
        guard let runtime = runtimes[sessionID] else { return }
        runtime.terminalView.scroll(toPosition: 1)
        runtime.isAtBottom = true
    }

    private static var citadelAvailable: Bool {
        TransportSelectionPolicy.isCitadelSupportedOnCurrentOS
    }
    private func persistCleanStartupSessions() {
        UserDefaults.standard.set(cleanStartupSessions.map(\.uuidString).sorted(), forKey: "cleanStartupSessionIDs")
    }

    private func configure(_ view: TerminalView, runtime: TerminalRuntime) {
        view.nativeForegroundColor = NSColor(calibratedWhite: 0.82, alpha: 1)
        view.nativeBackgroundColor = NSColor(calibratedRed: 0.025, green: 0.029, blue: 0.036, alpha: 1)
        view.caretColor = .systemCyan
        let defaults = UserDefaults.standard
        runtime.appliedAppearance = TerminalAppearance.apply(
            appearanceProfile,
            fontDelta: fontSizeDelta,
            dark: usesDarkAppearance,
            to: view,
            previous: nil
        )
        TerminalChrome.hideScrollIndicators(in: view)
        view.linkReporting = .implicit
        let requestedMetal = defaults.object(forKey: "useMetal") == nil ? true : defaults.bool(forKey: "useMetal")
        if let surface = view as? any FocusableTerminalSurface {
            surface.activationHandler = { [weak runtime] id in runtime?.onActivate?(id) }
            surface.prefersMetal = requestedMetal && MetalRuntimeSupport.isAvailable
            surface.bellHandler = { [weak self, weak runtime] in
                guard let runtime else { return }
                self?.onBell?(runtime.sessionID)
            }
            surface.scrollHandler = { [weak runtime, weak view] position in
                guard let runtime else { return }
                let canScroll = view?.canScroll ?? false
                let atBottom = !canScroll || position >= 0.999
                if runtime.isAtBottom != atBottom { runtime.isAtBottom = atBottom }
            }
            surface.linkOpenHandler = { [weak self, weak runtime] link in
                guard let runtime else { return }
                self?.onLinkOpenRequested?(runtime.sessionID, link)
            }
            surface.pasteGuard = { [weak self, weak runtime] text, proceed in
                guard let self, let runtime, let onPasteConfirmationNeeded else { return false }
                let defaults = UserDefaults.standard
                let warningEnabled = defaults.object(forKey: "pasteWarningEnabled") == nil
                    || defaults.bool(forKey: "pasteWarningEnabled")
                let assessment = TerminalPastePolicy.assess(text, warningEnabled: warningEnabled)
                guard assessment.needsConfirmation else { return false }
                onPasteConfirmationNeeded(PendingTerminalPaste(
                    sessionID: runtime.sessionID,
                    text: text,
                    lineCount: assessment.lineCount,
                    byteCount: assessment.byteCount,
                    proceed: proceed
                ))
                return true
            }
        }
        if let local = view as? FocusableLocalProcessTerminalView {
            local.outputHandler = { [weak self, weak runtime] bytes in
                guard let self, let runtime else { return }
                // Everything first-output-only runs behind a plain latch: this
                // closure is on the main thread for every PTY chunk, and
                // `finishStartup` used to take the observation registrar lock
                // on every one of them long after startup had finished.
                if runtime.outputGate.consume() {
                    runtime.receivedOutput = true
                    runtime.firstOutputAt = .now
                    self.finishStartup(runtime.sessionID)
                }
                // Ring append: bounded memcpy, no per-chunk Data allocation.
                self.appendRecentOutput(bytes, runtime: runtime)
                if runtime.stalled, local.process.running {
                    runtime.state = .running
                }
                let captureOutput = self.shouldCaptureOutput?(runtime.sessionID) ?? (self.onOutput != nil)
                guard runtime.captureDiagnostics || captureOutput else { return }
                if runtime.captureDiagnostics { runtime.diagnosticTail.append(bytes) }
                if captureOutput { self.onOutput?(runtime.sessionID, Data(bytes)) }
            }
            let delegate = RuntimeDelegate(runtime: runtime, resizeHandler: { [weak self] columns, rows in
                self?.reportResizeIfNeeded(runtime: runtime, columns: columns, rows: rows)
            }, terminationHandler: { [weak self, weak runtime] exitCode in
                guard let self, let runtime else { return }
                let decoded = ProcessExitStatusDecoder.decode(exitCode)
                DispatchQueue.main.async { self.handleProcessTermination(runtime: runtime, exitCode: decoded) }
            })
            runtimeDelegateStorage[runtime.sessionID] = delegate
            local.processDelegate = delegate
        } else if let managed = view as? FocusableManagedTerminalView {
            managed.titleHandler = { [weak runtime] title in
                guard let runtime, !runtime.consumeRemoteAgentReadinessTitle(title),
                      runtime.title != title else { return }
                runtime.title = title
                runtime.session?.title = title
                runtime.onTitle?(runtime.sessionID, title)
            }
            managed.directoryHandler = { [weak runtime] path in
                guard let runtime, let snapshot = runtime.acceptCurrentDirectory(path) else { return }
                runtime.onDirectory?(snapshot)
            }
        }
    }

    @ObservationIgnored private var runtimeDelegateStorage: [UUID: RuntimeDelegate] = [:]

    private func startManaged(runtime: TerminalRuntime, session: TerminalSession,
                              host: HostProfile?, jumpHosts: [HostProfile]) {
        guard let host, let credentialProvider, let hostKeyStore, let approvalHandler,
              let view = runtime.terminalView as? FocusableManagedTerminalView else {
            runtime.state = .failed(String(localized: "Citadel is not configured for this connection.")); return
        }
        runtime.beginConnectionGeneration()
        runtime.connectionTask = Task { [weak self, weak runtime] in
            guard let self, let runtime else { return }
            var attempt = 0
            while !Task.isCancelled, !runtime.stopping {
                let transport: CitadelTransport
                if let citadelPool {
                    transport = CitadelTransport(pool: citadelPool)
                } else {
                    transport = CitadelTransport(
                        credentialProvider: credentialProvider,
                        hostKeyStore: hostKeyStore,
                        approvalHandler: approvalHandler
                    )
                }
                runtime.transport = transport
                do {
                    runtime.state = .connecting(stage: jumpHosts.isEmpty ? String(localized: "target") : String(localized: "jump chain"))
                    runtime.outputGate.reset()
                    try await transport.connect(configuration: .init(profile: host, jumpHosts: jumpHosts))
                    let terminal = view.getTerminal()
                    let pixelSize = view.convertToBacking(view.bounds).size
                    let size = TerminalSize(columns: max(terminal.cols, 2), rows: max(terminal.rows, 2),
                                            pixelWidth: Int(pixelSize.width), pixelHeight: Int(pixelSize.height))
                    let channel = try await transport.openPTY(size: size, environment: managedEnvironment())
                    resetManagedIO(runtime)
                    runtime.channel = channel
                    view.sendHandler = { [weak self, weak runtime] data in
                        guard let self, let runtime else { return }
                        self.enqueueManagedInput(data, channel: channel, runtime: runtime)
                    }
                    view.resizeHandler = { columns, rows, width, height in
                        self.reportResizeIfNeeded(runtime: runtime, columns: columns, rows: rows)
                        self.enqueueManagedResize(
                            .init(columns: columns, rows: rows, pixelWidth: width, pixelHeight: height),
                            channel: channel,
                            runtime: runtime
                        )
                    }
                    runtime.state = .running
                    runtime.lastConnectedAt = .now; runtime.lastDisconnectReason = nil
                    let connectedAt = ContinuousClock.now
                    var resetReconnectBudget = false
                    if let directory = runtime.currentDirectory ?? runtime.session?.directoryIntent ?? session.directoryIntent {
                        let command = ShellQuoting.directoryRestoreCommand(directory)
                            + " || printf '%s\\n' 'SunShell could not restore the saved directory.' >&2\n"
                        try await channel.send(Data(command.utf8))
                    }
                    for try await data in channel.output {
                        guard !Task.isCancelled else { break }
                        if !resetReconnectBudget,
                           connectedAt.duration(to: .now) >= .seconds(5) {
                            attempt = 0
                            runtime.reconnectAttempt = 0
                            resetReconnectBudget = true
                        }
                        if runtime.outputGate.consume() {
                            runtime.receivedOutput = true
                            runtime.firstOutputAt = .now
                        }
                        self.appendRecentOutput(data, runtime: runtime)
                        if self.shouldCaptureOutput?(runtime.sessionID) ?? (self.onOutput != nil) {
                            self.onOutput?(runtime.sessionID, data)
                        }
                        if !view.feedOutput(data) {
                            await view.pacer.waitUntilBelowLowWatermark()
                            try Task.checkCancellation()
                        }
                    }
                    if connectedAt.duration(to: .now) >= .seconds(5) {
                        attempt = 0
                        runtime.reconnectAttempt = 0
                    }
                    resetManagedIO(runtime)
                    await channel.close()
                    if runtime.stopping {
                        await transport.disconnect()
                        return
                    }
                    await transport.disconnectAndInvalidate()
                    throw TaskShellError.processFailed("The SSH transport closed unexpectedly.")
                } catch is CancellationError {
                    resetManagedIO(runtime)
                    await transport.disconnect()
                    if !Task.isCancelled, !runtime.stopping {
                        runtime.beginConnectionGeneration()
                        runtime.state = .failed(String(localized: "Connection cancelled."))
                    }
                    return
                } catch let error as TaskShellError {
                    resetManagedIO(runtime)
                    await transport.disconnectAndInvalidate()
                    guard !Task.isCancelled, !runtime.stopping else { return }
                    runtime.beginConnectionGeneration()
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
                    resetManagedIO(runtime)
                    await transport.disconnectAndInvalidate()
                    guard !Task.isCancelled, !runtime.stopping else { return }
                    runtime.beginConnectionGeneration()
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
                              host: HostProfile?, jumpHosts: [HostProfile],
                              beginsConnectionGeneration: Bool = true) {
        guard let view = runtime.terminalView as? FocusableLocalProcessTerminalView else { return }
        if beginsConnectionGeneration { runtime.beginConnectionGeneration() }
        let launch: (String, [String], String?, String?, [String]?)
        let isSSH: Bool
        switch session.kind {
        case .ssh:
            isSSH = true
            guard let host else {
                runtime.state = .failed(String(localized: "The connection referenced by this SSH session no longer exists.")); return
            }
            var invocation: OpenSSHInvocation
            do {
                switch session.launchIntent {
                case .loginShell:
                    runtime.remoteAgentReadinessTitle = nil
                    runtime.remoteAgentSecretReadinessTitle = nil
                    runtime.remoteAgentSecretReferences.removeAll(keepingCapacity: false)
                    runtime.remoteAgentSecretInputFailed = false
                    runtime.remoteAgentReady = false
                    invocation = try OpenSSHInvocation.make(profile: host, jumpHosts: jumpHosts,
                                                            directoryIntent: session.directoryIntent)
                case .textEditor(let path):
                    invocation = try OpenSSHInvocation.makeRemoteCommand(
                        profile: host,
                        jumpHosts: jumpHosts,
                        command: ShellQuoting.preferredTextEditorExecCommand(path),
                        allocateTTY: true
                    )
                case .remoteAgent(let agentLaunch):
                    let bootstrap = try RemoteAgentTerminalBootstrap.make(launch: agentLaunch)
                    runtime.remoteAgentReadinessTitle = bootstrap.readinessTitle
                    runtime.remoteAgentSecretReadinessTitle = bootstrap.secretReadinessTitle
                    runtime.remoteAgentSecretReferences = bootstrap.orderedSecretReferences
                    runtime.remoteAgentSecretInputFailed = false
                    runtime.remoteAgentReady = false
                    invocation = try OpenSSHInvocation.makeRemoteCommand(
                        profile: host,
                        jumpHosts: jumpHosts,
                        command: bootstrap.remoteCommand,
                        allocateTTY: true
                    )
                }
            }
            catch { runtime.state = .failed(error.localizedDescription); return }
            runtime.askPassBroker?.cancel(); runtime.askPassBroker = nil
            if let broker = askPassBroker(for: host, jumpHosts: jumpHosts) {
                do {
                    prepareAuthenticationArguments(
                        &invocation.arguments,
                        for: host,
                        jumpHosts: jumpHosts
                    )
                    let askPass = try broker.start()
                    askPass.prepareOpenSSH(arguments: &invocation.arguments)
                    invocation.environment.merge(askPass.variables(helperPath: askPassHelperPath())) { _, new in new }
                    runtime.askPassBroker = broker
                } catch { runtime.state = .failed(error.localizedDescription); return }
            }
            launch = (invocation.executable, invocation.arguments, "ssh", nil, mergedEnvironment(invocation.environment))
        case .local:
            isSSH = false
            if session.isRemoteAgent {
                runtime.state = .failed(String(localized: "Remote Agents require an SSH connection."))
                return
            }
            let shell = UserDefaults.standard.string(forKey: "defaultShell").flatMap { $0.isEmpty ? nil : $0 }
                ?? ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"
            let workingDirectory = session.directoryIntent ?? FileManager.default.homeDirectoryForCurrentUser.path
            let shellName = URL(fileURLWithPath: shell).lastPathComponent
            let cleanStartup = cleanStartupSessions.contains(session.id)
            let arguments: [String]
            switch session.launchIntent {
            case .textEditor(let path):
                arguments = ["-lc", ShellQuoting.preferredTextEditorExecCommand(path)]
                let editorShell = ["bash", "sh", "zsh"].contains(shellName) ? shell : "/bin/zsh"
                launch = (editorShell, arguments, "editor", workingDirectory, localTerminalEnvironment())
            case .loginShell:
                if cleanStartup && shellName == "zsh" { arguments = ["-f", "-l"] }
                else if cleanStartup && shellName == "bash" { arguments = ["--noprofile", "--norc", "-l"] }
                else { arguments = ["-l"] }
                launch = (shell, arguments, "-" + shellName, workingDirectory, localTerminalEnvironment())
            case .remoteAgent:
                runtime.state = .failed(String(localized: "Remote Agents require an SSH connection."))
                return
            }
        }
        runtime.diagnosticTail.removeAll()
        runtime.receivedOutput = false
        runtime.outputGate.reset()
        runtime.captureDiagnostics = isSSH
        runtime.connectionWasStable = false
        runtime.firstOutputAt = nil
        runtime.reconnectCancelled = false
        runtime.state = runtime.remoteAgentReadinessTitle == nil
            ? .running
            : .connecting(stage: String(localized: "Starting remote Agent"))
        runtime.processLaunchGeneration &+= 1
        let launchGeneration = runtime.processLaunchGeneration
        view.startProcess(executable: launch.0, args: launch.1, environment: launch.4,
                          execName: launch.2, currentDirectory: launch.3)
        if isSSH {
            runtime.lastConnectedAt = .now
            scheduleSSHStabilityCheck(runtime: runtime, launchGeneration: launchGeneration, after: 5)
        }
        if !isSSH, !cleanStartupSessions.contains(session.id) {
            scheduleStartupHealthCheck(runtime: runtime, launchGeneration: launchGeneration)
        }
    }

    private func start(runtime: TerminalRuntime, session: TerminalSession,
                       host: HostProfile?, jumpHosts: [HostProfile]) {
        if runtime.transportSelection?.engine == .citadel {
            startManaged(runtime: runtime, session: session, host: host, jumpHosts: jumpHosts)
        } else {
            startProcess(runtime: runtime, session: session, host: host, jumpHosts: jumpHosts)
        }
    }

    private func promotePendingStart(_ sessionID: UUID, to priority: RuntimeStartPriority) {
        guard var pending = pendingStarts[sessionID], priority > pending.priority else { return }
        pending.priority = priority
        pendingStarts[sessionID] = pending
        drainPendingStarts()
    }

    private func drainPendingStarts() {
        while activeStarts.count < Self.maximumConcurrentRestores,
              let next = pendingStarts.max(by: { lhs, rhs in
                  if lhs.value.priority == rhs.value.priority {
                      return lhs.value.order > rhs.value.order
                  }
                  return lhs.value.priority < rhs.value.priority
              }) {
            let sessionID = next.key
            let pending = next.value
            pendingStarts.removeValue(forKey: sessionID)
            guard let runtime = runtimes[sessionID], !runtime.stopping else { continue }
            activeStarts.insert(sessionID)
            start(runtime: runtime, session: pending.session,
                  host: pending.host, jumpHosts: pending.jumpHosts)
            guard activeStarts.contains(sessionID) else { continue }
            startupTimeoutTasks[sessionID]?.cancel()
            startupTimeoutTasks[sessionID] = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(10))
                guard !Task.isCancelled else { return }
                self?.finishStartup(sessionID)
            }
        }
    }

    private func handleRuntimeStateChange(_ sessionID: UUID, state: TerminalRuntimeState) {
        activityGeneration &+= 1
        switch state {
        case .running:
            guard let runtime = runtimes[sessionID] else { return }
            if runtime.transportSelection?.engine == .openSSH,
               runtime.hostID != nil, runtime.firstOutputAt == nil {
                return
            }
            finishStartup(sessionID)
        case .stalled, .exited, .blocked, .failed:
            finishStartup(sessionID)
        case .idle, .awaitingCredential, .awaitingHostTrust, .connecting, .reconnecting:
            break
        }
    }

    private func finishStartup(_ sessionID: UUID) {
        guard activeStarts.remove(sessionID) != nil else { return }
        startupTimeoutTasks.removeValue(forKey: sessionID)?.cancel()
        drainPendingStarts()
    }

    private func appendRecentOutput(_ data: Data, runtime: TerminalRuntime) {
        guard recentOutputCaptureEnabled, !data.isEmpty else { return }
        runtime.recentOutputTail.append(data)
    }

    private func appendRecentOutput(_ bytes: ArraySlice<UInt8>, runtime: TerminalRuntime) {
        guard recentOutputCaptureEnabled, !bytes.isEmpty else { return }
        runtime.recentOutputTail.append(bytes)
    }

    private func handleProcessTermination(runtime: TerminalRuntime, exitCode: Int32?) {
        runtime.askPassBroker?.cancel(); runtime.askPassBroker = nil
        guard !runtime.stopping else { return }
        guard !runtime.remoteAgentSecretInputFailed else { return }
        guard runtime.hostID != nil, let session = runtime.session else {
            if case .stalled = runtime.state { return }
            runtime.state = .exited(exitCode); return
        }
        runtime.beginConnectionGeneration()
        if case .textEditor = session.launchIntent {
            runtime.state = .exited(exitCode)
            return
        }
        if exitCode == 0 { runtime.state = .exited(exitCode); return }
        let output = String(decoding: runtime.diagnosticTail.contents, as: UTF8.self)
        if session.isRemoteAgent, !runtime.remoteAgentReady,
           let failure = RemoteAgentTerminalFailureClassifier.classify(output: output) {
            runtime.retryTask?.cancel()
            runtime.retryTask = nil
            runtime.reconnectCancelled = true
            runtime.remoteAgentReadinessTitle = nil
            runtime.remoteAgentSecretReadinessTitle = nil
            runtime.remoteAgentSecretReferences.removeAll(keepingCapacity: false)
            runtime.captureDiagnostics = false
            runtime.diagnosticTail.removeAll()
            runtime.lastDisconnectReason = failure.reason
            runtime.state = .failed(failure.reason)
            return
        }
        let kind = OpenSSHRuntimeFailureClassifier.classify(
            output: output, exitStatus: exitCode, connectionWasStable: runtime.connectionWasStable
        )
        let reason = diagnosticReason(kind: kind, output: output, exitCode: exitCode)
        runtime.lastDisconnectReason = reason
        if case .remoteAgent(let launch) = session.launchIntent,
           case .direct = launch.persistence {
            runtime.state = .failed(
                String(localized: "The non-durable remote Agent disconnected and was not restarted. Restart it explicitly to avoid replaying work.")
            )
            return
        }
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
                              jumpHosts: runtime.jumpHosts, beginsConnectionGeneration: false)
        }
    }

    private func send(_ data: Data, runtime: TerminalRuntime) {
        if let local = runtime.terminalView as? FocusableLocalProcessTerminalView {
            local.send(source: local, data: Array(data)[...])
        } else if let managed = runtime.terminalView as? FocusableManagedTerminalView {
            managed.sendProgrammatic(data)
        }
    }

    private func provideRemoteAgentSecrets(
        _ references: [AgentSecretReference],
        to sessionID: UUID
    ) {
        guard let runtime = runtimes[sessionID], !runtime.stopping,
              runtime.remoteAgentReadinessTitle != nil else { return }
        do {
            var payload = try RemoteAgentTerminalSecretPayload.make(
                references: references,
                storeResolver: agentSecretStoreResolver
            )
            defer {
                payload.resetBytes(in: payload.startIndex..<payload.endIndex)
                payload.removeAll(keepingCapacity: false)
            }
            send(payload, runtime: runtime)
        } catch {
            runtime.remoteAgentSecretInputFailed = true
            runtime.remoteAgentSecretReferences.removeAll(keepingCapacity: false)
            runtime.remoteAgentReadinessTitle = nil
            runtime.remoteAgentSecretReadinessTitle = nil
            runtime.captureDiagnostics = false
            runtime.diagnosticTail.removeAll()
            runtime.state = .failed(error.localizedDescription)
            if let local = runtime.terminalView as? FocusableLocalProcessTerminalView,
               local.process.running {
                local.terminate()
            }
        }
    }

    /// SwiftTerm reports input synchronously and in order. Appending it before
    /// creating an async drain preserves that order and collapses bursts (paste,
    /// key repeat) into far fewer actor hops than one unstructured Task per key.
    private func enqueueManagedInput(_ data: Data, channel: any PTYChannel,
                                     runtime: TerminalRuntime) {
        guard !data.isEmpty, !runtime.stopping else { return }
        runtime.pendingManagedInput.append(data)
        guard runtime.managedInputTask == nil else { return }
        let generation = runtime.managedIOGeneration
        runtime.managedInputTask = Task { @MainActor [weak runtime] in
            guard let runtime else { return }
            while !Task.isCancelled, !runtime.stopping,
                  runtime.managedIOGeneration == generation,
                  !runtime.pendingManagedInput.isEmpty {
                let payload = runtime.pendingManagedInput
                runtime.pendingManagedInput.removeAll(keepingCapacity: true)
                do { try await channel.send(payload) }
                catch {
                    if runtime.managedIOGeneration == generation {
                        runtime.pendingManagedInput.removeAll(keepingCapacity: true)
                    }
                    if !Task.isCancelled, !runtime.stopping,
                       runtime.managedIOGeneration == generation {
                        await channel.close()
                    }
                    break
                }
            }
            if runtime.managedIOGeneration == generation { runtime.managedInputTask = nil }
        }
    }

    /// Window animations and split drags can emit dozens of size callbacks per
    /// frame. Keep only the newest size and send at most once per display frame.
    private func enqueueManagedResize(_ size: TerminalSize, channel: any PTYChannel,
                                      runtime: TerminalRuntime) {
        guard !runtime.stopping else { return }
        runtime.pendingManagedResize = size
        guard runtime.managedResizeTask == nil else { return }
        let generation = runtime.managedIOGeneration
        runtime.managedResizeTask = Task { @MainActor [weak runtime] in
            guard let runtime else { return }
            while !Task.isCancelled, !runtime.stopping,
                  runtime.managedIOGeneration == generation {
                try? await Task.sleep(for: .milliseconds(16))
                guard !Task.isCancelled, runtime.managedIOGeneration == generation,
                      let size = runtime.pendingManagedResize else { break }
                runtime.pendingManagedResize = nil
                do { try await channel.resize(size) }
                catch {
                    if !Task.isCancelled, !runtime.stopping,
                       runtime.managedIOGeneration == generation {
                        await channel.close()
                    }
                    break
                }
                if runtime.pendingManagedResize == nil { break }
            }
            if runtime.managedIOGeneration == generation { runtime.managedResizeTask = nil }
        }
    }

    private func reportResizeIfNeeded(runtime: TerminalRuntime, columns: Int, rows: Int) {
        let size = (columns: columns, rows: rows)
        guard runtime.lastReportedSize?.columns != size.columns
                || runtime.lastReportedSize?.rows != size.rows else { return }
        runtime.lastReportedSize = size
        if shouldCaptureOutput?(runtime.sessionID) ?? (onResize != nil) {
            onResize?(runtime.sessionID, columns, rows)
        }
    }

    private func resetManagedIO(_ runtime: TerminalRuntime) {
        runtime.managedIOGeneration &+= 1
        runtime.managedInputTask?.cancel(); runtime.managedInputTask = nil
        runtime.managedResizeTask?.cancel(); runtime.managedResizeTask = nil
        runtime.pendingManagedInput.removeAll(keepingCapacity: false)
        runtime.pendingManagedResize = nil
        runtime.lastReportedSize = nil
        if let view = runtime.terminalView as? FocusableManagedTerminalView {
            view.sendHandler = nil
            view.resizeHandler = nil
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

    private func scheduleStartupHealthCheck(runtime: TerminalRuntime, launchGeneration: UInt) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak runtime] in
            guard let runtime, runtime.processLaunchGeneration == launchGeneration,
                  runtime.state == .running else { return }
            if !runtime.receivedOutput {
                runtime.state = .stalled(String(localized: "Shell startup appears blocked by a startup file or protected path."))
            }
        }
    }

    /// Bounded, cancellable stability probe. The old self-rescheduling
    /// main-queue timer polled silent SSH sessions at 2 Hz forever; this task
    /// stops at the cap and treats uninterrupted uptime as stability.
    private static let stabilityPollCap: Duration = .seconds(60)

    private func scheduleSSHStabilityCheck(runtime: TerminalRuntime, launchGeneration: UInt,
                                            after delay: TimeInterval) {
        runtime.stabilityTask?.cancel()
        runtime.stabilityTask = Task { [weak runtime] in
            try? await Task.sleep(for: .seconds(delay))
            let deadline = ContinuousClock.now + Self.stabilityPollCap
            while !Task.isCancelled {
                guard let runtime, runtime.processLaunchGeneration == launchGeneration,
                      runtime.state == .running, !runtime.stopping else { return }
                if let firstOutputAt = runtime.firstOutputAt,
                   firstOutputAt.duration(to: .now) >= .seconds(1) { break }
                if ContinuousClock.now >= deadline { break }
                try? await Task.sleep(for: .milliseconds(500))
            }
            guard !Task.isCancelled, let runtime,
                  runtime.processLaunchGeneration == launchGeneration,
                  runtime.state == .running, !runtime.stopping else { return }
            runtime.connectionWasStable = true
            runtime.captureDiagnostics = false
            runtime.diagnosticTail.removeAll()
            runtime.reconnectAttempt = 0
            runtime.lastDisconnectReason = nil
            runtime.stabilityTask = nil
        }
    }

    private func mergedEnvironment(_ overrides: [String: String]) -> [String]? {
        mergedEnvironmentDictionary(overrides).map { "\($0.key)=\($0.value)" }
    }

    private func mergedEnvironmentDictionary(_ overrides: [String: String]) -> [String: String] {
        let inherited = ProcessInfo.processInfo.environment
        var result: [String: String] = [:]
        for key in ["HOME", "USER", "LOGNAME", "SHELL", "TMPDIR", "SSH_AUTH_SOCK", "DISPLAY",
                    "LANG", "LC_ALL", "LC_CTYPE", "LC_COLLATE", "LC_MESSAGES", "LC_MONETARY",
                    "LC_NUMERIC", "LC_TIME"] {
            if let value = inherited[key], !value.isEmpty { result[key] = value }
        }
        result["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        result.merge(managedEnvironment()) { _, new in new }
        result.merge(overrides) { _, new in new }
        if result["LANG"] == nil { result["LANG"] = "en_US.UTF-8" }
        return result
    }

    private func managedEnvironment() -> [String: String] {
        ["TERM": "xterm-256color", "COLORTERM": "truecolor", "TERM_PROGRAM": "SunShell", "TERM_PROGRAM_VERSION": "1.0.3"]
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

    private func askPassBroker(
        for host: HostProfile,
        jumpHosts: [HostProfile]
    ) -> AskPassBroker? {
        if let credentialProvider, let approvalHandler {
            let responder = OpenSSHAskPassResponder(
                target: host,
                jumpHosts: jumpHosts,
                credentialProvider: credentialProvider,
                hostKeyApprovalHandler: approvalHandler
            )
            return AskPassBroker(secretID: nil, promptResponder: responder)
        }
        guard let secretID = host.authentication.secretID else { return nil }
        return AskPassBroker(
            secretID: secretID,
            secretStore: credentialStore(for: host.authentication.secretStorage)
        )
    }

    private func prepareAuthenticationArguments(
        _ arguments: inout [String],
        for host: HostProfile,
        jumpHosts: [HostProfile]
    ) {
        arguments.insert(
            contentsOf: OpenSSHArguments.authenticationArguments(
                profile: host,
                jumpHosts: jumpHosts
            ),
            at: 0
        )
    }
}

@MainActor
private final class RuntimeDelegate: NSObject, SunShellLocalProcessTerminalDelegate {
    weak var runtime: TerminalRuntime?
    let resizeHandler: (Int, Int) -> Void
    let terminationHandler: (Int32?) -> Void
    init(runtime: TerminalRuntime, resizeHandler: @escaping (Int, Int) -> Void,
         terminationHandler: @escaping (Int32?) -> Void) {
        self.runtime = runtime; self.resizeHandler = resizeHandler; self.terminationHandler = terminationHandler
    }
    func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
        resizeHandler(newCols, newRows)
    }
    func setTerminalTitle(source: TerminalView, title: String) {
        guard let runtime, !runtime.consumeRemoteAgentReadinessTitle(title),
              runtime.title != title else { return }
        runtime.title = title
        runtime.session?.title = title
        runtime.onTitle?(runtime.sessionID, title)
    }
    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {
        guard let runtime, let snapshot = runtime.acceptCurrentDirectory(directory) else { return }
        runtime.onDirectory?(snapshot)
    }
    func processTerminated(source: TerminalView, exitCode: Int32?) {
        // Report the exit only after the emulator has seen the process's final
        // output, so a shell's parting bytes are not dropped on teardown.
        guard let view = source as? FocusableLocalProcessTerminalView else {
            terminationHandler(exitCode)
            return
        }
        view.pacer.enqueueBarrier { [terminationHandler] in
            terminationHandler(exitCode)
        }
    }
}

private final class RuntimeDividerOverlayView: NSView {
    var edges: TerminalDividerEdges = [] { didSet { needsDisplay = true } }
    var fillColor = NSColor.clear { didSet { needsDisplay = true } }
    var lineColor = NSColor.separatorColor { didSet { needsDisplay = true } }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard !edges.isEmpty else { return }

        let eraser = NSBezierPath()
        let divider = NSBezierPath()
        if edges.contains(.trailing) {
            let x = bounds.maxX - 1
            eraser.move(to: CGPoint(x: x, y: bounds.minY))
            eraser.line(to: CGPoint(x: x, y: bounds.maxY))
            divider.move(to: CGPoint(x: x, y: bounds.minY + 5))
            divider.line(to: CGPoint(x: x, y: bounds.maxY - 5))
        }
        if edges.contains(.bottom) {
            let y = bounds.minY + 1
            eraser.move(to: CGPoint(x: bounds.minX, y: y))
            eraser.line(to: CGPoint(x: bounds.maxX, y: y))
            divider.move(to: CGPoint(x: bounds.minX + 5, y: y))
            divider.line(to: CGPoint(x: bounds.maxX - 5, y: y))
        }
        eraser.lineWidth = 2
        fillColor.setStroke()
        eraser.stroke()
        divider.lineWidth = 1
        divider.setLineDash([3, 4], count: 2, phase: 0)
        lineColor.setStroke()
        divider.stroke()
    }
}

final class RuntimeContainerView: NSView {
    weak var terminalView: NSView?
    private(set) var sessionID: UUID?
    private(set) var attachmentCount = 0
    private(set) var detachmentCount = 0
    private(set) var committedResizeCount = 0
    private var contentVisible = true
    private weak var resizeCoordinator: TerminalInteractiveResizeCoordinator?
    private var coordinatedResizeActive = false
    private var windowResizeActive = false
    private let dividerOverlay = RuntimeDividerOverlayView(frame: .zero)

    override var allowsVibrancy: Bool { false }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        configureCompositingLayer()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        configureCompositingLayer()
    }

    private func configureCompositingLayer() {
        alphaValue = 1
        wantsLayer = true
        layer?.masksToBounds = true
        layer?.opacity = 1
        layer?.allowsGroupOpacity = false
    }

    override func layout() {
        super.layout()
        if inLiveResize, !windowResizeActive {
            setWindowResizeActive(true)
        }
        layoutTerminalSurface()
        if let terminalView, dividerOverlay.frame != terminalView.bounds {
            dividerOverlay.frame = terminalView.bounds
        }
    }

    override func viewWillStartLiveResize() {
        super.viewWillStartLiveResize()
        setWindowResizeActive(true)
    }

    override func viewDidEndLiveResize() {
        super.viewDidEndLiveResize()
        setWindowResizeActive(false)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil, windowResizeActive {
            setWindowResizeActive(false)
        }
    }

    func setResizeCoordinator(_ coordinator: TerminalInteractiveResizeCoordinator?) {
        guard resizeCoordinator !== coordinator else { return }
        resizeCoordinator?.unregister(self)
        resizeCoordinator = coordinator
        coordinator?.register(self)
    }

    func setCoordinatedResizeActive(_ active: Bool) {
        guard coordinatedResizeActive != active else { return }
        let wasResizing = isInteractiveResizeActive
        coordinatedResizeActive = active
        interactiveResizeStateDidChange(wasResizing: wasResizing)
    }

    func configureDivider(edges: TerminalDividerEdges, fillColor: NSColor, lineColor: NSColor) {
        dividerOverlay.edges = edges
        dividerOverlay.fillColor = fillColor
        dividerOverlay.lineColor = lineColor
        dividerOverlay.isHidden = edges.isEmpty
    }

    func setContentVisible(_ visible: Bool) {
        guard contentVisible != visible else { return }
        contentVisible = visible
        terminalView?.isHidden = !visible
        if let surface = terminalView as? any FocusableTerminalSurface {
            surface.displaySuppressed = !visible
        }
    }

    func attach(_ view: NSView, sessionID: UUID? = nil) {
        if terminalView === view, self.sessionID == sessionID, view.superview === self {
            layoutTerminalSurface()
            return
        }
        if terminalView !== view || self.sessionID != sessionID {
            detach()
            self.sessionID = sessionID
            terminalView = view
        }
        view.isHidden = !contentVisible
        if let surface = view as? any FocusableTerminalSurface {
            surface.displaySuppressed = !contentVisible
        }
        if view.superview !== self {
            PerformanceSignposts.event("TerminalAttach")
            attachmentCount += 1
            view.removeFromSuperview()
            addSubview(view)
        }
        if dividerOverlay.superview !== view {
            dividerOverlay.removeFromSuperview()
            view.addSubview(dividerOverlay, positioned: .above, relativeTo: nil)
        }
        if view.frame.size == .zero || !isInteractiveResizeActive {
            commitTerminalFrameIfNeeded()
        } else {
            alignFrozenTerminalToTopLeading()
        }
    }

    func detach() {
        dividerOverlay.removeFromSuperview()
        if let terminalView, terminalView.superview === self {
            PerformanceSignposts.event("TerminalDetach")
            detachmentCount += 1
            terminalView.removeFromSuperview()
        }
        terminalView = nil
        sessionID = nil
    }

    private var isInteractiveResizeActive: Bool {
        coordinatedResizeActive || windowResizeActive
    }

    private func setWindowResizeActive(_ active: Bool) {
        guard windowResizeActive != active else { return }
        let wasResizing = isInteractiveResizeActive
        windowResizeActive = active
        if active, !wasResizing {
            PerformanceSignposts.event("ResizeFreeze")
        }
        interactiveResizeStateDidChange(wasResizing: wasResizing)
    }

    private func interactiveResizeStateDidChange(wasResizing: Bool) {
        if isInteractiveResizeActive {
            if !wasResizing {
                alignFrozenTerminalToTopLeading()
            }
        } else if wasResizing {
            commitTerminalFrameIfNeeded()
        }
    }

    private func layoutTerminalSurface() {
        if isInteractiveResizeActive {
            alignFrozenTerminalToTopLeading()
        } else {
            commitTerminalFrameIfNeeded()
        }
    }

    /// Keep the top-left terminal cell stable while the container changes.
    /// Only the origin moves; SwiftTerm's frame size (and therefore its grid)
    /// remains untouched.
    private func alignFrozenTerminalToTopLeading() {
        guard let terminalView else { return }
        let origin = CGPoint(
            x: bounds.minX,
            y: bounds.maxY - terminalView.frame.height
        )
        guard terminalView.frame.origin != origin else { return }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0
            context.allowsImplicitAnimation = false
            terminalView.setFrameOrigin(origin)
        }
    }

    private func commitTerminalFrameIfNeeded() {
        guard let terminalView, terminalView.frame != bounds else { return }
        let sizeChanged = terminalView.frame.size != bounds.size
        let signpost = PerformanceSignposts.begin("ResizeCommit")
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0
            context.allowsImplicitAnimation = false
            terminalView.frame = bounds
        }
        if dividerOverlay.frame != terminalView.bounds {
            dividerOverlay.frame = terminalView.bounds
        }
        if sizeChanged {
            committedResizeCount += 1
        }
        PerformanceSignposts.end("ResizeCommit", signpost)
    }
}

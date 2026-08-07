import AppKit
import Observation
import SwiftUI
@preconcurrency import SwiftTerm
import TaskShellCore
import UniformTypeIdentifiers

final class ReadOnlyRecordingTerminalView: TerminalView, @preconcurrency TerminalViewDelegate {
    override init(frame: CGRect) {
        super.init(frame: frame); terminalDelegate = self
        nativeForegroundColor = NSColor(calibratedWhite: 0.84, alpha: 1)
        nativeBackgroundColor = NSColor(calibratedRed: 0.025, green: 0.029, blue: 0.036, alpha: 1)
        caretColor = .clear
        TerminalAppearance.apply(.default, fontDelta: 0, to: self)
        linkReporting = .implicit
    }
    required init?(coder: NSCoder) { nil }
    func send(source: TerminalView, data: ArraySlice<UInt8>) {}
    func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {}
    func setTerminalTitle(source: TerminalView, title: String) {}
    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
    func scrolled(source: TerminalView, position: Double) {}
    func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
}

@MainActor @Observable
final class RecordingPlaybackController {
    private(set) var terminalView = ReadOnlyRecordingTerminalView(frame: .zero)
    private(set) var document: AsciicastDocument?
    private(set) var position: TimeInterval = 0
    private(set) var isPlaying = false
    private(set) var isLoading = false
    var speed = 1.0
    var followsCursor = true {
        didSet { if followsCursor { terminalView.scrollTo(row: .max) } }
    }
    var error: String?
    private var playbackTask: Task<Void, Never>?
    private var seekTask: Task<Void, Never>?
    private var nextEventIndex = 0
    private var appearanceProfile = TerminalAppearanceProfile.default
    private var usesDarkAppearance = false

    var duration: TimeInterval { document?.events.last?.time ?? 0 }

    func applyAppearance(_ profile: TerminalAppearanceProfile, isDark: Bool) {
        appearanceProfile = profile
        usesDarkAppearance = isDark
        TerminalAppearance.apply(profile, fontDelta: 0, dark: isDark, to: terminalView)
        terminalView.caretColor = .clear
    }

    func load(_ url: URL) {
        pause(); seekTask?.cancel(); isLoading = true; error = nil
        seekTask = Task {
            do {
                let value = try await Task.detached { try AsciicastDocument.read(from: url) }.value
                guard !Task.isCancelled else { return }
                document = value; replaceTerminal(); position = 0; nextEventIndex = 0; isLoading = false
                play()
            } catch {
                guard !Task.isCancelled else { return }
                isLoading = false; self.error = error.localizedDescription
            }
        }
    }

    func togglePlayback() { isPlaying ? pause() : play() }

    func play() {
        guard let document, !isPlaying else { return }
        if position >= duration { replaceTerminal(); position = 0; nextEventIndex = 0 }
        isPlaying = true
        playbackTask = Task {
            let events = document.events
            var index = min(nextEventIndex, events.endIndex)
            while index < events.endIndex, !Task.isCancelled {
                let event = events[index]
                let delay = max(0, (event.time - position) / max(speed, 0.1))
                if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
                guard !Task.isCancelled else { break }
                apply(event); position = event.time; index += 1; nextEventIndex = index
                if index.isMultiple(of: 128) { await Task.yield() }
            }
            if !Task.isCancelled {
                isPlaying = false
                await Task.yield()
                await refreshFollowedViewport()
            }
        }
    }

    func pause() { playbackTask?.cancel(); playbackTask = nil; isPlaying = false }

    func cancel() {
        pause(); seekTask?.cancel(); seekTask = nil
    }

    func restart() { seek(to: 0, resumePlayback: false) }

    func jumpToEnd() { seek(to: duration, resumePlayback: false) }

    func setSpeed(_ value: Double) {
        let resume = isPlaying; pause(); speed = value; if resume { play() }
    }

    func seek(to requested: TimeInterval, resumePlayback: Bool? = nil) {
        guard let document else { return }
        let resume = resumePlayback ?? isPlaying
        pause(); seekTask?.cancel()
        let target = min(max(0, requested), duration)
        seekTask = Task {
            replaceTerminal(); nextEventIndex = 0
            var outputParts: [String] = []
            var outputBytes = 0
            let endIndex = eventIndex(after: target, in: document.events)
            for index in 0..<endIndex {
                guard !Task.isCancelled else { return }
                let event = document.events[index]
                switch event.kind {
                case .output:
                    outputParts.append(event.data)
                    outputBytes += event.data.utf8.count
                    if outputBytes >= 64 * 1_024 {
                        terminalView.feed(text: outputParts.joined())
                        outputParts.removeAll(keepingCapacity: true)
                        outputBytes = 0
                        await Task.yield()
                    }
                case .resize:
                    if !outputParts.isEmpty {
                        terminalView.feed(text: outputParts.joined())
                        outputParts.removeAll(keepingCapacity: true)
                        outputBytes = 0
                    }
                    apply(event)
                case .input, .marker:
                    break
                }
                if index.isMultiple(of: 256) { await Task.yield() }
            }
            if !outputParts.isEmpty { terminalView.feed(text: outputParts.joined()) }
            guard !Task.isCancelled else { return }
            nextEventIndex = endIndex
            position = target
            await Task.yield()
            await refreshFollowedViewport()
            if resume { play() }
        }
    }

    private func eventIndex(after target: TimeInterval, in events: [AsciicastEvent]) -> Int {
        var lower = 0
        var upper = events.count
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            if events[middle].time <= target { lower = middle + 1 }
            else { upper = middle }
        }
        return lower
    }

    private func resetTerminal() {
        terminalView.getTerminal().resetToInitialState()
        if let header = document?.header { terminalView.getTerminal().resize(cols: header.width, rows: header.height) }
    }

    private func replaceTerminal() {
        terminalView = ReadOnlyRecordingTerminalView(frame: .zero)
        TerminalAppearance.apply(
            appearanceProfile,
            fontDelta: 0,
            dark: usesDarkAppearance,
            to: terminalView
        )
        terminalView.caretColor = .clear
        resetTerminal()
    }

    private func apply(_ event: AsciicastEvent) {
        switch event.kind {
        case .output:
            terminalView.feed(text: event.data)
            if followsCursor { terminalView.scroll(toPosition: 1) }
        case .resize:
            let values = event.data.split(separator: "x", maxSplits: 1).compactMap { Int($0) }
            if values.count == 2 { terminalView.getTerminal().resize(cols: values[0], rows: values[1]) }
        case .input, .marker: break
        }
    }

    private func refreshFollowedViewport() async {
        guard followsCursor else { return }
        // SwiftTerm throttles display updates by roughly one 60 Hz frame. Let
        // the feed pass finish before correcting the final viewport.
        try? await Task.sleep(for: .milliseconds(20))
        terminalView.scrollTo(row: .max)
        terminalView.getTerminal().updateFullScreen()
        // Schedule a second renderer pass for the corrected scroll position.
        terminalView.feed(text: "")
        try? await Task.sleep(for: .milliseconds(20))
    }
}

private struct RecordingPlayerHost: NSViewRepresentable {
    let controller: RecordingPlaybackController
    func makeNSView(context: Context) -> RuntimeContainerView {
        let container = RuntimeContainerView(frame: .zero); container.attach(controller.terminalView); return container
    }
    func updateNSView(_ nsView: RuntimeContainerView, context: Context) { nsView.attach(controller.terminalView) }
    static func dismantleNSView(_ nsView: RuntimeContainerView, coordinator: Void) {
        nsView.terminalView?.removeFromSuperview()
    }
}

struct RecordingPlaybackRequest: Identifiable {
    let id = UUID()
    let title: String
    let url: URL
    let recordingID: UUID?

    init(title: String, url: URL, recordingID: UUID? = nil) {
        self.title = title; self.url = url; self.recordingID = recordingID
    }
}

struct RecordingPlayerSheet: View {
    @Environment(\.sunShellTheme) private var theme
    @Environment(AppModel.self) private var model
    @Environment(AppearanceController.self) private var appearance
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    let request: RecordingPlaybackRequest
    var onDelete: (() -> Void)?
    @State private var controller = RecordingPlaybackController()
    @State private var keyMonitor: Any?
    @State private var scrubPosition: TimeInterval?

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(request.title).font(.headline).lineLimit(1)
                    Text("Read-only asciinema playback").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                if let onDelete {
                    Button(role: .destructive) {
                        close(); onDelete()
                    } label: { Label("Delete recording", systemImage: "trash") }
                    .buttonStyle(.borderless)
                }
                Button("Cancel") { close() }.keyboardShortcut(.cancelAction)
                Button { close() } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(SunShellInteractiveButtonStyle(role: .icon))
                    .foregroundStyle(.secondary).help("Close playback")
            }
            .padding(14)
            .background(theme.sidebarBackground(for: colorScheme))
            Rectangle().fill(theme.separator(for: colorScheme)).frame(height: 0.5)
            ZStack {
                RecordingPlayerHost(controller: controller)
                    .background {
                        TerminalCanvasBackgroundView(
                            color: terminalBackground,
                            imagePath: appearance.backgroundImagePath,
                            imageOpacity: appearance.backgroundImageOpacity,
                            imageMode: appearance.backgroundImageMode
                        )
                    }
                if controller.isLoading { ProgressView().controlSize(.large) }
                if let error = controller.error {
                    ContentUnavailableView("Could not open recording", systemImage: "exclamationmark.triangle",
                                           description: Text(error))
                }
            }
            Rectangle().fill(theme.separator(for: colorScheme)).frame(height: 0.5)
            HStack(spacing: 12) {
                Button { controller.togglePlayback() } label: {
                    Image(systemName: controller.isPlaying ? "pause.fill" : "play.fill").frame(width: 16)
                }.buttonStyle(.borderedProminent).disabled(controller.document == nil)
                Button { controller.restart() } label: { Image(systemName: "backward.end.fill") }
                    .help("Restart playback")
                    .disabled(controller.document == nil)
                Button { controller.jumpToEnd() } label: { Image(systemName: "forward.end.fill") }
                    .help("Jump to end")
                    .disabled(controller.document == nil)
                Button { controller.followsCursor.toggle() } label: {
                    Label(controller.followsCursor ? "Following cursor" : "Follow cursor",
                          systemImage: controller.followsCursor ? "lock.fill" : "lock.open")
                }
                .help(controller.followsCursor ? "Unlock playback cursor" : "Follow playback cursor")
                .disabled(controller.document == nil)
                Slider(value: Binding(
                    get: { scrubPosition ?? controller.position },
                    set: { scrubPosition = $0 }
                ), in: 0...max(controller.duration, 0.001)) { editing in
                    guard !editing, let target = scrubPosition else { return }
                    scrubPosition = nil
                    controller.seek(to: target)
                }
                    .disabled(controller.document == nil)
                Text("\(format(scrubPosition ?? controller.position)) / \(format(controller.duration))")
                    .font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary).frame(width: 105)
                Text(playbackStatus)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(controller.isPlaying ? theme.accent(for: colorScheme) : .secondary)
                Picker("Speed", selection: Binding(get: { controller.speed }, set: { controller.setSpeed($0) })) {
                    Text("0.5×").tag(0.5); Text("1×").tag(1.0); Text("2×").tag(2.0)
                }.labelsHidden().frame(width: 80)
            }
            .padding(12)
            .background(theme.sidebarBackground(for: colorScheme))
        }
        .frame(minWidth: 760, idealWidth: 900, minHeight: 500, idealHeight: 620)
        .onAppear {
            controller.applyAppearance(model.terminalAppearanceProfile, isDark: colorScheme == .dark)
            keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
                let commandW = event.modifierFlags.contains(.command)
                    && event.charactersIgnoringModifiers?.lowercased() == "w"
                guard event.keyCode == 53 || commandW else { return event }
                DispatchQueue.main.async { close() }
                return nil
            }
            controller.load(request.url)
        }
        .onChange(of: colorScheme) { _, value in
            controller.applyAppearance(model.terminalAppearanceProfile, isDark: value == .dark)
        }
        .onChange(of: appearance.themeID) { _, _ in
            controller.applyAppearance(model.terminalAppearanceProfile, isDark: colorScheme == .dark)
        }
        .onChange(of: appearance.customAccentHex) { _, _ in
            controller.applyAppearance(model.terminalAppearanceProfile, isDark: colorScheme == .dark)
        }
        .onChange(of: appearance.customThemeConfiguration) { _, _ in
            controller.applyAppearance(model.terminalAppearanceProfile, isDark: colorScheme == .dark)
        }
        .onChange(of: appearance.backgroundOpacity) { _, _ in
            controller.applyAppearance(model.terminalAppearanceProfile, isDark: colorScheme == .dark)
        }
        .onExitCommand { close() }
        .onDisappear {
            if let keyMonitor { NSEvent.removeMonitor(keyMonitor); self.keyMonitor = nil }
            controller.cancel()
        }
    }

    private var playbackStatus: LocalizedStringKey {
        if controller.isPlaying { return "Playing" }
        if controller.document != nil, controller.position >= controller.duration { return "Finished" }
        return "Paused"
    }

    private var terminalBackground: SwiftUI.Color {
        let profile = model.terminalAppearanceProfile
        let terminalTheme = colorScheme == .dark ? profile.darkTheme : profile.lightTheme
        return SwiftUI.Color(nsColor: NSColor(terminalHex: terminalTheme.background) ?? .black)
            .opacity(TerminalAppearance.effectiveBackgroundOpacity(profile.backgroundOpacity))
    }

    private func close() {
        controller.cancel()
        dismiss()
    }

    private func format(_ value: TimeInterval) -> String {
        let seconds = max(0, Int(value)); return String(format: "%02d:%02d", seconds / 60, seconds % 60)
    }
}

struct RecordingsInspector: View {
    @Environment(\.sunShellTheme) private var theme
    @Environment(AppModel.self) private var model
    @Environment(\.colorScheme) private var colorScheme
    @State private var playback: RecordingPlaybackRequest?
    @State private var deleting: RecordingMetadata?
    @State private var renaming: RecordingMetadata?
    @State private var renameText = ""

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Label("Recordings", systemImage: "record.circle").font(.headline)
                Spacer()
                Menu {
                    Button("Open external .cast…") { openExternal(importIntoLibrary: false) }
                    Button("Import into library…") { openExternal(importIntoLibrary: true) }
                    Divider()
                    Button("Show recording folder") { NSWorkspace.shared.open(model.recordings.directory) }
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .frame(width: LayoutMetrics.iconButtonSize,
                               height: LayoutMetrics.iconButtonSize)
                }
                .menuStyle(.borderlessButton)
                .buttonStyle(SunShellInteractiveButtonStyle(role: .icon))
                .menuIndicator(.hidden)
                .fixedSize()
                .accessibilityLabel("Recording actions")
            }.padding(.horizontal, 12).frame(height: 42)
            Divider()
            activeRecordingCard
            if model.recordings.recordings.isEmpty {
                ContentUnavailableView("No recordings", systemImage: "record.circle",
                                       description: Text("Start an explicit output-only recording from a terminal pane."))
            } else {
                ScrollView {
                    LazyVStack(spacing: 8) {
                        ForEach(model.recordings.recordings) { metadata in recordingRow(metadata) }
                    }.padding(10)
                }
            }
        }
        .sheet(item: $playback) { request in
            RecordingPlayerSheet(request: request, onDelete: request.recordingID.map { recordingID in
                {
                    guard let metadata = model.recordings.recordings.first(where: { $0.id == recordingID }) else { return }
                    deleting = metadata
                }
            })
        }
        .confirmationDialog("Delete this recording?", isPresented: Binding(
            get: { deleting != nil }, set: { if !$0 { deleting = nil } }
        ), titleVisibility: .visible) {
            Button("Delete recording", role: .destructive) {
                guard let value = deleting else { return }; deleting = nil
                Task { do { try await model.recordings.delete(value) } catch { model.banner = error.localizedDescription } }
            }
            Button("Cancel", role: .cancel) { deleting = nil }
        } message: { Text("The .cast file will be permanently removed.") }
        .alert("Rename recording", isPresented: Binding(
            get: { renaming != nil }, set: { if !$0 { renaming = nil } }
        )) {
            TextField("Name", text: $renameText)
            Button("Rename") {
                guard let value = renaming else { return }; renaming = nil
                Task { do { try await model.recordings.rename(value, title: renameText) } catch { model.banner = error.localizedDescription } }
            }
            Button("Cancel", role: .cancel) { renaming = nil }
        }
    }

    private var activeRecordingCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(activeTitle).font(.subheadline.weight(.semibold)).lineLimit(1)
                    Text("Output only · input is never recorded").font(.caption2).foregroundStyle(.secondary)
                }
                Spacer()
                Button(action: model.toggleActiveRecording) {
                    Label(activeButtonTitle, systemImage: isActiveRecording ? "stop.fill" : "record.circle")
                }.buttonStyle(.borderedProminent)
                    .tint(isActiveRecording ? .red : theme.accent(for: colorScheme)).controlSize(.small)
                    .disabled(model.activeSession == nil || isFinishing || (!isActiveRecording && !activeTerminalIsRunning))
            }
            if case .recording(let startedAt, _) = activeState {
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    Label(format(context.date.timeIntervalSince(startedAt)), systemImage: "circle.fill")
                        .font(.system(size: 10, design: .monospaced)).foregroundStyle(.red)
                }
            }
        }
        .padding(10).sunShellSurface(.raised, radius: 7)
        .padding(10)
    }

    private func recordingRow(_ metadata: RecordingMetadata) -> some View {
        let missing = !FileManager.default.fileExists(atPath: metadata.fileURL.path)
        return VStack(alignment: .leading, spacing: 7) {
            HStack(alignment: .top) {
                Image(systemName: missing ? "questionmark.square.dashed" : "play.rectangle")
                    .foregroundStyle(missing ? .orange : .secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(metadata.title).font(.caption.weight(.semibold)).lineLimit(2)
                    Text(metadata.startedAt.formatted(date: .abbreviated, time: .shortened))
                        .font(.caption2).foregroundStyle(.secondary)
                }
                Spacer()
                Button { playback = .init(title: metadata.title, url: metadata.fileURL, recordingID: metadata.id) } label: {
                    Image(systemName: "play.fill")
                }
                .buttonStyle(SunShellInteractiveButtonStyle(role: .icon))
                .disabled(missing).help("Play recording")
            }
            HStack {
                Text(format(metadata.duration))
                Text(ByteCountFormatter.string(fromByteCount: metadata.byteCount, countStyle: .file))
                if metadata.wasRecovered { Label("Recovered", systemImage: "cross.case") }
                if missing { Text("File missing").foregroundStyle(.orange) }
            }.font(.caption2).foregroundStyle(.secondary)
        }
        .padding(9).frame(maxWidth: .infinity, alignment: .leading)
        .sunShellSurface(.raised, radius: 7)
        .contextMenu {
            Button("Play") { playback = .init(title: metadata.title, url: metadata.fileURL, recordingID: metadata.id) }
                .disabled(missing)
            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([metadata.fileURL]) }.disabled(missing)
            Button("Rename") { renaming = metadata; renameText = metadata.title }.disabled(missing)
            Divider(); Button("Delete", role: .destructive) { deleting = metadata }
        }
    }

    private func openExternal(importIntoLibrary: Bool) {
        guard let castType = UTType(filenameExtension: "cast") else { return }
        let panel = NSOpenPanel(); panel.allowedContentTypes = [castType]
        panel.canChooseDirectories = false; panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        if importIntoLibrary {
            Task {
                do {
                    let value = try await model.recordings.importCast(url)
                    playback = .init(title: value.title, url: value.fileURL, recordingID: value.id)
                } catch { model.banner = error.localizedDescription }
            }
        } else { playback = .init(title: url.deletingPathExtension().lastPathComponent, url: url) }
    }

    private var activeState: RecordingState {
        guard let id = model.activeSession?.id else { return .inactive }
        return model.recordings.state(for: id)
    }
    private var activeTitle: String { model.activeSession?.title ?? String(localized: "No active terminal") }
    private var isActiveRecording: Bool { if case .recording = activeState { true } else { false } }
    private var isFinishing: Bool { if case .finishing = activeState { true } else { false } }
    private var activeTerminalIsRunning: Bool {
        guard let id = model.activeSession?.id else { return false }
        return model.runtimes.state(for: id) == .running
    }
    private var activeButtonTitle: LocalizedStringKey { isActiveRecording ? "Stop" : isFinishing ? "Finishing…" : "Record" }
    private func format(_ value: TimeInterval) -> String {
        let seconds = max(0, Int(value)); let hours = seconds / 3600
        return hours > 0 ? String(format: "%d:%02d:%02d", hours, seconds % 3600 / 60, seconds % 60)
            : String(format: "%02d:%02d", seconds / 60, seconds % 60)
    }
}

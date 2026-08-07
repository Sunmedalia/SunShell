import AppKit
import SwiftUI
import TaskShellCore

@main
struct SunShellApp: App {
    @NSApplicationDelegateAdaptor(SunShellApplicationDelegate.self) private var applicationDelegate
    @State private var model: AppModel
    @State private var appearance: AppearanceController
    @AppStorage("interfaceLanguage") private var interfaceLanguage = "system"

    init() {
        LegacyTerminalSettingsMigration.migrate()
        let appearance = AppearanceController()
        _appearance = State(initialValue: appearance)
        _model = State(initialValue: AppModel(appearance: appearance))
    }

    private var interfaceLocale: Locale {
        switch interfaceLanguage {
        case "zh-Hans": Locale(identifier: "zh-Hans")
        case "en": Locale(identifier: "en")
        default: .autoupdatingCurrent
        }
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(model)
                .environment(appearance)
                .environment(\.sunShellTheme, appearance.theme)
                .environment(\.locale, interfaceLocale)
                .preferredColorScheme(appearance.mode.preferredColorScheme)
                .frame(minWidth: 980, minHeight: 620)
                .sheet(isPresented: Binding(
                    get: { model.showCommandPalette }, set: { model.showCommandPalette = $0 }
                )) { CommandPaletteView().environment(model).padding(18) }
                .task {
                    applicationDelegate.prepareForTermination = { await model.shutdown() }
                    MetalRuntimeSupport.warmUp()
                    await model.load()
                }
        }
        .defaultSize(width: 1380, height: 820)
        .windowToolbarStyle(.unifiedCompact)
        .commands { SunShellCommands(model: model) }

        WindowGroup("File Editor", id: FileEditorWindow.sceneID, for: UUID.self) { $editorID in
            if let editorID {
                FileEditorWindow(editorID: editorID)
                    .environment(model)
                    .environment(appearance)
                    .environment(\.sunShellTheme, appearance.theme)
                    .environment(\.locale, interfaceLocale)
                    .preferredColorScheme(appearance.mode.preferredColorScheme)
            }
        }
        .defaultSize(width: 920, height: 680)
        .windowToolbarStyle(.unifiedCompact)

        Settings {
            SettingsView()
                .environment(model)
                .environment(appearance)
                .environment(\.sunShellTheme, appearance.theme)
                .environment(\.locale, interfaceLocale)
                .preferredColorScheme(appearance.mode.preferredColorScheme)
                .buttonStyle(SunShellInteractiveButtonStyle(role: .control))
        }
    }
}

struct SunShellCommands: Commands {
    let model: AppModel
    var body: some Commands {
        CommandGroup(after: .newItem) {
            Button("Management Console") { model.showConsole() }
                .keyboardShortcut("h", modifiers: [.command, .shift])
            // Disabled in a workspace so ⌘N falls through to New Window there.
            Button("New resource") { model.consoleCommandRequest = .createResource }
                .keyboardShortcut("n", modifiers: [.command])
                .disabled(model.isWorkspaceOpen)
            Divider()
            Button("New tab like active terminal") { model.newTabMatchingActive() }
                .keyboardShortcut("t", modifiers: [.command])
                .disabled(!model.isWorkspaceOpen)
            Button("New local shell") { model.newLocalTab() }
                .keyboardShortcut("t", modifiers: [.command, .option])
                .disabled(!model.isWorkspaceOpen)
            Button("Close tab") { model.closeActiveTab() }
                .keyboardShortcut("w", modifiers: [.command])
                .disabled(!model.isWorkspaceOpen)
            // No Control-W equivalent: menu key equivalents intercept events before
            // the focused terminal, and Control-W is readline's delete-word.
            Button("Split right") { model.splitActive(.horizontal) }
                .keyboardShortcut("d", modifiers: [.command])
                .disabled(!model.isWorkspaceOpen)
            Button("Split down") { model.splitActive(.vertical) }
                .keyboardShortcut("d", modifiers: [.command, .shift])
                .disabled(!model.isWorkspaceOpen)
            Button("Close pane") { model.closeActivePane() }
                .keyboardShortcut("w", modifiers: [.command, .shift])
                .disabled(!model.isWorkspaceOpen)
            Button("Command palette") { model.showCommandPalette.toggle() }.keyboardShortcut("p", modifiers: [.command, .shift])
            Divider()
            Button("Toggle left sidebar") { model.toggleSidebar() }
                .keyboardShortcut("s", modifiers: [.command, .control])
                .disabled(!model.isWorkspaceOpen)
            Button("Toggle focus mode") { model.toggleFocusMode() }
                .keyboardShortcut("f", modifiers: [.command, .shift])
                .disabled(!model.isWorkspaceOpen)
            Button("Toggle inspector") { model.toggleInspector() }
                .keyboardShortcut("i", modifiers: [.command, .option])
                .disabled(!model.isWorkspaceOpen)
        }
        CommandMenu("Console") {
            Group {
                Button("Overview") { model.showConsole(.overview) }
                Button("Connections") { model.showConsole(.connections) }
                Button("Workspaces") { model.showConsole(.workspaces) }
                Button("SSH Keys") { model.showConsole(.sshKeys) }
                Button("AI & Agents") { model.showConsole(.aiAgents) }
            }
            .disabled(model.isWorkspaceOpen)
        }
        // One owner for ⌘1–⌘9: console sections when the console is visible,
        // tabs when a workspace is open. Registering the same equivalent from
        // two menus leaves AppKit's resolution order undefined.
        CommandMenu("Go") {
            Button("Next tab") { model.cycleTab(1) }
                .keyboardShortcut(KeyEquivalent("\t"), modifiers: [.control])
                .disabled(!model.isWorkspaceOpen)
            Button("Previous tab") { model.cycleTab(-1) }
                .keyboardShortcut(KeyEquivalent("\t"), modifiers: [.control, .shift])
                .disabled(!model.isWorkspaceOpen)
            Divider()
            ForEach(1..<9, id: \.self) { number in
                Button(goToTitle(number)) { model.goToNumbered(number) }
                    .keyboardShortcut(KeyEquivalent(Character("\(number)")), modifiers: [.command])
                    .disabled(!model.isWorkspaceOpen && number > 5)
            }
            Button("Last tab") { model.goToNumbered(9) }
                .keyboardShortcut("9", modifiers: [.command])
                .disabled(!model.isWorkspaceOpen)
        }
        CommandMenu("Terminal") {
            // Single ⌘F owner for both contexts: terminal find panel in a
            // workspace, search-field focus in the console.
            Button("Find") {
                if model.isWorkspaceOpen { sendFindAction(.showFindPanel) }
                else { model.consoleCommandRequest = .focusSearch }
            }
            .keyboardShortcut("f", modifiers: [.command])
            Group {
                Button("Find next") { sendFindAction(.next) }.keyboardShortcut("g", modifiers: [.command])
                Button("Find previous") { sendFindAction(.previous) }.keyboardShortcut("g", modifiers: [.command, .shift])
                Divider()
                Button("Clear") { model.clearActiveTerminal() }.keyboardShortcut("k", modifiers: [.command])
                Button("Clear scrollback only") { model.clearActiveTerminalScrollback() }
                    .keyboardShortcut("k", modifiers: [.command, .option])
                // "=" so the unshifted key zooms, matching Terminal.app.
                Button("Increase font size") { model.changeFontSize(by: 1) }.keyboardShortcut("=", modifiers: [.command])
                Button("Decrease font size") { model.changeFontSize(by: -1) }.keyboardShortcut("-", modifiers: [.command])
                Button("Reset font size") { model.resetFontSize() }.keyboardShortcut("0", modifiers: [.command])
                Divider()
                Button("Focus left") { model.focusPane(.left) }.keyboardShortcut(.leftArrow, modifiers: [.command, .option])
                Button("Focus right") { model.focusPane(.right) }.keyboardShortcut(.rightArrow, modifiers: [.command, .option])
                Button("Focus up") { model.focusPane(.up) }.keyboardShortcut(.upArrow, modifiers: [.command, .option])
                Button("Focus down") { model.focusPane(.down) }.keyboardShortcut(.downArrow, modifiers: [.command, .option])
                Button("Resize left") { model.resizeActiveSplit(.left) }.keyboardShortcut(.leftArrow, modifiers: [.command, .control])
                Button("Resize right") { model.resizeActiveSplit(.right) }.keyboardShortcut(.rightArrow, modifiers: [.command, .control])
                Button("Resize up") { model.resizeActiveSplit(.up) }.keyboardShortcut(.upArrow, modifiers: [.command, .control])
                Button("Resize down") { model.resizeActiveSplit(.down) }.keyboardShortcut(.downArrow, modifiers: [.command, .control])
                Button("Equalize splits") { model.equalizeSplits() }.keyboardShortcut("=", modifiers: [.command, .control])
                Button("Toggle pane zoom") { model.togglePaneZoom() }.keyboardShortcut(.return, modifiers: [.command, .shift])
                Button("Restart terminal") { model.restartActive() }
                Divider()
                Button("Start or stop recording") { model.toggleActiveRecording() }
                    .keyboardShortcut("r", modifiers: [.command, .option])
                Divider()
                Button("Ask AI about selection") { model.openAIInspector(attachSelection: true) }
                    .keyboardShortcut("a", modifiers: [.command, .option])
                Button("Open AI assistant") { model.openAIInspector() }
            }
            .disabled(!model.isWorkspaceOpen)
        }
    }

    private func goToTitle(_ number: Int) -> String {
        guard !model.isWorkspaceOpen else { return String(localized: "Tab \(number)") }
        switch number {
        case 1: return String(localized: "Overview")
        case 2: return String(localized: "Connections")
        case 3: return String(localized: "Workspaces")
        case 4: return String(localized: "SSH Keys")
        case 5: return String(localized: "AI & Agents")
        default: return String(localized: "Tab \(number)")
        }
    }

    private func sendFindAction(_ action: NSFindPanelAction) {
        let item = NSMenuItem(); item.tag = Int(action.rawValue)
        NSApp.sendAction(#selector(NSTextView.performFindPanelAction(_:)), to: nil, from: item)
    }
}

@MainActor
final class SunShellApplicationDelegate: NSObject, NSApplicationDelegate {
    var prepareForTermination: (() async -> Void)?
    private var isPreparingToTerminate = false

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let prepareForTermination else { return .terminateNow }
        guard !isPreparingToTerminate else { return .terminateLater }
        isPreparingToTerminate = true
        Task {
            await prepareForTermination()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}

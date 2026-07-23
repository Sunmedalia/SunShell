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
                    await model.load()
                }
        }
        .defaultSize(width: 1380, height: 820)
        .windowToolbarStyle(.unifiedCompact)
        .commands { SunShellCommands(model: model) }

        Settings {
            SettingsView()
                .environment(model)
                .environment(appearance)
                .environment(\.sunShellTheme, appearance.theme)
                .environment(\.locale, interfaceLocale)
                .preferredColorScheme(appearance.mode.preferredColorScheme)
        }
    }
}

struct SunShellCommands: Commands {
    let model: AppModel
    var body: some Commands {
        CommandGroup(after: .newItem) {
            Button("Management Console") { model.showConsole() }
                .keyboardShortcut("h", modifiers: [.command, .shift])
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
            Button("Close tab with Control-W") { model.closeActiveTab() }
                .keyboardShortcut("w", modifiers: [.control])
                .disabled(!model.isWorkspaceOpen)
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
        CommandMenu("Tabs") {
            Group {
                Button("Next tab") { model.cycleTab(1) }.keyboardShortcut(KeyEquivalent("\t"), modifiers: [.control])
                Button("Previous tab") { model.cycleTab(-1) }.keyboardShortcut(KeyEquivalent("\t"), modifiers: [.control, .shift])
                Divider()
                Button("Tab 1") { model.selectTab(number: 1) }.keyboardShortcut("1", modifiers: [.command])
                Button("Tab 2") { model.selectTab(number: 2) }.keyboardShortcut("2", modifiers: [.command])
                Button("Tab 3") { model.selectTab(number: 3) }.keyboardShortcut("3", modifiers: [.command])
                Button("Tab 4") { model.selectTab(number: 4) }.keyboardShortcut("4", modifiers: [.command])
                Button("Tab 5") { model.selectTab(number: 5) }.keyboardShortcut("5", modifiers: [.command])
                Button("Tab 6") { model.selectTab(number: 6) }.keyboardShortcut("6", modifiers: [.command])
                Button("Tab 7") { model.selectTab(number: 7) }.keyboardShortcut("7", modifiers: [.command])
                Button("Tab 8") { model.selectTab(number: 8) }.keyboardShortcut("8", modifiers: [.command])
                Button("Last tab") { model.selectTab(number: 9) }.keyboardShortcut("9", modifiers: [.command])
            }
            .disabled(!model.isWorkspaceOpen)
        }
        CommandMenu("Terminal") {
            Group {
                Button("Find") { sendFindAction(.showFindPanel) }.keyboardShortcut("f", modifiers: [.command])
                Button("Find next") { sendFindAction(.next) }.keyboardShortcut("g", modifiers: [.command])
                Button("Find previous") { sendFindAction(.previous) }.keyboardShortcut("g", modifiers: [.command, .shift])
                Divider()
                Button("Clear") { model.clearActiveTerminal() }.keyboardShortcut("k", modifiers: [.command])
                Button("Increase font size") { model.changeFontSize(by: 1) }.keyboardShortcut("+", modifiers: [.command])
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

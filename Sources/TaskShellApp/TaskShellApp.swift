import AppKit
import SwiftUI
import TaskShellCore

@main
struct TaskShellApp: App {
    @State private var model = AppModel()
    @AppStorage("interfaceLanguage") private var interfaceLanguage = "system"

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
                .environment(\.locale, interfaceLocale)
                .frame(minWidth: 980, minHeight: 620)
                .preferredColorScheme(.dark)
                .task { await model.load() }
        }
        .defaultSize(width: 1380, height: 820)
        .windowStyle(.hiddenTitleBar)
        .commands { TaskShellCommands(model: model) }

        Settings { SettingsView().environment(model).environment(\.locale, interfaceLocale) }
    }
}

struct TaskShellCommands: Commands {
    let model: AppModel
    var body: some Commands {
        CommandGroup(after: .newItem) {
            Button("New local tab") { model.newLocalTab() }.keyboardShortcut("t", modifiers: [.command])
            Button("Split right") { model.splitActive(.horizontal) }.keyboardShortcut("d", modifiers: [.command])
            Button("Split down") { model.splitActive(.vertical) }.keyboardShortcut("d", modifiers: [.command, .shift])
            Button("Close pane") { model.closeActivePane() }.keyboardShortcut("w", modifiers: [.command, .shift])
            Divider()
            Button("Toggle focus mode") { model.focusMode.toggle() }.keyboardShortcut("f", modifiers: [.command, .shift])
            Button("Toggle inspector") { model.toggleInspector() }.keyboardShortcut("i", modifiers: [.command, .option])
        }
        CommandMenu("Terminal") {
            Button("Find") { sendFindAction(.showFindPanel) }.keyboardShortcut("f", modifiers: [.command])
            Button("Find next") { sendFindAction(.next) }.keyboardShortcut("g", modifiers: [.command])
            Button("Find previous") { sendFindAction(.previous) }.keyboardShortcut("g", modifiers: [.command, .shift])
            Divider()
            Button("Clear") { model.clearActiveTerminal() }.keyboardShortcut("k", modifiers: [.command])
            Button("Restart terminal") { model.restartActive() }
        }
    }

    private func sendFindAction(_ action: NSFindPanelAction) {
        let item = NSMenuItem(); item.tag = Int(action.rawValue)
        NSApp.sendAction(#selector(NSTextView.performFindPanelAction(_:)), to: nil, from: item)
    }
}

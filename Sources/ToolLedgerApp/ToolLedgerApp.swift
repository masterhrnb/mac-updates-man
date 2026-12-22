import SwiftUI
import ToolLedgerCore

@main
struct ToolLedgerApp: App {
    @StateObject private var model = LedgerModel()

    var body: some Scene {
        Window("ツール台帳", id: "main") {
            ContentView()
                .environmentObject(model)
                .frame(minWidth: 960, minHeight: 520)
                .task { await model.start() }
        }
        .defaultSize(width: 1280, height: 760)
        .commands {
            CommandGroup(after: .toolbar) {
                Button("新しい版を調べる") { Task { await model.scan(check: true) } }
                    .keyboardShortcut("r")
                    .disabled(model.busy != nil)
                Button("一覧だけ読み直す") { Task { await model.scan(check: false) } }
                    .keyboardShortcut("r", modifiers: [.command, .shift])
                    .disabled(model.busy != nil)
            }
        }

        Settings {
            SettingsView().environmentObject(model)
        }
    }
}

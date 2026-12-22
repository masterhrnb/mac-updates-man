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
        .defaultSize(width: 1360, height: 780)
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

        // 同じ値の書き戻しで画面の更新が止まらなくなるのを防ぐ
        MenuBarExtra(isInserted: Binding(get: { model.settings.showMenuBar }, set: { shown in
            if shown != model.settings.showMenuBar { model.settings.showMenuBar = shown }
        })) {
            MenuBarContent().environmentObject(model)
        } label: {
            let count = model.rows(for: .updates).count
            Image(systemName: "tray.full")
            if count > 0 { Text("\(count)") }
        }

        Settings {
            SettingsView().environmentObject(model)
        }
    }
}

private struct MenuBarContent: View {
    @EnvironmentObject private var model: LedgerModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        let updates = model.rows(for: .updates)
        Text(model.busy ?? (updates.isEmpty ? "更新が必要なものはありません" : "更新あり \(updates.count)件"))
        ForEach(updates.prefix(10)) { row in
            Button("\(row.name)  \(row.version) → \(row.latest)") {
                model.filter = .updates
                model.selection = row.id
                show()
            }
        }
        Divider()
        Button("ツール台帳を開く") { show() }
        Button("新しい版を調べる") { Task { await model.scan(check: true) } }.disabled(model.busy != nil)
        Button("終了") { NSApplication.shared.terminate(nil) }
    }

    private func show() {
        openWindow(id: "main")
        NSApplication.shared.activate(ignoringOtherApps: true)
    }
}

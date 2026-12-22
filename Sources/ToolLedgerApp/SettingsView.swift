import SwiftUI
import ToolLedgerCore

struct SettingsView: View {
    @EnvironmentObject private var model: LedgerModel

    var body: some View {
        TabView {
            places.tabItem { Label("場所", systemImage: "folder") }
            checking.tabItem { Label("確認", systemImage: "arrow.down.circle") }
        }
        .frame(width: 560, height: 520)
    }

    private var places: some View {
        Form {
            Section {
                ForEach(model.settings.toolFolders) { folder in
                    HStack {
                        VStack(alignment: .leading) {
                            Text(folder.path).truncationMode(.middle).lineLimit(1)
                            Text(folder.listsChildren ? "中のフォルダを1つずつ載せる" : "このフォルダを1つのツールとして載せる")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("外す") { model.settings.toolFolders.removeAll { $0 == folder } }
                    }
                }
                HStack {
                    Button("ツールのフォルダを追加…") { model.addToolFolder(listsChildren: false) }
                    Button("まとめ置きのフォルダを追加…") { model.addToolFolder(listsChildren: true) }
                }
            } header: {
                Text("フォルダに置いたツール")
            } footer: {
                Text("外付けディスクのフォルダも追加できます。外しても、フォルダの中身はそのまま残ります。")
                    .foregroundStyle(.secondary)
            }
            Section("アプリを探す場所(「アプリケーション」のほかに)") {
                ForEach(model.settings.appFolders, id: \.self) { path in
                    HStack {
                        Text(path).truncationMode(.middle).lineLimit(1)
                        Spacer()
                        Button("外す") { model.settings.appFolders.removeAll { $0 == path } }
                    }
                }
                Button("場所を追加…") { model.addAppFolder() }
            }
        }
        .formStyle(.grouped)
    }

    private var checking: some View {
        Form {
            Toggle("1日1回、自動で調べる(開いている間)", isOn: $model.settings.checkOnLaunch)
            Toggle("新しい版が見つかったら通知する", isOn: Binding(get: { model.settings.notify }, set: { model.setNotify($0) }))
            Toggle("メニューバーに件数を出す", isOn: $model.settings.showMenuBar)
            Toggle("ログインしたときに開く", isOn: Binding(get: { model.opensAtLogin }, set: { model.setOpensAtLogin($0) }))
            Toggle("ほかのものと一緒に入った部品も載せる", isOn: $model.settings.showDependencies)
            Picker("App Storeの国", selection: $model.settings.country) {
                Text("日本").tag("jp")
                Text("アメリカ").tag("us")
            }
            Section("版が分からないコマンド") {
                Button("\(model.unknownCommands.count)件にまとめて版を聞く") { Task { await model.askVersions(model.unknownCommands) } }
                    .disabled(model.unknownCommands.isEmpty || model.busy != nil)
                Text("コマンドに --version を付けて1回ずつ動かします。").foregroundStyle(.secondary)
            }
            Section {
                Text("新しい版を調べるときだけ、各アプリの更新元・App Store・Homebrew・GitHub・npm・PyPIなどに問い合わせます。送るのは、調べたいアプリやパッケージの名前だけです。")
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}

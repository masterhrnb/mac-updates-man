import SwiftUI
import ToolLedgerCore

struct DetailPanel: View {
    @EnvironmentObject private var model: LedgerModel
    @State private var editing: LedgerRow?

    var body: some View {
        Group {
            if let row = model.selected {
                ScrollView { content(row).padding(16).frame(maxWidth: .infinity, alignment: .leading) }
            } else {
                Text("一覧から選ぶと、ここに詳しい情報が出ます")
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .sheet(item: $editing) { OverrideEditor(row: $0) }
    }

    @ViewBuilder private func content(_ row: LedgerRow) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text(row.name).font(.title2).bold().textSelection(.enabled)
                StateBadge(row: row)
                if row.needsUpdate { Text("\(row.version) → \(row.latest)").font(.headline).monospacedDigit() }
            }
            HStack {
                let action = PrimaryAction(row: row, model: model)
                Button(action.title) { action.run() }
                    .buttonStyle(.borderedProminent)
                    .fixedSize()
                    .disabled(!action.isEnabled)
                Menu("ほかの操作") { RowActions(row: row) }.fixedSize()
            }
            if let message = row.result?.message, !message.isEmpty { Text(message).foregroundStyle(.secondary) }
            if let note = row.item.note { Text(note).foregroundStyle(.secondary) }
            if row.item.kind == .command, row.version == "不明" {
                Button("版を聞く") { Task { await model.askVersions([row]) } }.disabled(model.busy != nil)
            }
            if let signature = model.signatures[row.id] { Label(signature, systemImage: "checkmark.seal") }
            Divider()
            facts(row)
            Button("情報を直す…") { editing = row }
            if let command = row.updateCommand, row.state == .available { commandBox(command) }
            if let notes = row.result?.notes { section("更新の内容") { Text(notes).textSelection(.enabled) } }
            if let url = TextTools.webURL(row.result?.notesURL) { Link("更新の内容をブラウザで見る", destination: url) }
            let events = model.history.filter { $0.itemID == row.id }.prefix(10)
            if !events.isEmpty {
                section("このツールの変更の記録") {
                    ForEach(Array(events)) { event in
                        HStack {
                            Text("\(event.date.formatted(date: .numeric, time: .omitted))  \(event.summary)").monospacedDigit()
                            if event.change == .updated, let old = event.from, old != row.item.version,
                               UpdatePlanner.rollback(row.item, to: old) != nil {
                                Button("\(old) に戻す…") { model.prepareRollback(row, to: old) }.disabled(model.busy != nil)
                            }
                        }
                    }
                }
            }
        }
    }

    private func facts(_ row: LedgerRow) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            fact("種類", row.item.kind.label)
            fact("現在の版", row.item.build.map { $0 == row.version ? row.version : "\(row.version) (\($0))" } ?? row.version)
            fact("新しい版", row.latest)
            fact("発行元", row.publisherBasis.map { "\(row.publisher)(\($0.label))" } ?? row.publisher)
            fact("チームID", row.item.teamID)
            fact("入れ方", row.item.installedBy)
            fact("確認先", row.result?.source?.label)
            fact("識別名", row.item.identifier)
            fact("パス", row.path)
            fact("公式ページ", row.item.homepage)
            fact("メモ", row.custom?.memo)
        }
    }

    @ViewBuilder private func fact(_ label: String, _ value: String?) -> some View {
        if let value, !value.isEmpty {
            VStack(alignment: .leading, spacing: 1) {
                Text(label).font(.caption).foregroundStyle(.secondary)
                Text(value).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func section<Content: View>(_ title: String, @ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.headline)
            content()
        }
    }

    private func commandBox(_ command: String) -> some View {
        section("ターミナルで更新するとき") {
            HStack {
                Text(command).font(.system(.callout, design: .monospaced)).textSelection(.enabled)
                Spacer(minLength: 4)
                Button { model.copy(command) } label: { Image(systemName: "doc.on.doc") }.help("コピー")
            }
            .padding(8)
            .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 6))
        }
    }
}


/// 自動で分からなかった情報を、自分で入れる画面
struct OverrideEditor: View {
    @EnvironmentObject private var model: LedgerModel
    @Environment(\.dismiss) private var dismiss
    let row: LedgerRow

    @State private var name = ""
    @State private var publisher = ""
    @State private var version = ""
    @State private var github = ""
    @State private var cask = ""
    @State private var page = ""
    @State private var memo = ""

    private var githubIsBad: Bool { !github.isEmpty && TextTools.githubRepo(github) == nil }
    private var pageIsBad: Bool { !page.isEmpty && TextTools.webURL(page) == nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("「\(row.item.name)」の情報を直す").font(.headline)
            Text("空欄のところは、自動で読んだ内容を使います。").foregroundStyle(.secondary)
            Form {
                TextField("名前", text: $name, prompt: Text(row.item.name))
                TextField("発行元", text: $publisher, prompt: Text(row.item.publisher ?? ""))
                TextField("現在の版", text: $version, prompt: Text(row.item.version ?? ""))
                TextField("GitHubのリポジトリ", text: $github, prompt: Text("owner/repo またはURL"))
                if githubIsBad { Text("「owner/repo」の形か、GitHubのURLで入れてください").foregroundStyle(.red) }
                TextField("Homebrewのcask名", text: $cask, prompt: Text("例: firefox"))
                TextField("更新ページのURL", text: $page, prompt: Text(row.result?.pageURL ?? "https://"))
                if pageIsBad { Text("https:// で始まるURLを入れてください").foregroundStyle(.red) }
                TextField("メモ", text: $memo, axis: .vertical).lineLimit(2...4)
            }
            HStack {
                Spacer()
                Button("キャンセル", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("保存") { save() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(githubIsBad || pageIsBad)
            }
        }
        .padding(20)
        .frame(width: 480)
        .onAppear {
            let c = row.custom ?? ToolOverride()
            name = c.name ?? ""; publisher = c.publisher ?? ""; version = c.version ?? ""
            github = c.githubRepo ?? ""; cask = c.caskToken ?? ""; page = c.pageURL ?? ""; memo = c.memo ?? ""
        }
    }

    private func save() {
        func value(_ s: String) -> String? {
            let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
            return t.isEmpty ? nil : t
        }
        model.setOverride(ToolOverride(name: value(name), publisher: value(publisher), version: value(version),
                                       githubRepo: TextTools.githubRepo(value(github)),
                                       caskToken: value(cask), pageURL: value(page), memo: value(memo)), for: row)
        dismiss()
    }
}

import SwiftUI
import ToolLedgerCore

struct ContentView: View {
    @EnvironmentObject private var model: LedgerModel

    var body: some View {
        NavigationSplitView {
            Sidebar().navigationSplitViewColumnWidth(min: 190, ideal: 210, max: 260)
        } detail: {
            VStack(spacing: 0) {
                if let warning = model.warning { WarningBar(text: warning) { model.warning = nil } }
                if model.filter == .history {
                    HistoryList(events: model.visibleHistory)
                } else {
                    HSplitView {
                        LedgerTable().frame(minWidth: 480, maxWidth: .infinity, maxHeight: .infinity)
                        if model.selected != nil {
                            DetailPanel().frame(minWidth: 280, idealWidth: 300, maxWidth: 420, maxHeight: .infinity)
                        }
                    }
                }
                Divider()
                StatusBar()
            }
            .navigationTitle(model.filter.title)
        }
        .sheet(isPresented: $model.showsUpdates) { UpdateSheet() }
        .searchable(text: $model.search, prompt: "名前・発行元・パスで探す")
        .toolbar {
            ToolbarItemGroup {
                Button { Task { await model.scan(check: false) } } label: {
                    Label("一覧だけ読み直す", systemImage: "arrow.clockwise")
                }
                .disabled(model.busy != nil)
                .help("通信せずに、入っているものだけを読み直します")
                Button { Task { await model.scan(check: true) } } label: {
                    Label("新しい版を調べる", systemImage: "arrow.down.circle")
                }
                .disabled(model.busy != nil)
                .help("入っているものを読み直し、新しい版があるかを調べます")
                Button { model.prepareUpdates(model.rows(for: .updates)) } label: {
                    Label("まとめて更新…", systemImage: "square.and.arrow.down.on.square")
                }
                .disabled(model.busy != nil || !model.rows(for: .updates).contains { UpdatePlanner.plan($0) != nil })
                .help("ここから更新できるものを一覧にして、確認してから更新します")
            }
        }
    }
}

private struct Sidebar: View {
    @EnvironmentObject private var model: LedgerModel

    var body: some View {
        List(selection: Binding(get: { model.filter }, set: { if let f = $0 { model.filter = f } })) {
            Section("一覧") {
                ForEach([SidebarFilter.all, .updates, .unknown, .ignored], id: \.self) { filterRow($0) }
            }
            Section("種類") {
                ForEach(ToolKind.allCases, id: \.self) { filterRow(.kind($0)) }
            }
            Section("記録") { filterRow(.history) }
        }
        .listStyle(.sidebar)
    }

    private func filterRow(_ filter: SidebarFilter) -> some View {
        Label(filter.title, systemImage: filter.icon)
            .badge(filter == .history ? model.history.count : model.rows(for: filter).count)
            .tag(filter)
    }
}

private struct WarningBar: View {
    let text: String
    let close: () -> Void
    var body: some View {
        HStack {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            Text(text).lineLimit(2)
            Spacer()
            Button("閉じる", action: close)
        }
        .padding(8)
        .background(.orange.opacity(0.12))
    }
}

private struct StatusBar: View {
    @EnvironmentObject private var model: LedgerModel
    var body: some View {
        HStack(spacing: 8) {
            if let busy = model.busy {
                ProgressView().controlSize(.small)
                Text(busy)
            } else {
                Text("\(model.filter == .history ? model.visibleHistory.count : model.visibleRows.count)件 / 更新あり \(model.rows(for: .updates).count)件")
            }
            Spacer()
            if let date = model.snapshot.checkedAt {
                Text("最後に調べた日時: \(date.formatted(date: .numeric, time: .shortened))")
            } else {
                Text("まだ新しい版を調べていません")
            }
        }
        .font(.callout)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
    }
}

struct StateBadge: View {
    let row: LedgerRow

    private var style: (String, Color) {
        if row.item.isMissing { return ("externaldrive.badge.questionmark", .secondary) }
        if row.isIgnored || row.isSkipped { return ("bell.slash", .secondary) }
        switch row.state {
        case .available: return ("arrow.up.circle.fill", .orange)
        case .current: return ("checkmark.circle", .green)
        case .needsNewerOS: return ("lock.circle", .secondary)
        case .system: return ("apple.logo", .secondary)
        case .failed: return ("wifi.exclamationmark", .red)
        case .incomparable, .noSource, .notChecked: return ("questionmark.circle", .secondary)
        }
    }

    var body: some View {
        Label(row.item.isMissing ? "見つからない" : row.stateLabel, systemImage: style.0)
            .foregroundStyle(style.1)
    }
}

private struct LedgerTable: View {
    @EnvironmentObject private var model: LedgerModel
    @State private var sort = [KeyPathComparator(\LedgerRow.order), KeyPathComparator(\LedgerRow.name)]

    var body: some View {
        let rows = model.visibleRows.sorted(using: sort)
        Table(rows, selection: $model.selection, sortOrder: $sort) {
            TableColumn("状態", value: \.order) { StateBadge(row: $0) }.width(min: 110, ideal: 118)
            TableColumn("名前", value: \.name) { row in
                Label(row.name, systemImage: row.item.kind.icon).help(row.item.kind.label)
            }.width(min: 100, ideal: 150)
            TableColumn("現在の版", value: \.version) { Text($0.version).monospacedDigit() }.width(min: 55, ideal: 75)
            TableColumn("新しい版", value: \.latest) { row in
                Text(row.latest).monospacedDigit().fontWeight(row.needsUpdate ? .semibold : .regular)
            }.width(min: 55, ideal: 80)
            TableColumn("発行元", value: \.publisher) { Text($0.publisher).help($0.publisher) }.width(min: 80, ideal: 110)
            TableColumn("確認先", value: \.sourceLabel) { Text($0.sourceLabel) }.width(min: 60, ideal: 75)
            TableColumn("パス", value: \.path) { row in
                Text(row.path).truncationMode(.middle).help(row.path)
            }.width(min: 100, ideal: 170)
        }
        .contextMenu(forSelectionType: LedgerRow.ID.self) { ids in
            if let row = rows.first(where: { ids.contains($0.id) }) { RowActions(row: row) }
        } primaryAction: { ids in
            if let row = rows.first(where: { ids.contains($0.id) }) { PrimaryAction(row: row, model: model).run() }
        }
        .overlay {
            if rows.isEmpty, model.busy == nil {
                Text(model.search.isEmpty ? emptyText : "「\(model.search)」に合うものはありません").foregroundStyle(.secondary)
            }
        }
    }

    private var emptyText: String {
        switch model.filter {
        case .updates: return "更新が必要なものはありません"
        case .kind(.folder): return "設定の「場所」で、ツールを置いたフォルダを追加できます"
        default: return "ここに当てはまるものはありません"
        }
    }
}

/// その行で一番に使う操作。更新のしかたに合わせて変わる。
@MainActor
struct PrimaryAction {
    let row: LedgerRow
    let model: LedgerModel

    private enum Kind { case update, system, store, app, page, none }
    private var kind: Kind {
        if UpdatePlanner.plan(row) != nil { return .update }
        if row.item.kind == .system { return .system }
        if row.result?.source == .appStore, row.pageURL != nil { return .store }
        if row.state == .available, row.result?.source == .system { return .system }
        if row.item.kind == .app, !row.item.isMissing,
           row.pageURL == nil || (row.state == .available && [.sparkle, .electron].contains(row.result?.source)) { return .app }
        return row.pageURL == nil ? .none : .page
    }

    var title: String {
        switch kind {
        case .update: return "更新する…"
        case .system: return "ソフトウェアアップデートを開く"
        case .store: return "App Storeで開く"
        case .app: return row.state == .available ? "アプリを開いて更新" : "アプリを開く"
        case .page, .none: return "更新ページを開く"
        }
    }
    var isEnabled: Bool { kind != .none && !(kind == .update && model.busy != nil) }

    func run() {
        switch kind {
        case .update: model.prepareUpdates([row])
        case .system: model.openSoftwareUpdate()
        case .store: model.openStore(row)
        case .app: model.openApp(row)
        case .page: model.openPage(row)
        case .none: break
        }
    }
}

/// 右クリックと詳細で同じ操作を出す
struct RowActions: View {
    @EnvironmentObject private var model: LedgerModel
    let row: LedgerRow

    var body: some View {
        if UpdatePlanner.plan(row) != nil { Button("更新する…") { model.prepareUpdates([row]) }.disabled(model.busy != nil) }
        if model.canReinstall(row) { Button("Homebrewで入れ直す…") { model.prepareReinstall(row) }.disabled(model.busy != nil) }
        Button("更新ページを開く") { model.openPage(row) }.disabled(row.pageURL == nil)
        if row.item.kind == .app { Button("アプリを開く") { model.openApp(row) }.disabled(row.item.isMissing) }
        Button("Finderで見る") { model.reveal(row) }.disabled(row.item.isMissing)
        Button("パスをコピー") { model.copy(row.path) }
        if let command = row.updateCommand { Button("更新コマンドをコピー") { model.copy(command) } }
        if row.item.kind == .command { Button("版を聞く(--version)") { Task { await model.askVersions([row]) } }.disabled(model.busy != nil) }
        if row.item.kind == .app || row.item.kind == .command {
            Button("署名を検査する") { Task { await model.checkSignature(row) } }.disabled(row.item.isMissing)
        }
        Divider()
        if row.state == .available { Button(row.isSkipped ? "この版を飛ばすのをやめる" : "この版は飛ばす") { model.toggleSkip(row) } }
        Button(row.isIgnored ? "無視するのをやめる" : "今後は無視する") { model.toggleIgnore(row) }
    }
}

struct HistoryList: View {
    let events: [HistoryEvent]
    var body: some View {
        Table(events) {
            TableColumn("日時") { Text($0.date.formatted(date: .numeric, time: .shortened)) }.width(min: 110, ideal: 140)
            TableColumn("名前") { Label($0.name, systemImage: $0.kind.icon) }
            TableColumn("種類") { Text($0.kind.label) }.width(min: 100, ideal: 150)
            TableColumn("変わったこと") { Text($0.summary) }
        }
        .overlay {
            if events.isEmpty {
                Text("バージョンが変わると、ここに日時と一緒に残ります").foregroundStyle(.secondary)
            }
        }
    }
}

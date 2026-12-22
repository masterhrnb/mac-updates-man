import AppKit
import SwiftUI
import ToolLedgerCore

enum SidebarFilter: Hashable {
    case updates, all, unknown, ignored, history
    case kind(ToolKind)

    var title: String {
        switch self {
        case .updates: return "更新あり"
        case .all: return "すべて"
        case .unknown: return "確認できないもの"
        case .ignored: return "無視・飛ばした版"
        case .history: return "変更の記録"
        case .kind(let k): return k.label
        }
    }
    var icon: String {
        switch self {
        case .updates: return "arrow.up.circle"
        case .all: return "tray.full"
        case .unknown: return "questionmark.circle"
        case .ignored: return "bell.slash"
        case .history: return "clock.arrow.circlepath"
        case .kind(let k): return k.icon
        }
    }
}

extension ToolKind {
    var icon: String {
        switch self {
        case .app: return "macwindow"
        case .formula: return "terminal"
        case .cask: return "shippingbox"
        case .npm: return "cube"
        case .python: return "chevron.left.forwardslash.chevron.right"
        case .command: return "command"
        case .folder: return "folder"
        }
    }
}

@MainActor
final class LedgerModel: ObservableObject {
    @Published private(set) var rows: [LedgerRow] = []
    @Published private(set) var history: [HistoryEvent] = []
    @Published private(set) var snapshot = Snapshot()
    @Published var settings: LedgerSettings { didSet { settingsChanged() } }
    @Published var filter: SidebarFilter = .all
    @Published var search = ""
    @Published var selection: LedgerRow.ID?
    @Published private(set) var busy: String?
    @Published var warning: String?

    private let store = Store()

    init() {
        settings = store.loadSettings()
        snapshot = store.loadSnapshot()
        history = store.loadHistory()
        rebuild()
    }

    // MARK: 一覧

    private func settingsChanged() {
        do { try store.save(settings) } catch { warning = "設定を保存できませんでした。\(error.localizedDescription)" }
        rebuild()
    }

    private func rebuild() {
        rows = snapshot.items
            .filter { settings.showDependencies || !$0.isDependency }
            .map { LedgerRow(item: $0, result: snapshot.results[$0.id], settings: settings) }
    }

    func rows(for filter: SidebarFilter) -> [LedgerRow] {
        switch filter {
        case .updates: return rows.filter(\.needsUpdate)
        case .all: return rows.filter { !$0.isIgnored }
        case .unknown:
            return rows.filter { !$0.isIgnored && [.noSource, .incomparable, .failed].contains($0.state) }
        case .ignored: return rows.filter { $0.isIgnored || $0.isSkipped }
        case .history: return []
        case .kind(let kind): return rows.filter { $0.item.kind == kind && !$0.isIgnored }
        }
    }

    var visibleRows: [LedgerRow] {
        let words = search.lowercased().split(separator: " ")
        let list = rows(for: filter)
        guard !words.isEmpty else { return list }
        return list.filter { row in
            let text = [row.name, row.publisher, row.path, row.item.identifier ?? "", row.custom?.memo ?? ""]
                .joined(separator: "\n").lowercased()
            return words.allSatisfy { text.contains($0) }
        }
    }

    var selected: LedgerRow? { rows.first { $0.id == selection } }

    // MARK: 調べる

    func start() async {
        await scan(check: false)
        let old = snapshot.checkedAt.map { Date().timeIntervalSince($0) > 86_400 } ?? true
        if settings.checkOnLaunch, old { await scan(check: true) }
    }

    /// 一覧を読み直す。`check` が true なら、続けて新しい版があるかを調べる。
    func scan(check: Bool) async {
        guard busy == nil else { return }
        busy = "Macの中を調べています…"
        warning = nil
        defer { busy = nil }

        let report = await InventoryScanner().scan(settings: settings, previous: snapshot.items, refreshHomebrew: check)
        let events = History.diff(old: snapshot.items, new: report.items, failed: Set(report.failures.keys))
        snapshot.items = report.items
        let ids = Set(report.items.map(\.id))
        snapshot.results = snapshot.results.filter { ids.contains($0.key) }
        snapshot.scannedAt = Date()
        if !events.isEmpty { history = events + history }
        warning = Set(report.failures.values).sorted().first
        persist(withHistory: !events.isEmpty)
        rebuild()
        guard check else { return }

        let targets = report.items.filter { !$0.isMissing && !settings.ignored.contains($0.id)
            && (settings.showDependencies || !$0.isDependency) }
        busy = "新しい版を調べています… 0/\(targets.count)"
        let checker = UpdateChecker(http: URLSessionClient(), system: .current(country: settings.country),
                                    cacheFile: store.catalogFile)
        let found = await checker.check(targets, overrides: settings.overrides) { done, total in
            Task { @MainActor [weak self] in
                if self?.busy != nil { self?.busy = "新しい版を調べています… \(done)/\(total)" }
            }
        }
        for (id, result) in found {
            // 通信に失敗したときは、前に分かっていた結果を消さない
            if result.state == .failed, let old = snapshot.results[id], old.state == .available || old.state == .current {
                snapshot.results[id]?.message = "今回は確認できませんでした。前回の結果です。\(result.message ?? "")"
            } else {
                snapshot.results[id] = result
            }
        }
        snapshot.checkedAt = Date()
        persist(withHistory: false)
        rebuild()
    }

    private func persist(withHistory: Bool) {
        do {
            try store.save(snapshot)
            if withHistory { try store.save(history) }
        } catch { warning = "結果を保存できませんでした。\(error.localizedDescription)" }
    }

    // MARK: 1件ごとの操作(どれも、ツール本体には触らない)

    func openPage(_ row: LedgerRow) {
        guard let url = row.pageURL else { return }
        NSWorkspace.shared.open(url)
    }

    func openApp(_ row: LedgerRow) { NSWorkspace.shared.open(URL(fileURLWithPath: row.path)) }

    func reveal(_ row: LedgerRow) {
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: row.path)])
    }

    func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    func toggleIgnore(_ row: LedgerRow) {
        if settings.ignored.contains(row.id) { settings.ignored.remove(row.id) } else { settings.ignored.insert(row.id) }
    }

    func toggleSkip(_ row: LedgerRow) {
        settings.skippedVersions[row.id] = row.isSkipped ? nil : row.latest
    }

    func setOverride(_ value: ToolOverride, for row: LedgerRow) {
        settings.overrides[row.id] = value.isEmpty ? nil : value
        guard let index = snapshot.items.firstIndex(where: { $0.id == row.id }) else { return }
        let item = snapshot.items[index]
        Task {
            let checker = UpdateChecker(http: URLSessionClient(), system: .current(country: settings.country),
                                        cacheFile: store.catalogFile)
            let found = await checker.check([item], overrides: settings.overrides)
            snapshot.results.merge(found) { _, new in new }
            persist(withHistory: false)
            rebuild()
        }
    }

    func addToolFolder(listsChildren: Bool) {
        for path in chooseFolders() where !settings.toolFolders.contains(where: { $0.path == path }) {
            settings.toolFolders.append(ToolFolder(path: path, listsChildren: listsChildren))
        }
        Task { await scan(check: false) }
    }

    func addAppFolder() {
        for path in chooseFolders() where !settings.appFolders.contains(path) { settings.appFolders.append(path) }
        Task { await scan(check: false) }
    }

    private func chooseFolders() -> [String] {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.prompt = "追加"
        return panel.runModal() == .OK ? panel.urls.map(\.path) : []
    }
}

import AppKit
import ServiceManagement
import SwiftUI
import ToolLedgerCore
import UserNotifications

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
        case .cargo: return "gearshape.2"
        case .gem: return "diamond"
        case .system: return "desktopcomputer"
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
    @Published var settings: LedgerSettings { didSet { if settings != oldValue { settingsChanged() } } }
    @Published var filter: SidebarFilter = .all
    @Published var search = ""
    @Published var selection: LedgerRow.ID?
    @Published private(set) var busy: String?
    @Published var warning: String?

    enum UpdateStage { case confirming, running, finished }
    @Published var jobs: [UpdateJob] = []
    @Published var showsUpdates = false
    @Published private(set) var updateStage = UpdateStage.confirming
    @Published private(set) var updateLog = ""
    @Published private(set) var stopRequested = false
    /// 署名の検査の結果(アプリを閉じるまで)
    @Published private(set) var signatures: [LedgerRow.ID: String] = [:]
    @Published private(set) var opensAtLogin = SMAppService.mainApp.status == .enabled

    private let store = Store()
    private var daily: Task<Void, Never>?
    private var notified: Set<String> = []
    private var brewPath: String? { HomebrewTool.path }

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

    var visibleHistory: [HistoryEvent] {
        let words = search.lowercased().split(separator: " ")
        return history.filter { event in words.allSatisfy { event.name.lowercased().contains($0) } }
    }

    var selected: LedgerRow? { rows.first { $0.id == selection } }

    // MARK: 調べる

    func start() async {
        await scan(check: false)
        await checkIfOld()
        guard daily == nil else { return }
        // 開いている間は、1時間ごとに「前回から1日たったか」だけを見る
        daily = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 3_600_000_000_000)
                await self?.checkIfOld()
            }
        }
    }

    private func checkIfOld() async {
        let old = snapshot.checkedAt.map { Date().timeIntervalSince($0) > 86_400 } ?? true
        guard settings.checkOnLaunch, old, !showsUpdates else { return }
        await scan(check: true)
        notifyIfNeeded()
    }

    private func notifyIfNeeded() {
        let new = rows(for: .updates).filter { !notified.contains("\($0.id)|\($0.latest)") }
        guard settings.notify, !new.isEmpty else { return }
        notified.formUnion(new.map { "\($0.id)|\($0.latest)" })
        let content = UNMutableNotificationContent()
        content.title = "新しい版が\(new.count)件あります"
        content.body = new.prefix(5).map(\.name).joined(separator: "、")
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "updates", content: content, trigger: nil))
    }

    func setNotify(_ on: Bool) {
        settings.notify = on
        guard on else { return }
        Task {
            let allowed = (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])) ?? false
            if !allowed {
                settings.notify = false
                warning = "通知が許可されていません。システム設定の「通知」で「ツール台帳」を許可してください"
            }
        }
    }

    func setOpensAtLogin(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch { warning = "ログイン時に開く設定を変えられませんでした。\(error.localizedDescription)" }
        opensAtLogin = SMAppService.mainApp.status == .enabled
    }

    /// 一覧を読み直す。`check` が true なら、続けて新しい版があるかを調べる。
    func scan(check: Bool) async {
        guard busy == nil else { return }
        busy = "Macの中を調べています…"
        warning = nil
        defer { busy = nil }
        await performScan(refresh: check)
        guard check else { return }
        await performCheck(snapshot.items.filter { !$0.isMissing && !settings.ignored.contains($0.id)
            && (settings.showDependencies || !$0.isDependency) })
        snapshot.checkedAt = Date()
        persist(withHistory: false)
        rebuild()
    }

    private func performScan(refresh check: Bool) async {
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
    }

    private func performCheck(_ targets: [ToolItem]) async {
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
    }

    // MARK: 更新する(必ず確認の画面を通す)

    /// 確認の画面に出す。まだ何も動かさない。
    func prepareUpdates(_ rows: [LedgerRow]) {
        present(rows.compactMap { row in
            UpdatePlanner.plan(row).map { UpdateJob(row: row, plan: $0, target: row.latest, isOn: true, isOpen: false) }
        })
    }

    func prepareReinstall(_ row: LedgerRow) {
        guard let plan = UpdatePlanner.reinstall(row, brew: brewPath) else { return }
        present([UpdateJob(row: row, plan: plan, target: row.latest, isOn: true, isOpen: false)])
    }

    func canReinstall(_ row: LedgerRow) -> Bool { UpdatePlanner.reinstall(row, brew: brewPath) != nil }

    func prepareRollback(_ row: LedgerRow, to version: String) {
        guard let plan = UpdatePlanner.rollback(row.item, to: version) else { return }
        present([UpdateJob(row: row, plan: plan, target: version, isOn: true, isOpen: false, isRollback: true)])
    }

    private func present(_ list: [UpdateJob]) {
        guard !list.isEmpty, !showsUpdates else { return }
        jobs = list
        updateLog = ""
        updateStage = .confirming
        stopRequested = false
        refreshOpenApps()
        showsUpdates = true
    }

    /// 開いているアプリは、作業中の内容を失わないように、はじめは印を外しておく
    func refreshOpenApps() {
        for i in jobs.indices where jobs[i].row.item.kind == .app {
            let open = jobs[i].row.item.identifier.map {
                !NSRunningApplication.runningApplications(withBundleIdentifier: $0).isEmpty
            } ?? false
            if open != jobs[i].isOpen { jobs[i].isOn = !open }
            jobs[i].isOpen = open
        }
    }

    func stopUpdates() { stopRequested = true }

    func closeUpdates() {
        guard updateStage != .running else { return }
        showsUpdates = false
    }

    func runUpdates() async {
        guard updateStage == .confirming, busy == nil else { return }
        updateStage = .running
        busy = "更新しています…"
        defer {
            busy = nil
            updateStage = .finished
        }
        for i in jobs.indices {
            guard jobs[i].isOn, !stopRequested else { jobs[i].phase = .skipped; continue }
            jobs[i].phase = .running
            let outcome = await Updater().run(jobs[i].plan) { text in
                Task { @MainActor [weak self] in self?.appendLog(text) }
            }
            switch outcome.status {
            case .succeeded: jobs[i].phase = .verifying
            case .needsTerminal: jobs[i].phase = .needsTerminal
            case .failed: jobs[i].phase = .failed
            }
        }
        // 「終わった」という表示を信じずに、入っている版を読み直して確かめる
        await performScan(refresh: false)
        let ids = Set(jobs.filter(\.isOn).map(\.id))
        await performCheck(snapshot.items.filter { ids.contains($0.id) })
        persist(withHistory: false)
        rebuild()
        for i in jobs.indices where jobs[i].phase == .verifying {
            let now = snapshot.items.first { $0.id == jobs[i].id }
            if let now, now.versionKey != jobs[i].row.item.versionKey {
                jobs[i].phase = .done(now.version == jobs[i].row.item.version ? now.fullVersion : now.version ?? now.fullVersion)
            } else {
                jobs[i].phase = .unchanged
            }
        }
    }

    private func appendLog(_ text: String) {
        updateLog = String((updateLog + text).suffix(60_000))
    }

    func openInTerminal(_ job: UpdateJob) {
        do { NSWorkspace.shared.open(try Updater.terminalScript(job.plan, folder: store.folder)) }
        catch { warning = "ターミナル用のファイルを作れませんでした。\(error.localizedDescription)" }
    }

    // MARK: 版を聞く・署名を調べる

    var unknownCommands: [LedgerRow] { rows.filter { $0.item.kind == .command && $0.item.version == nil && $0.custom?.version == nil } }

    func askVersions(_ rows: [LedgerRow]) async {
        guard busy == nil else { return }
        busy = "コマンドに版を聞いています…"
        defer { busy = nil }
        var missed: [String] = []
        for row in rows {
            if let version = await CommandVersion.ask(row.path) {
                settings.askedVersions[row.id] = AskedVersion(version: version, path: row.path)
            } else { missed.append(row.name) }
        }
        await performScan(refresh: false)
        let ids = Set(rows.map(\.id))
        await performCheck(snapshot.items.filter { ids.contains($0.id) })
        persist(withHistory: false)
        rebuild()
        if !missed.isEmpty { warning = "版を答えなかったコマンド: \(missed.joined(separator: "、"))。「情報を直す」で入れられます" }
    }

    func checkSignature(_ row: LedgerRow) async {
        signatures[row.id] = "調べています…"
        signatures[row.id] = await SignatureCheck.run(row.path, isApp: row.item.kind == .app)
    }

    private func persist(withHistory: Bool) {
        do {
            try store.save(snapshot)
            if withHistory { try store.save(history) }
        } catch { warning = "結果を保存できませんでした。\(error.localizedDescription)" }
    }

    // MARK: 1件ごとの操作

    func openPage(_ row: LedgerRow) {
        guard let url = row.pageURL else { return }
        NSWorkspace.shared.open(url)
    }

    func openSoftwareUpdate() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Software-Update-Settings.extension")!)
    }

    /// App Storeのアプリで、そのアプリのページを開く
    func openStore(_ row: LedgerRow) {
        guard let page = row.pageURL, var parts = URLComponents(url: page, resolvingAgainstBaseURL: false) else { return }
        parts.scheme = "macappstore"
        if let url = parts.url { NSWorkspace.shared.open(url) }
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

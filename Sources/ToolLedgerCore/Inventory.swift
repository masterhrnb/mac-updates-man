import Foundation

/// 自分で直した情報。
public struct ToolOverride: Codable, Hashable, Sendable {
    public var name: String?
    public var publisher: String?
    public var version: String?
    public var githubRepo: String?
    public var caskToken: String?
    public var pageURL: String?
    public var memo: String?
    public init(name: String? = nil, publisher: String? = nil, version: String? = nil, githubRepo: String? = nil,
                caskToken: String? = nil, pageURL: String? = nil, memo: String? = nil) {
        self.name = name
        self.publisher = publisher
        self.version = version
        self.githubRepo = githubRepo
        self.caskToken = caskToken
        self.pageURL = pageURL
        self.memo = memo
    }
    public var isEmpty: Bool { self == ToolOverride() }
}

public struct LedgerSettings: Codable, Equatable, Sendable {
    public var appFolders: [String] = []
    public var toolFolders: [ToolFolder] = []
    public var ignored: Set<String> = []
    public var skippedVersions: [String: String] = [:]
    public var overrides: [String: ToolOverride] = [:]
    public var country: String = "jp"
    public var checkOnLaunch = true
    public var showDependencies = false
    /// `--version` で聞いた版
    public var askedVersions: [String: AskedVersion] = [:]
    public var showMenuBar = true
    public var notify = false

    public init() {}

    // 項目が増えても、前の設定ファイルを読めるようにする
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = LedgerSettings()
        appFolders = try c.decodeIfPresent([String].self, forKey: .appFolders) ?? d.appFolders
        toolFolders = try c.decodeIfPresent([ToolFolder].self, forKey: .toolFolders) ?? d.toolFolders
        ignored = try c.decodeIfPresent(Set<String>.self, forKey: .ignored) ?? d.ignored
        skippedVersions = try c.decodeIfPresent([String: String].self, forKey: .skippedVersions) ?? d.skippedVersions
        overrides = try c.decodeIfPresent([String: ToolOverride].self, forKey: .overrides) ?? d.overrides
        country = try c.decodeIfPresent(String.self, forKey: .country) ?? d.country
        checkOnLaunch = try c.decodeIfPresent(Bool.self, forKey: .checkOnLaunch) ?? d.checkOnLaunch
        showDependencies = try c.decodeIfPresent(Bool.self, forKey: .showDependencies) ?? d.showDependencies
        askedVersions = try c.decodeIfPresent([String: AskedVersion].self, forKey: .askedVersions) ?? d.askedVersions
        showMenuBar = try c.decodeIfPresent(Bool.self, forKey: .showMenuBar) ?? d.showMenuBar
        notify = try c.decodeIfPresent(Bool.self, forKey: .notify) ?? d.notify
    }
}

/// コマンドに聞いた版。ファイルが入れ替わったら使わない。
public struct AskedVersion: Codable, Hashable, Sendable {
    public var version: String
    public var modified: Double

    public init(version: String, path: String) {
        self.version = version
        modified = Self.stamp(path)
    }
    static func stamp(_ path: String) -> Double {
        let real = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        let date = (try? FileManager.default.attributesOfItem(atPath: real))?[.modificationDate] as? Date
        return (date?.timeIntervalSince1970 ?? 0).rounded()
    }
    func isValid(for path: String) -> Bool { modified != 0 && modified == Self.stamp(path) }
}

public struct ScanReport: Sendable {
    public var items: [ToolItem]
    /// 読めなかった種類と、その理由
    public var failures: [ToolKind: String]
}

/// Macの中を調べて、1つの一覧にまとめる。
public struct InventoryScanner: Sendable {
    let runner: CommandRunning
    let home: String
    var appRoots: [String]
    var brewPaths: [String]?

    public init(runner: CommandRunning = ProcessRunner(), home: String = NSHomeDirectory()) {
        self.runner = runner
        self.home = home
        appRoots = ["/Applications", home + "/Applications"]
    }

    /// `previous` は、外付けディスクが外れているときに前の情報を残すために使う。
    public func scan(settings: LedgerSettings, previous: [ToolItem] = [], refreshHomebrew: Bool = false) async -> ScanReport {
        var failures: [ToolKind: String] = [:]
        let folderParents = settings.toolFolders.filter(\.listsChildren).map(\.path)
        let cargo = CargoScanner(home: home).scan()
        async let systemTask = SystemScanner(runner: runner).scan()
        async let appsTask = AppScanner(runner: runner, home: home).scan(roots: appRoots + settings.appFolders + folderParents)
        async let commandsTask = CommandScanner(home: home, runner: runner, cargoBins: cargo.bins).scan()

        var formulae: [ToolItem] = []
        var casks: [HomebrewScanner.Cask] = []
        for brew in brewPaths ?? HomebrewScanner.locate() {
            do {
                let r = try await HomebrewScanner(runner: runner).scan(brew: brew, refresh: refreshHomebrew)
                formulae += r.formulae
                casks += r.casks
            } catch {
                let message = (error as? CommandError)?.message ?? error.localizedDescription
                failures[.formula] = message
                failures[.cask] = message
            }
        }
        let folders = FolderScanner().scan(settings.toolFolders)
        var items = Self.merge(apps: await appsTask, casks: casks)
        items += formulae
        items += NpmScanner(home: home).scan()
        items += NodeManagerScanner(home: home).scan()
        items += PythonScanner(home: home).scan()
        items += cargo.items
        items += GemScanner(home: home).scan()
        items += await commandsTask.map { item in
            guard item.version == nil, let asked = settings.askedVersions[item.id], asked.isValid(for: item.path) else { return item }
            var item = item
            item.version = asked.version
            return item
        }
        items += await systemTask
        items += folders.items

        // 読めなかった種類と、外れているディスクの分は、前回の情報を残す
        var ids = Set(items.map(\.id))
        for old in previous where !ids.contains(old.id) {
            let lostVolume = Self.volumeIsGone(old.path)
                || folders.missing.contains { old.path == $0.path || old.path.hasPrefix($0.path + "/") }
            guard failures[old.kind] != nil || lostVolume else { continue }
            var kept = old
            if lostVolume { kept.isMissing = true }
            ids.insert(kept.id)
            items.append(kept)
        }
        for folder in folders.missing where !folder.listsChildren && !ids.contains("folder:\(folder.path)") {
            items.append(ToolItem(id: "folder:\(folder.path)", kind: .folder,
                                  name: (folder.path as NSString).lastPathComponent, path: folder.path, isMissing: true))
        }
        var unique = Set<String>()
        items = items.filter { unique.insert($0.id).inserted }
        return ScanReport(items: items, failures: failures)
    }

    static func volumeIsGone(_ path: String) -> Bool {
        let parts = path.split(separator: "/")
        guard parts.count >= 2, parts[0] == "Volumes" else { return false }
        return !FileManager.default.fileExists(atPath: "/Volumes/\(parts[1])")
    }

    /// Homebrewで入れたアプリは、アプリとcaskで2回出ないように1つにまとめる。
    static func merge(apps: [ToolItem], casks: [HomebrewScanner.Cask]) -> [ToolItem] {
        var apps = apps
        var rest: [ToolItem] = []
        for cask in casks {
            var merged = false
            for name in cask.appNames {
                let match = apps.firstIndex {
                    $0.brew == nil && !$0.hints.fromAppStore
                        && ($0.path as NSString).lastPathComponent.lowercased() == name.lowercased()
                }
                guard let i = match else { continue }
                apps[i].brew = cask.item.brew
                apps[i].installedBy = "Homebrew(cask: \(cask.item.identifier ?? ""))"
                apps[i].homepage = cask.item.homepage
                apps[i].toolPath = cask.item.toolPath
                if apps[i].note == nil { apps[i].note = cask.item.note }
                merged = true
            }
            if !merged {
                var item = cask.item
                if !cask.appNames.isEmpty, item.note == nil {
                    item.note = "Homebrewの記録にはありますが、アプリ本体が見つかりません"
                }
                rest.append(item)
            }
        }
        return apps + rest
    }
}

// MARK: - 変更の記録

public struct HistoryEvent: Codable, Hashable, Identifiable, Sendable {
    public enum Change: String, Codable, Sendable { case added, updated, removed }
    public var id = UUID()
    public var date: Date
    public var itemID: String
    public var name: String
    public var kind: ToolKind
    public var change: Change
    public var from: String?
    public var to: String?

    public var summary: String {
        switch change {
        case .added: return to.map { "追加 (\($0))" } ?? "追加"
        case .removed: return from.map { "削除 (\($0))" } ?? "削除"
        case .updated: return "\(from ?? "?") → \(to ?? "?")"
        }
    }
}

public enum History {
    /// 前回の一覧と比べて、変わったところを取り出す。初めて調べたときは何も書かない。
    public static func diff(old: [ToolItem], new: [ToolItem], failed: Set<ToolKind> = [], date: Date = Date()) -> [HistoryEvent] {
        guard !old.isEmpty else { return [] }
        let before = Dictionary(old.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let after = Set(new.map(\.id))
        var events: [HistoryEvent] = []
        for item in new where !item.isMissing && !failed.contains(item.kind) {
            guard let was = before[item.id] else {
                events.append(HistoryEvent(date: date, itemID: item.id, name: item.name, kind: item.kind,
                                           change: .added, from: nil, to: label(item)))
                continue
            }
            if was.versionKey != item.versionKey, !(was.isMissing && was.version == nil) {
                let sameVersion = was.version == item.version
                events.append(HistoryEvent(date: date, itemID: item.id, name: item.name, kind: item.kind, change: .updated,
                                           from: sameVersion ? label(was) : was.version,
                                           to: sameVersion ? label(item) : item.version))
            }
        }
        for item in old where !after.contains(item.id) && !failed.contains(item.kind) {
            events.append(HistoryEvent(date: date, itemID: item.id, name: item.name, kind: item.kind,
                                       change: .removed, from: label(item), to: nil))
        }
        return events
    }

    private static func label(_ item: ToolItem) -> String? {
        guard let version = item.version else { return item.build }
        guard let build = item.build, build != version else { return version }
        return "\(version) (\(build))"
    }
}

// MARK: - 画面に出す1行

public struct LedgerRow: Identifiable, Hashable, Sendable {
    public var item: ToolItem
    public var result: UpdateResult?
    public var custom: ToolOverride?
    public var state: UpdateState
    public var isIgnored: Bool
    public var isSkipped: Bool

    public var id: String { item.id }
    public var name: String { custom?.name ?? item.name }
    public var version: String { custom?.version ?? item.version ?? "不明" }
    public var latest: String { result?.latestVersion ?? "" }
    public var publisher: String { custom?.publisher ?? item.publisher ?? result?.sellerName ?? "不明" }
    public var publisherBasis: PublisherBasis? {
        if custom?.publisher != nil { return .manual }
        return item.publisher != nil ? item.publisherBasis : nil
    }
    public var path: String { item.path }
    public var sourceLabel: String { result?.source?.shortLabel ?? "" }
    public var stateLabel: String {
        if isIgnored { return "無視中" }
        if isSkipped { return "この版は飛ばす" }
        return state.label
    }
    /// 「更新あり」に数えるか
    public var needsUpdate: Bool { state == .available && !isIgnored && !isSkipped && !item.isMissing }
    public var order: Int {
        if isIgnored { return 9 }
        if isSkipped { return 8 }
        return state.order
    }
    public var pageURL: URL? { TextTools.webURL(custom?.pageURL ?? result?.pageURL ?? item.homepage) }

    public init(item: ToolItem, result: UpdateResult?, settings: LedgerSettings) {
        self.item = item
        self.result = result
        custom = settings.overrides[item.id]
        isIgnored = settings.ignored.contains(item.id)
        isSkipped = false
        state = result?.state ?? .notChecked
        if let result, let latest = result.latestVersion {
            var current = item
            if let v = custom?.version { current.version = v; current.build = nil }
            if state == .available || state == .needsNewerOS, current.versionKey != result.checkedVersionKey {
                // 確認したあとに手元の版が変わっていれば、比べ直す
                if item.hints.gitCommit != nil { state = .notChecked }
                else { state = UpdateChecker.compared(current.version, latest) }
            }
            isSkipped = state == .available && settings.skippedVersions[item.id] == latest
        }
    }

    /// 自分でターミナルに貼って使う、更新のコマンド
    public var updateCommand: String? { UpdatePlanner.plan(self)?.display }
}

// MARK: - 保存

public struct Snapshot: Codable, Sendable {
    public var items: [ToolItem] = []
    public var results: [String: UpdateResult] = [:]
    public var scannedAt: Date?
    public var checkedAt: Date?
    public init() {}
}

/// 設定と前回の結果を、このMacの中だけに保存する。
public struct Store: Sendable {
    public let folder: URL

    public init(folder: URL? = nil) {
        if let folder {
            self.folder = folder
        } else if let custom = ProcessInfo.processInfo.environment["TOOLLEDGER_HOME"], !custom.isEmpty {
            self.folder = URL(fileURLWithPath: custom, isDirectory: true)
        } else {
            self.folder = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("ToolLedger", isDirectory: true)
        }
    }

    public var catalogFile: URL { folder.appendingPathComponent("cask-catalog.json") }

    private func read<T: Decodable>(_ name: String, _ type: T.Type) -> T? {
        let url = folder.appendingPathComponent(name)
        guard let data = try? Data(contentsOf: url) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let value = try? decoder.decode(type, from: data) { return value }
        // 読めないファイルは上書きで消さずに、名前を変えて残す
        let backup = folder.appendingPathComponent("\(name).broken-\(Int(Date().timeIntervalSince1970))")
        try? FileManager.default.moveItem(at: url, to: backup)
        return nil
    }

    private func write<T: Encodable>(_ name: String, _ value: T) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(value).write(to: folder.appendingPathComponent(name), options: .atomic)
    }

    public func loadSettings() -> LedgerSettings { read("settings.json", LedgerSettings.self) ?? LedgerSettings() }
    public func save(_ settings: LedgerSettings) throws { try write("settings.json", settings) }
    public func loadSnapshot() -> Snapshot { read("snapshot.json", Snapshot.self) ?? Snapshot() }
    public func save(_ snapshot: Snapshot) throws { try write("snapshot.json", snapshot) }
    public func loadHistory() -> [HistoryEvent] { read("history.json", [HistoryEvent].self) ?? [] }
    /// 新しいものから5000件まで残す
    public func save(_ history: [HistoryEvent]) throws { try write("history.json", Array(history.prefix(5000))) }
}

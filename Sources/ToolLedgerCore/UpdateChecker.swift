import Foundation

/// 続けて聞きすぎないように、間をあける。
actor Pacer {
    private var recent: [Date] = []
    private let count: Int
    private let window: TimeInterval
    init(count: Int, per window: TimeInterval) {
        self.count = count
        self.window = window
    }
    func wait() async {
        while true {
            let now = Date()
            recent.removeAll { now.timeIntervalSince($0) >= window }
            if recent.count < count { recent.append(now); return }
            let delay = window - now.timeIntervalSince(recent[0])
            try? await Task.sleep(nanoseconds: UInt64(max(0.05, delay) * 1_000_000_000))
            if Task.isCancelled { return }
        }
    }
}

/// 同じ問い合わせを1回にまとめる。
actor Once<Value: Sendable> {
    private var tasks: [String: Task<Value, Error>] = [:]
    func get(_ key: String, _ make: @escaping @Sendable () async throws -> Value) async throws -> Value {
        if let task = tasks[key] { return try await task.value }
        let task = Task { try await make() }
        tasks[key] = task
        return try await task.value
    }
}

/// 1つずつ更新元に聞いて、新しい版があるかを調べる。見るだけで、何も入れ替えない。
public final class UpdateChecker: @unchecked Sendable {
    let http: HTTPClient
    let system: SystemInfo
    let cacheFile: URL?
    let runner: CommandRunning
    private let formulas = Once<FormulaCatalog>()
    private let pythons = Once<String?>()
    private let offers = Once<[SystemScanner.Offer]>()
    private let refs = Once<GitRemote>()
    private let stores = StoreShelf()
    private let appStorePacer = Pacer(count: 18, per: 60)
    private let releases = Once<Release>()
    private let catalogs = Once<CaskCatalog>()

    public init(http: HTTPClient, system: SystemInfo, cacheFile: URL? = nil, runner: CommandRunning = ProcessRunner()) {
        self.runner = runner
        self.http = http
        self.system = system
        self.cacheFile = cacheFile
    }

    public func check(_ items: [ToolItem], overrides: [String: ToolOverride] = [:],
                      progress: @escaping @Sendable (Int, Int) -> Void = { _, _ in }) async -> [String: UpdateResult] {
        let counter = Counter()
        let total = items.count
        await prefetchStore(items)
        let pairs = await concurrentMap(items, limit: 8) { item -> (String, UpdateResult) in
            var item = item
            let custom = overrides[item.id]
            if let version = custom?.version { item.version = version; item.build = nil }
            var result = await self.check(item, custom: custom)
            result.checkedVersionKey = item.versionKey
            if TextTools.webURL(result.pageURL) == nil { result.pageURL = custom?.pageURL ?? item.homepage }
            if let page = custom?.pageURL { result.pageURL = page }
            progress(await counter.next(), total)
            return (item.id, result)
        }
        return Dictionary(pairs, uniquingKeysWith: { a, _ in a })
    }

    private actor Counter {
        var value = 0
        func next() -> Int { value += 1; return value }
    }

    // MARK: どこに聞くか

    func check(_ item: ToolItem, custom: ToolOverride?) async -> UpdateResult {
        // 自分で決めた更新元を一番に使う
        if let repo = TextTools.githubRepo(custom?.githubRepo) {
            return await attempt(.github) { try await self.github(item, repo: repo) }
        }
        if let token = custom?.caskToken, !token.isEmpty {
            return await attempt(.caskCatalog) { try await self.catalog(item, token: token) }
        }
        switch item.kind {
        case .app: return await checkApp(item)
        case .formula: return homebrewFormula(item)
        case .cask: return homebrewCask(item)
        case .npm:
            guard item.identifier != nil else { return noSource("手元のフォルダにつないだものなので、公開版とは比べません") }
            return await attempt(.npm) { try await self.npm(item) }
        case .python:
            if item.identifier == nil {
                guard let repo = item.hints.githubRepo else { return noSource("直接入れたものなので、更新元が分かりません") }
                return await attempt(.github) { try await self.github(item, repo: repo) }
            }
            return await attempt(.pypi) { try await self.pypi(item) }
        case .cargo:
            if item.identifier == nil {
                guard let repo = item.hints.githubRepo else { return noSource("直接入れたものなので、更新元が分かりません") }
                return await attempt(.github) { try await self.github(item, repo: repo) }
            }
            return await attempt(.crates) { try await self.crates(item) }
        case .gem: return await attempt(.rubygems) { try await self.rubygems(item) }
        case .system: return await attempt(.system) { try await self.softwareUpdate(item) }
        case .command: return await checkCommand(item)
        case .folder:
            if item.hints.gitCommit != nil, item.hints.gitRemote != nil {
                let source: UpdateSource = item.hints.githubRepo == nil ? .git : .github
                return await attempt(source) { try await self.gitFolder(item) }
            }
            return noSource("取得元の記録がないフォルダです。「情報を直す」でGitHubのリポジトリを指定すると確認できます")
        }
    }

    private func checkApp(_ item: ToolItem) async -> UpdateResult {
        if item.hints.fromAppStore { return await attempt(.appStore) { try await self.appStore(item) } }
        var failure: UpdateResult?
        func settle(_ r: UpdateResult) -> UpdateResult? {
            if [.available, .current, .needsNewerOS].contains(r.state) { return r }
            if failure == nil, r.state != .noSource { failure = r }
            return nil
        }
        if let feed = item.hints.sparkleFeed,
           let r = settle(await attempt(.sparkle) { try await self.sparkle(item, feed: feed) }) { return await withPage(r, item) }
        if item.hints.electronBaseURL != nil || item.hints.githubRepo != nil,
           let r = settle(await attempt(.electron) { try await self.electron(item) }) { return await withPage(r, item) }
        if item.brew != nil, let r = settle(homebrewCask(item)) { return r }
        if let repo = item.identifier.flatMap({ Self.knownApps[$0] }),
           let r = settle(await attempt(.github) { try await self.github(item, repo: repo) }) { return r }
        if item.identifier?.lowercased().hasPrefix("org.python.") == true,
           let r = settle(await attempt(.pythonOrg) { try await self.pythonOrg(item) }) { return r }
        if let r = settle(await attempt(.caskCatalog) { try await self.catalog(item, token: nil) }) { return r }
        if item.identifier?.hasPrefix("com.apple.") == true {
            // Safariのように、本体がシステムの中にあるもの
            if URL(fileURLWithPath: item.path).resolvingSymlinksInPath().path.hasPrefix("/System/") {
                // Safariのように、macOSとは別に新しい版が配られることもある
                let own = await attempt(.system) { try await self.softwareUpdate(item) }
                return own.state == .available ? own
                    : UpdateResult(state: .system, source: .system, message: "macOSの更新で新しくなります")
            }
            // Appleのサイトから入れたXcodeなど
            if let r = settle(await attempt(.appStore) { try await self.appStore(item) }) { return r }
        }
        return failure ?? noSource("更新元が見つかりませんでした。「情報を直す」で指定できます")
    }

    /// 更新フィードに公式ページが書かれていなければ、Homebrewの公開一覧から補う
    private func withPage(_ result: UpdateResult, _ item: ToolItem) async -> UpdateResult {
        guard item.brew == nil, let catalog = try? await loadCatalog() else { return result }
        var r = result
        let entry = catalog.match(appFile: (item.path as NSString).lastPathComponent, bundleID: item.identifier)
        if r.pageURL == nil { r.pageURL = entry?.homepage }
        r.caskToken = entry?.token
        return r
    }

    private func loadCatalog() async throws -> CaskCatalog {
        try await catalogs.get("") { [http, system, cacheFile] in
            try await CaskCatalog.load(http: http, system: system, cacheFile: cacheFile)
        }
    }

    /// アプリの中にもHomebrewの一覧にも更新元が書かれていないが、公式の配布元がGitHubだと分かっているもの
    static let knownApps = ["com.microsoft.powershell": "PowerShell/PowerShell"]

    private func noSource(_ message: String) -> UpdateResult { UpdateResult(state: .noSource, message: message) }

    private func attempt(_ source: UpdateSource, _ body: () async throws -> UpdateResult) async -> UpdateResult {
        do {
            var r = try await body()
            if r.source == nil, r.state != .noSource { r.source = source }
            return r
        } catch let error as CommandError {
            return UpdateResult(state: .failed, source: source, message: error.message)
        } catch {
            return UpdateResult(state: .failed, source: source, message: "通信できませんでした(\(error.localizedDescription))")
        }
    }

    private func fetch(_ url: URL, headers: [String: String] = [:]) async throws -> HTTPResponse {
        var target = url
        // macOSは暗号化していない通信を止めるので、先にhttpsで試す
        if target.scheme == "http", var parts = URLComponents(url: target, resolvingAgainstBaseURL: false) {
            parts.scheme = "https"
            target = parts.url ?? target
        }
        return try await http.get(target, headers: headers)
    }

    private func body(_ url: URL, headers: [String: String] = [:]) async throws -> Data {
        let r = try await fetch(url, headers: headers)
        guard r.status == 200 else { throw CommandError(message: "更新元から応答がありませんでした(\(r.status))") }
        return r.body
    }

    /// 手元の版と比べて、状態を決める
    static func compared(_ installed: String?, _ latest: String) -> UpdateState {
        guard let installed, Version.hasNumber(installed), Version.hasNumber(latest) else { return .incomparable }
        return Version.isNewer(latest, than: installed) ? .available : .current
    }

    // MARK: アプリ

    func sparkle(_ item: ToolItem, feed: String) async throws -> UpdateResult {
        guard let url = TextTools.webURL(feed) else { return noSource("") }
        guard let entries = SparkleFeed.parse(try await body(url)) else {
            throw CommandError(message: "アプリの更新フィードを読めませんでした")
        }
        guard let best = SparkleFeed.best(entries, system: system) else {
            return UpdateResult(state: .noSource, message: "更新フィードに、このMac向けの版がありませんでした")
        }
        let state: UpdateState
        if let build = item.build, let version = best.version {
            state = Self.compared(build, version)
        } else {
            state = Self.compared(item.version, best.shortVersion ?? best.version!)
        }
        var shown = best.shortVersion ?? best.version!
        if state == .available, shown == item.version, let build = best.version { shown += " (\(build))" }
        return UpdateResult(state: state, latestVersion: shown,
                            pageURL: TextTools.webURL(best.link)?.absoluteString,
                            notes: TextTools.clip(best.descriptionHTML.map(TextTools.plain(html:))),
                            notesURL: TextTools.webURL(best.notesLink)?.absoluteString, publishedAt: best.pubDate)
    }

    func electron(_ item: ToolItem) async throws -> UpdateResult {
        let file = "\(item.hints.electronChannel ?? "latest")-mac.yml"
        var base = item.hints.electronBaseURL
        var page: String?
        if base == nil, let repo = item.hints.githubRepo {
            base = "https://github.com/\(repo)/releases/latest/download"
            page = "https://github.com/\(repo)/releases/latest"
        }
        guard let base, let url = TextTools.webURL(base)?.appendingPathComponent(file) else { return noSource("") }
        let map = TextTools.flatYAML(String(decoding: try await body(url), as: UTF8.self))
        guard let latest = map["version"] else { throw CommandError(message: "アプリの更新フィードを読めませんでした") }
        return UpdateResult(state: Self.compared(item.version, latest), latestVersion: latest, pageURL: page,
                            notesURL: page, publishedAt: map["releaseDate"])
    }

    func appStore(_ item: ToolItem) async throws -> UpdateResult {
        guard let id = item.identifier else { return noSource("バンドルIDがないため、App Storeに聞けません") }
        let ios = item.hints.isIOSApp
        var found = await stores.get(id, ios: ios)
        if found == nil {
            // 設定した国になければ、アメリカのストアも見る
            for country in system.country == "us" ? ["us"] : [system.country, "us"] {
                found = try await storeLookup([id], ios: ios, country: country)[id.lowercased()]
                if found != nil { break }
            }
        }
        guard let app = found else {
            return noSource("App Storeに見つかりませんでした。配布が終わったアプリの可能性があります")
        }
        let latest = app.version
        var result = UpdateResult(state: Self.compared(item.version, latest), latestVersion: latest,
                                  pageURL: app.page, notes: TextTools.clip(app.notes), publishedAt: app.date,
                                  sellerName: app.seller)
        if result.state == .available, let min = app.minimumOS, !ios,
           Version.isNewer(min, than: system.osVersion) {
            result.state = .needsNewerOS
            result.message = "新しい \(latest) を入れるには、macOS \(min)以上が必要です"
        }
        return result
    }

    struct StoreApp: Sendable {
        var version: String
        var page: String?
        var notes: String?
        var date: String?
        var seller: String?
        var minimumOS: String?
    }

    actor StoreShelf {
        private var apps: [String: StoreApp] = [:]
        func put(_ found: [String: StoreApp], ios: Bool) { for (k, v) in found { apps["\(ios)|\(k)"] = v } }
        func get(_ id: String, ios: Bool) -> StoreApp? { apps["\(ios)|\(id.lowercased())"] }
    }

    /// App Storeのアプリは、50件ずつまとめて聞いておく
    private func prefetchStore(_ items: [ToolItem]) async {
        for ios in [false, true] {
            let ids = items.filter { $0.hints.fromAppStore && $0.hints.isIOSApp == ios }.compactMap(\.identifier)
            for start in stride(from: 0, to: ids.count, by: 50) {
                let part = Array(ids[start..<min(start + 50, ids.count)])
                if let found = try? await storeLookup(part, ios: ios, country: system.country) { await stores.put(found, ios: ios) }
            }
        }
    }

    private func storeLookup(_ ids: [String], ios: Bool, country: String) async throws -> [String: StoreApp] {
        await appStorePacer.wait()
        var parts = URLComponents(string: "https://itunes.apple.com/lookup")!
        parts.queryItems = [URLQueryItem(name: "bundleId", value: ids.joined(separator: ",")), URLQueryItem(name: "country", value: country)]
        if !ios { parts.queryItems!.append(URLQueryItem(name: "entity", value: "macSoftware")) }
        let r = try await fetch(parts.url!)
        guard r.status == 200, let json = JSON(data: r.body) else {
            throw CommandError(message: r.status == 403 || r.status == 429
                ? "App Storeへの問い合わせが混み合っています。しばらくして試してください" : "App Storeから応答がありませんでした(\(r.status))")
        }
        var result: [String: StoreApp] = [:]
        for app in json["results"].array {
            // iPhone版の番号を、Mac版と取り違えない
            guard ios || app["kind"].string == "mac-software", let version = app["version"].string else { continue }
            guard let id = app["bundleId"].string ?? (ids.count == 1 ? ids[0] : nil) else { continue }
            result[id.lowercased()] = StoreApp(version: version, page: app["trackViewUrl"].string?.replacingOccurrences(of: "&uo=4", with: ""),
                                               notes: app["releaseNotes"].string, date: app["currentVersionReleaseDate"].string,
                                               seller: app["sellerName"].string, minimumOS: app["minimumOsVersion"].string)
        }
        return result
    }

    // MARK: Appleのソフトウェアアップデート

    func softwareUpdate(_ item: ToolItem) async throws -> UpdateResult {
        let list = try await self.offers.get("") { [runner] in
            guard let out = try? await runner.run("/usr/sbin/softwareupdate", ["-l"], environment: ["LC_ALL": "C"], timeout: 180),
                  out.status == 0 else { throw CommandError(message: "ソフトウェアアップデートに聞けませんでした") }
            return SystemScanner.offers(out.text + "\n" + out.errorText)
        }
        let mine = list.filter { offer in
            item.name == "macOS" ? offer.title.hasPrefix("macOS") : offer.title.hasPrefix(item.name)
        }.filter { Self.compared(item.version, $0.version) == .available }
        guard !mine.isEmpty else { return UpdateResult(state: .current, latestVersion: item.version) }
        // 今と同じ世代の更新を先に出し、新しい世代はその下に書く
        let major = item.version?.split(separator: ".").first
        let sorted = mine.sorted { Version.isNewer($0.version, than: $1.version) }
        let pick = sorted.first { $0.version.split(separator: ".").first == major } ?? sorted[0]
        let others = sorted.filter { $0 != pick }.map(\.title)
        return UpdateResult(state: .available, latestVersion: pick.version,
                            message: others.isEmpty ? "システム設定の「ソフトウェアアップデート」から入れられます"
                                : "システム設定の「ソフトウェアアップデート」から入れられます。ほかに \(others.joined(separator: "、")) もあります")
    }

    /// python.orgのインストーラで入れたPythonに付くアプリ。同じ3.x系の中で比べる。
    func pythonOrg(_ item: ToolItem) async throws -> UpdateResult {
        guard let version = item.version, version.split(separator: ".").count >= 2 else { return noSource("") }
        let minor = version.split(separator: ".").prefix(2).joined(separator: ".")
        let latest = try await pythons.get(minor) {
            let list = JSON(data: try await self.body(URL(string:
                "https://www.python.org/api/v2/downloads/release/?is_published=true&pre_release=false&version=3")!))
            let releases = (list?.array ?? []).compactMap { r -> (String, String)? in
                guard let name = r["name"].string, name.hasPrefix("Python \(minor)."),
                      let id = r["resource_uri"].string?.split(separator: "/").last else { return nil }
                return (String(name.dropFirst(7)), String(id))
            }.sorted { Version.isNewer($0.0, than: $1.0) }
            // 古い系列の新しい版は、Mac用のインストーラが配られないことがある
            for (number, id) in releases.prefix(12) {
                let files = JSON(data: try await self.body(URL(string: "https://www.python.org/api/v2/downloads/release_file/?release=\(id)")!))
                if files?.array.contains(where: { $0["url"].string?.hasSuffix(".pkg") == true }) == true { return number }
            }
            return nil
        }
        guard let latest else { return noSource("python.orgに、この系列のMac用の配布がありません") }
        return UpdateResult(state: Self.compared(version, latest), latestVersion: latest, pageURL: "https://www.python.org/downloads/macos/")
    }

    // MARK: 単体のコマンド

    private func checkCommand(_ item: ToolItem) async -> UpdateResult {
        if let known = KnownCommand.table[item.name] {
            if let package = known.npm {
                var asNpm = item
                asNpm.identifier = package
                var r = await attempt(.npm) { try await self.npm(asNpm) }
                r.pageURL = known.homepage
                return explainMissing(r, item)
            }
            if let repo = known.github { return explainMissing(await attempt(.github) { try await self.github(item, repo: repo) }, item) }
        }
        if item.goModule != nil, let module = item.identifier {
            return await attempt(.goProxy) { try await self.goProxy(item, module: module) }
        }
        // 自分で書いた小さなスクリプトを、同じ名前のツールと取り違えない
        let real = URL(fileURLWithPath: item.path).resolvingSymlinksInPath().path
        guard item.installedBy != nil || CommandScanner.isMachO(real) else {
            return noSource("自分で置いたスクリプトのようです。「情報を直す」でGitHubのリポジトリを指定すると確認できます")
        }
        let r = await attempt(.caskCatalog) { () async throws -> UpdateResult in
            let formula = try await self.formulas.get("") { [http, cacheFile] in
                try await FormulaCatalog.load(http: http, cacheFile: cacheFile?.deletingLastPathComponent().appendingPathComponent("formula-catalog.json"))
            }.match(command: item.name)
            if let formula {
                return UpdateResult(state: Self.compared(item.version, formula.version), latestVersion: formula.version,
                                    pageURL: formula.homepage, message: "Homebrewの公開一覧の「\(formula.name)」と名前で照らし合わせた結果です")
            }
            guard let cask = try await self.loadCatalog().match(command: item.name) else {
                return self.noSource("更新元が見つかりませんでした。「情報を直す」で指定できます")
            }
            return UpdateResult(state: Version.caskState(cask: cask.version, short: item.version, build: nil) ?? .incomparable,
                                latestVersion: cask.version.split(separator: ",").first.map(String.init), pageURL: cask.homepage,
                                message: "Homebrewの公開一覧の「\(cask.token)」と名前で照らし合わせた結果です")
        }
        return explainMissing(r, item)
    }

    private func explainMissing(_ result: UpdateResult, _ item: ToolItem) -> UpdateResult {
        guard result.state == .incomparable, item.version == nil else { return result }
        var r = result
        r.message = "手元の版が分かりません。「版を聞く」を押すと、コマンドに --version を付けて調べます"
        return r
    }

    func goProxy(_ item: ToolItem, module: String) async throws -> UpdateResult {
        guard let url = URL(string: "https://proxy.golang.org/\(GoBinary.escape(module))/@latest") else { return noSource("") }
        guard let latest = JSON(data: try await body(url))?["Version"].string else { throw CommandError(message: "Goの公開一覧を読めませんでした") }
        return UpdateResult(state: Self.compared(item.version, latest), latestVersion: latest.hasPrefix("v") ? String(latest.dropFirst()) : latest,
                            pageURL: item.homepage ?? "https://pkg.go.dev/\(module)")
    }

    func crates(_ item: ToolItem) async throws -> UpdateResult {
        let name = item.identifier!
        guard let url = URL(string: "https://crates.io/api/v1/crates/\(name)") else { return noSource("") }
        guard let crate = JSON(data: try await body(url))?["crate"],
              let latest = crate["max_stable_version"].string ?? crate["max_version"].string else {
            throw CommandError(message: "crates.ioを読めませんでした")
        }
        return UpdateResult(state: Self.compared(item.version, latest), latestVersion: latest, pageURL: "https://crates.io/crates/\(name)")
    }

    func rubygems(_ item: ToolItem) async throws -> UpdateResult {
        let name = item.identifier!
        guard let url = URL(string: "https://rubygems.org/api/v1/versions/\(name)/latest.json") else { return noSource("") }
        guard let latest = JSON(data: try await body(url))?["version"].string, latest != "unknown" else {
            return noSource("RubyGemsに公開されていないパッケージです")
        }
        return UpdateResult(state: Self.compared(item.version, latest), latestVersion: latest, pageURL: "https://rubygems.org/gems/\(name)")
    }

    // MARK: Homebrew

    func homebrewFormula(_ item: ToolItem) -> UpdateResult {
        guard let brew = item.brew else { return noSource("") }
        var r = UpdateResult(state: brew.outdated ? .available : .current, source: .homebrew,
                             latestVersion: brew.latest, pageURL: item.homepage)
        if brew.pinned { r.message = "Homebrewで固定(pin)しているため、自動では上がりません" }
        return r
    }

    func homebrewCask(_ item: ToolItem) -> UpdateResult {
        guard let brew = item.brew, let latest = brew.latest else { return noSource("") }
        let shown = latest.split(separator: ",").first.map(String.init) ?? latest
        var r = UpdateResult(state: .incomparable, source: .homebrew, latestVersion: shown, pageURL: item.homepage)
        if item.kind == .app, let state = Version.caskState(cask: latest, short: item.version, build: item.build) {
            // 自分で更新するアプリはHomebrewの記録とずれるので、アプリ本体の番号で比べる
            r.state = state
        } else if latest == "latest" {
            r.latestVersion = nil
            r.message = "いつも最新版が配られる形で、番号がありません"
        } else if item.kind == .cask {
            r.state = brew.outdated ? .available : Self.compared(item.version, latest)
        } else {
            r.message = "Homebrewとアプリで番号の付け方が違うため、比べられません"
        }
        return r
    }

    func catalog(_ item: ToolItem, token: String?) async throws -> UpdateResult {
        let catalog = try await loadCatalog()
        let found = token.map { catalog.entry(token: $0) }
            ?? catalog.match(appFile: (item.path as NSString).lastPathComponent, bundleID: item.identifier)
        guard let entry = found else {
            if let token { throw CommandError(message: "Homebrewの公開一覧に「\(token)」がありません") }
            return noSource("")
        }
        let shown = entry.version.split(separator: ",").first.map(String.init) ?? entry.version
        var r = UpdateResult(state: .incomparable, latestVersion: entry.version == "latest" ? nil : shown,
                             pageURL: entry.homepage)
        if let state = Version.caskState(cask: entry.version, short: item.version, build: item.build) {
            r.state = state
            r.caskToken = entry.token
            r.message = "Homebrewの公開一覧の「\(entry.token)」と名前で照らし合わせた結果です"
        } else {
            r.message = "公開一覧の「\(entry.token)」と番号の付け方が違うため、比べられません"
        }
        if r.state == .available, let min = entry.minimumOS, Version.isNewer(min, than: system.osVersion) {
            r.state = .needsNewerOS
            r.message = "新しい \(shown) を入れるには、macOS \(min)以上が必要です"
        }
        return r
    }

    // MARK: パッケージ

    func npm(_ item: ToolItem) async throws -> UpdateResult {
        let name = item.identifier!
        let escaped = name.replacingOccurrences(of: "/", with: "%2F")
        guard let url = URL(string: "https://registry.npmjs.org/\(escaped)/latest") else { return noSource("") }
        let r = try await fetch(url)
        if r.status == 404 { return noSource("npmに公開されていないパッケージです") }
        guard r.status == 200, let latest = JSON(data: r.body)?["version"].string else {
            throw CommandError(message: "npmから応答がありませんでした(\(r.status))")
        }
        return UpdateResult(state: Self.compared(item.version, latest), latestVersion: latest,
                            pageURL: "https://www.npmjs.com/package/\(name)")
    }

    func pypi(_ item: ToolItem) async throws -> UpdateResult {
        let name = PythonScanner.normalize(item.identifier!)
        guard let url = URL(string: "https://pypi.org/pypi/\(name)/json") else { return noSource("") }
        let r = try await fetch(url)
        if r.status == 404 { return noSource("PyPIに公開されていないパッケージです") }
        guard r.status == 200, let json = JSON(data: r.body), var latest = json["info"]["version"].string else {
            throw CommandError(message: "PyPIから応答がありませんでした(\(r.status))")
        }
        var message: String?
        if let python = item.pythonVersion, !Self.python(python, satisfies: json["info"]["requires_python"].string) {
            // 最新版がこのPythonに対応していなければ、対応している中で一番新しい版と比べる
            let usable = json["releases"].dictionary.compactMap { version, files -> String? in
                let ok = JSON(files).array.contains {
                    !$0["yanked"].bool && Self.python(python, satisfies: $0["requires_python"].string)
                }
                return ok && !Version.isPrerelease(version) ? version : nil
            }.max { Version.isNewer($1, than: $0) }
            message = "最新の \(latest) は、このPython \(python)に対応していません"
            latest = usable ?? item.version ?? latest
        }
        return UpdateResult(state: Self.compared(item.version, latest), latestVersion: latest,
                            pageURL: "https://pypi.org/project/\(name)/", message: message)
    }

    /// ">=3.9,<4" のような条件を、"3.12" の形で分かっているPythonが満たすか
    static func python(_ python: String, satisfies spec: String?) -> Bool {
        guard let spec, !spec.trimmingCharacters(in: .whitespaces).isEmpty else { return true }
        for raw in spec.split(separator: ",") {
            let clause = raw.trimmingCharacters(in: .whitespaces)
            guard let op = ["~=", ">=", "<=", "==", "!=", ">", "<"].first(where: clause.hasPrefix) else { continue }
            var target = clause.dropFirst(op.count).trimmingCharacters(in: .whitespaces)
            if target.hasSuffix(".*") { target.removeLast(2) }
            let numbers = target.split(separator: ".").map(String.init)
            let minor = numbers.prefix(2).joined(separator: ".")
            let hasPatch = numbers.count > 2 && numbers[2] != "0"
            let order = Version.compare(python, minor)
            let ok: Bool
            switch op {
            case ">=": ok = order != .orderedAscending
            case ">": ok = hasPatch ? order != .orderedAscending : order == .orderedDescending
            case "<=": ok = order != .orderedDescending
            case "<": ok = hasPatch ? order != .orderedDescending : order == .orderedAscending
            case "==": ok = numbers.count == 1 ? python.hasPrefix(target + ".") : order == .orderedSame
            case "!=": ok = numbers.count > 2 || order != .orderedSame
            default:   // ~=
                ok = numbers.count > 2 ? order == .orderedSame
                    : order != .orderedAscending && python.split(separator: ".").first == target.split(separator: ".").first
            }
            if !ok { return false }
        }
        return true
    }

    // MARK: GitHub

    struct Release: Sendable {
        var tag: String?
        var notes: String?
        var url: String?
        var date: String?
    }

    static let githubHeaders = ["Accept": "application/vnd.github+json", "X-GitHub-Api-Version": "2022-11-28"]
    static let limitMessage = "GitHubが混み合っています。1時間ほどあけて試してください"

    func latestRelease(_ repo: String) async throws -> Release {
        try await releases.get(repo) {
            let r = try await self.fetch(URL(string: "https://api.github.com/repos/\(repo)/releases/latest")!,
                                         headers: Self.githubHeaders)
            switch r.status {
            case 200:
                let json = JSON(data: r.body)
                return Release(tag: json?["tag_name"].string, notes: json?["body"].string,
                               url: json?["html_url"].string, date: json?["published_at"].string)
            case 404:
                return Release()
            case 403, 429:
                // 回数制限のときは、公開ページの移動先からタグ名だけを読む
                let page = try await self.fetch(URL(string: "https://github.com/\(repo)/releases/latest")!)
                guard page.status == 200, let final = page.finalURL else { throw CommandError(message: Self.limitMessage) }
                let parts = final.pathComponents
                guard let i = parts.firstIndex(of: "tag"), i + 1 < parts.count else { return Release() }
                return Release(tag: parts[(i + 1)...].joined(separator: "/"), url: final.absoluteString)
            default:
                throw CommandError(message: "GitHubから応答がありませんでした(\(r.status))")
            }
        }
    }

    private func remoteRefs(_ remote: String) async throws -> GitRemote {
        try await refs.get(remote) {
            guard let url = GitRemote.refsURL(remote) else { throw CommandError(message: "gitの取得元のURLを読めませんでした") }
            let r = try await self.fetch(url, headers: ["User-Agent": "git/2.0 (ToolLedger)"])
            if r.status == 401 || r.status == 404 { throw CommandError(message: "取得元が非公開か、なくなっているため確認できません") }
            guard r.status == 200, let parsed = GitRemote.parse(r.body) else {
                throw CommandError(message: "gitの取得元から応答がありませんでした(\(r.status))")
            }
            return parsed
        }
    }

    /// gitで取ってきたフォルダ。手元のコミットと、取得元の先頭を比べる。
    func gitFolder(_ item: ToolItem) async throws -> UpdateResult {
        let remoteURL = item.hints.gitRemote!, commit = item.hints.gitCommit!
        if item.hints.gitTag != nil {
            // タグで版を固定しているときは、版どうしを比べる
            if let repo = item.hints.githubRepo { return try await github(item, repo: repo) }
            let remote = try await remoteRefs(remoteURL)
            guard let newest = remote.newestTag, let number = Version.fromTag(newest) else { return noSource("取得元に、番号の付いた版がありません") }
            var r = UpdateResult(state: Self.compared(item.hints.gitTag.flatMap(Version.fromTag), number), latestVersion: number, pageURL: item.homepage)
            r.latestTag = newest
            return r
        }
        guard let head = try await remoteRefs(remoteURL).head else { return noSource("取得元に中身がありません") }
        var r = UpdateResult(state: .current, pageURL: item.homepage, message: "手元は取得元の先頭と同じです")
        if head == commit { return r }
        r.state = .available
        r.latestVersion = "新しい変更あり"
        r.message = "取得元の先頭が、手元と違うコミットに進んでいます"
        guard let repo = item.hints.githubRepo,
              let compare = try? await fetch(URL(string: "https://api.github.com/repos/\(repo)/compare/\(commit)...\(head)")!, headers: Self.githubHeaders),
              compare.status == 200, let ahead = JSON(data: compare.body)?["ahead_by"].int else { return r }
        // 件数まで分かったとき。手元のほうが進んでいるだけなら、更新はいらない
        if ahead == 0 {
            r.state = .current
            r.latestVersion = nil
            r.message = "手元のほうが取得元より進んでいます"
        } else {
            r.latestVersion = "+\(ahead)件の変更"
            r.message = "手元より新しい変更が\(ahead)件あります"
            r.notesURL = "https://github.com/\(repo)/compare/\(commit)...\(head)"
        }
        return r
    }

    func github(_ item: ToolItem, repo: String) async throws -> UpdateResult {
        let release = try await latestRelease(repo)
        guard let tag = release.tag else {
            // 公開版(Release)を作らないリポジトリは、番号の付いたタグで比べる
            let remote = try await remoteRefs("https://github.com/\(repo).git")
            guard let newest = remote.newestTag, let number = Version.fromTag(newest) else {
                return noSource("GitHubに、番号の付いた版がありません")
            }
            var r = UpdateResult(state: Self.compared(item.hints.gitTag.flatMap(Version.fromTag) ?? item.version, number), latestVersion: number,
                                 pageURL: "https://github.com/\(repo)/tags")
            r.latestTag = newest
            return r
        }
        var result = UpdateResult(state: .incomparable, latestVersion: Version.fromTag(tag) ?? tag,
                                  pageURL: release.url ?? "https://github.com/\(repo)",
                                  notes: TextTools.clip(release.notes), publishedAt: release.date)
        result.latestTag = tag
        let installed = item.hints.gitTag.flatMap(Version.fromTag) ?? item.version
        result.state = Self.compared(installed, Version.fromTag(tag) ?? tag)
        if result.state == .incomparable {
            result.message = installed == nil ? "手元の版が分かりません。「情報を直す」でバージョンを入れると比べられます"
                : "番号の付け方が違うため、比べられません"
        }
        return result
    }
}

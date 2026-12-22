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
    private let appStorePacer = Pacer(count: 18, per: 60)
    private let releases = Once<Release>()
    private let catalogs = Once<CaskCatalog>()

    public init(http: HTTPClient, system: SystemInfo, cacheFile: URL? = nil) {
        self.http = http
        self.system = system
        self.cacheFile = cacheFile
    }

    public func check(_ items: [ToolItem], overrides: [String: ToolOverride] = [:],
                      progress: @escaping @Sendable (Int, Int) -> Void = { _, _ in }) async -> [String: UpdateResult] {
        let counter = Counter()
        let total = items.count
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
        case .command: return noSource("「情報を直す」でGitHubのリポジトリを指定すると確認できます")
        case .folder:
            guard let repo = item.hints.githubRepo else {
                return noSource("「情報を直す」でGitHubのリポジトリを指定すると確認できます")
            }
            return await attempt(.github) { try await self.github(item, repo: repo) }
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
        if let r = settle(await attempt(.caskCatalog) { try await self.catalog(item, token: nil) }) { return r }
        if item.identifier?.hasPrefix("com.apple.") == true {
            // Safariのように、本体がシステムの中にあるもの
            if URL(fileURLWithPath: item.path).resolvingSymlinksInPath().path.hasPrefix("/System/") {
                return UpdateResult(state: .system, source: .system, message: "macOSの更新で新しくなります")
            }
            // Appleのサイトから入れたXcodeなど
            if let r = settle(await attempt(.appStore) { try await self.appStore(item) }) { return r }
        }
        return failure ?? noSource("更新元が見つかりませんでした。「情報を直す」で指定できます")
    }

    /// 更新フィードに公式ページが書かれていなければ、Homebrewの公開一覧から補う
    private func withPage(_ result: UpdateResult, _ item: ToolItem) async -> UpdateResult {
        guard result.pageURL == nil, item.homepage == nil, let catalog = try? await loadCatalog() else { return result }
        var r = result
        r.pageURL = catalog.match(appFile: (item.path as NSString).lastPathComponent, bundleID: item.identifier)?.homepage
        return r
    }

    private func loadCatalog() async throws -> CaskCatalog {
        try await catalogs.get("") { [http, system, cacheFile] in
            try await CaskCatalog.load(http: http, system: system, cacheFile: cacheFile)
        }
    }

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
        await appStorePacer.wait()
        var parts = URLComponents(string: "https://itunes.apple.com/lookup")!
        parts.queryItems = [URLQueryItem(name: "bundleId", value: id), URLQueryItem(name: "country", value: system.country)]
        if !item.hints.isIOSApp { parts.queryItems!.append(URLQueryItem(name: "entity", value: "macSoftware")) }
        let r = try await fetch(parts.url!)
        guard r.status == 200, let json = JSON(data: r.body) else {
            throw CommandError(message: r.status == 403 || r.status == 429
                ? "App Storeへの問い合わせが混み合っています。しばらくして試してください" : "App Storeから応答がありませんでした(\(r.status))")
        }
        // iPhone版の番号を、Mac版と取り違えない
        let wanted = json["results"].array.first { item.hints.isIOSApp || $0["kind"].string == "mac-software" }
        guard let app = wanted, let latest = app["version"].string else {
            return noSource("App Store(\(system.country))に見つかりませんでした。配布が終わったか、別の国のストアのアプリです")
        }
        var result = UpdateResult(state: Self.compared(item.version, latest), latestVersion: latest,
                                  pageURL: app["trackViewUrl"].string?.replacingOccurrences(of: "&uo=4", with: ""),
                                  notes: TextTools.clip(app["releaseNotes"].string),
                                  publishedAt: app["currentVersionReleaseDate"].string,
                                  sellerName: app["sellerName"].string)
        if result.state == .available, let min = app["minimumOsVersion"].string, !item.hints.isIOSApp,
           Version.isNewer(min, than: system.osVersion) {
            result.state = .needsNewerOS
            result.message = "新しい \(latest) を入れるには、macOS \(min)以上が必要です"
        }
        return result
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
    static let limitMessage = "GitHubの回数制限(1時間60回)に達しました。1時間ほどあけて試してください"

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

    func github(_ item: ToolItem, repo: String) async throws -> UpdateResult {
        // gitで取ってきたフォルダは、手元のコミットと公開中の先頭を比べる
        if let commit = item.hints.gitCommit, item.hints.gitTag == nil, repo == item.hints.githubRepo {
            let r = try await fetch(URL(string: "https://api.github.com/repos/\(repo)/compare/\(commit)...HEAD")!,
                                    headers: Self.githubHeaders)
            var result = UpdateResult(state: .incomparable, pageURL: "https://github.com/\(repo)")
            switch r.status {
            case 200:
                let ahead = JSON(data: r.body)?["ahead_by"].int ?? 0
                result.state = ahead > 0 ? .available : .current
                result.message = ahead > 0 ? "手元より新しい変更が\(ahead)件あります" : "手元は公開中の先頭と同じです"
                if ahead > 0 {
                    result.latestVersion = "+\(ahead)件の変更"
                    result.notesURL = "https://github.com/\(repo)/compare/\(commit)...HEAD"
                }
            case 404: result.message = "手元のコミットがGitHubにないため、比べられません"
            case 403, 429: throw CommandError(message: Self.limitMessage)
            default: throw CommandError(message: "GitHubから応答がありませんでした(\(r.status))")
            }
            return result
        }
        let release = try await latestRelease(repo)
        guard let tag = release.tag else {
            return noSource("GitHubに公開版(Release)がありません")
        }
        var result = UpdateResult(state: .incomparable, latestVersion: Version.fromTag(tag) ?? tag,
                                  pageURL: release.url ?? "https://github.com/\(repo)",
                                  notes: TextTools.clip(release.notes), publishedAt: release.date)
        let installed = item.hints.gitTag.flatMap(Version.fromTag) ?? item.version
        result.state = Self.compared(installed, Version.fromTag(tag) ?? tag)
        if result.state == .incomparable {
            result.message = installed == nil ? "手元の版が分かりません。「情報を直す」でバージョンを入れると比べられます"
                : "番号の付け方が違うため、比べられません"
        }
        return result
    }
}

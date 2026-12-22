import Foundation

/// Homebrewの公開一覧に載っているアプリ1つ分。
struct CaskEntry: Codable, Equatable, Sendable {
    var token: String
    var version: String
    var apps: [String]
    /// 片付け方の説明に出てくる、バンドルIDらしい文字列
    var ids: [String]
    /// このcaskが入れるコマンドの名前
    var binaries: [String] = []
    var homepage: String?
    var minimumOS: String?

    static func appNames(_ cask: JSON) -> [String] {
        cask["artifacts"].array.flatMap { artifact -> [String] in
            let values = artifact["app"].array
            guard !values.isEmpty else { return [] }
            if let target = artifact["target"].string { return [(target as NSString).lastPathComponent] }
            if let target = values.compactMap({ $0["target"].string }).first {
                return [(target as NSString).lastPathComponent]
            }
            return values.compactMap { $0.string.map { ($0 as NSString).lastPathComponent } }
        }
    }

    static func parse(_ cask: JSON, system: SystemInfo) -> CaskEntry? {
        guard let token = cask["token"].string, var version = cask["version"].string,
              !cask["disabled"].bool else { return nil }
        if let key = codename(system), let special = cask["variations"][key]["version"].string { version = special }
        var ids = Set<String>(), binaries = Set<String>()
        for artifact in cask["artifacts"].array {
            for text in artifact["uninstall"].allStrings() + artifact["zap"].allStrings() {
                ids.formUnion(bundleIDs(in: text))
            }
            let binary = artifact["binary"].array
            if let source = binary.first?.string {
                let target = artifact["target"].string ?? binary.compactMap { $0["target"].string }.first ?? source
                binaries.insert((target as NSString).lastPathComponent)
            }
        }
        return CaskEntry(token: token, version: version, apps: appNames(cask), ids: ids.sorted(),
                         binaries: binaries.sorted(), homepage: cask["homepage"].string,
                         minimumOS: cask["depends_on"]["macos"][">="].array.first?.string)
    }

    static func bundleIDs(in text: String) -> [String] {
        text.split(separator: "/").compactMap { piece in
            var s = String(piece)
            for suffix in [".plist", ".savedState", ".binarycookies", ".sfl*", ".sfl2", ".sfl3", "*"] where s.hasSuffix(suffix) {
                s.removeLast(suffix.count)
            }
            return s.range(of: "^[A-Za-z][A-Za-z0-9-]*(\\.[A-Za-z0-9_-]+){2,}$", options: .regularExpression) != nil ? s : nil
        }
    }

    /// Homebrewが、macOSの版ごとの違いを書くときの名前
    static func codename(_ system: SystemInfo) -> String? {
        let names = ["13": "ventura", "14": "sonoma", "15": "sequoia", "26": "tahoe", "27": "golden_gate"]
        guard let major = system.osVersion.split(separator: ".").first, let name = names[String(major)] else { return nil }
        return system.isAppleSilicon ? "arm64_\(name)" : name
    }
}

/// Homebrewを使っていなくても、公開一覧から最新版の番号を調べる。
struct CaskCatalog: Sendable {
    private var byApp: [String: [CaskEntry]] = [:]
    /// アプリの名前が書かれていない(インストーラで入る)ものを、バンドルIDから引く
    private var byID: [String: [CaskEntry]] = [:]
    private var byBinary: [String: [CaskEntry]] = [:]
    private var byToken: [String: CaskEntry] = [:]

    init(_ entries: [CaskEntry]) {
        for e in entries {
            byToken[e.token] = e
            for app in e.apps { byApp[app.lowercased(), default: []].append(e) }
            if e.apps.isEmpty { for id in Set(e.ids.map { $0.lowercased() }) { byID[id, default: []].append(e) } }
            for name in e.binaries { byBinary[name, default: []].append(e) }
        }
    }

    func entry(token: String) -> CaskEntry? { byToken[token] }

    /// 名前が同じでも、バンドルIDから別のアプリだと分かるものは除く。
    func match(appFile: String, bundleID: String?) -> CaskEntry? {
        var list = byApp[appFile.lowercased()] ?? []
        if let id = bundleID?.lowercased() {
            let vendor = id.split(separator: ".").prefix(2).joined(separator: ".") + "."
            list = list.filter { e in
                e.ids.isEmpty || e.ids.contains { ($0.lowercased() + ".").hasPrefix(vendor) }
            }
            let exact = list.filter { $0.ids.contains { $0.lowercased() == id } }
            if !exact.isEmpty { list = exact }
            if list.isEmpty {
                list = byID[id] ?? []
                // "Microsoft Word" と "microsoft-word" のように、名前がそろうものがあれば、それを使う
                let name = (appFile as NSString).deletingPathExtension.lowercased().replacingOccurrences(of: " ", with: "-")
                if let same = list.first(where: { $0.token == name }) { return same }
            }
        }
        // "foo" と "foo@beta" があれば、ふつうの版を使う
        let stable = list.filter { !$0.token.contains("@") }
        if !stable.isEmpty { list = stable }
        return list.count == 1 ? list[0] : nil
    }

    func match(command: String) -> CaskEntry? {
        let list = (byBinary[command] ?? []).filter { !$0.token.contains("@") }
        return list.first { $0.token == command } ?? (list.count == 1 ? list[0] : nil)
    }

    // MARK: 取得と保存

    private struct Saved: Codable {
        var fetchedAt: Date
        var system: String
        var entries: [CaskEntry]
    }

    static let url = URL(string: "https://formulae.brew.sh/api/cask.json")!

    /// 1日1回だけ取り直す。取れないときは、前に取ったものを使う。
    static func load(http: HTTPClient, system: SystemInfo, cacheFile: URL?, now: Date = Date()) async throws -> CaskCatalog {
        let key = "2-\(system.osVersion)-\(system.isAppleSilicon)"
        let saved = cacheFile.flatMap { try? Data(contentsOf: $0) }.flatMap { try? JSONDecoder().decode(Saved.self, from: $0) }
        if let saved, saved.system == key, now.timeIntervalSince(saved.fetchedAt) < 86_400 { return CaskCatalog(saved.entries) }
        do {
            let response = try await http.get(url, headers: [:])
            guard response.status == 200, let json = JSON(data: response.body) else {
                throw CommandError(message: "Homebrewの公開一覧を取れませんでした(\(response.status))")
            }
            let entries = json.array.compactMap { CaskEntry.parse($0, system: system) }
            guard !entries.isEmpty else { throw CommandError(message: "Homebrewの公開一覧が空でした") }
            if let cacheFile, let data = try? JSONEncoder().encode(Saved(fetchedAt: now, system: key, entries: entries)) {
                try? FileManager.default.createDirectory(at: cacheFile.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? data.write(to: cacheFile, options: .atomic)
            }
            return CaskCatalog(entries)
        } catch {
            if let saved { return CaskCatalog(saved.entries) }
            throw error
        }
    }
}

/// Homebrewの公開一覧のうち、コマンドの分。単体で置かれたコマンドの最新版を調べる。
struct FormulaCatalog: Sendable {
    struct Entry: Codable, Equatable, Sendable {
        var name: String
        var version: String
        var commands: [String]
        var homepage: String?
    }
    private struct Saved: Codable {
        var fetchedAt: Date
        var entries: [Entry]
    }
    private var byCommand: [String: [Entry]] = [:]

    init(_ entries: [Entry]) {
        for e in entries { for c in e.commands { byCommand[c, default: []].append(e) } }
    }

    func match(command: String) -> Entry? {
        let list = (byCommand[command] ?? []).filter { !$0.name.contains("@") }
        return list.first { $0.name == command } ?? (list.count == 1 ? list[0] : nil)
    }

    static let url = URL(string: "https://formulae.brew.sh/api/formula.json")!

    static func parse(_ json: JSON) -> [Entry] {
        json.array.compactMap { f in
            guard let name = f["name"].string, let version = f["versions"]["stable"].string, !f["disabled"].bool else { return nil }
            let commands = f["executables"].array.compactMap { $0.string.map { ($0 as NSString).lastPathComponent } }
            return commands.isEmpty ? nil : Entry(name: name, version: version, commands: commands, homepage: f["homepage"].string)
        }
    }

    static func load(http: HTTPClient, cacheFile: URL?, now: Date = Date()) async throws -> FormulaCatalog {
        let saved = cacheFile.flatMap { try? Data(contentsOf: $0) }.flatMap { try? JSONDecoder().decode(Saved.self, from: $0) }
        if let saved, now.timeIntervalSince(saved.fetchedAt) < 86_400 { return FormulaCatalog(saved.entries) }
        do {
            let response = try await http.get(url, headers: [:])
            guard response.status == 200, let json = JSON(data: response.body) else {
                throw CommandError(message: "Homebrewの公開一覧を取れませんでした(\(response.status))")
            }
            let entries = parse(json)
            if let cacheFile, !entries.isEmpty, let data = try? JSONEncoder().encode(Saved(fetchedAt: now, entries: entries)) {
                try? FileManager.default.createDirectory(at: cacheFile.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? data.write(to: cacheFile, options: .atomic)
            }
            return FormulaCatalog(entries)
        } catch {
            if let saved { return FormulaCatalog(saved.entries) }
            throw error
        }
    }
}

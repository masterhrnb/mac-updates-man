import Foundation

/// 更新に使うコマンドを、よくある置き場所から探す。
enum ToolFinder {
    static func find(_ name: String, home: String, extra: [String] = []) -> String? {
        let dirs = extra + ["/opt/homebrew/bin", "/usr/local/bin", "\(home)/.local/bin", "\(home)/.cargo/bin",
                            "\(home)/Library/pnpm", "\(home)/Library/pnpm/bin", "\(home)/.bun/bin", "\(home)/.volta/bin",
                            "/usr/local/go/bin", "/opt/homebrew/opt/rustup/bin", "/usr/local/opt/rustup/bin"]
            + Glob.expand("~/.nvm/versions/node/*/bin", home: home).reversed()
            + (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map(String.init)
        return dirs.map { "\($0)/\(name)" }.first { FileManager.default.isExecutableFile(atPath: $0) }
    }
}

/// pnpm・Yarn・Bunで全体に入れたもの。自分で入れたものだけが、隣の package.json に書かれている。
struct NodeManagerScanner: Sendable {
    static let places = [("pnpm", "~/Library/pnpm/global/*"), ("pnpm", "~/Library/pnpm/global/*/*"),
                         ("pnpm", "~/.local/share/pnpm/global/*"),
                         ("yarn", "~/.config/yarn/global"), ("bun", "~/.bun/install/global")]
    let home: String

    func scan() -> [ToolItem] {
        // pnpmは同じ中身を、本体のフォルダとリンクの両方で置く。更新しても名前が変わらないリンクのほうを使う
        var seen = Set<String>()
        func isLink(_ path: String) -> Bool { (try? FileManager.default.destinationOfSymbolicLink(atPath: path)) != nil }
        return Self.places.flatMap { manager, pattern in
            let roots = Glob.expand(pattern, home: home)
            return (roots.filter(isLink) + roots.filter { !isLink($0) }).flatMap { root -> [ToolItem] in
                guard seen.insert(URL(fileURLWithPath: root).resolvingSymlinksInPath().path).inserted, let data = FileManager.default.contents(atPath: root + "/package.json"), let json = JSON(data: data)
                else { return [] }
                let wanted = Set(json["dependencies"].dictionary.keys)
                let tool = ToolFinder.find(manager, home: home)
                return NpmScanner.packages(in: root + "/node_modules", linksAreLocal: false).compactMap { item in
                    guard wanted.contains(item.name) else { return nil }
                    var item = item
                    item.installedBy = manager
                    item.isDependency = false
                    item.toolPath = tool
                    return item
                }
            }
        }
    }
}

/// `cargo install` で入れたもの。
struct CargoScanner: Sendable {
    let home: String

    func scan() -> (items: [ToolItem], bins: Set<String>) {
        var bins = Set<String>()
        let root = home + "/.cargo"
        // rustupが入れるコマンドは、rustupの1行にまとめる
        if FileManager.default.fileExists(atPath: root + "/bin/rustup") {
            bins = ["cargo", "rustc", "rustdoc", "rustfmt", "cargo-fmt", "clippy-driver", "cargo-clippy", "cargo-miri",
                    "rust-gdb", "rust-gdbgui", "rust-lldb", "rust-analyzer", "rls"]
        }
        guard let data = FileManager.default.contents(atPath: root + "/.crates2.json"), let json = JSON(data: data) else {
            return ([], bins)
        }
        let tool = ToolFinder.find("cargo", home: home)
        var items: [ToolItem] = []
        for (key, value) in json["installs"].dictionary.sorted(by: { $0.key < $1.key }) {
            let parts = key.split(separator: " ", maxSplits: 2).map(String.init)
            guard parts.count >= 2 else { continue }
            let names = JSON(value)["bins"].array.compactMap(\.string)
            bins.formUnion(names)
            var item = ToolItem(id: "cargo:\(parts[0])", kind: .cargo, name: parts[0], identifier: parts[0],
                                path: "\(root)/bin/\(names.first ?? parts[0])", version: parts[1], installedBy: "cargo")
            item.toolPath = tool
            if parts.count > 2, !parts[2].contains("registry+"), !parts[2].contains("sparse+") {
                item.identifier = nil
                item.note = "crates.ioではなく、場所を指定して入れたものです"
                item.hints.githubRepo = TextTools.githubRepo(parts[2].trimmingCharacters(in: CharacterSet(charactersIn: "()")))
            }
            items.append(item)
        }
        return (items, bins)
    }
}

/// RubyGemsで入れたもの。ほかのgemの部品になっているものは、部品として扱う。
struct GemScanner: Sendable {
    static let patterns = [
        "~/.gem/ruby/*/specifications", "~/.local/share/gem/ruby/*/specifications",
        "~/.rbenv/versions/*/lib/ruby/gems/*/specifications", "~/.anyenv/envs/rbenv/versions/*/lib/ruby/gems/*/specifications",
        "~/.asdf/installs/ruby/*/lib/ruby/gems/*/specifications", "~/.local/share/mise/installs/ruby/*/lib/ruby/gems/*/specifications",
        "/opt/homebrew/lib/ruby/gems/*/specifications", "/usr/local/lib/ruby/gems/*/specifications",
        "/Library/Ruby/Gems/*/specifications",
    ]
    /// Rubyに最初から付いてくるもの
    static let bundled: Set<String> = ["minitest", "power_assert", "rake", "test-unit", "rexml", "rss", "net-ftp", "net-imap", "net-pop",
                                       "net-smtp", "matrix", "prime", "rbs", "typeprof", "debug", "racc", "mutex_m", "getoptlong",
                                       "base64", "bigdecimal", "observer", "abbrev", "rinda", "drb", "nkf", "syslog", "csv", "repl_type_completor",
                                       "bundler", "irb", "net-telnet", "xmlrpc", "did_you_mean", "rubygems-update", "net-http", "sqlite3", "reline", "rdoc", "logger", "ostruct", "pstore", "benchmark", "fiddle", "readline"]
    let home: String
    var patterns = GemScanner.patterns

    func scan() -> [ToolItem] {
        patterns.flatMap { Glob.expand($0, home: home) }.flatMap { dir -> [ToolItem] in
            let fm = FileManager.default
            var used = Set<String>()
            var newest: [String: ToolItem] = [:]
            for file in ((try? fm.contentsOfDirectory(atPath: dir)) ?? []).sorted() where file.hasSuffix(".gemspec") {
                guard let data = fm.contents(atPath: "\(dir)/\(file)") else { continue }
                let text = String(decoding: data, as: UTF8.self)
                guard let name = Self.first("s\\.name = \"([^\"]+)\"", text), let version = Self.first("s\\.version = \"([^\"]+)\"", text)
                else { continue }
                used.formUnion(Self.all("add_(?:runtime_)?dependency\\(\\s*(?:%q<|\")([^>\"]+)", text).filter { $0 != name })
                if let old = newest[name]?.version, !Version.isNewer(version, than: old) { continue }
                let root = (dir as NSString).deletingLastPathComponent
                var item = ToolItem(id: "gem:\(root):\(name)", kind: .gem, name: name, identifier: name,
                                    path: "\(root)/gems/\(name)-\(version)", version: version,
                                    homepage: TextTools.webURL(Self.first("s\\.homepage = \"([^\"]+)\"", text))?.absoluteString,
                                    installedBy: "gem")
                if let who = Self.first("s\\.authors = \\[\"([^\"]+)\"", text) {
                    item.publisher = Self.unescape(who)
                    item.publisherBasis = .declared
                }
                item.toolPath = Self.gemCommand(for: root)
                newest[name] = item
            }
            return newest.values.sorted { $0.name < $1.name }.map { item in
                var item = item
                item.isDependency = used.contains(item.name) || Self.bundled.contains(item.name)
                return item
            }
        }
    }

    /// "Dur\\xC3\\xA1n" のように書かれた文字を元に戻す
    static func unescape(_ s: String) -> String {
        var bytes: [UInt8] = []
        var rest = Substring(s)
        while let c = rest.first {
            if rest.hasPrefix("\\x"), let byte = UInt8(rest.dropFirst(2).prefix(2), radix: 16) {
                bytes.append(byte)
                rest = rest.dropFirst(4)
            } else {
                bytes += Array(String(c).utf8)
                rest = rest.dropFirst()
            }
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    /// そのgemを入れたRubyの gem コマンド
    static func gemCommand(for root: String) -> String? {
        var candidates: [String] = []
        if let range = root.range(of: "/lib/ruby/gems/") {
            let prefix = String(root[..<range.lowerBound])
            candidates.append(prefix + "/bin/gem")
            candidates += Glob.expand(prefix + "/opt/ruby*/bin", home: "").map { $0 + "/gem" }
        }
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    static func all(_ pattern: String, _ text: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let ns = text as NSString
        return regex.matches(in: text, range: NSRange(location: 0, length: ns.length)).map { ns.substring(with: $0.range(at: 1)) }
    }
    static func first(_ pattern: String, _ text: String) -> String? { all(pattern, text).first }
}

/// macOS本体と、Appleのコマンドラインツール。
struct SystemScanner: Sendable {
    let runner: CommandRunning

    func scan() async -> [ToolItem] {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        let number = v.patchVersion == 0 ? "\(v.majorVersion).\(v.minorVersion)" : "\(v.majorVersion).\(v.minorVersion).\(v.patchVersion)"
        var items = [ToolItem(id: "system:macos", kind: .system, name: "macOS", identifier: "macOS", path: "/System",
                              publisher: "Apple", publisherBasis: .inferred, version: number, installedBy: "ソフトウェアアップデート")]
        if let out = try? await runner.run("/usr/sbin/pkgutil", ["--pkg-info", "com.apple.pkg.CLTools_Executables"],
                                           environment: [:], timeout: 10), out.status == 0,
           let full = PackageReceipt.parse(out.text).version {
            // "16.4.0.0.1.1747106510" の後ろは組み立て番号
            let version = full.split(separator: ".").prefix(2).joined(separator: ".")
            items.append(ToolItem(id: "system:clt", kind: .system, name: "Command Line Tools", identifier: "Command Line Tools",
                                  path: "/Library/Developer/CommandLineTools", publisher: "Apple", publisherBasis: .inferred,
                                  version: version, installedBy: "ソフトウェアアップデート"))
        }
        return items
    }

    struct Offer: Equatable {
        var title: String
        var version: String
    }

    /// `softwareupdate -l` の表示を読む
    static func offers(_ text: String) -> [Offer] {
        text.split(whereSeparator: \.isNewline).compactMap { line in
            guard let t = line.range(of: "Title: "), let v = line.range(of: ", Version: ") else { return nil }
            let version = line[v.upperBound...].prefix { $0 != "," }
            return Offer(title: String(line[t.upperBound..<v.lowerBound]), version: version.trimmingCharacters(in: .whitespaces))
        }
    }
}

/// インストーラ(.pkg)で入れたものの記録。
struct PackageReceipt: Equatable {
    var id: String?
    var version: String?

    static func owner(of path: String, runner: CommandRunning) async -> PackageReceipt? {
        guard let out = try? await runner.run("/usr/sbin/pkgutil", ["--file-info", path], environment: [:], timeout: 10),
              out.status == 0 else { return nil }
        let receipt = parse(out.text)
        return receipt.id == nil ? nil : receipt
    }

    static func parse(_ text: String) -> PackageReceipt {
        var r = PackageReceipt()
        for line in text.split(whereSeparator: \.isNewline) {
            let kv = line.split(separator: ":", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            guard kv.count == 2 else { continue }
            // 同じファイルを何度も入れ直していれば、最後の記録が今のもの
            if kv[0] == "pkgid" || kv[0] == "package-id" { r.id = kv[1] }
            if kv[0] == "pkg-version" || kv[0] == "version", Version.hasNumber(kv[1]), kv[1] != "0" { r.version = kv[1] }
        }
        return r
    }
}

/// `go version -m` で、Goのコマンドに書き込まれた名前と版を読む。コマンド自体は動かさない。
struct GoBinary: Equatable {
    var install: String
    var module: String
    var version: String

    static func read(_ path: String, go: String, runner: CommandRunning) async -> GoBinary? {
        guard let out = try? await runner.run(go, ["version", "-m", path], environment: [:], timeout: 10), out.status == 0 else { return nil }
        return parse(out.text)
    }

    static func parse(_ text: String) -> GoBinary? {
        var install: String?, module: (String, String)?
        for line in text.split(whereSeparator: \.isNewline) {
            let f = line.split(separator: "\t", omittingEmptySubsequences: true).map(String.init)
            if f.first == "path", f.count > 1 { install = f[1] }
            if f.first == "mod", f.count > 2 { module = (f[1], f[2]) }
        }
        guard let install, let module, module.1.hasPrefix("v") else { return nil }
        return GoBinary(install: install, module: module.0, version: String(module.1.dropFirst()))
    }

    /// 公開一覧のURLでは、大文字を "!小文字" と書く決まり
    static func escape(_ module: String) -> String {
        module.map { $0.isUppercase ? "!" + $0.lowercased() : String($0) }.joined()
    }
}

/// アプリのプログラムの中に書かれた、更新フィードのURLを探す。
enum EmbeddedFeed {
    static func find(app contents: String, bundleID: String?, executable: String?, home: String) -> String? {
        let fm = FileManager.default
        guard fm.fileExists(atPath: contents + "/Frameworks/Sparkle.framework") else { return nil }
        // アプリの設定に保存されていることがある
        if let id = bundleID, let data = fm.contents(atPath: "\(home)/Library/Preferences/\(id).plist"),
           let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
           let feed = TextTools.webURL(plist["SUFeedURL"] as? String) { return feed.absoluteString }
        guard let executable,
              let data = try? Data(contentsOf: URL(fileURLWithPath: "\(contents)/MacOS/\(executable)"), options: .alwaysMapped),
              data.count < 400_000_000 else { return nil }
        return search(data)
    }

    static func search(_ data: Data) -> String? {
        let head = Data("https://".utf8)
        var from = data.startIndex
        var fallback: String?
        while let hit = data.range(of: head, in: from..<data.endIndex) {
            let limit = data.index(hit.lowerBound, offsetBy: 300, limitedBy: data.endIndex) ?? data.endIndex
            let end = data[hit.lowerBound..<limit].firstIndex { $0 <= 0x20 || $0 >= 0x7F || $0 == 0x22 || $0 == 0x3C || $0 == 0x3E } ?? limit
            let text = String(decoding: data[hit.lowerBound..<end], as: UTF8.self).lowercased()
            if text.contains(".xml") || text.contains("appcast"), !text.contains("%"), !text.contains("xml-namespaces"),
               let url = TextTools.webURL(String(decoding: data[hit.lowerBound..<end], as: UTF8.self)) {
                // ベータ版用のフィードも並んでいることがあるので、ふつうの版を優先する
                if text.contains("appcast"), !["beta", "nightly", "dev", "alpha", "test"].contains(where: text.contains) { return url.absoluteString }
                if fallback == nil, text.contains("appcast") { fallback = url.absoluteString }
            }
            from = max(end, hit.upperBound)
        }
        return fallback
    }
}

/// 署名と公証(Appleの検査)が正しいかを調べる。大きいアプリは数秒かかるので、頼まれたときだけ動かす。
public enum SignatureCheck {
    public static func run(_ path: String, isApp: Bool, runner: CommandRunning = ProcessRunner()) async -> String {
        guard let verify = try? await runner.run("/usr/bin/codesign", ["--verify", "--strict", path], environment: ["LC_ALL": "C"], timeout: 120)
        else { return "検査を最後まで終えられませんでした" }
        guard verify.status == 0 else {
            return verify.errorText.contains("not signed at all") ? "署名がありません" : "署名と中身が合っていません。入れ直しをおすすめします"
        }
        guard isApp else { return "署名は正しく、書き換えられていません" }
        let assess = try? await runner.run("/usr/sbin/spctl", ["--assess", "--type", "execute", "-vv", path], environment: [:], timeout: 120)
        let text = (assess?.errorText ?? "") + (assess?.text ?? "")
        if assess?.status == 0 {
            if text.contains("Notarized Developer ID") { return "署名は正しく、Appleの公証も通っています" }
            if text.contains("App Store") { return "署名は正しく、App Storeのアプリです" }
            return "署名は正しく、macOSが起動を認めています"
        }
        return "署名は正しいですが、Appleの公証は確かめられませんでした"
    }
}

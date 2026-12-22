import Foundation

/// "~/.nvm/versions/node/*/lib" のような場所の指定を、実際のフォルダに広げる。
enum Glob {
    static func expand(_ pattern: String, home: String) -> [String] {
        let full = pattern.hasPrefix("~") ? home + pattern.dropFirst() : pattern
        var paths = [""]
        for part in full.split(separator: "/").map(String.init) {
            if part.contains("*") {
                let pieces = part.split(separator: "*", maxSplits: 1, omittingEmptySubsequences: false)
                let head = String(pieces[0]), tail = String(pieces[1])
                paths = paths.flatMap { base -> [String] in
                    let names = (try? FileManager.default.contentsOfDirectory(atPath: base.isEmpty ? "/" : base)) ?? []
                    return names.sorted().filter {
                        !$0.hasPrefix(".") && $0.hasPrefix(head) && $0.hasSuffix(tail)
                            && $0.count >= head.count + tail.count
                    }.map { "\(base)/\($0)" }
                }
            } else {
                paths = paths.map { "\($0)/\(part)" }
            }
        }
        return paths.filter { FileManager.default.fileExists(atPath: $0) }
    }
}

/// npmで全体に入れた(-g)パッケージ。npmは動かさず、フォルダの中の package.json を読む。
struct NpmScanner: Sendable {
    static let patterns = [
        "/opt/homebrew/lib/node_modules", "/usr/local/lib/node_modules",
        "~/.npm-global/lib/node_modules", "~/.local/lib/node_modules", "~/node_modules_global/lib/node_modules",
        "~/.nvm/versions/node/*/lib/node_modules", "~/.nodebrew/node/*/lib/node_modules",
        "~/.nodenv/versions/*/lib/node_modules", "~/.anyenv/envs/nodenv/versions/*/lib/node_modules",
        "~/.asdf/installs/nodejs/*/lib/node_modules", "~/.local/share/mise/installs/node/*/lib/node_modules",
        "~/.volta/tools/image/packages/*/lib/node_modules",
        "~/Library/Application Support/fnm/node-versions/*/installation/lib/node_modules",
        "~/.local/share/fnm/node-versions/*/installation/lib/node_modules",
    ]

    let home: String
    var patterns = NpmScanner.patterns

    func scan() -> [ToolItem] {
        var roots = patterns.flatMap { Glob.expand($0, home: home) }
        // ~/.npmrc に書かれた置き場所
        if let rc = FileManager.default.contents(atPath: home + "/.npmrc") {
            for line in String(decoding: rc, as: UTF8.self).split(whereSeparator: \.isNewline) {
                let kv = line.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
                if kv.count == 2, kv[0] == "prefix" {
                    let prefix = kv[1].replacingOccurrences(of: "${HOME}", with: home)
                    roots += Glob.expand(prefix + "/lib/node_modules", home: home)
                }
            }
        }
        var seen = Set<String>()
        return roots.flatMap { root -> [ToolItem] in
            let real = URL(fileURLWithPath: root).resolvingSymlinksInPath().path
            guard seen.insert(real).inserted else { return [] }
            let prefix = ((root as NSString).deletingLastPathComponent as NSString).deletingLastPathComponent
            let volta = root.contains("/.volta/")
            let tool = volta ? ToolFinder.find("volta", home: home) : "\(prefix)/bin/npm"
            return Self.packages(in: root).map { item in
                var item = item
                if volta { item.installedBy = "volta" }
                if let tool, FileManager.default.isExecutableFile(atPath: tool) { item.toolPath = tool }
                return item
            }
        }
    }

    static func packages(in root: String, linksAreLocal: Bool = true) -> [ToolItem] {
        let fm = FileManager.default
        var dirs: [String] = []
        for name in ((try? fm.contentsOfDirectory(atPath: root)) ?? []).sorted() where !name.hasPrefix(".") {
            if name.hasPrefix("@") {
                let scoped = ((try? fm.contentsOfDirectory(atPath: "\(root)/\(name)")) ?? []).sorted()
                dirs += scoped.filter { !$0.hasPrefix(".") }.map { "\(root)/\(name)/\($0)" }
            } else {
                dirs.append("\(root)/\(name)")
            }
        }
        return dirs.compactMap { dir in
            guard let data = fm.contents(atPath: dir + "/package.json"), let json = JSON(data: data),
                  let name = json["name"].string else { return nil }
            var item = ToolItem(id: "npm:\(dir)", kind: .npm, name: name, identifier: name, path: dir,
                                version: json["version"].string, installedBy: "npm",
                                // Node.jsに最初から付いてくるもの
                                isDependency: name == "npm" || name == "corepack")
            let author = json["author"]
            if let who = author["name"].string ?? author.string.flatMap(personName) {
                item.publisher = who
                item.publisherBasis = .declared
            }
            let repo = json["repository"]["url"].string ?? json["repository"].string
            if let github = TextTools.githubRepo(repo?.replacingOccurrences(of: "github:", with: "")) {
                item.homepage = "https://github.com/\(github)"
                if item.publisher == nil {
                    item.publisher = github.split(separator: "/").first.map(String.init)
                    item.publisherBasis = .inferred
                }
            }
            if let home = TextTools.webURL(json["homepage"].string) { item.homepage = home.absoluteString }
            // npm link でつないだ自作のものは、公開版と比べない
            if linksAreLocal, (try? fm.destinationOfSymbolicLink(atPath: dir)) != nil {
                item.note = "手元のフォルダにつないだもの(npm link)です"
                item.identifier = nil
            }
            return item
        }
    }

    /// "Name <mail> (url)" から名前だけを取り出す
    static func personName(_ s: String) -> String? {
        let name = s.prefix { $0 != "<" && $0 != "(" }.trimmingCharacters(in: CharacterSet(charactersIn: " \"\t"))
        return name.isEmpty || name.contains("@") ? nil : name
    }
}

/// pip・pipx・uvで入れたもの。Pythonは動かさず、*.dist-info を読む。
struct PythonScanner: Sendable {
    static let sitePatterns = [
        "/opt/homebrew/lib/python*/site-packages", "/usr/local/lib/python*/site-packages",
        "/Library/Frameworks/Python.framework/Versions/*/lib/python*/site-packages",
        "~/Library/Python/*/lib/python/site-packages", "~/.pyenv/versions/*/lib/python*/site-packages",
        "~/.anyenv/envs/pyenv/versions/*/lib/python*/site-packages",
        "~/.asdf/installs/python/*/lib/python*/site-packages",
        "~/.local/share/mise/installs/python/*/lib/python*/site-packages",
        "~/miniconda3/lib/python*/site-packages", "~/anaconda3/lib/python*/site-packages",
        "~/miniforge3/lib/python*/site-packages", "/opt/miniconda3/lib/python*/site-packages",
        "/opt/anaconda3/lib/python*/site-packages",
    ]
    /// ツールごとに専用の置き場所を作る入れ方。中心のパッケージだけを載せる。
    static let toolPatterns = [
        ("pipx", "~/.local/pipx/venvs/*"), ("pipx", "~/.local/share/pipx/venvs/*"),
        ("pipx", "~/Library/Application Support/pipx/venvs/*"),
        ("uv", "~/.local/share/uv/tools/*"),
    ]

    let home: String
    var sitePatterns = PythonScanner.sitePatterns

    func scan() -> [ToolItem] {
        var items: [ToolItem] = []
        var seen = Set<String>()
        for site in sitePatterns.flatMap({ Glob.expand($0, home: home) }) {
            guard seen.insert(URL(fileURLWithPath: site).resolvingSymlinksInPath().path).inserted else { continue }
            let python = Self.interpreter(for: site)
            let managed = python.map(Self.isExternallyManaged) ?? false
            items += Self.packages(in: site).map { item in
                var item = item
                item.toolPath = python
                if managed { item.externallyManaged = true }
                return item
            }
        }
        for (tool, pattern) in Self.toolPatterns {
            let command = ToolFinder.find(tool, home: home)
            for venv in Glob.expand(pattern, home: home) {
                let wanted = Self.normalize((venv as NSString).lastPathComponent)
                for site in Glob.expand(venv + "/lib/python*/site-packages", home: home) {
                    for var item in Self.packages(in: site) where Self.normalize(item.name) == wanted {
                        item.isDependency = false
                        item.installedBy = tool
                        item.toolPath = command
                        item.path = venv
                        item.id = "python:\(venv)"
                        items.append(item)
                    }
                }
            }
        }
        return items
    }

    /// そのパッケージを使っているPython本体
    static func interpreter(for site: String) -> String? {
        guard let version = pythonVersion(from: site) else { return nil }
        let name = "python\(version)"
        var candidates: [String] = []
        if site.contains("/Library/Python/") {
            candidates = ["/Library/Frameworks/Python.framework/Versions/\(version)/bin/\(name)", "/opt/homebrew/bin/\(name)",
                          "/usr/local/bin/\(name)"]
            if version == "3.9" { candidates.append("/usr/bin/python3") }
        } else if let range = site.range(of: "/lib/python", options: .backwards) {
            candidates = ["\(site[..<range.lowerBound])/bin/\(name)"]
        }
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    static func isExternallyManaged(_ python: String) -> Bool {
        let real = URL(fileURLWithPath: python).resolvingSymlinksInPath()
        let version = pythonVersion(from: python.replacingOccurrences(of: "/bin/python", with: "/bin/")) ?? "3"
        let lib = real.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("lib/python\(version)/EXTERNALLY-MANAGED")
        return FileManager.default.fileExists(atPath: lib.path)
    }

    static func normalize(_ name: String) -> String {
        name.lowercased().replacingOccurrences(of: "[-_.]+", with: "-", options: .regularExpression)
    }

    static func packages(in site: String) -> [ToolItem] {
        let fm = FileManager.default
        let names = ((try? fm.contentsOfDirectory(atPath: site)) ?? []).filter { $0.hasSuffix(".dist-info") }.sorted()
        let python = pythonVersion(from: site)
        return names.compactMap { dir in
            let base = "\(site)/\(dir)"
            guard let data = fm.contents(atPath: base + "/METADATA") else { return nil }
            let meta = metadata(String(decoding: data, as: UTF8.self))
            guard let name = meta["name"]?.first else { return nil }
            let installer = fm.contents(atPath: base + "/INSTALLER")
                .map { String(decoding: $0, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) } ?? "pip"
            let requested = fm.fileExists(atPath: base + "/REQUESTED")
            let bundled = ["pip", "setuptools", "wheel"].contains(normalize(name))
            var item = ToolItem(id: "python:\(site):\(normalize(name))", kind: .python, name: name, identifier: name,
                                path: site, version: meta["version"]?.first,
                                installedBy: python.map { "\(installer)(Python \($0))" } ?? installer,
                                isDependency: !requested || bundled || installer == "conda" || installer == "brew",
                                pythonVersion: python)
            for key in ["author", "author-email", "maintainer", "maintainer-email"] {
                let people = (meta[key]?.first ?? "").split(separator: ",").compactMap { NpmScanner.personName(String($0)) }
                if !people.isEmpty {
                    item.publisher = people.joined(separator: ", ")
                    item.publisherBasis = .declared
                    break
                }
            }
            let urls = (meta["project-url"] ?? []).compactMap { line -> (String, String)? in
                let kv = line.split(separator: ",", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
                return kv.count == 2 ? (kv[0].lowercased(), kv[1]) : nil
            }
            let page = meta["home-page"]?.first(where: { $0.lowercased() != "unknown" })
                ?? urls.first { ["homepage", "home", "repository", "source", "github"].contains($0.0) }?.1
                ?? urls.first?.1
            item.homepage = TextTools.webURL(page)?.absoluteString
            if let direct = fm.contents(atPath: base + "/direct_url.json").flatMap({ JSON(data: $0) }) {
                // PyPIからではなく、フォルダやGitHubから直接入れたもの
                item.isDependency = false
                item.identifier = nil
                item.note = "PyPIではなく、場所を指定して直接入れたものです"
                if direct["vcs_info"].exists {
                    item.hints.githubRepo = TextTools.githubRepo(direct["url"].string)
                    item.hints.gitCommit = direct["vcs_info"]["commit_id"].string
                }
            }
            return item
        }
    }

    static func pythonVersion(from path: String) -> String? {
        for part in path.split(separator: "/").reversed() {
            let text = part.hasPrefix("python") ? part.dropFirst(6) : part
            if text.range(of: "^3\\.\\d+$", options: .regularExpression) != nil { return String(text) }
        }
        return nil
    }

    /// METADATAの見出し部分。本文(説明文)は読まない。
    static func metadata(_ text: String) -> [String: [String]] {
        var result: [String: [String]] = [:]
        for line in text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            if line.isEmpty { break }
            if line.first == " " || line.first == "\t" { continue }
            guard let colon = line.firstIndex(of: ":") else { continue }
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if !value.isEmpty { result[line[..<colon].lowercased(), default: []].append(value) }
        }
        return result
    }
}

/// ほかの方法で管理されていない、単体のコマンド。
struct CommandScanner: Sendable {
    static let patterns = ["/usr/local/bin", "~/.local/bin", "~/bin", "~/.cargo/bin", "~/go/bin"]
    /// ここにつながっているものは、ほかの種類で載せている
    static let managed = ["/Cellar/", "/Caskroom/", "/Homebrew/", "/node_modules/", "/pipx/", "/uv/tools/",
                          "/uv/python/", ".app/", "/Library/Frameworks/", "/site-packages/", "/.volta/", "/.nvm/", "/ruby/gems/"]

    let home: String
    let runner: CommandRunning
    var patterns = CommandScanner.patterns
    /// ほかの種類で載せているコマンドの名前(~/.cargo/bin の中)
    var cargoBins: Set<String> = []

    func scan() async -> [ToolItem] {
        let fm = FileManager.default
        var found: [ToolItem] = []
        var seen = Set<String>()
        for dir in patterns.flatMap({ Glob.expand($0, home: home) }) {
            for name in ((try? fm.contentsOfDirectory(atPath: dir)) ?? []).sorted() where !name.hasPrefix(".") {
                let path = "\(dir)/\(name)"
                let real = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: real, isDirectory: &isDir), !isDir.boolValue,
                      fm.isExecutableFile(atPath: real), !Self.managed.contains(where: real.contains),
                      !real.hasPrefix("/usr/bin/"), !real.hasPrefix("/System/"),
                      !(dir.hasSuffix("/.cargo/bin") && cargoBins.contains(name)),
                      seen.insert(real).inserted else { continue }
                var item = ToolItem(id: "command:\(path)", kind: .command, name: name, path: path,
                                    version: Self.version(inPath: real))
                if real != path { item.note = "本体の場所: \(real)" }
                found.append(item)
            }
        }
        let go = ToolFinder.find("go", home: home)
        return await concurrentMap(found, limit: 8) { item in
            var item = item
            let real = URL(fileURLWithPath: item.path).resolvingSymlinksInPath().path
            if let receipt = await PackageReceipt.owner(of: real, runner: runner) {
                item.installedBy = "インストーラ(\(receipt.id ?? ""))"
                if item.version == nil { item.version = receipt.version }
            }
            if let known = KnownCommand.table[item.name] {
                item.publisher = known.publisher
                item.publisherBasis = .inferred
                item.homepage = known.homepage
            }
            if item.path.contains("/go/bin/"), let go, let info = await GoBinary.read(real, go: go, runner: runner) {
                item.identifier = info.module
                item.goModule = info.install
                item.version = info.version
                item.toolPath = go
                item.installedBy = "go install"
                if let repo = TextTools.githubRepo("https://" + info.module) {
                    item.homepage = "https://github.com/\(repo)"
                    item.publisher = repo.split(separator: "/").first.map(String.init)
                    item.publisherBasis = .inferred
                }
            }
            guard Self.isMachO(item.path) else { return item }
            if let sign = await CodeSignature.read(item.path, runner: runner), let who = sign.publisher {
                item.publisher = who
                item.publisherBasis = .signature
                item.teamID = sign.teamID
            }
            return item
        }
    }

    /// 勝手にコマンドを動かさないため、置き場所の名前に番号があるときだけ使う
    static func version(inPath path: String) -> String? {
        let parts: [String] = path.split(separator: "/").map(String.init)
        let found = parts.last { $0.range(of: "^v?\\d+(\\.\\d+)+$", options: .regularExpression) != nil }
        guard let found else { return nil }
        return found.hasPrefix("v") ? String(found.dropFirst()) : found
    }

    static func isMachO(_ path: String) -> Bool {
        guard let handle = FileHandle(forReadingAtPath: path) else { return false }
        defer { try? handle.close() }
        guard let head = try? handle.read(upToCount: 4), head.count == 4 else { return false }
        return [[0xCF, 0xFA, 0xED, 0xFE], [0xCA, 0xFE, 0xBA, 0xBE], [0xCA, 0xFE, 0xBA, 0xBF],
                [0xCE, 0xFA, 0xED, 0xFE]].contains(Array(head))
    }
}

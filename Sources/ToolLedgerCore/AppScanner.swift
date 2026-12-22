import Foundation

/// アプリ(.app)を探して、名前・バージョン・発行元・更新情報の置き場所を読む。
struct AppScanner: Sendable {
    let runner: CommandRunning
    var home = NSHomeDirectory()

    func scan(roots: [String]) async -> [ToolItem] {
        // 別名(シンボリックリンク)と本体の両方があれば、本体だけを載せる
        let all = roots.flatMap { Self.findApps(in: $0) }
        let isLink = { (path: String) in (try? FileManager.default.destinationOfSymbolicLink(atPath: path)) != nil }
        var seen = Set<String>()
        let paths = (all.filter { !isLink($0) } + all.filter(isLink)).filter {
            seen.insert(URL(fileURLWithPath: $0).resolvingSymlinksInPath().path).inserted
        }
        return await concurrentMap(paths, limit: 8) { await self.inspect($0) }.compactMap { $0 }
    }

    /// フォルダの中を3段目まで探す。アプリの中身には入らない。
    static func findApps(in root: String, depth: Int = 3) -> [String] {
        let fm = FileManager.default
        guard depth > 0, let names = try? fm.contentsOfDirectory(atPath: root) else { return [] }
        var found: [String] = []
        for name in names.sorted() where !name.hasPrefix(".") {
            let path = (root as NSString).appendingPathComponent(name)
            if name.lowercased().hasSuffix(".app") {
                found.append(path)
                continue
            }
            var isDir: ObjCBool = false
            let isLink = (try? fm.destinationOfSymbolicLink(atPath: path)) != nil
            guard !isLink, (name as NSString).pathExtension.isEmpty || name.contains(" "),
                  fm.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue else { continue }
            found += findApps(in: path, depth: depth - 1)
        }
        return found
    }

    func inspect(_ path: String) async -> ToolItem? {
        guard var item = Self.readBundle(path, home: home) else { return nil }
        if let signature = await CodeSignature.read(path, runner: runner) {
            item.publisher = signature.publisher
            item.publisherBasis = signature.publisher == nil ? nil : .signature
            item.teamID = signature.teamID
            if item.note == nil { item.note = signature.note }
        }
        return item
    }

    /// Info.plistなど、ファイルを読むだけで分かる分
    static func readBundle(_ path: String, home: String = NSHomeDirectory()) -> ToolItem? {
        let fm = FileManager.default
        var contents = path + "/Contents"
        var hints = SourceHints()
        if !fm.fileExists(atPath: contents + "/Info.plist") {
            // iPhone・iPad用アプリは Wrapper の中に本体がある
            let wrapper = path + "/Wrapper"
            guard let inner = (try? fm.contentsOfDirectory(atPath: wrapper))?.first(where: { $0.hasSuffix(".app") })
            else { return nil }
            contents = wrapper + "/" + inner
            hints.isIOSApp = true
            hints.fromAppStore = true
        }
        guard let data = fm.contents(atPath: contents + "/Info.plist"),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil),
              let info = plist as? [String: Any] else { return nil }

        if fm.fileExists(atPath: contents + "/_MASReceipt/receipt") { hints.fromAppStore = true }
        if let feed = info["SUFeedURL"] as? String { hints.sparkleFeed = TextTools.webURL(feed)?.absoluteString }
        if let yml = fm.contents(atPath: contents + "/Resources/app-update.yml") {
            let map = TextTools.flatYAML(String(decoding: yml, as: UTF8.self))
            hints.electronChannel = map["channel"]
            if map["provider"] == "github", let owner = map["owner"], let repo = map["repo"] {
                hints.githubRepo = TextTools.githubRepo("\(owner)/\(repo)")
            } else if map["provider"] == "generic" {
                hints.electronBaseURL = TextTools.webURL(map["url"])?.absoluteString
            }
        }
        func text(_ key: String) -> String? {
            guard let v = info[key] else { return nil }
            let s = "\(v)".trimmingCharacters(in: .whitespacesAndNewlines)
            return s.isEmpty ? nil : s
        }
        if hints.sparkleFeed == nil, !hints.fromAppStore {
            hints.sparkleFeed = EmbeddedFeed.find(app: contents, bundleID: text("CFBundleIdentifier"),
                                                  executable: text("CFBundleExecutable"), home: home)
        }
        let file = ((path as NSString).lastPathComponent as NSString).deletingPathExtension
        var item = ToolItem(id: "app:\(path)", kind: .app, name: file, identifier: text("CFBundleIdentifier"),
                            path: path, version: text("CFBundleShortVersionString") ?? text("CFBundleVersion"),
                            build: text("CFBundleVersion"), hints: hints)
        if hints.isIOSApp { item.note = "iPhone・iPad用のアプリです" }
        if hints.fromAppStore { item.installedBy = "App Store" }
        return item
    }
}

/// `codesign -dv` の表示から、署名の名義を読む。署名が正しいかの検査まではしない。
struct CodeSignature: Equatable {
    var publisher: String?
    var teamID: String?
    var note: String?

    static func read(_ path: String, runner: CommandRunning) async -> CodeSignature? {
        guard let output = try? await runner.run("/usr/bin/codesign", ["-dv", "--verbose=4", path],
                                                 environment: ["LC_ALL": "C"], timeout: 30) else { return nil }
        return parse(output.errorText + "\n" + output.text)
    }

    static func parse(_ text: String) -> CodeSignature {
        var authorities: [String] = []
        var result = CodeSignature()
        if text.contains("not signed at all") {
            result.note = "署名がないため、発行元を確かめられません"
            return result
        }
        for line in text.split(whereSeparator: \.isNewline) {
            if line.hasPrefix("Authority=") { authorities.append(String(line.dropFirst(10))) }
            if line.hasPrefix("TeamIdentifier=") {
                let id = String(line.dropFirst(15))
                if id != "not set" { result.teamID = id }
            }
        }
        guard let first = authorities.first else {
            result.note = "開発元の名前がない署名(ad-hoc)です"
            return result
        }
        for prefix in ["Developer ID Application: ", "Apple Development: ", "Mac Developer: ",
                       "Apple Distribution: ", "3rd Party Mac Developer Application: ", "iPhone Distribution: "]
        where first.hasPrefix(prefix) {
            var name = String(first.dropFirst(prefix.count))
            if let open = name.range(of: " (", options: .backwards), name.hasSuffix(")") {
                name = String(name[..<open.lowerBound])
            }
            result.publisher = name
            return result
        }
        if first == "Software Signing" || first == "Apple Code Signing Certification Authority" {
            result.publisher = "Apple"
        } else if first.hasPrefix("Apple Mac OS Application Signing") || first.hasPrefix("Apple iPhone OS Application Signing") {
            // App Storeのアプリは、更新の確認で販売元の名前を受け取る
            result.publisher = nil
        } else {
            result.publisher = first
        }
        return result
    }
}

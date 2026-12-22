import Foundation

/// 一覧に加えるフォルダ。
public struct ToolFolder: Codable, Hashable, Identifiable, Sendable {
    public var id: String { path }
    public var path: String
    /// true: 中のフォルダ1つずつを別のツールとして載せる / false: このフォルダ自体が1つのツール
    public var listsChildren: Bool
    public init(path: String, listsChildren: Bool) {
        self.path = path
        self.listsChildren = listsChildren
    }
}

/// フォルダに置いただけのツールを読む。gitは動かさず、.git の中のファイルを読む。
struct FolderScanner: Sendable {
    /// 見つからなかった(外付けディスクが外れているなど)フォルダも返す
    func scan(_ folders: [ToolFolder]) -> (items: [ToolItem], missing: [ToolFolder]) {
        let fm = FileManager.default
        var items: [ToolItem] = []
        var missing: [ToolFolder] = []
        for folder in folders {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: folder.path, isDirectory: &isDir), isDir.boolValue else {
                missing.append(folder)
                continue
            }
            if folder.listsChildren {
                let names = ((try? fm.contentsOfDirectory(atPath: folder.path)) ?? []).sorted()
                for name in names where !name.hasPrefix(".") && !name.hasSuffix(".app") {
                    let path = (folder.path as NSString).appendingPathComponent(name)
                    var childIsDir: ObjCBool = false
                    if fm.fileExists(atPath: path, isDirectory: &childIsDir), childIsDir.boolValue {
                        items.append(Self.inspect(path))
                    }
                }
            } else {
                items.append(Self.inspect(folder.path))
            }
        }
        return (items, missing)
    }

    static func inspect(_ path: String) -> ToolItem {
        let fm = FileManager.default
        var item = ToolItem(id: "folder:\(path)", kind: .folder, name: (path as NSString).lastPathComponent, path: path,
                            installedBy: "フォルダに置いたもの")
        func read(_ name: String) -> String? {
            fm.contents(atPath: "\(path)/\(name)").map { String(decoding: $0.prefix(200_000), as: UTF8.self) }
        }
        item.version = read("pyproject.toml").flatMap(tomlVersion)
            ?? read("package.json").flatMap { JSON(data: Data($0.utf8))?["version"].string }
            ?? ["VERSION", "version.txt", "VERSION.txt"].lazy.compactMap { read($0) }.compactMap(plainVersion).first

        if let git = GitFolder.read(path) {
            item.hints.gitCommit = git.commit
            item.hints.gitTag = git.tag
            item.hints.gitBranch = git.branch
            item.hints.gitRemote = GitRemote.httpsURL(git.originURL)
            if item.version == nil, let tag = git.tag { item.version = Version.fromTag(tag) }
            item.build = git.commit.map { String($0.prefix(7)) }
            if let repo = TextTools.githubRepo(git.originURL) {
                item.hints.githubRepo = repo
                item.homepage = "https://github.com/\(repo)"
                item.publisher = repo.split(separator: "/").first.map(String.init)
                item.publisherBasis = .inferred
            } else if let remote = item.hints.gitRemote, let url = URL(string: remote) {
                // GitHub以外(GitLab、Hugging Faceなど)
                item.homepage = remote.hasSuffix(".git") ? String(remote.dropLast(4)) : remote
                item.publisher = url.pathComponents.dropFirst().first
                item.publisherBasis = .inferred
            }
        }
        return item
    }

    /// [project] か [tool.poetry] の version だけを読む
    static func tomlVersion(_ text: String) -> String? {
        var section = ""
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("[") { section = line; continue }
            guard section == "[project]" || section == "[tool.poetry]" else { continue }
            let kv = line.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            if kv.count == 2, kv[0] == "version", let q = kv[1].first, q == "\"" || q == "'" {
                return kv[1].dropFirst().split(separator: q, omittingEmptySubsequences: false).first.map(String.init)
            }
        }
        return nil
    }

    static func plainVersion(_ text: String) -> String? {
        let line = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return line.count <= 40 && !line.contains("\n") && Version.hasNumber(line) ? line : nil
    }
}

struct GitFolder: Equatable {
    var originURL: String?
    var commit: String?
    var tag: String?
    var branch: String?

    static func read(_ path: String) -> GitFolder? {
        let fm = FileManager.default
        var gitDir = path + "/.git"
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: gitDir, isDirectory: &isDir) else { return nil }
        func text(_ p: String) -> String? { fm.contents(atPath: p).map { String(decoding: $0, as: UTF8.self) } }
        if !isDir.boolValue {
            // サブモジュールやworktreeは、.git が場所を書いたファイルになっている
            guard let line = text(gitDir)?.trimmingCharacters(in: .whitespacesAndNewlines), line.hasPrefix("gitdir: ")
            else { return nil }
            let target = String(line.dropFirst(8))
            gitDir = target.hasPrefix("/") ? target : path + "/" + target
        }
        var common = gitDir
        if let c = text(gitDir + "/commondir")?.trimmingCharacters(in: .whitespacesAndNewlines) {
            common = c.hasPrefix("/") ? c : gitDir + "/" + c
        }
        var result = GitFolder()
        var inOrigin = false
        for raw in (text(common + "/config") ?? "").split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("[") { inOrigin = line == "[remote \"origin\"]"; continue }
            if inOrigin, line.hasPrefix("url"), let eq = line.firstIndex(of: "=") {
                result.originURL = line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            }
        }
        var packed: [String: String] = [:]   // 参照名 → コミット
        var lastRef: String?
        for line in (text(common + "/packed-refs") ?? "").split(whereSeparator: \.isNewline) where !line.hasPrefix("#") {
            if line.hasPrefix("^") {
                if let ref = lastRef { packed[ref] = String(line.dropFirst()) }   // 注釈付きタグの指す先
                continue
            }
            let kv = line.split(separator: " ", maxSplits: 1).map(String.init)
            if kv.count == 2 { packed[kv[1]] = kv[0]; lastRef = kv[1] }
        }
        if let head = text(gitDir + "/HEAD")?.trimmingCharacters(in: .whitespacesAndNewlines) {
            if head.hasPrefix("ref: ") {
                let ref = String(head.dropFirst(5))
                if ref.hasPrefix("refs/heads/") { result.branch = String(ref.dropFirst(11)) }
                result.commit = text(common + "/" + ref)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? packed[ref]
            } else if head.count >= 40 {
                result.commit = head
            }
        }
        if let commit = result.commit {
            var tags = packed.filter { $0.key.hasPrefix("refs/tags/") && $0.value == commit }
                .map { String($0.key.dropFirst(10)) }
            for name in (try? fm.subpathsOfDirectory(atPath: common + "/refs/tags")) ?? []
            where text(common + "/refs/tags/" + name)?.trimmingCharacters(in: .whitespacesAndNewlines) == commit {
                tags.append(name)
            }
            result.tag = tags.sorted { Version.compare($0, $1) == .orderedAscending }.last
        }
        return result
    }
}

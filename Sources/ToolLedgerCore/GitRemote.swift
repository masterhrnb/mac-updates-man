import Foundation

/// gitの取得元に、先頭のコミットとタグの一覧を聞く。GitHubの回数制限を受けず、GitHub以外でも使える。
struct GitRemote: Equatable {
    var head: String?
    /// タグ名 → コミット
    var tags: [String: String] = [:]

    static func httpsURL(_ origin: String?) -> String? {
        guard var s = origin?.trimmingCharacters(in: .whitespaces), !s.isEmpty else { return nil }
        if s.hasPrefix("ssh://") { s = String(s.dropFirst(6)) } else if s.hasPrefix("git://") { s = "https://" + s.dropFirst(6) }
        if !s.contains("://") {
            // git@host:owner/repo.git
            guard let at = s.firstIndex(of: "@") else { return nil }
            var rest = String(s[s.index(after: at)...])
            guard let cut = rest.firstIndex(where: { $0 == ":" || $0 == "/" }) else { return nil }
            rest.replaceSubrange(cut...cut, with: "/")
            s = "https://" + rest
        }
        guard var parts = URLComponents(string: s), parts.host?.isEmpty == false,
              parts.scheme == "https" || parts.scheme == "http" else { return nil }
        // URLに書き込まれた名前や鍵は使わない
        parts.user = nil
        parts.password = nil
        parts.scheme = "https"
        return parts.url?.absoluteString
    }

    static func refsURL(_ remote: String) -> URL? {
        let base = remote.hasSuffix("/") ? String(remote.dropLast()) : remote
        return URL(string: base + "/info/refs?service=git-upload-pack")
    }

    /// 4桁の16進数で長さが書かれた行の並びを読む
    static func parse(_ data: Data) -> GitRemote? {
        var result = GitRemote()
        var i = data.startIndex
        var sawAny = false
        while let sizeEnd = data.index(i, offsetBy: 4, limitedBy: data.endIndex),
              let size = Int(String(decoding: data[i..<sizeEnd], as: UTF8.self), radix: 16) {
            if size < 4 { i = sizeEnd; continue }
            guard let end = data.index(i, offsetBy: size, limitedBy: data.endIndex) else { break }
            let line = data[sizeEnd..<end].prefix { $0 != 0 && $0 != 0x0A }
            i = end
            let kv = String(decoding: line, as: UTF8.self).split(separator: " ", maxSplits: 1).map(String.init)
            guard kv.count == 2, kv[0].count >= 40 else { continue }
            sawAny = true
            if kv[1] == "HEAD" { result.head = kv[0] }
            if kv[1].hasPrefix("refs/tags/") {
                let name = String(kv[1].dropFirst(10))
                // "^{}" は、注釈付きタグが指すコミット
                if name.hasSuffix("^{}") { result.tags[String(name.dropLast(3))] = kv[0] } else if result.tags[name] == nil { result.tags[name] = kv[0] }
            }
        }
        return sawAny ? result : nil
    }

    /// 番号の付いたタグの中で、一番新しい正式版
    var newestTag: String? {
        tags.keys.filter { tag in Version.fromTag(tag).map { $0.contains(".") && !Version.isPrerelease($0) } ?? false }
            .max { Version.isNewer(Version.fromTag($1)!, than: Version.fromTag($0)!) }
    }
}

import Foundation

public enum HomebrewTool {
    /// このMacで使っているHomebrew
    public static var path: String? { HomebrewScanner.locate().first }
}

/// Homebrewに `brew info --json=v2 --installed` で聞く。
struct HomebrewScanner: Sendable {
    let runner: CommandRunning

    static let candidates = ["/opt/homebrew/bin/brew", "/usr/local/bin/brew"]
    static func locate(_ candidates: [String] = candidates) -> [String] {
        candidates.filter { FileManager.default.isExecutableFile(atPath: $0) }
    }

    struct Cask: Sendable {
        var item: ToolItem
        /// このcaskが入れるアプリのファイル名("Foo.app")
        var appNames: [String]
    }
    struct Result: Sendable {
        var formulae: [ToolItem] = []
        var casks: [Cask] = []
    }

    /// `refresh` が true のときは、Homebrew自身に最新の一覧を取り直させる。
    func scan(brew: String, refresh: Bool) async throws -> Result {
        var env = ["HOMEBREW_NO_ENV_HINTS": "1", "HOMEBREW_NO_COLOR": "1", "HOMEBREW_NO_ANALYTICS": "1",
                   "PATH": "\((brew as NSString).deletingLastPathComponent):/usr/bin:/bin:/usr/sbin:/sbin"]
        if !refresh { env["HOMEBREW_NO_AUTO_UPDATE"] = "1" }
        let output = try await runner.run(brew, ["info", "--json=v2", "--installed"], environment: env, timeout: 300)
        guard output.status == 0 else {
            let last = output.errorText.split(whereSeparator: \.isNewline).last.map(String.init) ?? ""
            throw CommandError(message: "Homebrewの一覧を読めませんでした。\(last)")
        }
        let prefix = ((brew as NSString).deletingLastPathComponent as NSString).deletingLastPathComponent
        var result = try Self.parse(output.stdout, prefix: prefix)
        for i in result.formulae.indices { result.formulae[i].toolPath = brew }
        for i in result.casks.indices { result.casks[i].item.toolPath = brew }
        return result
    }

    static func parse(_ data: Data, prefix: String) throws -> Result {
        // 先頭に案内文が混ざることがあるので、最初の "{" から読む
        guard let start = data.firstIndex(of: UInt8(ascii: "{")), let json = JSON(data: data[start...]) else {
            throw CommandError(message: "Homebrewの一覧の形が、思っていたものと違いました")
        }
        var result = Result()
        for f in json["formulae"].array {
            guard let name = f["name"].string else { continue }
            let installed = f["installed"].array
            guard let keg = installed.last else { continue }
            var latest = f["versions"]["stable"].string
            if let stable = latest, let revision = f["revision"].int, revision > 0 { latest = "\(stable)_\(revision)" }
            let tap = f["tap"].string ?? "homebrew/core"
            let info = BrewInfo(token: f["full_name"].string ?? name, latest: latest, outdated: f["outdated"].bool,
                                pinned: f["pinned"].bool, deprecated: f["deprecated"].bool || f["disabled"].bool)
            result.formulae.append(ToolItem(
                id: "formula:\(prefix):\(name)", kind: .formula, name: name, identifier: name,
                path: "\(prefix)/opt/\(name)", publisher: publisher(homepage: f["homepage"].string),
                publisherBasis: .inferred, version: keg["version"].string, homepage: f["homepage"].string,
                installedBy: "Homebrew(\(tap))",
                isDependency: installed.allSatisfy { !$0["installed_on_request"].bool },
                note: note(info), brew: info))
        }
        for c in json["casks"].array {
            guard let token = c["token"].string else { continue }
            let version = c["installed"].string
            let info = BrewInfo(token: c["full_token"].string ?? token, latest: c["version"].string,
                                outdated: c["outdated"].bool, autoUpdates: c["auto_updates"].bool,
                                deprecated: c["deprecated"].bool || c["disabled"].bool)
            let apps = CaskEntry.appNames(c)
            let item = ToolItem(
                id: "cask:\(prefix):\(token)", kind: .cask, name: c["name"].array.first?.string ?? token,
                identifier: token, path: "\(prefix)/Caskroom/\(token)",
                publisher: publisher(homepage: c["homepage"].string), publisherBasis: .inferred,
                version: version, homepage: c["homepage"].string,
                installedBy: "Homebrew(\(c["tap"].string ?? "homebrew/cask"))", note: note(info), brew: info)
            result.casks.append(Cask(item: item, appNames: apps))
        }
        return result
    }

    private static func note(_ info: BrewInfo) -> String? {
        if info.deprecated { return "Homebrewで配布終了、または終了予定になっています" }
        if info.pinned { return "Homebrewで今の版に固定(pin)しています" }
        return nil
    }

    /// Homebrewは発行元を持たないので、公式サイトの置き場所から推定する
    static func publisher(homepage: String?) -> String? {
        guard let url = TextTools.webURL(homepage), var host = url.host?.lowercased() else { return nil }
        if host.hasPrefix("www.") { host.removeFirst(4) }
        if host == "github.com" || host == "gitlab.com" {
            return url.pathComponents.dropFirst().first ?? host
        }
        return host
    }
}

import XCTest
@testable import ToolLedgerCore

final class CheckerTests: XCTestCase {
    private func checker(_ pages: [String: HTTPResponse], _ system: SystemInfo = mac,
                         outputs: [String: CommandOutput] = [:]) -> UpdateChecker {
        UpdateChecker(http: FakeHTTP(pages: pages), system: system, runner: FakeRunner(outputs: outputs))
    }
    private func app(_ version: String, _ build: String, _ set: (inout SourceHints) -> Void = { _ in }) -> ToolItem {
        var hints = SourceHints()
        set(&hints)
        return ToolItem(id: "app:/Applications/Foo.app", kind: .app, name: "Foo", identifier: "com.example.foo",
                        path: "/Applications/Foo.app", version: version, build: build, hints: hints)
    }

    static let feed = """
    <?xml version="1.0"?><rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle"><channel>
    <item><title>3.0 beta</title><sparkle:channel>beta</sparkle:channel><sparkle:version>300</sparkle:version></item>
    <item><title>2.2</title><sparkle:version>220</sparkle:version><sparkle:shortVersionString>2.2</sparkle:shortVersionString>
      <sparkle:minimumSystemVersion>26.0</sparkle:minimumSystemVersion></item>
    <item><title>2.1</title><link>https://example.com/dl</link><description><![CDATA[<h2>New</h2><ul><li>A &amp; B</li></ul>]]></description>
      <sparkle:hardwareRequirements>arm64</sparkle:hardwareRequirements>
      <enclosure url="https://example.com/2.1.zip" sparkle:version="210" sparkle:shortVersionString="2.1"/>
      <sparkle:deltas><enclosure url="https://example.com/d" sparkle:version="999" sparkle:deltaFrom="200"/></sparkle:deltas></item>
    <item><title>2.0</title><enclosure url="https://example.com/2.0.zip" sparkle:version="200" sparkle:shortVersionString="2.0"/></item>
    </channel></rss>
    """
    private let feedURL = "https://example.com/appcast.xml"

    func testSparkle() async {
        let pages = [feedURL: FakeHTTP.ok(Self.feed)]
        let old = app("2.0", "200") { $0.sparkleFeed = self.feedURL }
        var r = await checker(pages).check(old, custom: nil)
        XCTAssertEqual(r.state, .available)
        XCTAssertEqual(r.latestVersion, "2.1", "ベータ版と、今のmacOSに入らない版は選ばない")
        XCTAssertEqual(r.pageURL, "https://example.com/dl")
        XCTAssertEqual(r.notes, "New\n\n・A & B")
        r = await checker(pages, intel).check(old, custom: nil)
        XCTAssertEqual(r.state, .current, "Appleシリコン専用の版は、IntelのMacには出さない")
        r = await checker(pages).check(app("2.1", "210") { $0.sparkleFeed = self.feedURL }, custom: nil)
        XCTAssertEqual(r.state, .current)
    }

    func testPageComesFromCatalogWhenFeedHasNone() async {
        let feed = Self.feed.replacingOccurrences(of: "<link>https://example.com/dl</link>", with: "")
        let pages = [feedURL: FakeHTTP.ok(feed), "https://formulae.brew.sh/api/cask.json": FakeHTTP.ok(Self.casks)]
        let r = await checker(pages).check(app("2.0", "200") { $0.sparkleFeed = self.feedURL }, custom: nil)
        XCTAssertEqual(r.source, .sparkle)
        XCTAssertEqual(r.latestVersion, "2.1")
        XCTAssertEqual(r.pageURL, "https://foo.example")
    }

    func testElectron() async {
        let url = "https://github.com/acme/foo/releases/latest/download/latest-mac.yml"
        let c = checker([url: FakeHTTP.ok("version: 1.5.0\nfiles:\n  - url: a.zip\n    size: 1\nreleaseDate: '2026-12-01T00:00:00.000Z'\n")])
        let r = await c.check(app("1.4.0", "1.4.0") { $0.githubRepo = "acme/foo" }, custom: nil)
        XCTAssertEqual(r.state, .available)
        XCTAssertEqual(r.latestVersion, "1.5.0")
        XCTAssertEqual(r.publishedAt, "2026-12-01T00:00:00.000Z")
    }

    func testAppStore() async {
        let url = "https://itunes.apple.com/lookup?bundleId=com.example.foo&country=jp&entity=macSoftware"
        func page(_ kind: String, _ min: String) -> [String: HTTPResponse] {
            [url.replacingOccurrences(of: "country=jp", with: "country=us"): FakeHTTP.ok(#"{"results":[]}"#),
             url: FakeHTTP.ok(#"{"resultCount":1,"results":[{"kind":"\#(kind)","version":"3.1","sellerName":"Example KK","minimumOsVersion":"\#(min)","trackViewUrl":"https://apps.apple.com/jp/app/foo/id1?mt=12&uo=4"}]}"#)]
        }
        let item = app("3.0", "30") { $0.fromAppStore = true }
        var r = await checker(page("mac-software", "13.0")).check(item, custom: nil)
        XCTAssertEqual(r.state, .available)
        XCTAssertEqual(r.sellerName, "Example KK")
        r = await checker(page("mac-software", "26.0")).check(item, custom: nil)
        XCTAssertEqual(r.state, .needsNewerOS)
        r = await checker(page("software", "13.0")).check(item, custom: nil)
        XCTAssertEqual(r.state, .noSource, "iPhone版の番号と比べない")
    }

    static let casks = """
    [{"token":"foo","version":"5.0","homepage":"https://foo.example","artifacts":[{"app":["Foo.app"]},{"zap":[{"trash":["~/Library/Preferences/com.example.foo.plist"]}]}],
      "variations":{"sequoia":{"version":"4.0"}}},
     {"token":"foo@beta","version":"6.0","artifacts":[{"app":["Foo.app"]}]},
     {"token":"other-foo","version":"9.0","artifacts":[{"app":["Foo.app"]},{"zap":[{"trash":"~/Library/Preferences/org.other.foo.plist"}]}]},
     {"token":"pkgapp","version":"2.0","artifacts":[{"uninstall":[{"quit":"com.pkg.app"}]},{"pkg":["x.pkg"]}]}]
    """

    func testCatalog() async {
        let pages = ["https://formulae.brew.sh/api/cask.json": FakeHTTP.ok(Self.casks),
                     "https://itunes.apple.com/lookup?bundleId=com.apple.Safari&country=jp&entity=macSoftware":
                        FakeHTTP.ok(#"{"results":[]}"#),
                     "https://itunes.apple.com/lookup?bundleId=com.apple.Safari&country=us&entity=macSoftware":
                        FakeHTTP.ok(#"{"results":[]}"#)]
        var r = await checker(pages).check(app("4.0", "1"), custom: nil)
        XCTAssertEqual(r.state, .available)
        XCTAssertEqual(r.latestVersion, "5.0", "同じ名前の別アプリやベータ版と取り違えない")
        XCTAssertEqual(r.source, .caskCatalog)
        r = await checker(pages, intel).check(app("4.0", "1"), custom: nil)
        XCTAssertEqual(r.state, .current, "Macの種類ごとの版を使う")
        var pkg = app("1.0", "1")
        pkg.identifier = "com.pkg.app"
        pkg.path = "/Applications/Pkg App.app"
        r = await checker(pages).check(pkg, custom: nil)
        XCTAssertEqual(r.latestVersion, "2.0")
        var apple = app("18", "1")
        apple.identifier = "com.apple.Safari"
        apple.path = "/System/Applications/Calendar.app"
        r = await checker(pages).check(apple, custom: nil)
        XCTAssertEqual(r.state, .system)
        apple.path = "/Applications/Xcode-example.app"
        r = await checker(pages).check(apple, custom: nil)
        XCTAssertEqual(r.state, .noSource, "macOSと一緒には更新されないAppleのアプリ")
    }

    func testSelfUpdatedCaskIsNotReportedAsOld() {
        // Homebrewの記録は1.0のままでも、アプリ本体が2.0に上がっていれば最新とする
        var item = app("2.0", "99")
        item.brew = BrewInfo(token: "foo", latest: "2.0,99", outdated: true, autoUpdates: true)
        XCTAssertEqual(checker([:]).homebrewCask(item).state, .current)
        item.version = "1.0"
        item.build = "10"
        XCTAssertEqual(checker([:]).homebrewCask(item).state, .available)
    }

    func testNpmAndPyPI() async {
        let pypi = """
        {"info":{"version":"3.0","requires_python":">=3.13"},"releases":{
          "2.9":[{"yanked":false,"requires_python":">=3.9"}],"2.10":[{"yanked":false,"requires_python":">=3.9,<4"}],
          "2.11":[{"yanked":true,"requires_python":">=3.9"}],"3.0b1":[{"yanked":false,"requires_python":null}]}}
        """
        let c = checker(["https://registry.npmjs.org/@scope%2Ftool/latest": FakeHTTP.ok(#"{"version":"1.2.0"}"#),
                         "https://pypi.org/pypi/my-pkg/json": FakeHTTP.ok(pypi)])
        let npm = ToolItem(id: "n", kind: .npm, name: "@scope/tool", identifier: "@scope/tool", path: "/x", version: "1.0.0")
        let npmResult = await c.check(npm, custom: nil)
        XCTAssertEqual(npmResult.state, .available)
        XCTAssertEqual(npmResult.pageURL, "https://www.npmjs.com/package/@scope/tool")

        var py = ToolItem(id: "p", kind: .python, name: "My_Pkg", identifier: "My_Pkg", path: "/x", version: "2.9", pythonVersion: "3.12")
        var r = await c.check(py, custom: nil)
        XCTAssertEqual(r.latestVersion, "2.10", "今のPythonで使える版と比べる")
        XCTAssertEqual(r.state, .available)
        py.pythonVersion = "3.13"
        r = await c.check(py, custom: nil)
        XCTAssertEqual(r.latestVersion, "3.0")
    }

    func testPythonSpecifier() {
        for (python, spec, ok) in [("3.12", ">=3.9", true), ("3.8", ">=3.9", false), ("3.12", ">=3.9,<3.12", false),
                                   ("3.12", ">=3.9,!=3.9.1,<4.0", true), ("3.12", "~=3.8", true), ("3.7", "~=3.8", false),
                                   ("3.12", "==3.*", true), ("2.7", ">=2.7, !=3.0.*", true), ("3.12", "<3.12.5", true)] {
            XCTAssertEqual(UpdateChecker.python(python, satisfies: spec), ok, "\(python) \(spec)")
        }
    }

    /// gitの取得元が返す形(長さ付きの行)を作る
    static func refs(_ list: [(String, String)]) -> HTTPResponse {
        func line(_ s: String) -> String { String(format: "%04x", s.utf8.count + 4) + s }
        var text = line("# service=git-upload-pack\n") + "0000"
        for (i, (sha, name)) in list.enumerated() { text += line("\(sha) \(name)" + (i == 0 ? "\0multi_ack symref=HEAD:refs/heads/main" : "") + "\n") }
        return HTTPResponse(status: 200, body: Data((text + "0000").utf8))
    }

    func testGitFolder() async {
        let old = String(repeating: "a", count: 40), new = String(repeating: "b", count: 40)
        var item = ToolItem(id: "f", kind: .folder, name: "Song", path: "/x", version: "1.5.0")
        item.hints.githubRepo = "acme/song"
        item.hints.gitRemote = "https://github.com/acme/song.git"
        item.hints.gitCommit = old
        item.hints.gitBranch = "main"
        let refs = "https://github.com/acme/song.git/info/refs?service=git-upload-pack"
        let compare = "https://api.github.com/repos/acme/song/compare/\(old)...\(new)"
        let moved = Self.refs([(new, "HEAD"), (new, "refs/heads/main")])
        var r = await checker([refs: moved, compare: FakeHTTP.ok(#"{"ahead_by":12}"#)]).check(item, custom: nil)
        XCTAssertEqual(r.state, .available)
        XCTAssertEqual(r.latestVersion, "+12件の変更")
        r = await checker([refs: moved, compare: HTTPResponse(status: 403, body: Data())]).check(item, custom: nil)
        XCTAssertEqual(r.state, .available, "回数制限でも、新しい変更があることは分かる")
        r = await checker([refs: moved, compare: FakeHTTP.ok(#"{"ahead_by":0}"#)]).check(item, custom: nil)
        XCTAssertEqual(r.state, .current, "手元のほうが進んでいるだけなら更新なし")
        r = await checker([refs: Self.refs([(old, "HEAD")])]).check(item, custom: nil)
        XCTAssertEqual(r.state, .current)

        // GitHub以外で、タグで版を固定しているとき
        item.hints.githubRepo = nil
        item.hints.gitRemote = "https://gitlab.com/acme/song.git"
        item.hints.gitTag = "v1.5.0"
        r = await checker(["https://gitlab.com/acme/song.git/info/refs?service=git-upload-pack":
            Self.refs([(new, "HEAD"), (old, "refs/tags/v1.5.0"), (new, "refs/tags/v1.10.0"), (new, "refs/tags/v2.0.0-beta.1")])]).check(item, custom: nil)
        XCTAssertEqual(r.state, .available)
        XCTAssertEqual(r.latestVersion, "1.10.0")
        XCTAssertEqual(r.latestTag, "v1.10.0")
    }

    func testCommandsUsePublicList() async {
        let formulas = """
        [{"name":"awscli","versions":{"stable":"2.44.6"},"homepage":"https://aws.example","executables":["aws","aws_completer"]},
         {"name":"foo","versions":{"stable":"3"},"executables":["foo","x"]},{"name":"foo@2","versions":{"stable":"2"},"executables":["foo"]},
         {"name":"y1","versions":{"stable":"1"},"executables":["same"]},{"name":"y2","versions":{"stable":"1"},"executables":["same"]}]
        """
        let c = checker(["https://formulae.brew.sh/api/formula.json": FakeHTTP.ok(formulas), "https://formulae.brew.sh/api/cask.json": FakeHTTP.ok(Self.casks)])
        func item(_ name: String, _ version: String?) -> ToolItem {
            ToolItem(id: name, kind: .command, name: name, path: "/none/\(name)", version: version, installedBy: "インストーラ")
        }
        var r = await c.check(item("aws", "2.40.0"), custom: nil)
        XCTAssertEqual(r.state, .available)
        XCTAssertEqual(r.latestVersion, "2.44.6")
        r = await c.check(item("aws", nil), custom: nil)
        XCTAssertEqual(r.state, .incomparable)
        XCTAssertTrue(r.message?.contains("版を聞く") == true)
        r = await c.check(item("foo", "3"), custom: nil)
        XCTAssertEqual(r.state, .current)
        r = await c.check(item("same", "1"), custom: nil)
        XCTAssertEqual(r.state, .noSource, "候補が2つあれば決めつけない")
        r = await c.check(ToolItem(id: "s", kind: .command, name: "aws", path: "/none/aws"), custom: nil)
        XCTAssertEqual(r.state, .noSource, "自分で書いたスクリプトとは比べない")
    }

    func testSoftwareUpdate() async {
        let text = """
        Software Update found the following new or updated software:
        * Label: macOS 27.3.1-26C91
        \tTitle: macOS 27.3.1, Version: 27.3.1, Size: 12820937KiB, Recommended: YES, Action: restart,
        * Label: macOS Sequoia 15.8.5-24H350
        \tTitle: macOS Sequoia 15.8.5, Version: 15.8.5, Size: 2227950KiB, Recommended: YES, Action: restart,
        """
        let c = checker([:], outputs: ["softwareupdate": CommandOutput(status: 0, stdout: Data(text.utf8), stderr: Data())])
        let r = await c.check(ToolItem(id: "m", kind: .system, name: "macOS", path: "/System", version: "15.7"), custom: nil)
        XCTAssertEqual(r.latestVersion, "15.8.5", "同じ世代の更新を先に出す")
        XCTAssertTrue(r.message?.contains("macOS 27.3.1") == true)
        let same = await c.check(ToolItem(id: "m", kind: .system, name: "macOS", path: "/System", version: "27.3.1"), custom: nil)
        XCTAssertEqual(same.state, .current)
    }

    func testOtherRegistries() async {
        let c = checker([
            "https://crates.io/api/v1/crates/ripgrep": FakeHTTP.ok(#"{"crate":{"max_version":"16.0.0-rc1","max_stable_version":"15.1.0"}}"#),
            "https://rubygems.org/api/v1/versions/cocoapods/latest.json": FakeHTTP.ok(#"{"version":"1.17.0"}"#),
            "https://proxy.golang.org/github.com/!acme/tool/@latest": FakeHTTP.ok(#"{"Version":"v0.76.0"}"#),
            "https://www.python.org/api/v2/downloads/release/?is_published=true&pre_release=false&version=3": FakeHTTP.ok(
                #"[{"name":"Python 3.12.11","resource_uri":"https://x/release/11/"},{"name":"Python 3.12.10","resource_uri":"https://x/release/10/"},{"name":"Python 3.13.1","resource_uri":"https://x/release/99/"}]"#),
            "https://www.python.org/api/v2/downloads/release_file/?release=11": FakeHTTP.ok(#"[{"url":"https://x/Python-3.12.11.tgz"}]"#),
            "https://www.python.org/api/v2/downloads/release_file/?release=10": FakeHTTP.ok(#"[{"url":"https://x/python-3.12.10-macos11.pkg"}]"#),
        ])
        var r = await c.check(ToolItem(id: "c", kind: .cargo, name: "ripgrep", identifier: "ripgrep", path: "/x", version: "14.0.0"), custom: nil)
        XCTAssertEqual(r.latestVersion, "15.1.0")
        r = await c.check(ToolItem(id: "g", kind: .gem, name: "cocoapods", identifier: "cocoapods", path: "/x", version: "1.17.0"), custom: nil)
        XCTAssertEqual(r.state, .current)
        var go = ToolItem(id: "o", kind: .command, name: "tool", identifier: "github.com/Acme/tool", path: "/x", version: "0.75.0")
        go.goModule = "github.com/Acme/tool/cmd/tool"
        r = await c.check(go, custom: nil)
        XCTAssertEqual(r.latestVersion, "0.76.0")
        let idle = ToolItem(id: "i", kind: .app, name: "IDLE", identifier: "org.python.IDLE", path: "/Applications/Python 3.12/IDLE.app", version: "3.12.9")
        r = await c.check(idle, custom: nil)
        XCTAssertEqual(r.latestVersion, "3.12.10", "Mac用のインストーラがない版はすすめない")
    }

    func testAppStoreIsAskedInOneGo() async {
        let url = "https://itunes.apple.com/lookup?bundleId=com.a,com.b&country=jp&entity=macSoftware"
        let c = checker([url: FakeHTTP.ok(#"{"results":[{"kind":"mac-software","bundleId":"com.a","version":"2"},{"kind":"mac-software","bundleId":"com.b","version":"1"}]}"#)])
        func item(_ id: String) -> ToolItem {
            var i = ToolItem(id: id, kind: .app, name: id, identifier: id, path: "/\(id).app", version: "1")
            i.hints.fromAppStore = true
            return i
        }
        let r = await c.check([item("com.a"), item("com.b")])
        XCTAssertEqual(r["com.a"]?.state, .available)
        XCTAssertEqual(r["com.b"]?.state, .current)
    }

    func testGitHubLimitFallsBackToPublicPage() async {
        let item = ToolItem(id: "c", kind: .command, name: "tool", path: "/usr/local/bin/tool")
        let custom = ToolOverride(version: "1.0", githubRepo: "https://github.com/acme/tool")
        let c = checker([
            "https://api.github.com/repos/acme/tool/releases/latest": HTTPResponse(status: 403, body: Data()),
            "https://github.com/acme/tool/releases/latest":
                HTTPResponse(status: 200, body: Data(), finalURL: URL(string: "https://github.com/acme/tool/releases/tag/v1.1")),
        ])
        let r = await c.check([item], overrides: ["c": custom])["c"]
        XCTAssertEqual(r?.state, .available)
        XCTAssertEqual(r?.latestVersion, "1.1")
    }

    func testNetworkFailureIsNotCurrent() async {
        let c = checker([feedURL: HTTPResponse(status: 500, body: Data())])
        let r = await c.check(app("1", "1") { $0.sparkleFeed = self.feedURL }, custom: nil)
        XCTAssertEqual(r.state, .failed)
    }
}

import XCTest
@testable import ToolLedgerCore

final class ScannerTests: TempCase {
    func testAppBundle() async throws {
        try writeApp("Apps/Foo.app", id: "com.example.foo", short: "1.2", build: "34",
                     extra: ["SUFeedURL": "https://example.com/appcast.xml"])
        try writeApp("Apps/Sub/Bar.app", id: "com.example.bar", short: "3.0", build: "3.0")
        try write("Apps/Sub/Bar.app/Contents/Resources/app-update.yml", "provider: github\nowner: acme\nrepo: bar\n")
        try writeApp("Apps/Foo.app/Contents/Helpers/Inner.app", id: "x.y.z", short: "1", build: "1")
        try write("Apps/Broken.app/readme.txt", "")
        try FileManager.default.createSymbolicLink(atPath: root + "/Apps/Alias.app", withDestinationPath: root + "/Apps/Foo.app")
        let sign = """
        Identifier=com.example.foo
        Authority=Developer ID Application: Example, Inc. (ABCDE12345)
        Authority=Developer ID Certification Authority
        TeamIdentifier=ABCDE12345
        """
        let runner = FakeRunner(outputs: ["codesign": CommandOutput(status: 0, stdout: Data(), stderr: Data(sign.utf8))])
        let items = await AppScanner(runner: runner).scan(roots: [root + "/Apps", root + "/none"])
        XCTAssertEqual(items.map(\.name), ["Foo", "Bar"])
        XCTAssertEqual(items[0].version, "1.2")
        XCTAssertEqual(items[0].build, "34")
        XCTAssertEqual(items[0].publisher, "Example, Inc.")
        XCTAssertEqual(items[0].teamID, "ABCDE12345")
        XCTAssertEqual(items[0].hints.sparkleFeed, "https://example.com/appcast.xml")
        XCTAssertEqual(items[1].hints.githubRepo, "acme/bar")
    }

    func testAppStoreAndIOSApp() throws {
        try writeApp("Store.app", id: "com.example.store", short: "1", build: "1")
        try write("Store.app/Contents/_MASReceipt/receipt", "x")
        XCTAssertEqual(AppScanner.readBundle(root + "/Store.app")?.hints.fromAppStore, true)

        let info = try PropertyListSerialization.data(
            fromPropertyList: ["CFBundleIdentifier": "com.example.phone", "CFBundleShortVersionString": "4.5"],
            format: .xml, options: 0)
        try write("Phone.app/Wrapper/PhoneInner.app/Info.plist", String(decoding: info, as: UTF8.self))
        // iPhone用アプリは、Info.plistがContentsの外にある
        let phone = AppScanner.readBundle(root + "/Phone.app")
        XCTAssertEqual(phone?.version, "4.5")
        XCTAssertEqual(phone?.hints.isIOSApp, true)
    }

    func testSignatureVariants() {
        XCTAssertEqual(CodeSignature.parse("x: code object is not signed at all").publisher, nil)
        XCTAssertNotNil(CodeSignature.parse("Signature=adhoc\nTeamIdentifier=not set").note)
        XCTAssertEqual(CodeSignature.parse("Authority=Software Signing\nTeamIdentifier=not set").publisher, "Apple")
        let store = CodeSignature.parse("Authority=Apple Mac OS Application Signing\nTeamIdentifier=ABCDE12345")
        XCTAssertNil(store.publisher)
        XCTAssertEqual(store.teamID, "ABCDE12345")
    }

    static let brewJSON = """
    {"formulae":[
      {"name":"wget","full_name":"wget","tap":"homebrew/core","homepage":"https://www.gnu.org/software/wget/",
       "versions":{"stable":"1.25.0"},"revision":1,"outdated":true,"pinned":false,"deprecated":false,"disabled":false,
       "installed":[{"version":"1.24.5","installed_on_request":true}]},
      {"name":"libidn2","full_name":"libidn2","homepage":"https://github.com/libidn/libidn2","versions":{"stable":"2.3.8"},
       "revision":0,"outdated":false,"pinned":false,"installed":[{"version":"2.3.8","installed_on_request":false}]}],
     "casks":[
      {"token":"foo","full_token":"foo","name":["Foo"],"homepage":"https://foo.example/","version":"2.0,99","installed":"1.0,10",
       "outdated":false,"auto_updates":true,"artifacts":[{"uninstall":[{"quit":"com.example.foo"}]},{"app":["Foo.app"]}]},
      {"token":"font-x","full_token":"font-x","name":["Font X"],"homepage":"https://fonts.example/","version":"3","installed":"3",
       "outdated":false,"auto_updates":null,"artifacts":[{"font":["X.ttf"]}]}]}
    """

    func testHomebrew() throws {
        let r = try HomebrewScanner.parse(Data(("Updating...\n" + Self.brewJSON).utf8), prefix: "/opt/homebrew")
        XCTAssertEqual(r.formulae.map(\.name), ["wget", "libidn2"])
        XCTAssertEqual(r.formulae[0].brew?.latest, "1.25.0_1")
        XCTAssertEqual(r.formulae[0].version, "1.24.5")
        XCTAssertFalse(r.formulae[0].isDependency)
        XCTAssertTrue(r.formulae[1].isDependency)
        XCTAssertEqual(r.formulae[1].publisher, "libidn")
        XCTAssertEqual(r.casks[0].appNames, ["Foo.app"])

        // アプリとcaskが、1つの行にまとまる
        let app = ToolItem(id: "app:/Applications/Foo.app", kind: .app, name: "Foo", path: "/Applications/Foo.app", version: "2.0")
        let merged = InventoryScanner.merge(apps: [app], casks: r.casks)
        XCTAssertEqual(merged.count, 2)
        XCTAssertEqual(merged[0].brew?.token, "foo")
        XCTAssertEqual(merged[1].identifier, "font-x")
    }

    func testHomebrewFailureIsReported() async {
        let bad = FakeRunner(outputs: ["brew": CommandOutput(status: 1, stdout: Data(), stderr: Data("Error: broken\n".utf8))])
        do {
            _ = try await HomebrewScanner(runner: bad).scan(brew: "/opt/homebrew/bin/brew", refresh: false)
            XCTFail("失敗するはず")
        } catch { XCTAssertTrue("\(error)".contains("broken")) }
    }

    func testNpm() throws {
        try write("lib/node_modules/@scope/tool/package.json",
                  #"{"name":"@scope/tool","version":"1.0.0","author":"Jane Doe <jane@example.com> (https://e.com)","repository":{"url":"git+https://github.com/scope/tool.git"}}"#)
        try write("lib/node_modules/plain/package.json", #"{"name":"plain","version":"2.1.0","repository":"github:acme/plain"}"#)
        try write("lib/node_modules/npm/package.json", #"{"name":"npm","version":"11.0.0"}"#)
        try write("home/.npmrc", "prefix=\(root)\n")
        let items = NpmScanner(home: root + "/home", patterns: []).scan()
        XCTAssertEqual(items.map(\.name), ["@scope/tool", "npm", "plain"])
        XCTAssertEqual(items[0].publisher, "Jane Doe")
        XCTAssertEqual(items[0].homepage, "https://github.com/scope/tool")
        XCTAssertTrue(items[1].isDependency)
        XCTAssertEqual(items[2].publisher, "acme")
    }

    func testPython() throws {
        let site = "lib/python3.12/site-packages"
        try write("\(site)/requests-2.31.0.dist-info/METADATA",
                  "Metadata-Version: 2.1\nName: requests\nVersion: 2.31.0\nAuthor-email: \"Kenneth R\" <me@example.com>\nProject-URL: Source, https://github.com/psf/requests\n\nVersion: 本文の中の文字\n")
        try write("\(site)/requests-2.31.0.dist-info/INSTALLER", "pip\n")
        try write("\(site)/requests-2.31.0.dist-info/REQUESTED", "")
        try write("\(site)/idna-3.0.dist-info/METADATA", "Name: idna\nVersion: 3.0\n")
        try write("\(site)/local-0.1.dist-info/METADATA", "Name: local\nVersion: 0.1\n")
        try write("\(site)/local-0.1.dist-info/direct_url.json",
                  #"{"url":"https://github.com/acme/local","vcs_info":{"vcs":"git","commit_id":"abc"}}"#)
        try write(".local/pipx/venvs/black/lib/python3.13/site-packages/black-24.0.dist-info/METADATA", "Name: black\nVersion: 24.0\n")
        try write(".local/pipx/venvs/black/lib/python3.13/site-packages/click-8.0.dist-info/METADATA", "Name: click\nVersion: 8.0\n")

        let items = PythonScanner(home: root, sitePatterns: ["~/lib/python*/site-packages"]).scan()
        let byName = Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0) })
        XCTAssertEqual(Set(byName.keys), ["requests", "idna", "local", "black"])
        XCTAssertEqual(byName["requests"]?.version, "2.31.0")
        XCTAssertEqual(byName["requests"]?.publisher, "Kenneth R")
        XCTAssertEqual(byName["requests"]?.pythonVersion, "3.12")
        XCTAssertEqual(byName["requests"]?.isDependency, false)
        XCTAssertEqual(byName["idna"]?.isDependency, true)
        XCTAssertNil(byName["local"]?.identifier)
        XCTAssertEqual(byName["local"]?.hints.githubRepo, "acme/local")
        XCTAssertEqual(byName["black"]?.installedBy, "pipx")
    }

    func testCommands() async throws {
        try write("bin/mytool", "#!/bin/sh\n", executable: true)
        try write("bin/readme.txt", "x")
        try write("share/claude/versions/2.1.5", "#!/bin/sh\n", executable: true)
        try write("Cellar/wget/1/bin/wget", "#!/bin/sh\n", executable: true)
        let fm = FileManager.default
        try fm.createSymbolicLink(atPath: root + "/bin/claude", withDestinationPath: root + "/share/claude/versions/2.1.5")
        try fm.createSymbolicLink(atPath: root + "/bin/wget", withDestinationPath: root + "/Cellar/wget/1/bin/wget")
        let items = await CommandScanner(home: root, runner: FakeRunner(), patterns: ["~/bin"]).scan()
        XCTAssertEqual(items.map(\.name), ["claude", "mytool"], "Homebrewのものは二重に載せない")
        XCTAssertEqual(items[0].version, "2.1.5")
        XCTAssertNil(items[1].version)
    }

    func testFolderWithGit() throws {
        let sha = String(repeating: "a", count: 40), tagObject = String(repeating: "b", count: 40)
        try write("tools/Song/.git/HEAD", "ref: refs/heads/main\n")
        try write("tools/Song/.git/config",
                  "[remote \"up\"]\n\turl = https://github.com/other/x.git\n[remote \"origin\"]\n\turl = git@github.com:acme/song.git\n")
        try write("tools/Song/.git/packed-refs",
                  "# pack-refs with: peeled\n\(sha) refs/heads/main\n\(tagObject) refs/tags/v1.5.0\n^\(sha)\n")
        try write("tools/Plain/VERSION", "0.9.1\n")
        try write("tools/Py/pyproject.toml", "[build-system]\nversion = \"9\"\n[project]\nname = \"py\"\nversion = \"1.5.2\" # 版\n")
        let r = FolderScanner().scan([ToolFolder(path: root + "/tools", listsChildren: true),
                                      ToolFolder(path: root + "/gone", listsChildren: false)])
        XCTAssertEqual(r.missing.map(\.path), [root + "/gone"])
        XCTAssertEqual(r.items.map(\.name), ["Plain", "Py", "Song"])
        XCTAssertEqual(r.items[0].version, "0.9.1")
        XCTAssertEqual(r.items[1].version, "1.5.2")
        XCTAssertEqual(r.items[2].hints.gitCommit, sha)
        XCTAssertEqual(r.items[2].hints.gitTag, "v1.5.0")
        XCTAssertEqual(r.items[2].hints.githubRepo, "acme/song")
        XCTAssertEqual(r.items[2].version, "1.5.0")
    }

    func testMissingFolderKeepsLastInfo() async {
        var scanner = InventoryScanner(runner: FakeRunner(), home: root)
        scanner.appRoots = []
        scanner.brewPaths = []
        var settings = LedgerSettings()
        settings.toolFolders = [ToolFolder(path: "/Volumes/存在しないディスク/ACE", listsChildren: false)]
        let old = ToolItem(id: "folder:/Volumes/存在しないディスク/ACE", kind: .folder, name: "ACE",
                           path: "/Volumes/存在しないディスク/ACE", version: "1.5")
        let report = await scanner.scan(settings: settings, previous: [old])
        let kept = report.items.first { $0.id == old.id }
        XCTAssertEqual(kept?.version, "1.5")
        XCTAssertEqual(kept?.isMissing, true)
        XCTAssertTrue(History.diff(old: [old], new: report.items.filter { $0.id == old.id }).isEmpty, "外しただけでは記録しない")
    }

    func testEmbeddedFeed() throws {
        let binary = "\u{1}http://www.andymatuschak.org/xml-namespaces/sparkle\0https://example.com/help.html\0https://example.com/beta/appcast.xml\0https://example.com/appcast.xml\0"
        XCTAssertEqual(EmbeddedFeed.search(Data(binary.utf8)), "https://example.com/appcast.xml")
        XCTAssertNil(EmbeddedFeed.search(Data("https://example.com/feed/rss.html".utf8)))
        try writeApp("Emb.app", id: "com.example.emb", short: "1", build: "1", extra: ["CFBundleExecutable": "Emb"])
        try write("Emb.app/Contents/MacOS/Emb", binary)
        XCTAssertNil(AppScanner.readBundle(root + "/Emb.app", home: root)?.hints.sparkleFeed, "Sparkleを使っていないアプリでは探さない")
        try write("Emb.app/Contents/Frameworks/Sparkle.framework/x", "")
        XCTAssertEqual(AppScanner.readBundle(root + "/Emb.app", home: root)?.hints.sparkleFeed, "https://example.com/appcast.xml")
    }

    func testCargoGemAndNodeManagers() throws {
        try write(".cargo/.crates2.json", #"{"installs":{"ripgrep 14.1.0 (registry+https://github.com/rust-lang/crates.io-index)":{"bins":["rg"]},"mine 0.1.0 (path+file:///x)":{"bins":["mine"]}}}"#)
        let cargo = CargoScanner(home: root).scan()
        XCTAssertEqual(cargo.items.map(\.name), ["mine", "ripgrep"])
        XCTAssertNil(cargo.items[0].identifier)
        XCTAssertEqual(cargo.items[1].version, "14.1.0")
        XCTAssertEqual(cargo.bins, ["rg", "mine"])

        let spec = "g/lib/ruby/gems/3.3.0/specifications"
        try write("\(spec)/cocoapods-1.16.0.gemspec", "s.name = \"cocoapods\".freeze\n  s.version = \"1.16.0\"\n s.authors = [\"Eloy\".freeze]\n s.homepage = \"https://cocoapods.org\"\n s.add_runtime_dependency(%q<claide>.freeze, [\">= 1\"])\n")
        try write("\(spec)/claide-1.1.0.gemspec", "s.name = \"claide\"\n s.version = \"1.1.0\"\n  s.add_dependency(\"nap\".freeze, [\">= 0\"])\n")
        try write("\(spec)/nap-1.0.0.gemspec", "s.name = \"nap\"\n s.version = \"1.0.0\"\n")
        let gems = GemScanner(home: root, patterns: ["~/g/lib/ruby/gems/*/specifications"]).scan()
        XCTAssertEqual(gems.map(\.name), ["claide", "cocoapods", "nap"])
        XCTAssertEqual(gems.map(\.isDependency), [true, false, true])
        XCTAssertEqual(gems[1].publisher, "Eloy")
        XCTAssertEqual(GemScanner.unescape("Dur\\xC3\\xA1n"), "Durán")

        try write(".bun/install/global/package.json", #"{"dependencies":{"cowsay":"^1"}}"#)
        try write(".bun/install/global/node_modules/cowsay/package.json", #"{"name":"cowsay","version":"1.5.0"}"#)
        try write(".bun/install/global/node_modules/part/package.json", #"{"name":"part","version":"1"}"#)
        let bun = NodeManagerScanner(home: root).scan()
        XCTAssertEqual(bun.map(\.name), ["cowsay"])
        XCTAssertEqual(bun[0].installedBy, "bun")
    }

    func testPnpmGlobalLayout() throws {
        try write("Library/pnpm/global/v11/abc/package.json", #"{"dependencies":{"cowsay":"1.5.0"}}"#)
        try write("Library/pnpm/global/v11/abc/node_modules/cowsay/package.json", #"{"name":"cowsay","version":"1.5.0"}"#)
        try FileManager.default.createSymbolicLink(atPath: root + "/Library/pnpm/global/v11/zzz", withDestinationPath: "abc")
        let found = NodeManagerScanner(home: root).scan()
        XCTAssertEqual(found.map(\.name), ["cowsay"])
        XCTAssertEqual(found.first?.installedBy, "pnpm")
        XCTAssertEqual(found.first?.path.contains("/zzz/"), true, "本体とリンクで2つに増やさない")
    }

    func testReceiptAndGo() {
        let receipt = PackageReceipt.parse("volume: /\npath: /usr/local/x\n\npkgid: com.example.x\npkg-version: 7.6.11\ninstall-time: 1\n")
        XCTAssertEqual(receipt, PackageReceipt(id: "com.example.x", version: "7.6.11"))
        let go = GoBinary.parse("/x/fzf: go1.25\n\tpath\tgithub.com/junegunn/fzf\n\tmod\tgithub.com/junegunn/fzf\tv0.70.0\th1:x\n")
        XCTAssertEqual(go, GoBinary(install: "github.com/junegunn/fzf", module: "github.com/junegunn/fzf", version: "0.70.0"))
        XCTAssertNil(GoBinary.parse("\tpath\tx\n\tmod\tx\t(devel)\n"))
    }

    func testRemoteURL() {
        XCTAssertEqual(GitRemote.httpsURL("git@gitlab.com:a/b.git"), "https://gitlab.com/a/b.git")
        XCTAssertEqual(GitRemote.httpsURL("https://user:secret@example.com/a/b"), "https://example.com/a/b", "書き込まれた鍵は使わない")
        XCTAssertNil(GitRemote.httpsURL("/local/path"))
    }

    func testAskedVersion() async throws {
        try write("tool", "#!/bin/sh\necho 'tool version v1.4.2 (build 9)'\n", executable: true)
        let version = await CommandVersion.ask(root + "/tool")
        XCTAssertEqual(version, "1.4.2")
        let asked = AskedVersion(version: "1.4.2", path: root + "/tool")
        XCTAssertTrue(asked.isValid(for: root + "/tool"))
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1000)], ofItemAtPath: root + "/tool")
        XCTAssertFalse(asked.isValid(for: root + "/tool"), "入れ替わったら聞き直す")
        XCTAssertNil(CommandVersion.parse("usage: tool [options]"))
        XCTAssertEqual(CommandVersion.parse("git version 2.56.1"), "2.56.1")
    }
}

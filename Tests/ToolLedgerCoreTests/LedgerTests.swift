import XCTest
@testable import ToolLedgerCore

final class LedgerTests: TempCase {
    private let item = ToolItem(id: "app:/A/Foo.app", kind: .app, name: "Foo", path: "/A/Foo.app", version: "1.0", build: "1")

    func testRowStates() {
        let result = UpdateResult(state: .available, latestVersion: "2.0", checkedVersionKey: item.versionKey)
        var settings = LedgerSettings()
        XCTAssertTrue(LedgerRow(item: item, result: result, settings: settings).needsUpdate)
        // 確認のあとに自分で更新したら、調べ直さなくても「更新あり」が消える
        var updated = item
        updated.version = "2.0"
        updated.build = "2"
        XCTAssertEqual(LedgerRow(item: updated, result: result, settings: settings).state, .current)
        settings.skippedVersions[item.id] = "2.0"
        XCTAssertFalse(LedgerRow(item: item, result: result, settings: settings).needsUpdate)
        let newer = UpdateResult(state: .available, latestVersion: "2.1", checkedVersionKey: item.versionKey)
        XCTAssertTrue(LedgerRow(item: item, result: newer, settings: settings).needsUpdate, "飛ばすのはその版だけ")
        settings.ignored = [item.id]
        XCTAssertFalse(LedgerRow(item: item, result: newer, settings: settings).needsUpdate)
    }

    func testHistory() {
        XCTAssertTrue(History.diff(old: [], new: [item]).isEmpty, "初回は記録しない")
        var updated = item
        updated.version = "1.1"
        let other = ToolItem(id: "npm:x", kind: .npm, name: "x", path: "/x", version: "3")
        let events = History.diff(old: [item], new: [updated, other])
        XCTAssertEqual(events.map(\.summary), ["1.0 → 1.1", "追加 (3)"])
        XCTAssertEqual(History.diff(old: [item, other], new: [item]).map(\.change), [.removed])
        XCTAssertTrue(History.diff(old: [item, other], new: [item], failed: [.npm]).isEmpty, "読めなかっただけでは削除にしない")
    }

    func testCommandsAreQuoted() {
        var folder = ToolItem(id: "f", kind: .folder, name: "x", path: "/Volumes/My Disk/it's; rm -rf ~")
        folder.hints.gitCommit = "abc"
        XCTAssertEqual(LedgerRow(item: folder, result: nil, settings: LedgerSettings()).updateCommand,
                       #"git -C '/Volumes/My Disk/it'\''s; rm -rf ~' pull --ff-only"#)
        // Homebrew側がまだ古いときは、効かないコマンドを出さない
        var app = item
        app.brew = BrewInfo(token: "foo", latest: "1.0", outdated: false)
        XCTAssertNil(LedgerRow(item: app, result: nil, settings: LedgerSettings()).updateCommand)
        app.brew?.latest = "1.1"
        XCTAssertEqual(LedgerRow(item: app, result: nil, settings: LedgerSettings()).updateCommand, "brew upgrade --cask foo")
        let npm = ToolItem(id: "n", kind: .npm, name: "a", identifier: "$(evil)", path: "/x")
        XCTAssertEqual(LedgerRow(item: npm, result: nil, settings: LedgerSettings()).updateCommand, "npm install -g '$(evil)@latest'")
    }

    func testRepoAndURL() {
        for (text, repo) in [("https://github.com/a/b.git", "a/b"), ("git@github.com:a/b.git", "a/b"), ("a/b", "a/b"),
                             ("git+ssh://git@github.com/a/b.git", "a/b"), ("https://github.com/a/b/tree/main", "a/b"),
                             ("https://gitlab.com/a/b", nil), ("https://notgithub.com/a/b", nil), ("abc", nil), ("", nil)] as [(String, String?)] {
            XCTAssertEqual(TextTools.githubRepo(text), repo, text)
        }
        XCTAssertNil(TextTools.webURL("file:///etc/passwd"))
        XCTAssertNil(TextTools.webURL("javascript:alert(1)"))
        XCTAssertNotNil(TextTools.webURL("https://example.com/a"))
    }

    func testStore() throws {
        let store = Store(folder: URL(fileURLWithPath: root + "/data"))
        var settings = LedgerSettings()
        settings.toolFolders = [ToolFolder(path: "/x", listsChildren: true)]
        settings.overrides["a"] = ToolOverride(memo: "メモ")
        try store.save(settings)
        XCTAssertEqual(store.loadSettings(), settings)
        var snapshot = Snapshot()
        snapshot.items = [item]
        snapshot.checkedAt = Date(timeIntervalSince1970: 1_000)
        try store.save(snapshot)
        XCTAssertEqual(store.loadSnapshot().items, [item])
        XCTAssertEqual(store.loadSnapshot().checkedAt, snapshot.checkedAt)

        try write("data/settings.json", #"{"country":"us"}"#)
        XCTAssertEqual(store.loadSettings().country, "us", "足りない項目があっても読める")
        try write("data/settings.json", "壊れたファイル")
        XCTAssertEqual(store.loadSettings(), LedgerSettings())
        let names = try FileManager.default.contentsOfDirectory(atPath: root + "/data")
        XCTAssertTrue(names.contains { $0.hasPrefix("settings.json.broken") }, "壊れたファイルは残しておく")
    }

    func testRealProcess() async throws {
        let out = try await ProcessRunner().run("/bin/echo", ["hi"], environment: [:], timeout: 5)
        XCTAssertEqual(out.text, "hi\n")
        do {
            _ = try await ProcessRunner().run("/bin/sleep", ["10"], environment: [:], timeout: 0.3)
            XCTFail("途中で止まるはず")
        } catch { XCTAssertTrue(error is CommandError) }
    }
}

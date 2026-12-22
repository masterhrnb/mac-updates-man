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

    private func row(_ item: ToolItem, _ change: (inout UpdateResult) -> Void = { _ in }) -> LedgerRow {
        var result = UpdateResult(state: .available, latestVersion: "9", checkedVersionKey: item.versionKey)
        change(&result)
        return LedgerRow(item: item, result: result, settings: LedgerSettings())
    }

    func testPlans() {
        var folder = ToolItem(id: "f", kind: .folder, name: "x", path: "/Volumes/My Disk/it's; rm -rf ~")
        folder.hints.gitCommit = "abc"
        folder.hints.gitBranch = "main"
        XCTAssertEqual(row(folder).updateCommand, #"/usr/bin/git -C '/Volumes/My Disk/it'\''s; rm -rf ~' pull --ff-only"#)
        folder.hints.gitTag = "v1"
        XCTAssertEqual(UpdatePlanner.plan(row(folder) { $0.latestTag = "v2" })?.steps.last, ["-C", folder.path, "checkout", "v2"])
        XCTAssertNil(UpdatePlanner.plan(row(folder) { $0.latestTag = "--evil" }))

        var npm = ToolItem(id: "n", kind: .npm, name: "a", identifier: "$(evil)", path: "/x", version: "1", installedBy: "npm")
        XCTAssertNil(row(npm).updateCommand, "npmの場所が分からなければ出さない")
        npm.toolPath = "/opt/homebrew/bin/npm"
        XCTAssertEqual(row(npm).updateCommand, "/opt/homebrew/bin/npm install -g '$(evil)@latest'")
        XCTAssertEqual(UpdatePlanner.rollback(npm, to: "1.0")?.steps, [["install", "-g", "$(evil)@1.0"]])
        XCTAssertNil(UpdatePlanner.rollback(npm, to: "1.0 --evil"))

        // Homebrew側がまだ古いときは、効かないコマンドを出さない
        var app = item
        app.toolPath = "/opt/homebrew/bin/brew"
        app.brew = BrewInfo(token: "foo", latest: "1.0", outdated: false)
        XCTAssertNil(row(app).updateCommand)
        app.brew?.latest = "1.1"
        XCTAssertEqual(row(app).updateCommand, "/opt/homebrew/bin/brew upgrade --cask foo")
        XCTAssertNil(LedgerRow(item: app, result: nil, settings: LedgerSettings()).updateCommand, "更新があると分かっているときだけ")

        var pip = ToolItem(id: "p", kind: .python, name: "x", identifier: "x", path: "/opt/homebrew/lib/python3.12/site-packages", version: "1")
        pip.toolPath = "/opt/homebrew/bin/python3.12"
        pip.externallyManaged = true
        XCTAssertEqual(UpdatePlanner.plan(row(pip))?.steps, [["-m", "pip", "install", "--break-system-packages", "--upgrade", "x"]])
    }

    func testPinnedUvTool() throws {
        var item = ToolItem(id: "u", kind: .python, name: "ruff", identifier: "ruff", path: root + "/uv/ruff", version: "0.1.0")
        item.installedBy = "uv"
        item.toolPath = "/opt/homebrew/bin/uv"
        try write("uv/ruff/uv-receipt.toml", "[tool]\nrequirements = [{ name = \"ruff\" }]\n")
        XCTAssertEqual(UpdatePlanner.plan(row(item))?.steps, [["tool", "upgrade", "ruff"]])
        try write("uv/ruff/uv-receipt.toml", "[tool]\nrequirements = [{ name = \"ruff\", specifier = \"==0.1.0\" }]\n")
        XCTAssertEqual(UpdatePlanner.plan(row(item))?.steps, [["tool", "install", "ruff@latest"]])
    }

    func testReinstallIsOnlyForUnmanagedApps() {
        var item = item
        XCTAssertNil(UpdatePlanner.reinstall(row(item) { $0.caskToken = "foo" }, brew: "/b/brew"), "別の場所にあると2つに増えてしまう")
        item.path = "/Applications/Foo.app"
        XCTAssertEqual(UpdatePlanner.reinstall(row(item) { $0.caskToken = "foo" }, brew: "/b/brew")?.steps, [["install", "--cask", "--force", "foo"]])
        XCTAssertNil(UpdatePlanner.reinstall(row(item) { $0.caskToken = "foo" }, brew: nil))
        var store = item
        store.hints.fromAppStore = true
        XCTAssertNil(UpdatePlanner.reinstall(row(store) { $0.caskToken = "foo" }, brew: "/b/brew"))
    }

    func testUpdaterRuns() async throws {
        var r = await Updater().run(UpdatePlan(executable: "/bin/echo", steps: [["一つ"], ["二つ"]]))
        XCTAssertEqual(r.status, .succeeded)
        XCTAssertTrue(r.output.contains("二つ"))
        r = await Updater().run(UpdatePlan(executable: "/bin/sh", steps: [["-c", "exit 3"], ["-c", "echo 動いてはいけない2"]]))
        XCTAssertEqual(r.status, .failed)
        XCTAssertFalse(r.output.contains("\n動いてはいけない2"), "失敗したら次へ進まない")
        r = await Updater().run(UpdatePlan(executable: "/bin/sh", steps: [["-c", "echo 'sudo: a terminal is required to read the password'; exit 1"]]))
        XCTAssertEqual(r.status, .needsTerminal)
        let file = try Updater.terminalScript(UpdatePlan(executable: "/bin/echo", steps: [["it's"]]), folder: URL(fileURLWithPath: root))
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: file.path))
        let out = try await ProcessRunner().run("/bin/bash", [file.path], environment: [:], timeout: 10)
        XCTAssertTrue(out.text.contains("\nit's\n"), out.text)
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

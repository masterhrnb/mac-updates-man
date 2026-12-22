import Foundation
import ToolLedgerCore

// 画面なしで同じ一覧を出すためのコマンド。動作確認にも使う。
let arguments = Array(CommandLine.arguments.dropFirst())
let command = arguments.first ?? "help"
let asJSON = arguments.contains("--json")

func printError(_ text: String) { FileHandle.standardError.write(Data((text + "\n").utf8)) }

guard ["scan", "check", "update"].contains(command) else {
    print("""
    使い方:
      toolledger scan  [--json]   入っているものを一覧にする(通信しない)
      toolledger check [--json]   一覧にしてから、新しい版があるかを調べる
      toolledger update 名前…     更新のコマンドを見せ、確認してから動かす(--yes で確認を省く)
      update に --homebrew を付けると、Homebrewで入れていないアプリをHomebrewの版に入れ替える
    """)
    exit(command == "help" || command == "--help" ? 0 : 2)
}

let store = Store()
let settings = store.loadSettings()
let started = Date()
let report = await InventoryScanner().scan(settings: settings, previous: store.loadSnapshot().items,
                                           refreshHomebrew: command != "scan")
printError("一覧: \(report.items.count)件 / \(String(format: "%.1f", Date().timeIntervalSince(started)))秒")
for (kind, message) in report.failures { printError("読めませんでした(\(kind.label)): \(message)") }

var results: [String: UpdateResult] = [:]
let visible = report.items.filter { settings.showDependencies || !$0.isDependency }
if command != "scan" {
    let checker = UpdateChecker(http: URLSessionClient(), system: .current(country: settings.country),
                                cacheFile: store.catalogFile)
    results = await checker.check(visible, overrides: settings.overrides)
    printError("確認: \(String(format: "%.1f", Date().timeIntervalSince(started)))秒")
}

let rows = visible.map { LedgerRow(item: $0, result: results[$0.id], settings: settings) }
    .sorted { ($0.order, $0.item.kind.rawValue, $0.name.lowercased()) < ($1.order, $1.item.kind.rawValue, $1.name.lowercased()) }

if command == "update" {
    let names = Set(arguments.dropFirst().filter { !$0.hasPrefix("--") }.map { $0.lowercased() })
    let brew = HomebrewTool.path
    let targets = rows.filter { names.contains($0.name.lowercased()) }.compactMap { row -> (LedgerRow, UpdatePlan)? in
        (arguments.contains("--homebrew") ? UpdatePlanner.reinstall(row, brew: brew) : UpdatePlanner.plan(row)).map { (row, $0) }
    }
    let planned = Set(targets.map { $0.0.id })
    for row in rows where names.contains(row.name.lowercased()) && !planned.contains(row.id) {
        printError("\(row.name)  \(row.version)  \(row.stateLabel): ここからは更新できません (\(row.path))")
    }
    guard !targets.isEmpty else {
        printError("ここから更新できるものがありませんでした")
        exit(1)
    }
    for (row, plan) in targets { print("\(row.name)  \(row.version) → \(row.latest)\n  \(plan.display)") }
    if !arguments.contains("--yes") {
        print("更新しますか? [y/N] ", terminator: "")
        guard readLine()?.lowercased() == "y" else { exit(0) }
    }
    var failed = false
    for (row, plan) in targets {
        let outcome = await Updater().run(plan) { print($0, terminator: "") }
        if outcome.status != .succeeded { failed = true; printError("\(row.name): 失敗しました") }
    }
    let after = await InventoryScanner().scan(settings: settings, previous: report.items)
    for (row, _) in targets {
        let now = after.items.first { $0.id == row.id }
        print("結果: \(row.name)  \(row.item.fullVersion) → \(now?.fullVersion ?? "見つかりません")")
    }
    exit(failed ? 1 : 0)
}

if asJSON {
    var snapshot = Snapshot()
    snapshot.items = visible
    snapshot.results = results
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    print(String(decoding: try encoder.encode(snapshot), as: UTF8.self))
} else {
    for r in rows {
        let latest = r.latest.isEmpty ? "" : " → \(r.latest)"
        print([r.stateLabel, r.item.kind.label, r.name, r.version + latest, r.publisher, r.sourceLabel, r.path]
            .joined(separator: "\t"))
    }
    for state in [UpdateState.available, .needsNewerOS, .current, .incomparable, .noSource, .system, .failed, .notChecked] {
        let count = rows.filter { $0.state == state }.count
        if count > 0 { printError("\(state.label): \(count)件") }
    }
}

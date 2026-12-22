import Foundation
import ToolLedgerCore

// 画面なしで同じ一覧を出すためのコマンド。動作確認にも使う。
let arguments = Array(CommandLine.arguments.dropFirst())
let command = arguments.first ?? "help"
let asJSON = arguments.contains("--json")

func printError(_ text: String) { FileHandle.standardError.write(Data((text + "\n").utf8)) }

guard ["scan", "check"].contains(command) else {
    print("""
    使い方:
      toolledger scan  [--json]   入っているものを一覧にする(通信しない)
      toolledger check [--json]   一覧にしてから、新しい版があるかを調べる
    """)
    exit(command == "help" || command == "--help" ? 0 : 2)
}

let store = Store()
let settings = store.loadSettings()
let started = Date()
let report = await InventoryScanner().scan(settings: settings, previous: store.loadSnapshot().items,
                                           refreshHomebrew: command == "check")
printError("一覧: \(report.items.count)件 / \(String(format: "%.1f", Date().timeIntervalSince(started)))秒")
for (kind, message) in report.failures { printError("読めませんでした(\(kind.label)): \(message)") }

var results: [String: UpdateResult] = [:]
let visible = report.items.filter { settings.showDependencies || !$0.isDependency }
if command == "check" {
    let checker = UpdateChecker(http: URLSessionClient(), system: .current(country: settings.country),
                                cacheFile: store.catalogFile)
    results = await checker.check(visible, overrides: settings.overrides)
    printError("確認: \(String(format: "%.1f", Date().timeIntervalSince(started)))秒")
}

let rows = visible.map { LedgerRow(item: $0, result: results[$0.id], settings: settings) }
    .sorted { ($0.order, $0.item.kind.rawValue, $0.name.lowercased()) < ($1.order, $1.item.kind.rawValue, $1.name.lowercased()) }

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

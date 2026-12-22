import Foundation
import XCTest
@testable import ToolLedgerCore

struct FakeHTTP: HTTPClient {
    var pages: [String: HTTPResponse]
    func get(_ url: URL, headers: [String: String]) async throws -> HTTPResponse {
        pages[url.absoluteString] ?? HTTPResponse(status: 404, body: Data(), finalURL: url)
    }
    static func ok(_ text: String) -> HTTPResponse { HTTPResponse(status: 200, body: Data(text.utf8)) }
}

struct FakeRunner: CommandRunning {
    var outputs: [String: CommandOutput] = [:]
    func run(_ path: String, _ arguments: [String], environment: [String: String],
             timeout: TimeInterval) async throws -> CommandOutput {
        let key = (path as NSString).lastPathComponent
        guard let out = outputs[key] else { throw CommandError(message: "\(key) はありません") }
        return out
    }
}

let mac = SystemInfo(osVersion: "15.3.0", isAppleSilicon: true, country: "jp")
let intel = SystemInfo(osVersion: "15.3.0", isAppleSilicon: false, country: "jp")

class TempCase: XCTestCase {
    var root = ""
    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("ledger-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try FileManager.default.removeItem(atPath: root) }

    func write(_ path: String, _ text: String, executable: Bool = false) throws {
        let full = root + "/" + path
        try FileManager.default.createDirectory(atPath: (full as NSString).deletingLastPathComponent,
                                                withIntermediateDirectories: true)
        try Data(text.utf8).write(to: URL(fileURLWithPath: full))
        if executable { try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: full) }
    }

    func writeApp(_ path: String, id: String, short: String, build: String, extra: [String: Any] = [:]) throws {
        var info: [String: Any] = ["CFBundleIdentifier": id, "CFBundleShortVersionString": short, "CFBundleVersion": build]
        info.merge(extra) { _, new in new }
        let data = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
        try write("\(path)/Contents/Info.plist", String(decoding: data, as: UTF8.self))
    }
}

import Foundation

// MARK: - JSON

/// 形が変わっても落ちないように読むための、JSONの薄い包み。
struct JSON {
    let raw: Any?
    init(_ raw: Any?) { self.raw = raw is NSNull ? nil : raw }
    init?(data: Data) {
        guard let value = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) else { return nil }
        self.init(value)
    }
    subscript(key: String) -> JSON { JSON((raw as? [String: Any])?[key]) }
    var string: String? { raw as? String }
    var int: Int? { (raw as? NSNumber)?.intValue }
    var bool: Bool { (raw as? Bool) ?? false }
    var array: [JSON] { (raw as? [Any])?.map(JSON.init) ?? [] }
    var dictionary: [String: Any] { (raw as? [String: Any]) ?? [:] }
    var exists: Bool { raw != nil }

    /// 中に含まれる文字列をすべて集める
    func allStrings() -> [String] {
        if let s = raw as? String { return [s] }
        if let a = raw as? [Any] { return a.flatMap { JSON($0).allStrings() } }
        if let d = raw as? [String: Any] { return d.values.flatMap { JSON($0).allStrings() } }
        return []
    }
}

// MARK: - 外部コマンド

public struct CommandOutput: Sendable {
    public var status: Int32
    public var stdout: Data
    public var stderr: Data
    public init(status: Int32, stdout: Data, stderr: Data) {
        self.status = status
        self.stdout = stdout
        self.stderr = stderr
    }
    public var text: String { String(decoding: stdout, as: UTF8.self) }
    public var errorText: String { String(decoding: stderr, as: UTF8.self) }
}

public protocol CommandRunning: Sendable {
    func run(_ path: String, _ arguments: [String], environment: [String: String],
             timeout: TimeInterval) async throws -> CommandOutput
}

public struct CommandError: Error, LocalizedError {
    public var message: String
    public var errorDescription: String? { message }
}

public struct ProcessRunner: CommandRunning {
    public init() {}

    private final class Box: @unchecked Sendable {
        var out = Data()
        var err = Data()
        var timedOut = false
    }

    public func run(_ path: String, _ arguments: [String], environment: [String: String],
                    timeout: TimeInterval) async throws -> CommandOutput {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: path)
                process.arguments = arguments
                process.environment = ProcessInfo.processInfo.environment.merging(environment) { _, new in new }
                process.standardInput = FileHandle.nullDevice
                let outPipe = Pipe(), errPipe = Pipe()
                process.standardOutput = outPipe
                process.standardError = errPipe
                do { try process.run() } catch {
                    continuation.resume(throwing: error)
                    return
                }
                let box = Box()
                let group = DispatchGroup()
                DispatchQueue.global().async(group: group) {
                    box.out = outPipe.fileHandleForReading.readDataToEndOfFile()
                }
                DispatchQueue.global().async(group: group) {
                    box.err = errPipe.fileHandleForReading.readDataToEndOfFile()
                }
                let killer = DispatchWorkItem {
                    if process.isRunning {
                        box.timedOut = true
                        process.terminate()
                    }
                }
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: killer)
                process.waitUntilExit()
                group.wait()
                killer.cancel()
                if box.timedOut {
                    let name = (path as NSString).lastPathComponent
                    continuation.resume(throwing: CommandError(message: "\(name) の応答がなく、途中で止めました"))
                } else {
                    continuation.resume(returning: CommandOutput(status: process.terminationStatus,
                                                                 stdout: box.out, stderr: box.err))
                }
            }
        }
    }
}

// MARK: - 通信

public struct HTTPResponse: Sendable {
    public var status: Int
    public var body: Data
    public var finalURL: URL?
    public init(status: Int, body: Data, finalURL: URL? = nil) {
        self.status = status
        self.body = body
        self.finalURL = finalURL
    }
}

public protocol HTTPClient: Sendable {
    func get(_ url: URL, headers: [String: String]) async throws -> HTTPResponse
}

public struct URLSessionClient: HTTPClient {
    private let session: URLSession
    public init() {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 20
        config.timeoutIntervalForResource = 120
        config.httpAdditionalHeaders = ["User-Agent": "ToolLedger/1.0"]
        session = URLSession(configuration: config)
    }
    public func get(_ url: URL, headers: [String: String]) async throws -> HTTPResponse {
        var request = URLRequest(url: url)
        for (key, value) in headers { request.setValue(value, forHTTPHeaderField: key) }
        let (data, response) = try await session.data(for: request)
        let http = response as? HTTPURLResponse
        return HTTPResponse(status: http?.statusCode ?? 0, body: data, finalURL: http?.url)
    }
}

// MARK: - 小物

/// 同時に動かす数を抑えながら、まとめて処理する。
func concurrentMap<T: Sendable, R: Sendable>(_ items: [T], limit: Int,
                                             _ body: @escaping @Sendable (T) async -> R) async -> [R] {
    var results = [R?](repeating: nil, count: items.count)
    await withTaskGroup(of: (Int, R).self) { group in
        var next = 0
        func add() {
            guard next < items.count else { return }
            let index = next, item = items[index]
            next += 1
            group.addTask { (index, await body(item)) }
        }
        for _ in 0..<max(1, limit) { add() }
        while let (index, value) = await group.next() {
            results[index] = value
            add()
        }
    }
    return results.compactMap { $0 }
}

public enum TextTools {
    /// ターミナルに貼り付けても安全な形にする
    public static func shellQuote(_ s: String) -> String {
        let safe = CharacterSet(charactersIn:
            "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_@%+=:,./-")
        if !s.isEmpty, s.unicodeScalars.allSatisfy(safe.contains), !s.hasPrefix("-") { return s }
        return "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// 開いてよいURL(httpかhttps)だけを通す
    public static func webURL(_ s: String?) -> URL? {
        guard let s = s?.trimmingCharacters(in: .whitespacesAndNewlines), let url = URL(string: s),
              let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http",
              url.host?.isEmpty == false else { return nil }
        return url
    }

    /// GitHubのURLや "owner/repo" から "owner/repo" を取り出す
    public static func githubRepo(_ text: String?) -> String? {
        guard var s = text?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else { return nil }
        if let range = s.range(of: "github.com", options: .caseInsensitive) {
            // "notgithub.com" のような別のサイトを除く
            if range.lowerBound > s.startIndex {
                let before = s[s.index(before: range.lowerBound)]
                guard before == "/" || before == "@" || before == "." else { return nil }
            }
            s = String(s[range.upperBound...])
            guard let first = s.first, first == "/" || first == ":" else { return nil }
            s.removeFirst()
        } else if s.contains(":") || s.hasPrefix("/") {
            return nil
        }
        let parts = s.split(whereSeparator: { $0 == "/" || $0 == "#" || $0 == "?" }).map(String.init)
        guard parts.count >= 2 else { return nil }
        if parts.count > 2, text?.range(of: "github.com", options: .caseInsensitive) == nil { return nil }
        var repo = parts[1]
        if repo.hasSuffix(".git") { repo.removeLast(4) }
        let ok = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_.-")
        guard !repo.isEmpty, (parts[0] + repo).unicodeScalars.allSatisfy(ok.contains) else { return nil }
        return "\(parts[0])/\(repo)"
    }

    /// 更新内容のHTMLを、読める文字だけにする
    static func plain(html: String) -> String {
        var s = html
        for (pattern, replacement) in [
            ("(?is)<(script|style)[^>]*>.*?</\\1>", ""), ("(?i)<li[^>]*>", "\n・"),
            ("(?i)<(br|/p|/h[1-6]|/ul|/ol|/div)[^>]*>", "\n"), ("(?s)<[^>]+>", ""),
        ] {
            s = s.replacingOccurrences(of: pattern, with: replacement, options: .regularExpression)
        }
        for (entity, char) in [("&lt;", "<"), ("&gt;", ">"), ("&quot;", "\""), ("&#39;", "'"),
                               ("&nbsp;", " "), ("&amp;", "&")] {
            s = s.replacingOccurrences(of: entity, with: char)
        }
        s = s.replacingOccurrences(of: "[ \\t]*\\n[ \\t]*", with: "\n", options: .regularExpression)
        s = s.replacingOccurrences(of: "\\n{3,}", with: "\n\n", options: .regularExpression)
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func clip(_ s: String?, _ limit: Int = 4000) -> String? {
        guard let s = s?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else { return nil }
        return s.count > limit ? String(s.prefix(limit)) + "\n…(続きは更新ページで)" : s
    }

    /// 更新ファイルに使われる、1段目だけの簡単なYAMLを読む
    static func flatYAML(_ text: String) -> [String: String] {
        var result: [String: String] = [:]
        for line in text.split(whereSeparator: \.isNewline) {
            guard let first = line.first, first != " ", first != "\t", first != "-", first != "#",
                  let colon = line.firstIndex(of: ":") else { continue }
            let key = String(line[..<colon]).trimmingCharacters(in: .whitespaces)
            var value = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
            if value.count >= 2, let q = value.first, q == "'" || q == "\"", value.last == q {
                value = String(value.dropFirst().dropLast())
            }
            if !value.isEmpty { result[key] = value }
        }
        return result
    }
}

/// 確認に使う、このMacの条件。
public struct SystemInfo: Sendable {
    public var osVersion: String
    public var isAppleSilicon: Bool
    public var country: String

    public init(osVersion: String, isAppleSilicon: Bool, country: String) {
        self.osVersion = osVersion
        self.isAppleSilicon = isAppleSilicon
        self.country = country
    }

    public static func current(country: String) -> SystemInfo {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        var arm: Int32 = 0
        var size = MemoryLayout<Int32>.size
        let ok = sysctlbyname("hw.optional.arm64", &arm, &size, nil, 0) == 0
        return SystemInfo(osVersion: "\(v.majorVersion).\(v.minorVersion).\(v.patchVersion)",
                          isAppleSilicon: ok && arm == 1, country: country)
    }
}

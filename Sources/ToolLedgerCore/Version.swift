import Foundation

/// バージョン番号の比較。「もう最新なのに更新ありと出る」を減らすのが目的。
public enum Version {
    enum Part: Equatable {
        case number(String)
        case pre(Int, String)   // 正式版より前 (beta, rc など)
        case post(String)       // 正式版より後 (post, 1.1.1w の w など)
    }

    private static let preWords: [String: Int] = [
        "dev": 0, "nightly": 0, "snapshot": 0, "canary": 0,
        "alpha": 1, "beta": 2, "pre": 3, "preview": 3, "insiders": 3, "insider": 3, "rc": 4,
    ]
    /// "1.0b2" のように後ろに数字が続くときだけ、正式版より前とみなす1文字
    private static let preLetters: [String: Int] = ["a": 1, "b": 2, "c": 4]

    static func parse(_ raw: String) -> [Part] {
        var text = raw.trimmingCharacters(in: .whitespaces).lowercased()
        // "7.0.5 (12345)" は前半だけを見る
        if let space = text.firstIndex(where: { $0 == " " || $0 == "(" }), space != text.startIndex {
            text = String(text[..<space])
        }
        // semverのビルド情報は比較に使わない
        if let plus = text.firstIndex(of: "+"), plus != text.startIndex { text = String(text[..<plus]) }
        if text.hasPrefix("v"), text.dropFirst().first?.isNumber == true { text.removeFirst() }

        var tokens: [String] = []
        var buffer = ""
        func flush() { if !buffer.isEmpty { tokens.append(buffer); buffer = "" } }
        for ch in text {
            let isDigit = ch.isASCII && ch.isNumber
            if isDigit || ch.isLetter {
                if let last = buffer.last, (last.isASCII && last.isNumber) != isDigit { flush() }
                buffer.append(ch)
            } else {
                flush()
            }
        }
        flush()

        var parts: [Part] = []
        for (i, token) in tokens.enumerated() {
            if token.first!.isASCII && token.first!.isNumber {
                let trimmed = String(token.drop(while: { $0 == "0" }))
                parts.append(.number(trimmed.isEmpty ? "0" : trimmed))
            } else if let rank = preWords[token] {
                parts.append(.pre(rank, ""))
            } else if let rank = preLetters[token], i + 1 < tokens.count, tokens[i + 1].first!.isNumber {
                parts.append(.pre(rank, ""))
            } else {
                parts.append(.post(token))
            }
        }
        return parts
    }

    static func compareNumbers(_ a: String, _ b: String) -> ComparisonResult {
        if a.count != b.count { return a.count < b.count ? .orderedAscending : .orderedDescending }
        return a == b ? .orderedSame : (a < b ? .orderedAscending : .orderedDescending)
    }

    /// `a` と `b` を比べる。"1.0" と "1.0.0" は同じとみなす。
    public static func compare(_ a: String, _ b: String) -> ComparisonResult {
        let x = parse(a), y = parse(b)
        for i in 0..<max(x.count, y.count) {
            let l = i < x.count ? x[i] : nil
            let r = i < y.count ? y[i] : nil
            let result: ComparisonResult
            switch (l, r) {
            case let (.number(m)?, .number(n)?): result = compareNumbers(m, n)
            case let (.pre(m, _)?, .pre(n, _)?):
                result = m == n ? .orderedSame : (m < n ? .orderedAscending : .orderedDescending)
            case let (.post(m)?, .post(n)?):
                result = m == n ? .orderedSame : (m < n ? .orderedAscending : .orderedDescending)
            case (.pre?, _): result = .orderedAscending
            case (_, .pre?): result = .orderedDescending
            case let (.number(m)?, nil): result = m == "0" ? .orderedSame : .orderedDescending
            case let (nil, .number(n)?): result = n == "0" ? .orderedSame : .orderedAscending
            case (.post?, nil): result = .orderedDescending
            case (nil, .post?): result = .orderedAscending
            case (.number?, .post?): result = .orderedDescending
            case (.post?, .number?): result = .orderedAscending
            case (nil, nil): result = .orderedSame
            }
            if result != .orderedSame { return result }
        }
        return .orderedSame
    }

    public static func isNewer(_ candidate: String, than installed: String) -> Bool {
        compare(installed, candidate) == .orderedAscending
    }

    public static func isPrerelease(_ v: String) -> Bool {
        parse(v).contains { if case .pre = $0 { return true } else { return false } }
    }

    static func hasNumber(_ v: String) -> Bool {
        parse(v).contains { if case .number = $0 { return true } else { return false } }
    }

    /// "desktop-v1.2.3" や "app@1.2.3" のようなタグから番号の部分を取り出す。
    public static func fromTag(_ tag: String) -> String? {
        let chars = Array(tag)
        for i in chars.indices where chars[i].isASCII && chars[i].isNumber {
            var before = i - 1
            if before >= 0, chars[before] == "v" || chars[before] == "V" { before -= 1 }
            if before < 0 || !(chars[before].isLetter || chars[before].isNumber || chars[before] == ".") {
                return String(chars[i...])
            }
        }
        return nil
    }

    /// Homebrewのcaskのバージョン("1.2.3,456")と、アプリの表示バージョン・ビルド番号を比べる。
    /// 番号の付け方が違って比べられないときは nil。
    public static func caskState(cask: String, short: String?, build: String?) -> UpdateState? {
        guard cask != "latest", hasNumber(cask) else { return nil }
        let pieces = cask.split(separator: ",").map(String.init)
        guard let main = pieces.first else { return nil }
        let shortText = short.flatMap { hasNumber($0) ? $0 : nil }
        guard let installed = shortText ?? build, hasNumber(installed) else { return nil }

        if compare(installed, main) != .orderedAscending { return .current }
        if let build {
            // ビルド番号だけが一致する場合や、"5.4" + ビルド "12033" = "5.4.12033" の場合は同じ版
            if pieces.dropFirst().contains(build) || build == main { return .current }
            if compare("\(installed).\(build)", main) == .orderedSame { return .current }
        }
        // "24" と "2024" のように、桁がかけ離れていれば付け方が違う
        if case let .number(a)? = parse(installed).first, case let .number(b)? = parse(main).first,
           b.count - a.count >= 2 { return nil }
        return .available
    }
}

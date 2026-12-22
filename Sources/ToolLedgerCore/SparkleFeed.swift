import Foundation

/// Sparkleの更新フィード(appcast)を読む。
final class SparkleFeed: NSObject, XMLParserDelegate {
    struct Entry: Equatable {
        var version: String?
        var shortVersion: String?
        var title: String?
        var channel: String?
        var minimumOS: String?
        var maximumOS: String?
        var hardware: String?
        var os: String?
        var link: String?
        var notesLink: String?
        var descriptionHTML: String?
        var pubDate: String?
        var hasDownload = false
    }

    private var entries: [Entry] = []
    private var current: Entry?
    private var text = ""
    private var inDeltas = 0

    static func parse(_ data: Data) -> [Entry]? {
        let feed = SparkleFeed()
        let parser = XMLParser(data: data)
        parser.shouldResolveExternalEntities = false
        parser.delegate = feed
        // 途中で壊れていても、読めた分があれば使う
        return parser.parse() || !feed.entries.isEmpty ? feed.entries : nil
    }

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
                qualifiedName: String?, attributes: [String: String]) {
        text = ""
        switch name {
        case "item": current = Entry()
        case "sparkle:deltas": inDeltas += 1
        case "enclosure" where inDeltas == 0:
            current?.hasDownload = true
            if let v = attributes["sparkle:version"], current?.version == nil { current?.version = v }
            if let v = attributes["sparkle:shortVersionString"], current?.shortVersion == nil { current?.shortVersion = v }
            if let v = attributes["sparkle:os"] { current?.os = v }
        default: break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) { text += string }
    func parser(_ parser: XMLParser, foundCDATA block: Data) { text += String(decoding: block, as: UTF8.self) }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        text = ""
        if name == "sparkle:deltas" { inDeltas -= 1; return }
        guard current != nil, inDeltas == 0 else { return }
        if name == "item" {
            entries.append(current!)
            current = nil
            return
        }
        guard !value.isEmpty else { return }
        switch name {
        case "title": current?.title = value
        case "link": current?.link = value
        case "description": current?.descriptionHTML = value
        case "pubDate": current?.pubDate = value
        case "sparkle:version": current?.version = value
        case "sparkle:shortVersionString": current?.shortVersion = value
        case "sparkle:channel": current?.channel = value
        case "sparkle:minimumSystemVersion": current?.minimumOS = value
        case "sparkle:maximumSystemVersion": current?.maximumOS = value
        case "sparkle:hardwareRequirements": current?.hardware = value
        case "sparkle:releaseNotesLink": current?.notesLink = value
        default: break
        }
    }

    /// このMacに入れられる中で、一番新しい正式版
    static func best(_ entries: [Entry], system: SystemInfo) -> Entry? {
        entries.filter { e in
            guard e.version != nil || e.shortVersion != nil else { return false }
            if e.channel != nil { return false }   // ベータ版など、希望した人だけのもの
            if let os = e.os, os != "macos", os != "osx" { return false }
            if let hw = e.hardware, hw.contains("arm64"), !system.isAppleSilicon { return false }
            if let min = e.minimumOS, Version.isNewer(min, than: system.osVersion) { return false }
            if let max = e.maximumOS, Version.isNewer(system.osVersion, than: max) { return false }
            return true
        }.max { a, b in
            Version.isNewer(b.version ?? b.shortVersion!, than: a.version ?? a.shortVersion!)
        }
    }
}

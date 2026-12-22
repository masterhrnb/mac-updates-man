import Foundation

/// 一覧に載せるものの種類。
public enum ToolKind: String, Codable, CaseIterable, Sendable {
    case app, formula, cask, npm, python, cargo, gem, command, folder, system

    public var label: String {
        switch self {
        case .app: return "アプリ"
        case .formula: return "Homebrewのコマンド"
        case .cask: return "Homebrewのcask"
        case .npm: return "npmのパッケージ"
        case .python: return "Pythonのパッケージ"
        case .cargo: return "Rustのコマンド"
        case .gem: return "Rubyのパッケージ"
        case .command: return "単体のコマンド"
        case .folder: return "登録したフォルダ"
        case .system: return "macOS"
        }
    }
}

/// 発行元の名前が何にもとづくか。
public enum PublisherBasis: String, Codable, Sendable {
    /// コード署名に書かれた名義
    case signature
    /// パッケージの作者が自分で書いた名前
    case declared
    /// 置き場所などからの推定
    case inferred
    /// 自分で入力した名前
    case manual

    public var label: String {
        switch self {
        case .signature: return "署名の名義"
        case .declared: return "作者の自己申告"
        case .inferred: return "推定"
        case .manual: return "自分で入力"
        }
    }
}

/// `brew info --json=v2 --installed` から取り出した情報。
public struct BrewInfo: Codable, Hashable, Sendable {
    public var token: String
    public var latest: String?
    public var outdated: Bool
    public var pinned: Bool
    public var autoUpdates: Bool
    public var deprecated: Bool

    public init(token: String, latest: String?, outdated: Bool, pinned: Bool = false,
                autoUpdates: Bool = false, deprecated: Bool = false) {
        self.token = token
        self.latest = latest
        self.outdated = outdated
        self.pinned = pinned
        self.autoUpdates = autoUpdates
        self.deprecated = deprecated
    }
}

/// アプリの中に入っていた、更新情報の置き場所。
public struct SourceHints: Codable, Hashable, Sendable {
    public var sparkleFeed: String?
    /// "owner/repo"
    public var githubRepo: String?
    public var electronBaseURL: String?
    public var electronChannel: String?
    public var fromAppStore = false
    /// iPhone・iPad用アプリをMacで動かしているもの
    public var isIOSApp = false
    /// GitHubのリポジトリをgitで取ってきたフォルダのときの、手元のコミット
    public var gitCommit: String?
    /// 手元のコミットにタグが付いているときの名前
    public var gitTag: String?
    /// いま使っているブランチ。コミットを直接選んでいるときは nil
    public var gitBranch: String?
    /// 取ってきた元の場所(https)
    public var gitRemote: String?

    public init() {}
}

/// Macに入っているもの1つ分。
public struct ToolItem: Codable, Hashable, Identifiable, Sendable {
    public var id: String
    public var kind: ToolKind
    public var name: String
    /// バンドルIDやパッケージ名
    public var identifier: String?
    public var path: String
    public var publisher: String?
    public var publisherBasis: PublisherBasis?
    public var teamID: String?
    public var version: String?
    public var build: String?
    public var homepage: String?
    /// "Homebrew(cask: foo)" のような、入れ方の説明
    public var installedBy: String?
    /// ほかのものに必要で一緒に入ったもの
    public var isDependency: Bool
    /// 外付けディスクが外れているなどで、いまは見えないもの
    public var isMissing: Bool
    public var note: String?
    public var brew: BrewInfo?
    public var hints: SourceHints
    /// Pythonのパッケージが入っているPythonのバージョン ("3.12")
    public var pythonVersion: String?
    /// 更新に使うコマンド(brew・npm・pythonなど)の場所
    public var toolPath: String? = nil
    /// Go言語で入れたコマンドの、もとの名前
    public var goModule: String? = nil
    /// Homebrewなどが管理しているPythonか
    public var externallyManaged: Bool? = nil

    public init(id: String, kind: ToolKind, name: String, identifier: String? = nil, path: String,
                publisher: String? = nil, publisherBasis: PublisherBasis? = nil, teamID: String? = nil,
                version: String? = nil, build: String? = nil, homepage: String? = nil,
                installedBy: String? = nil, isDependency: Bool = false, isMissing: Bool = false,
                note: String? = nil, brew: BrewInfo? = nil, hints: SourceHints = SourceHints(),
                pythonVersion: String? = nil) {
        self.id = id
        self.kind = kind
        self.name = name
        self.identifier = identifier
        self.path = path
        self.publisher = publisher
        self.publisherBasis = publisherBasis
        self.teamID = teamID
        self.version = version
        self.build = build
        self.homepage = homepage
        self.installedBy = installedBy
        self.isDependency = isDependency
        self.isMissing = isMissing
        self.note = note
        self.brew = brew
        self.hints = hints
        self.pythonVersion = pythonVersion
    }

    /// 版の番号が同じままでも中身が変わるもの(gitのフォルダなど)まで見分けられる書き方
    public var fullVersion: String {
        guard let version else { return build ?? "不明" }
        guard let build, build != version else { return version }
        return "\(version) (\(build))"
    }

    /// 前回の確認から中身が変わったかを見るための印
    public var versionKey: String { "\(version ?? "")|\(build ?? "")|\(hints.gitCommit ?? "")" }
}

public enum UpdateSource: String, Codable, Sendable {
    case sparkle, electron, appStore, github, git, homebrew, caskCatalog, npm, pypi, pythonOrg, crates, rubygems, goProxy, system

    public var label: String {
        switch self {
        case .sparkle: return "アプリの更新フィード(Sparkle)"
        case .electron: return "アプリの更新フィード(Electron)"
        case .appStore: return "App Store"
        case .github: return "GitHub"
        case .git: return "gitの取得元"
        case .pythonOrg: return "python.org"
        case .crates: return "crates.io"
        case .rubygems: return "RubyGems"
        case .goProxy: return "Goの公開一覧"
        case .homebrew: return "Homebrew"
        case .caskCatalog: return "Homebrewの公開一覧(推定)"
        case .npm: return "npm"
        case .pypi: return "PyPI"
        case .system: return "macOSの更新"
        }
    }

    public var shortLabel: String {
        switch self {
        case .sparkle: return "Sparkle"
        case .electron: return "Electron"
        case .caskCatalog: return "Homebrew(推定)"
        default: return label
        }
    }
}

public enum UpdateState: String, Codable, Sendable {
    /// 新しい版がある
    case available
    /// 最新
    case current
    /// 新しい版はあるが、今のmacOSには入らない
    case needsNewerOS
    /// 更新元は見つかったが、手元の版が分からない・比べられない
    case incomparable
    /// 更新元が見つからない
    case noSource
    /// macOSと一緒に更新される
    case system
    /// 通信エラーなどで確認できなかった
    case failed
    /// まだ確認していない
    case notChecked

    public var label: String {
        switch self {
        case .available: return "更新あり"
        case .current: return "最新"
        case .needsNewerOS: return "macOSが古い"
        case .incomparable: return "比べられない"
        case .noSource: return "更新元なし"
        case .system: return "macOSと一緒に更新"
        case .failed: return "確認できず"
        case .notChecked: return "未確認"
        }
    }

    /// 並べ替えの順番。更新があるものを一番上にする。
    public var order: Int {
        switch self {
        case .available: return 0
        case .needsNewerOS: return 1
        case .failed: return 2
        case .incomparable: return 3
        case .notChecked: return 4
        case .current: return 5
        case .system: return 6
        case .noSource: return 7
        }
    }
}

/// 更新の確認結果1つ分。
public struct UpdateResult: Codable, Hashable, Sendable {
    public var state: UpdateState
    public var source: UpdateSource?
    public var latestVersion: String?
    public var pageURL: String?
    public var notes: String?
    public var notesURL: String?
    public var publishedAt: String?
    /// 更新元が教えてくれた発行元(App Storeの販売元など)
    public var sellerName: String?
    public var message: String?
    /// 新しい版に付いているgitのタグ
    public var latestTag: String? = nil
    /// Homebrewの公開一覧で見つかった名前
    public var caskToken: String? = nil
    public var checkedAt: Date
    public var checkedVersionKey: String

    public init(state: UpdateState, source: UpdateSource? = nil, latestVersion: String? = nil,
                pageURL: String? = nil, notes: String? = nil, notesURL: String? = nil,
                publishedAt: String? = nil, sellerName: String? = nil, message: String? = nil,
                checkedAt: Date = Date(), checkedVersionKey: String = "") {
        self.state = state
        self.source = source
        self.latestVersion = latestVersion
        self.pageURL = pageURL
        self.notes = notes
        self.notesURL = notesURL
        self.publishedAt = publishedAt
        self.sellerName = sellerName
        self.message = message
        self.checkedAt = checkedAt
        self.checkedVersionKey = checkedVersionKey
    }
}

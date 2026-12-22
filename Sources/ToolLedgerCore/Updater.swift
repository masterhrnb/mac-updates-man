import Foundation

/// 更新のために動かすコマンド。必ず画面で見せて、利用者が決めてから動かす。
public struct UpdatePlan: Hashable, Sendable {
    public var executable: String
    /// 順番に動かす。途中で失敗したら、そこで止める。
    public var steps: [[String]]
    public var caution: String?

    public init(executable: String, steps: [[String]], caution: String? = nil) {
        self.executable = executable
        self.steps = steps
        self.caution = caution
    }

    /// ターミナルに貼り付けられる形
    public var display: String {
        steps.map { ([executable] + $0).map(TextTools.shellQuote).joined(separator: " ") }.joined(separator: " && ")
    }
}

public enum UpdatePlanner {
    /// その行を、アプリの中から更新するときのコマンド。できないものは nil。
    public static func plan(_ row: LedgerRow) -> UpdatePlan? {
        guard row.state == .available, !row.item.isMissing else { return nil }
        let item = row.item
        // "-" で始まる名前は、指示と取り違えられるので使わない
        guard ![item.identifier, item.brew?.token, item.goModule].contains(where: { $0?.hasPrefix("-") == true }) else { return nil }
        switch item.kind {
        case .formula:
            guard let brew = item.brew, let tool = item.toolPath else { return nil }
            return UpdatePlan(executable: tool, steps: [["upgrade", "--formula", brew.token]],
                              caution: brew.pinned ? "Homebrewで版を固定しているため、固定を外すまで上がりません" : nil)
        case .cask:
            guard let brew = item.brew, let tool = item.toolPath else { return nil }
            return UpdatePlan(executable: tool, steps: [["upgrade", "--cask", brew.token]])
        case .app:
            // Homebrewの一覧にまだ新しい版がないときは、動かしても上がらない
            guard let brew = item.brew, let tool = item.toolPath, let latest = brew.latest,
                  Version.caskState(cask: latest, short: item.version, build: item.build) == .available else { return nil }
            return UpdatePlan(executable: tool, steps: [["upgrade", "--cask", brew.token]])
        case .npm:
            guard let name = item.identifier, let tool = item.toolPath else { return nil }
            return UpdatePlan(executable: tool, steps: [nodeInstall(item, name + "@latest")])
        case .python:
            guard let name = item.identifier, let tool = item.toolPath else { return nil }
            switch item.installedBy {
            case "pipx": return UpdatePlan(executable: tool, steps: [["upgrade", name]])
            case "uv":
                // 版を指定して入れたもの(前の版に戻したものも)は、upgradeでは上がらない
                let receipt = (try? String(contentsOfFile: item.path + "/uv-receipt.toml", encoding: .utf8)) ?? ""
                let pinned = receipt.range(of: #"name\s*=\s*"\#(NSRegularExpression.escapedPattern(for: name))"[^}]*specifier\s*=\s*"=="#,
                                           options: [.regularExpression, .caseInsensitive]) != nil
                return UpdatePlan(executable: tool, steps: [pinned ? ["tool", "install", name + "@latest"] : ["tool", "upgrade", name]])
            default:
                // 新しい版が今のPythonに対応していないときも、pipが対応している版を選ぶ
                return UpdatePlan(executable: tool, steps: [pip(item) + ["--upgrade", name]],
                                  caution: "同じPythonを使うほかのパッケージの部品も、一緒に新しくなることがあります")
            }
        case .cargo:
            guard let name = item.identifier, let tool = item.toolPath else { return nil }
            return UpdatePlan(executable: tool, steps: [["install", name]], caution: "ソースから組み立てるため、時間がかかります")
        case .gem:
            guard let name = item.identifier, let tool = item.toolPath else { return nil }
            return UpdatePlan(executable: tool, steps: [["update", name]])
        case .folder:
            return folder(row)
        case .command:
            if let own = KnownCommand.table[item.name], let args = own.selfUpdate {
                return UpdatePlan(executable: item.path, steps: [args], caution: "コマンド自身の更新機能を使います")
            }
            if let module = item.goModule, let tool = item.toolPath {
                return UpdatePlan(executable: tool, steps: [["install", module + "@latest"]])
            }
            return nil
        case .system: return nil
        }
    }

    private static func nodeInstall(_ item: ToolItem, _ spec: String) -> [String] {
        switch item.installedBy {
        case "pnpm", "bun": return ["add", "-g", spec]
        case "yarn": return ["global", "add", spec]
        case "volta": return ["install", spec]
        default: return ["install", "-g", spec]
        }
    }

    private static func pip(_ item: ToolItem) -> [String] {
        var args = ["-m", "pip", "install"]
        if item.path.contains("/Library/Python/") { args.append("--user") }
        // Homebrewなどが管理するPythonに自分で入れたパッケージは、この指定がないと上げられない
        if item.externallyManaged == true { args.append("--break-system-packages") }
        return args
    }

    private static func folder(_ row: LedgerRow) -> UpdatePlan? {
        let item = row.item, git = "/usr/bin/git"
        guard item.hints.gitCommit != nil else { return nil }
        let caution = "手元で書き換えたファイルと重なるときは、何も変えずに止まります。部品(venvなど)の入れ直しは、ツールの説明書を見てください"
        if item.hints.gitTag != nil {
            guard let tag = row.result?.latestTag, !tag.hasPrefix("-") else { return nil }
            return UpdatePlan(executable: git, steps: [["-C", item.path, "fetch", "origin", "tag", tag],
                                                       ["-C", item.path, "checkout", tag]], caution: caution)
        }
        let tail = item.hints.gitBranch == nil ? ["origin", "HEAD"] : []
        return UpdatePlan(executable: git, steps: [["-C", item.path, "pull", "--ff-only"] + tail], caution: caution)
    }

    /// 自分の更新機能もHomebrewの記録もないアプリを、Homebrewの版に入れ替えるコマンド
    public static func reinstall(_ row: LedgerRow, brew: String?) -> UpdatePlan? {
        guard let brew, let token = row.result?.caskToken, row.item.kind == .app, row.item.brew == nil,
              !row.item.hints.fromAppStore, row.state == .available, !row.item.isMissing,
              row.item.path == "/Applications/" + (row.item.path as NSString).lastPathComponent else { return nil }
        return UpdatePlan(executable: brew, steps: [["install", "--cask", "--force", token]],
                          caution: "アプリ本体をHomebrewの「\(token)」に入れ替えます。設定やデータはそのまま残り、次からはここで更新できます。サイトで買った有料版は、入れ替えずに公式ページから更新してください")
    }

    /// 前の版に戻すコマンド。版を指定して入れられるものだけ。
    public static func rollback(_ item: ToolItem, to version: String) -> UpdatePlan? {
        guard let name = item.identifier, !name.hasPrefix("-"), let tool = item.toolPath,
              version.range(of: "^[A-Za-z0-9][A-Za-z0-9.+_!-]*$", options: .regularExpression) != nil else { return nil }
        switch item.kind {
        case .npm: return UpdatePlan(executable: tool, steps: [nodeInstall(item, "\(name)@\(version)")])
        case .python:
            if item.installedBy == "pipx" { return UpdatePlan(executable: tool, steps: [["install", "--force", "\(name)==\(version)"]]) }
            if item.installedBy == "uv" { return UpdatePlan(executable: tool, steps: [["tool", "install", "\(name)==\(version)"]]) }
            return UpdatePlan(executable: tool, steps: [pip(item) + ["\(name)==\(version)"]])
        case .cargo: return UpdatePlan(executable: tool, steps: [["install", name, "--version", version]])
        case .gem: return UpdatePlan(executable: tool, steps: [["install", name, "-v", version]])
        default: return nil
        }
    }
}

/// 更新のコマンドを動かした結果。
public struct UpdateOutcome: Sendable, Equatable {
    public enum Status: Sendable, Equatable { case succeeded, needsTerminal, failed }
    public var status: Status
    public var output: String
}

public struct Updater: Sendable {
    public init() {}

    private final class Log: @unchecked Sendable {
        private let lock = NSLock()
        private var text = ""
        func add(_ s: String) { lock.lock(); text += s; lock.unlock() }
        var value: String { lock.lock(); defer { lock.unlock() }; return text }
    }

    /// 出力を流しながら動かす。パスワードは受け取らない(入力はつながない)。
    public func run(_ plan: UpdatePlan, onOutput: @escaping @Sendable (String) -> Void = { _ in }) async -> UpdateOutcome {
        let log = Log()
        let add: @Sendable (String) -> Void = { log.add($0); onOutput($0) }
        for step in plan.steps {
            add("$ " + UpdatePlan(executable: plan.executable, steps: [step]).display + "\n")
            let status = await launch(plan.executable, step, add)
            guard status == 0 else {
                let text = log.value
                let wantsPassword = ["a terminal is required", "a password is required", "sudo: no tty", "incorrect password",
                                     "need sudo access", "needs to be an Administrator"].contains(where: text.contains)
                return UpdateOutcome(status: wantsPassword ? .needsTerminal : .failed, output: text)
            }
        }
        return UpdateOutcome(status: .succeeded, output: log.value)
    }

    private func launch(_ path: String, _ arguments: [String], _ add: @escaping @Sendable (String) -> Void) async -> Int32 {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: path)
                process.arguments = arguments
                process.environment = Self.environment(for: path)
                process.standardInput = FileHandle.nullDevice
                let pipe = Pipe()
                process.standardOutput = pipe
                process.standardError = pipe
                do { try process.run() } catch {
                    add("始められませんでした: \(error.localizedDescription)\n")
                    continuation.resume(returning: -1)
                    return
                }
                let handle = pipe.fileHandleForReading
                while case let data = handle.availableData, !data.isEmpty {
                    add(String(decoding: data, as: UTF8.self))
                }
                process.waitUntilExit()
                continuation.resume(returning: process.terminationStatus)
            }
        }
    }

    /// 画面から開いたアプリにはターミナルの設定が届かないので、コマンドの置き場所を補う
    static func environment(for path: String) -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        let here = (path as NSString).deletingLastPathComponent
        let extra = [here, "/opt/homebrew/bin", "/usr/local/bin", NSHomeDirectory() + "/.cargo/bin", "/usr/bin", "/bin", "/usr/sbin", "/sbin"]
        var seen = Set<String>()
        env["PATH"] = (extra + (env["PATH"] ?? "").split(separator: ":").map(String.init))
            .filter { seen.insert($0).inserted }.joined(separator: ":")
        env["HOMEBREW_NO_ENV_HINTS"] = "1"
        env["HOMEBREW_NO_COLOR"] = "1"
        env["HOMEBREW_NO_UPDATE_REPORT_NEW"] = "1"
        // 古い一覧のまま更新して「変わらなかった」とならないように、Homebrewには一覧を取り直してもらう
        env["HOMEBREW_NO_AUTO_UPDATE"] = ""
        env["NO_COLOR"] = "1"
        env["GIT_TERMINAL_PROMPT"] = "0"
        return env
    }

    /// 管理者のパスワードが要るときに、ターミナルで続けるためのファイルを作る
    public static func terminalScript(_ plan: UpdatePlan, folder: URL) throws -> URL {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("update.command")
        let text = """
        #!/bin/bash
        export PATH=\(TextTools.shellQuote((plan.executable as NSString).deletingLastPathComponent)):"$PATH"
        echo \(TextTools.shellQuote("動かすコマンド: " + plan.display))
        \(plan.display)
        echo
        echo '終わったら、ツール台帳で「一覧だけ読み直す」を押してください。'

        """
        try Data(text.utf8).write(to: file, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
        return file
    }
}

/// 自分で更新する機能を持つ、よく使われる単体のコマンド。
struct KnownCommand {
    var publisher: String
    var homepage: String
    var npm: String?
    var github: String?
    var selfUpdate: [String]?

    static let table: [String: KnownCommand] = [
        "claude": .init(publisher: "Anthropic", homepage: "https://docs.claude.com/en/docs/claude-code/overview",
                        npm: "@anthropic-ai/claude-code", selfUpdate: ["update"]),
        "uv": .init(publisher: "Astral", homepage: "https://docs.astral.sh/uv/", github: "astral-sh/uv", selfUpdate: ["self", "update"]),
        "deno": .init(publisher: "Deno", homepage: "https://deno.com/", github: "denoland/deno", selfUpdate: ["upgrade"]),
        "bun": .init(publisher: "Oven", homepage: "https://bun.sh/", github: "oven-sh/bun", selfUpdate: ["upgrade"]),
        "mise": .init(publisher: "jdx", homepage: "https://mise.jdx.dev/", github: "jdx/mise", selfUpdate: ["self-update", "--yes"]),
    ]
}

/// コマンドに `--version` を付けて、版を聞く。中身を動かすことになるので、利用者が選んだときだけ使う。
public enum CommandVersion {
    public static func ask(_ path: String, runner: CommandRunning = ProcessRunner()) async -> String? {
        guard let output = try? await runner.run(path, ["--version"], environment: ["NO_COLOR": "1"], timeout: 10) else { return nil }
        return parse(output.text) ?? parse(output.errorText)
    }

    static func parse(_ text: String) -> String? {
        for line in text.split(whereSeparator: \.isNewline).prefix(5) {
            if let range = line.range(of: "(?<![A-Za-z0-9.])v?\\d+(\\.\\d+)+([-+_][A-Za-z0-9.]+)?", options: .regularExpression) {
                let found = String(line[range])
                return found.hasPrefix("v") ? String(found.dropFirst()) : found
            }
        }
        return nil
    }
}

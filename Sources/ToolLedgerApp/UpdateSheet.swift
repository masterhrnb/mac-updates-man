import AppKit
import SwiftUI
import ToolLedgerCore

/// 更新1件分の準備と進み具合。
struct UpdateJob: Identifiable {
    enum Phase: Equatable {
        case waiting, running, verifying
        case done(String)
        case unchanged, needsTerminal, failed, skipped

        var label: String {
            switch self {
            case .waiting: return ""
            case .running: return "更新しています…"
            case .verifying: return "新しい版が入ったか確かめています…"
            case .done(let version): return "\(version) になりました"
            case .unchanged: return "終わりましたが、版は変わっていません"
            case .needsTerminal: return "管理者のパスワードが必要です。ターミナルで続けてください"
            case .failed: return "失敗しました。下の記録で理由を確かめてください"
            case .skipped: return "動かしていません"
            }
        }
        var isProblem: Bool { self == .failed || self == .needsTerminal || self == .unchanged }
    }

    var id: String { row.id }
    var row: LedgerRow
    var plan: UpdatePlan
    var target: String
    var isOn: Bool
    var isOpen: Bool
    var isRollback = false
    var phase = Phase.waiting
}

struct UpdateSheet: View {
    @EnvironmentObject private var model: LedgerModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(.title3).bold()
            if model.updateStage == .confirming {
                Text("下のコマンドを、このMacで動かします。止めたいものは印を外してください。").foregroundStyle(.secondary)
            }
            List($model.jobs) { $job in
                HStack(alignment: .top, spacing: 8) {
                    Toggle("", isOn: $job.isOn).labelsHidden().disabled(model.updateStage != .confirming)
                    VStack(alignment: .leading, spacing: 3) {
                        HStack {
                            Text(job.row.name).bold()
                            Text("\(job.row.version) → \(job.target)").monospacedDigit().foregroundStyle(.secondary)
                        }
                        Text(job.plan.display).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                        if let caution = job.plan.caution { Text(caution).font(.caption).foregroundStyle(.secondary) }
                        if job.isOpen, job.phase == .waiting {
                            Label("いま開いています。保存して終了してから更新してください", systemImage: "exclamationmark.triangle")
                                .font(.caption).foregroundStyle(.orange)
                        }
                        if job.phase != .waiting {
                            HStack {
                                Text(job.phase.label).foregroundStyle(job.phase.isProblem ? .orange : .primary)
                                if job.phase == .needsTerminal || job.phase == .failed {
                                    Button("ターミナルで動かす") { model.openInTerminal(job) }
                                }
                            }.font(.callout)
                        }
                    }
                }
                .padding(.vertical, 3)
            }
            .frame(minHeight: 160)
            if !model.updateLog.isEmpty {
                ScrollViewReader { proxy in
                    ScrollView {
                        Text(model.updateLog).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading).padding(6)
                        Color.clear.frame(height: 1).id("end")
                    }
                    .frame(height: 150)
                    .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 6))
                    .onChange(of: model.updateLog) { _ in proxy.scrollTo("end") }
                }
            }
            HStack {
                if model.updateStage == .confirming, model.jobs.contains(where: \.isOpen) {
                    Button("開いているか見直す") { model.refreshOpenApps() }
                }
                if model.updateStage == .running { ProgressView().controlSize(.small) }
                Spacer()
                switch model.updateStage {
                case .confirming:
                    Button("やめる", role: .cancel) { model.closeUpdates() }.keyboardShortcut(.cancelAction)
                    Button(isRollback ? "戻す" : "\(model.jobs.filter(\.isOn).count)件を更新する") { Task { await model.runUpdates() } }
                        .buttonStyle(.borderedProminent)
                        .disabled(!model.jobs.contains(where: \.isOn) || model.busy != nil)
                case .running:
                    Button("残りをやめる") { model.stopUpdates() }.disabled(model.stopRequested)
                case .finished:
                    Button("閉じる") { model.closeUpdates() }.keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(20)
        .frame(width: 640, height: 520)
        .interactiveDismissDisabled(model.updateStage == .running)
    }

    private var isRollback: Bool { model.jobs.contains(where: \.isRollback) }

    private var title: String {
        switch model.updateStage {
        case .confirming:
            guard model.jobs.count == 1, let job = model.jobs.first else { return "まとめて更新しますか?" }
            return isRollback ? "「\(job.row.name)」を \(job.target) に戻しますか?" : "「\(job.row.name)」を更新しますか?"
        case .running: return isRollback ? "前の版に戻しています" : "更新しています"
        case .finished: return isRollback ? "前の版に戻す作業が終わりました" : "更新が終わりました"
        }
    }
}

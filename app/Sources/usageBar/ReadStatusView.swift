import AppKit
import SwiftUI
import usageBarCore

@MainActor
final class ReadStatusWindowController {
    static let shared = ReadStatusWindowController()
    private var window: NSWindow?
    func close() { window?.orderOut(nil) }

    func show(model: UsageViewModel) {
        if let window { window.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true); return }
        let window = NSWindow(contentViewController: NSHostingController(rootView: ReadStatusView(model: model)))
        window.title = UsageRuntime.isIsolated ? "usageBar Test · 读取状态" : "usageBar · 读取状态与首次使用"
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.isReleasedWhenClosed = false
        window.setContentSize(NSSize(width: 620, height: 580))
        window.minSize = NSSize(width: 520, height: 400)
        window.center()
        self.window = window
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
}

struct ReadStatusView: View {
    @ObservedObject var model: UsageViewModel
    @ObservedObject private var quotaStore = RateLimitStore.shared
    @ObservedObject private var quotaSettings = RateLimitSettings.shared
    @State private var report: String?
    @State private var copied = false
    @State private var showsOverview = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 5) {
                    Text("读取状态与首次使用")
                        .font(.title2.weight(.semibold))
                    Text("已读取的历史可以继续查看；停止只影响本次读取，不删除历史。")
                        .font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
                if model.isRefreshing { ProgressView().controlSize(.small).accessibilityLabel("正在读取") }
            }
            if UsageRuntime.isIsolated {
                Label("独立测试版 · 不改正式历史 · 默认不联网", systemImage: "checkmark.shield")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let failure = model.persistenceFailure {
                Label(ReadStatusText.failure(failure), systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange).font(.callout)
            }
            if model.orderedReadStates.isEmpty {
                Text("正在恢复本地历史并检测支持的工具…").foregroundStyle(.secondary)
            }
            if !model.isRefreshing && !model.orderedReadStates.isEmpty
                && model.orderedReadStates.allSatisfy({ $0.outcome == .notFound }) {
                Text("未发现可读取来源。下面是支持清单；安装并使用其中一个工具后，再次检测即可。")
                    .font(.callout).padding(12).background(.quaternary, in: RoundedRectangle(cornerRadius: 10))
            }
            ScrollView {
                LazyVStack(spacing: 10) {
                    ForEach(model.orderedReadStates) { state in
                        TimelineView(.periodic(from: .now, by: 1)) { timeline in
                            sourceRow(state, now: timeline.date)
                        }
                    }
                }
            }
            Divider()
            HStack {
                Button(model.isRefreshing ? "读取进行中" : "再次检测") { Task { await model.refresh() } }
                    .disabled(model.isRefreshing)
                Button("查看诊断") { report = model.diagnosticReport(); copied = false }
                Spacer()
                if UsageRuntime.isIsolated {
                    Button("查看用量界面") { showsOverview = true }
                }
                Button(model.firstResultShown ? "完成引导" : "稍后处理") {
                    model.dismissGuide()
                    ReadStatusWindowController.shared.close()
                }
                if model.isRefreshing {
                    Button("继续在后台读取") { ReadStatusWindowController.shared.close() }
                }
            }
            Text(model.firstResultShown ? "已经展示过有效结果。以后仍可从设置重新打开本页。" : "稍后处理只结束引导，不会被记成读取成功。")
                .font(.caption).foregroundStyle(.secondary)
        }
        .padding(20)
        .sheet(isPresented: Binding(get: { report != nil }, set: { if !$0 { report = nil } })) {
            diagnosticSheet
        }
        .sheet(isPresented: $showsOverview) {
            VStack {
                UsageRootView(viewModel: model)
                Button("返回读取状态") { showsOverview = false }.padding(8)
            }.padding()
        }
    }

    private func sourceRow(_ state: ProviderReadState, now: Date) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                ProviderIcon(providerId: state.id)
                Text(ProviderMetaLookup.meta(for: state.id).displayName).font(.headline)
                Spacer()
                Text(state.outcome == .failed && state.hasHistory ? "部分可用 · 本次未完整读取"
                     : state.outcome == .needsConfiguration && state.hasHistory ? "历史可用 · 需要开启新记录"
                     : ReadStatusText.outcome(state.outcome))
                    .font(.caption.weight(.medium))
                    .foregroundStyle(state.outcome == .failed ? Color.orange : Color.secondary)
            }
            Text(ReadStatusText.explanation(state)).font(.callout).foregroundStyle(.secondary)
            actualResultSummary(state)
            if state.hasQuotaResult && state.outcome != .ready {
                Text("当前账号额度已读取；上方状态说明的是用量记录或本次更新。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if state.isRunning || state.progress != nil {
                HStack(spacing: 8) {
                    Text(ReadStatusText.stage(state.progress?.stage ?? .discovering))
                    if let p = state.progress {
                        Text("已处理 \(p.completedFiles) 次文件读取 · 复用 \(p.cacheHits) 项")
                    }
                    Spacer()
                    Text("\(Int(state.elapsed(at: now))) 秒")
                }.font(.caption).foregroundStyle(.secondary)
            }
            if state.isRunning && state.elapsed(at: now) >= 30 {
                Text("这项读取较慢。可以继续在后台读取，或停止本次读取；一个大文件中断后可能需要重读。")
                    .font(.caption).foregroundStyle(.orange)
            }
            if !(state.progress?.warnings.isEmpty ?? true) {
                Text("部分记录不完整，请查看诊断；当前数字不代表完整读取。")
                    .font(.caption).foregroundStyle(.orange)
            }
            HStack {
                if state.isRunning {
                    Button(state.outcome == .stopping ? "正在停止…" : "停止本次读取") { model.stopReading(state.id) }
                        .disabled(state.outcome == .stopping)
                } else {
                    Button("重新读取 \(ProviderMetaLookup.meta(for: state.id).displayName)") {
                        Task { await model.refresh(providerID: state.id, trigger: .retry) }
                    }
                }
                if state.offersAuthorizationHelp || state.outcome == .needsConfiguration {
                    Button("查看配置与授权") {
                        if state.outcome == .needsConfiguration {
                            SettingsNavigation.shared.requestFocusRecording(provider: state.id)
                        } else {
                            SettingsNavigation.shared.requestFocusQuota(row: RateLimitSettings.logicalKey(forProvider: state.id) ?? state.id)
                        }
                        SettingsWindowController.shared.showWindow()
                    }
                }
                if state.hasHistory { Text("历史已保留").font(.caption).foregroundStyle(.secondary) }
            }.controlSize(.small)
        }
        .padding(12)
        .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 10))
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder
    private func actualResultSummary(_ state: ProviderReadState) -> some View {
        if let history = model.historicalTokenSummary(for: state.id) {
            Text("累计已读取：\(history.token.formatted()) token")
                .font(.callout.monospacedDigit())
                .confirmsFirstResult(model.presentationEvidence(for: state.id, kind: .usage), model: model)
        } else if state.id == "doubao-work", let credits = model.doubaoHistoricalCredits {
            Text("累计已读取：\(credits.formatted(.number.precision(.fractionLength(0...4)))) 积分")
                .font(.callout.monospacedDigit())
                .confirmsFirstResult(model.presentationEvidence(for: state.id, kind: .usage), model: model)
        }
        if state.id == "qoder-cli", let credits = model.qoderHistoricalCredits, credits.hasActivity {
            Text("累计本地记录：\(credits.label)")
                .font(.callout.monospacedDigit())
                .confirmsFirstResult(credits.hasValue ? model.presentationEvidence(for: state.id, kind: .usage) : nil,
                                     model: model)
            Text(credits.explanation).font(.caption).foregroundStyle(.secondary)
        }
        if quotaSettings.isEnabled(forProvider: state.id), let snapshot = quotaStore.snapshot(for: state.id) {
            let lines = QuotaReadEvidence.summaryLines(snapshot)
            if !lines.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    Text("账号额度（当前读取结果）").font(.caption).foregroundStyle(.secondary)
                    ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                        Text(line).font(.callout.monospacedDigit())
                            .confirmsFirstResult(model.presentationEvidence(for: state.id, kind: .quota), model: model)
                    }
                }
            }
        }
    }

    private var diagnosticSheet: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("诊断预览").font(.title2.weight(.semibold))
            Text("只包含工具类别、阶段、耗时和错误类别。可以先删减，再复制；打开反馈页不会自动发送。")
                .font(.callout).foregroundStyle(.secondary)
            TextEditor(text: Binding(get: { report ?? "" }, set: {
                if report != $0 { copied = false }
                report = $0
            }))
                .font(.system(.caption, design: .monospaced))
                .accessibilityLabel("可编辑的本地诊断报告")
            HStack {
                Button(copied ? "已复制诊断" : "复制诊断") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(report ?? "", forType: .string)
                    model.diagnosticWasCopied()
                    copied = true
                }
                Button("打开反馈入口") {
                    if let url = URL(string: "https://github.com/ChanningYuan/usageBar/issues/new") {
                        NSWorkspace.shared.open(url)
                    }
                }
                Spacer()
                Button("关闭预览") { report = nil }
            }
        }.padding(20).frame(width: 600, height: 480)
    }
}

enum ReadStatusText {
    static func outcome(_ value: ProviderReadOutcome) -> String {
        switch value {
        case .detecting: return "正在检测"
        case .reading: return "正在读取"
        case .ready: return "已就绪"
        case .noRecords: return "暂无记录"
        case .notFound: return "未发现来源"
        case .needsConfiguration: return "需要开启记录"
        case .needsAuthorization: return "需要登录或授权"
        case .failed: return "本次未读取成功"
        case .stopping: return "正在停止"
        case .stopped: return "本次已停止"
        }
    }
    static func stage(_ value: ScanStage) -> String {
        switch value {
        case .discovering: return "检测文件"
        case .reading: return "读取文件"
        case .parsing: return "解析记录"
        case .networking: return "联网同步"
        case .aggregating: return "汇总结果"
        case .saving: return "保存成果"
        case .finished: return "本轮结束"
        case .stopping: return "等待安全停止"
        case .stopped: return "已停止"
        }
    }
    static func failure(_ value: ScanFailure) -> String {
        switch value {
        case .permissionDenied: return "数据访问被拒绝。请检查对应工具的数据访问权限，再主动重试；不要先清空历史。"
        case .sourceMissing: return "读取时来源已不存在，已保存的历史仍可查看。"
        case .sourceChanged: return "工具正在更新记录，本次没有覆盖已确认的历史。稍后重新读取。"
        case .malformedData: return "部分记录格式损坏，读取范围可能不完整。"
        case .unsupportedFormat: return "当前数据格式无法识别，请复制诊断反馈。"
        case .databaseUnavailable: return "工具数据库暂时无法读取，可能正忙；稍后重试。"
        case .networkUnavailable: return "联网读取失败，本地历史不受影响；网络恢复后主动重试。"
        case .notLoggedIn: return "尚未登录或登录已失效。请先在对应工具登录，再主动重试。"
        case .saveFailed: return "本次成果未能保存；请检查可用磁盘空间和文件访问权限，不要删除旧历史。"
        case .cacheIncompatible: return "历史文件版本不兼容，已阻止覆盖原文件；请复制诊断反馈。"
        case .cacheUnreadable: return "历史文件无法读取，已阻止覆盖原文件；请复制诊断反馈。"
        case .cancelled: return "本次读取已停止，已完成的成果和历史仍保留。"
        case .readFailed: return "本次读取失败，历史仍保留。请重试或查看诊断。"
        case .timedOut: return "读取超过 2 分钟没有进展，已停止等待，历史仍保留。常见原因是在等系统授权框；处理完后，下次刷新会重新读取。"
        }
    }
    static func explanation(_ state: ProviderReadState) -> String {
        if let error = state.failure { return failure(error) }
        switch state.outcome {
        case .ready:
            return state.hasQuotaResult && !state.hasHistory
                ? "已读取可信的账号额度；数值为 0 也有效。用量历史暂无记录，可在工具正常使用后再读取。"
                : "已读取可用历史。今日没有使用时可切换到累计查看，不需要重新配置。"
        case .noRecords: return "已发现工具，但暂无可用记录。在该工具完成一次正常使用后再读取。"
        case .notFound: return "没有发现约定的数据来源；这不代表从未安装过该工具。"
        case .needsConfiguration:
            return state.hasHistory
                ? "已保存的历史可以查看，但用量记录尚未开启；开启只影响之后的新请求。"
                : "工具已存在，但用量记录尚未开启。先查看影响说明，再选择开启。"
        case .needsAuthorization: return "此工具的数据需要主动登录或授权；不授权不会影响其他本地统计。"
        case .stopping: return "正在结束底层读取，确认结束后才能重新开始。"
        case .stopped: return "只停止本次任务，没有删除历史，也没有关闭长期监测。"
        default: return state.hasHistory ? "已有历史可以查看，新记录仍在读取。" : "正在读取本地历史，其他已就绪工具可以继续使用。"
        }
    }
}

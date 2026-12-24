import Foundation
import SwiftUI
import usageBarCore
import usageBarProviders

@MainActor
final class UsageViewModel: ObservableObject {
    @Published var window: TimeWindow = .today
    /// 当前窗口的 5 条 StatRecord（UI 直接用）
    @Published var stats: [StatRecord] = []
    @Published var isRefreshing: Bool = false
    @Published var lastRefreshAt: Date?
    @Published var justRefreshed: Bool = false
    /// 首扫（缓存为空的第一次全量索引）进行中。驱动弹层 footer 的「首次索引历史数据…」提示（0709 R2）。
    @Published var isFirstScan: Bool = false
    /// 扫描进度（done/total 数据源）。仅刷新进行中非 nil。
    @Published var scanProgress: (done: Int, total: Int)?
    @Published private(set) var readStates: [String: ProviderReadState] = [:]
    @Published private(set) var persistenceFailure: ScanFailure?
    @Published private(set) var mergedRefreshes = 0
    /// 每个工具连续读失败的次数（断网、被叫停不算；读成功清零）。≥ `stuckThreshold` 才在那一行挂「一直读不到 去反馈」：
    /// 只失败一次多半下一轮就好了，提示了你也做不了什么（v0.3.49，spec 3.1）
    @Published private(set) var failureStreaks: [String: Int] = [:]
    /// 每个工具最近一次读取的失败原因，跨轮保留（`readStates` 每轮开头会重置），读成功清掉。豆包工作「登录已失效」靠它
    @Published private(set) var lastFailures: [String: ScanFailure] = [:] {
        didSet { updateDoubaoLoginWatch() }
    }
    /// 豆包工作登录失效期间盯着它的 cookie 库，一变就重读（v0.3.50，见 `DoubaoWorkLoginWatch`）
    private var doubaoLoginWatchTask: Task<Void, Never>?
    /// 本机装了 / 用过的工具（每轮刷新开头判一次）。决定「读取中…」行和「一个工具都没发现」空状态
    @Published private(set) var presentProviders: Set<String> = []
    static let stuckThreshold = 3
    private var providerTasks: [String: Task<ReadResult, Never>] = [:]
    private var scanContexts: [String: ScanContext] = [:]
    /// 判定「无响应」的看门狗，每个正在读的工具一个（见 `ScanContext.stallLimit`、`ProviderReadTickets.markStalled`）。
    /// 以前一个工具卡在没人点的钥匙串框上，之后所有自动刷新都被当成重复请求跳过。
    private var stallWatchdogs: [String: Task<Void, Never>] = [:]
    private var loadedHistory = false
    private var historyLoadTask: Task<LedgerPersistenceResult, Never>?
    private var readTickets = ProviderReadTickets()
    private lazy var readLifecycle = ReadLifecycleLog(providerIDs: Set(ProviderRegistry.all.map(\.id)))
    private var readRounds: [String: Int] = [:]
    private var detectionRecorded: Set<String> = []
    private var confirmedQuotaProviders: Set<String> = []
    @Published private(set) var doubaoHistoricalCredits: Double?
    @Published private(set) var qoderHistoricalCredits: CreditUsage?
    private var recordedTokenProviders: Set<String> = []
    private var prunedCheckpoints = false

    private struct ReadResult: Sendable {
        let id: String
        let recordCount: Int
        let progress: ScanProgress
        let failure: ScanFailure?
        var confirmedRemoteResult = false
        var accountRevision: QuotaReadGenerations.Token?
    }

    /// 一轮刷新等一个工具：读取结束、或判「无响应」（给 nil），先到先算（spec A4）。卡住的那一步可能很久不回来，
    /// 不能让这一轮的收尾（首次读取完成、自动隐藏没用过的工具、刷新额度……）一直挂着等它。
    private final class ReadWait: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<ReadResult?, Never>?
        private var done = false
        private var value: ReadResult?

        func wait() async -> ReadResult? {
            await withCheckedContinuation { continuation in
                let ready: (ReadResult?)? = lock.withLock {
                    if done { return .some(value) }
                    self.continuation = continuation
                    return nil
                }
                if let ready { continuation.resume(returning: ready) }
            }
        }

        func resume(_ result: ReadResult?) {
            let waiting: CheckedContinuation<ReadResult?, Never>? = lock.withLock {
                guard !done else { return nil }
                done = true
                value = result
                defer { continuation = nil }
                return continuation
            }
            waiting?.resume(returning: result)
        }
    }
    private var readWaits: [String: ReadWait] = [:]
    /// 渐进上屏的节流：每入账一个文件就把整份账本重新汇总上屏太频繁（0.3.48 起 Codex 一个文件一条，冷启动两百多个
    /// 文件 = 主线程汇总两百多次），同一工具最多每秒一次。第一份结果立刻上屏；读完时 `commitAggregation` 再汇总一次，
    /// 最后的数不会漏
    private var lastProgressivePublish: [String: Date] = [:]

    var orderedReadStates: [ProviderReadState] {
        ProviderRegistry.all.compactMap { readStates[$0.id] }
    }

    /// 这个工具还没读出过任何数、正在读：弹层里先占一行「读取中…」（只在第一次读它时出现，平时刷新不改行）
    /// 判「出过数」看账本汇总（累计有没有数），不只看 `hasHistory`：后者有的工具要等整个读完才更新，
    /// 读到一半数字已经上屏、行里还写「读取中…」（12-07 验收实测 Claude Code）
    func isReadingWithoutResult(_ id: String) -> Bool {
        guard presentProviders.contains(id), let state = readStates[id], state.isRunning, !state.hasHistory else { return false }
        return !allStats.contains { $0.provider == id && $0.time == TimeWindow.all.id && $0.token > 0 }
    }

    /// 同一个工具连续 `stuckThreshold` 次没读成功 → 弹层那一行挂「一直读不到 去反馈」
    func isStuck(_ id: String) -> Bool { (failureStreaks[id] ?? 0) >= Self.stuckThreshold }

    /// 有过用量（任意周期）。空状态据此多一行「以前的用量，切到「累计」能看到」
    var hasAnyUsage: Bool { allStats.contains { $0.time == TimeWindow.all.id && $0.token > 0 } }

    /// 本机一个支持的工具都没发现、也没有任何历史（读完之后才判）
    var noToolDetected: Bool { !isRefreshing && lastRefreshAt != nil && presentProviders.isEmpty && !hasAnyUsage }

    /// 登录失效就开始盯，恢复 / 关掉额度（失败原因被清）就停。每 3 秒只看一次文件修改时间
    private func updateDoubaoLoginWatch() {
        guard lastFailures["doubao-work"] == .notLoggedIn else {
            doubaoLoginWatchTask?.cancel()
            doubaoLoginWatchTask = nil
            return
        }
        guard doubaoLoginWatchTask == nil, UsageRuntime.allowsNetwork else { return }
        doubaoLoginWatchTask = Task { [weak self] in
            var watch = DoubaoWorkLoginWatch(baseline: DoubaoWorkLoginWatch.cookieModifiedAt())
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(3))
                guard !Task.isCancelled, self != nil else { return }
                if watch.shouldReread(modifiedAt: DoubaoWorkLoginWatch.cookieModifiedAt(), now: Date()) {
                    await RateLimitCoordinator.refreshOne("doubao-work")
                }
            }
        }
    }

    /// 一次读取结束：更新连续失败次数与最近失败原因。断网、被叫停不算失败（断网时整台电脑都看得出来，提示给不出行动）
    private func noteReadOutcome(_ id: String, failure: ScanFailure?) {
        guard let failure else {
            failureStreaks[id] = 0
            lastFailures[id] = nil
            return
        }
        guard failure != .cancelled else { return }
        lastFailures[id] = failure
        guard failure != .networkUnavailable else { return }
        failureStreaks[id, default: 0] += 1
    }

    /// Called only after the coordinator has accepted the current authorization generation
    /// and published this snapshot to the store observed by the UI. Restored snapshots do not call it.
    func quotaReadDidComplete(_ snapshot: RateLimitSnapshot, round: Int? = nil) {
        guard QuotaReadEvidence.isTrusted(snapshot),
              ProviderRegistry.all.contains(where: { $0.id == snapshot.providerId }) else { return }
        confirmedQuotaProviders.insert(snapshot.providerId)
        var state = readStates[snapshot.providerId]
            ?? ProviderReadState(id: snapshot.providerId, outcome: .ready)
        state.hasQuotaResult = true
        if [.noRecords, .notFound, .needsAuthorization].contains(state.outcome) {
            state.outcome = .ready
        }
        readStates[snapshot.providerId] = state
    }

    func quotaReadDisabled(_ providerIDs: [String]) {
        for id in providerIDs {
            readTickets.discardRetry(id)
            confirmedQuotaProviders.remove(id)
            if id == "doubao-work" { lastFailures[id] = nil; failureStreaks[id] = 0 }
            guard var state = readStates[id] else { continue }
            state.hasQuotaResult = false
            if state.outcome == .ready && !state.hasHistory {
                state.outcome = ProviderReadCompletion.outcome(providerID: id, hasTrustedRecords: false,
                    failure: nil, isPresent: ProviderPresence.isPresent(id), recordingEnabled: nil)
            }
            readStates[id] = state
        }
    }

    func stopReading(_ id: String) {
        guard readStates[id]?.isRunning == true else { return }
        readLifecycle.record(.stopRequested, round: readRounds[id], provider: id)
        readTickets.markStopping(id)
        readStates[id]?.outcome = .stopping
        scanContexts[id]?.cancel()
        providerTasks[id]?.cancel()
    }

    /// 「反馈问题」/「去反馈」打开的 GitHub 新建 issue 页：正文预填诊断，用户在网页上看得到、能删改，点 Create 才提交。
    /// `focus` = 从弹层某一行点进来的那个工具，正文里多写一句（v0.3.49，spec 6.1）
    func feedbackURL(focus: String? = nil) -> URL? {
        #if DEBUG
        let optimized = false
        #else
        let optimized = true
        #endif
        #if arch(arm64)
        let architecture = "Apple silicon"
        #else
        let architecture = "Intel"
        #endif
        let body = ScanDiagnosticReport.renderIssueBody(
            version: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "development",
            systemVersion: ProcessInfo.processInfo.operatingSystemVersionString,
            architecture: architecture, optimizedBuild: optimized, states: orderedReadStates,
            persistenceFailure: persistenceFailure, focus: focus)
        return FeedbackLink.newIssueURL(body: body)
    }

    func diagnosticReport() -> String {
        #if DEBUG
        let optimized = false
        #else
        let optimized = true
        #endif
        #if arch(arm64)
        let architecture = "Apple silicon"
        #else
        let architecture = "Intel"
        #endif
        return ScanDiagnosticReport.render(
            version: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "development",
            systemVersion: ProcessInfo.processInfo.operatingSystemVersionString,
            architecture: architecture, optimizedBuild: optimized, states: orderedReadStates,
            mergedRefreshes: mergedRefreshes, persistenceFailure: persistenceFailure)
            + "\n\n" + readLifecycle.render()
    }

    // MARK: - drill-in 详情（懒加载，独立于主刷新快路径）

    /// 非 nil = 正在看某个可展开 provider 的详情页；nil = 列表态
    @Published var detailProviderId: String? = nil
    /// 已加载的详情（nil 且 detailProviderId != nil = 加载中）
    @Published var detail: ProviderDetail? = nil
    @Published private(set) var qoderCreditDates: Set<String> = []
    /// 豆包工作有积分消耗的日期（v0.3.45）。豆包工作没有 token，主列表靠它决定这一行在当期显不显示。
    @Published private(set) var doubaoCreditDates: Set<String> = []
    /// 本机有没有豆包工作（主列表「去开启」提示、首次运行保留判据用；每次刷新重判）
    @Published private(set) var doubaoWorkInstalled = DoubaoWorkEnv.isInstalled()
    /// 这台电脑用过豆包工作的日期（v0.3.48，见 `DoubaoWorkLocalUse`）。装了豆包工作或今天有积分时才去算
    @Published private(set) var doubaoLocalUseDates: Set<String> = []

    func hasQoderCredits(in window: TimeWindow) -> Bool {
        let includes = DailyAggregator.windowPredicate(window, weekStartMonday: TabSettings.shared.weekStartMonday)
        return qoderCreditDates.contains(where: includes)
    }

    /// 这台电脑今天用过豆包工作（v0.3.48）。积分是账号级的（手机豆包 App、另一台电脑也扣），
    /// 今日这一行（含「去开启」）只在本机今天用过时出现，不然一整天没开豆包工作也冒出一行；其它周期照旧按账号看
    var doubaoUsedHereToday: Bool {
        doubaoLocalUseDates.contains(DailyAggregator.dateString(for: Date()))
    }

    func hasDoubaoCredits(in window: TimeWindow) -> Bool {
        if window == .today, !doubaoUsedHereToday { return false }
        let includes = DailyAggregator.windowPredicate(window, weekStartMonday: TabSettings.shared.weekStartMonday)
        return doubaoCreditDates.contains(where: includes)
    }

    private var doubaoLedgerObserver: NSObjectProtocol?

    init() {
        // 豆包工作的积分走额度采集那一路联网同步（打开弹层 / 设置里刚开开关都会触发），
        // 写进账本后这里重算——不等下一次 10 分钟刷新
        doubaoLedgerObserver = NotificationCenter.default.addObserver(
            forName: .doubaoWorkLedgerDidChange, object: nil, queue: .main
        ) { [weak self] notification in
            guard let event = notification.object as? DoubaoLedgerNotification else { return }
            Task { @MainActor [weak self] in await self?.doubaoLedgerDidChange(event) }
        }
    }

    private func doubaoLedgerDidChange(_ event: DoubaoLedgerNotification) async {
        guard RateLimitCoordinator.canCommitAccountRead("doubao-work", revision: event.revision) else { return }
        await recomputeFromCache()
        let status = await DoubaoWorkStore.shared.status()
        guard RateLimitCoordinator.canCommitAccountRead("doubao-work", revision: event.revision) else { return }
        if let failure = event.failure {
            readStates["doubao-work"]?.outcome = .failed
            readStates["doubao-work"]?.failure = failure
            if failure != .cancelled { lastFailures["doubao-work"] = failure }
        } else if status.error == nil, status.lastSyncAt != nil {
            if lastFailures["doubao-work"] == .notLoggedIn { lastFailures["doubao-work"] = nil }
            if readStates["doubao-work"]?.isRunning != true {
                readStates["doubao-work"]?.outcome = .ready
                readStates["doubao-work"]?.failure = nil
                readStates["doubao-work"]?.hasHistory = true
            }
        }
        if detailProviderId == "doubao-work" { await loadDetail(providerId: "doubao-work") }
    }

    /// 全量缓存：4 窗口 × 5 provider = 20 条
    private var allStats: [StatRecord] = []

    private var justRefreshedTask: Task<Void, Never>?

    var grandTotalToken: Int {
        stats.reduce(0) { $0 + $1.token }
    }

    /// 可见 provider 的合计(用户在 Settings 关闭的不计入,菜单栏 title 用这个)
    var visibleGrandTotalToken: Int {
        let visible = Set(ProviderVisibilitySettings.shared.visibleProviderIds())
        return stats
            .filter { visible.contains($0.provider) }
            .reduce(0) { $0 + $1.token }
    }

    /// 指定周期的可见合计（不看当前 window）。菜单栏 title 用它固定读「今日」。
    func visibleTotal(for window: TimeWindow) -> Int {
        let visible = Set(ProviderVisibilitySettings.shared.visibleProviderIds())
        return allStats
            .filter { $0.time == window.id && visible.contains($0.provider) }
            .reduce(0) { $0 + $1.token }
    }

    /// 当前窗口内最大 token 数（条形归一化）
    var maxToken: Int {
        stats.map { $0.token }.max() ?? 0
    }

    /// 触发一次"所有 provider 并发扫盘刷新缓存 + 按缓存全量(持久账本)聚合"。
    ///
    /// **持久账本语义**(2026-05-29 拍板):聚合数据源是 `FileMtimeCache.allEntries()`(按 path
    /// 的全量缓存),而非各 provider 当前扫到的现存文件。这样会话文件被删/轮转后,其历史条目仍
    /// 留在缓存里继续计入「累计/近 30 天」——消耗过的 token 不丢。providers 的 fetchDailyRecords
    /// 在这里只为**副作用**:把新增/变更文件解析进缓存(命中 mtime/size 则跳过)。
    ///
    /// ⚠️ 代价:`file-cache.json` 升为承载历史真相的关键文件,损坏/删除会丢失已删源文件的历史
    /// (现存文件仍可重扫恢复)。后续建议加定期备份。
    func refresh(providerID: String? = nil, forceAccountRead: Bool = false,
                 trigger: ReadTrigger = .manual) async {
        // A whole-app trigger merges while busy; an idle individual source may retry
        // without waiting for an unrelated slow source. Ownership lasts through network work.
        if providerID == nil, !readTickets.busyIDs.isEmpty { mergedRefreshes += 1; return }
        let requested = ProviderRegistry.all.filter { providerID == nil || $0.id == providerID }
        var runs: [(any UsageProvider, ProviderReadTickets.Ticket)] = []
        for provider in requested {
            guard let ticket = readTickets.begin(provider.id) else {
                if providerID != nil {
                    readTickets.retryAfterStop(provider.id, forceAccountRead: forceAccountRead, trigger: trigger)
                }
                mergedRefreshes += 1
                continue
            }
            runs.append((provider, ticket))
            readStates[provider.id] = ProviderReadState(id: provider.id, outcome: .detecting)
            readStates[provider.id]?.hasQuotaResult = confirmedQuotaProviders.contains(provider.id)
        }
        guard !runs.isEmpty else { return }
        for (provider, _) in runs {
            if ProviderPresence.isPresent(provider.id) { presentProviders.insert(provider.id) }
            else { presentProviders.remove(provider.id) }
        }
        let round = readLifecycle.begin(trigger: trigger)
        defer {
            // 底栏表示整轮刷新。打开面板时单独读取豆包工作，不能重置其他工具的时间。
            // 若整轮结束时仍有单项在读，下方会提前返回，仍需记录本轮完成。
            if providerID == nil {
                lastRefreshAt = Date()
                triggerJustRefreshedFlash()
            }
            readLifecycle.record(.finished, round: round)
            for (provider, _) in runs where readRounds[provider.id] == round {
                readRounds.removeValue(forKey: provider.id)
                detectionRecorded.remove(provider.id)
            }
        }
        for (provider, _) in runs {
            readRounds[provider.id] = round
            detectionRecorded.remove(provider.id)
            if trigger == .retry {
                readLifecycle.record(.retryRequested, round: round, provider: provider.id)
            }
        }
        isRefreshing = true
        // 调试日志只在 DEBUG 构建保留;release .app(swift build -c release)编译掉,避免污染系统日志
        let log: (String) -> Void = { msg in
            #if DEBUG
            fputs("[\(Date())] [refresh] \(msg)\n", stderr)
            #endif
        }
        log("called")
        let providerIds = ProviderRegistry.all.map { $0.id }

        if !loadedHistory {
            if historyLoadTask == nil {
                historyLoadTask = Task { await FileMtimeCache.shared.loadFromDisk() }
            }
            let result = await historyLoadTask!.value
            persistenceFailure = result.failure
            loadedHistory = true
            await commitAggregation(providerIds: providerIds, log: log)
        }

        // 首扫判定：缓存为空 = 首次全量索引（0709 R2）。驱动「首次索引历史数据…」提示与渐进期 0 值行过滤。
        isFirstScan = await FileMtimeCache.shared.count() == 0
        updateReadActivity()

        // 1) 并发扫盘:解析新增/变更文件 → 存入 FileMtimeCache(副作用)。
        //    渐进提交（0709 R1）：每个 provider 完成即聚合上屏，不等最慢的那个——
        //    否则 12 个源 1 秒扫完、最大的源扫 15 秒,用户就看 15 秒的 0。
        let history = await FileMtimeCache.shared.allEntries()
        for (provider, _) in runs {
            let stopping = readStates[provider.id]?.outcome == .stopping
            let hasHistory = ProviderReadCompletion.hasLocalHistory(providerID: provider.id, entries: history)
            readStates[provider.id] = ProviderReadState(id: provider.id, outcome: stopping ? .stopping : .reading, hasHistory: hasHistory)
            readStates[provider.id]?.hasQuotaResult = confirmedQuotaProviders.contains(provider.id)
        }
        await withTaskGroup(of: (ReadResult?, ProviderReadTickets.Ticket, String).self) { group in
            for (p, ticket) in runs {
                let shouldRefreshDoubao = p.id == "doubao-work" && UsageRuntime.allowsNetwork
                    && RateLimitSettings.shared.isEnabled("doubao-work")
                    && (forceAccountRead || RateLimitCoordinator.allowsKeychainAccess)
                let accountRevision = RateLimitCoordinator.accountRevision(for: p.id)
                let context = ScanContext(providerID: p.id) { [weak self] progress in
                    Task { @MainActor [weak self] in
                        guard let self, self.readTickets.isCurrent(p.id, ticket: ticket), self.readStates[p.id]?.isRunning == true else { return }
                        let committedBefore = self.readStates[p.id]?.progress?.committedUnits ?? 0
                        if progress.stage != .discovering, self.detectionRecorded.insert(p.id).inserted {
                            self.readLifecycle.record(.detected, round: round, provider: p.id)
                        }
                        self.readStates[p.id]?.progress = progress
                        if progress.committedUnits > committedBefore,
                           Date().timeIntervalSince(self.lastProgressivePublish[p.id] ?? .distantPast) >= 1 {
                            self.lastProgressivePublish[p.id] = Date()
                            await self.publishLocalResult(id: p.id, ticket: ticket)
                        }
                    }
                }
                scanContexts[p.id] = context
                if readStates[p.id]?.outcome == .stopping { context.cancel() }
                let task = Task.detached(priority: .utility) { [weak self] in
                    await ScanContext.$current.withValue(context) {
                        do {
                            try ScanContext.checkCancellation()
                            var records = try await p.fetchDailyRecords()
                            try ScanContext.checkCancellation()
                            var confirmedRemoteResult = false
                            if p.id == "doubao-work" {
                                let savedStatus = await DoubaoWorkStore.shared.status()
                                confirmedRemoteResult = savedStatus.error == nil && savedStatus.lastSyncAt != nil
                            }
                            if shouldRefreshDoubao {
                                await self?.publishLocalResult(id: p.id, ticket: ticket, accountRevision: accountRevision)
                                context.setStage(.networking)
                                let status = try await RateLimitCoordinator.refreshDoubaoForRead(force: forceAccountRead,
                                    revision: accountRevision, round: round)
                                try ScanContext.checkCancellation()
                                if let error = status.error {
                                    switch error {
                                    case .notInstalled: throw ScanFailure.sourceMissing
                                    case .authDenied: throw ScanFailure.permissionDenied
                                    case .loggedOut: throw ScanFailure.notLoggedIn
                                    case .network: throw ScanFailure.networkUnavailable
                                    }
                                }
                                guard status.lastSyncAt != nil else { throw ScanFailure.unsupportedFormat }
                                records = try await p.fetchDailyRecords()
                                confirmedRemoteResult = true
                            }
                            try ScanContext.checkCancellation()
                            context.setStage(.finished)
                            return ReadResult(id: p.id, recordCount: records.count, progress: context.snapshot(), failure: nil,
                                              confirmedRemoteResult: confirmedRemoteResult,
                                              accountRevision: shouldRefreshDoubao ? accountRevision : nil)
                        } catch {
                            let failure = ScanFailure.classify(error)
                            context.recordFailure(failure)
                            context.setStage(failure == .cancelled ? .stopped : .finished)
                            return ReadResult(id: p.id, recordCount: 0, progress: context.snapshot(), failure: failure)
                        }
                    }
                }
                providerTasks[p.id] = task
                let wait = ReadWait()
                readWaits[p.id] = wait
                Task { [weak self] in
                    let result = await task.value
                    wait.resume(result)
                    // 判过「无响应」的读取：这一轮的收尾已经不等它了，它真正结束时在这里交还读取权
                    self?.releaseStalledRead(p.id, ticket: ticket)
                }
                stallWatchdogs[p.id] = Task { [weak self] in
                    while !Task.isCancelled {
                        try? await Task.sleep(for: .seconds(5))
                        guard !Task.isCancelled, let self else { return }
                        guard self.readTickets.isCurrent(p.id, ticket: ticket),
                              self.readStates[p.id]?.isRunning == true else { return }
                        if context.secondsSinceProgress >= ScanContext.stallLimit {
                            self.markStalled(p.id, round: round)
                            return
                        }
                    }
                }
                group.addTask { (await wait.wait(), ticket, p.id) }
            }
            for await (outcome, ticket, id) in group {
                guard readTickets.isCurrent(id, ticket: ticket) else { continue }
                stallWatchdogs.removeValue(forKey: id)?.cancel()
                readWaits[id] = nil
                await commitAggregation(providerIds: providerIds, log: log)
                // 判「无响应」：这一轮不再等它，读取权仍由它占着（见 `releaseStalledRead`）
                guard let result = outcome else { updateReadActivity(); continue }
                // 判过「无响应」后才结束的读取：结果作废（已被叫停、也写不进账本），界面保持「无响应」
                if !readTickets.isStalled(result.id) {
                    await completeRead(result, round: round)
                }
                // 周期性缓存落盘（0709 §9）：只有正常退出才存的话，首扫 20 分钟中途强退 = 全部白扫。
                // 节流 + 后台 fire-and-forget，不拖慢渐进上屏。
                let saved = await FileMtimeCache.shared.saveToDiskThrottled()
                if let failure = saved.failure { persistenceFailure = failure }
                providerTasks[result.id] = nil
                scanContexts[result.id] = nil
                readTickets.finish(result.id, ticket: ticket)
                if let retry = readTickets.takeRetryAfterFinish(result.id) {
                    let revision = RateLimitCoordinator.accountRevision(for: result.id)
                    Task {
                        if retry.trigger == .account,
                           !RateLimitCoordinator.canCommitAccountRead(result.id, revision: revision) { return }
                        await self.refresh(providerID: result.id, forceAccountRead: retry.forceAccountRead,
                                           trigger: retry.trigger)
                    }
                }
                updateReadActivity()
            }
        }

        guard readTickets.busyIDs.isEmpty else { return }
        scanProgress = nil
        isFirstScan = false

        // 2) 收尾聚合(保证终态完整)。
        await commitAggregation(providerIds: providerIds, log: log)
        let saved = await FileMtimeCache.shared.saveToDisk()
        let loaded = await FileMtimeCache.shared.loadResult
        persistenceFailure = saved.failure ?? loaded.failure
        // 首次运行智能默认：只保留「用过」的 provider（有用量 ∪ 有本地数据），其余自动隐藏（仅一次）。
        // Qoder CLI / 千问办公特例：没开各自 EXPOSE_TOKEN_USAGE gate 时日志零 token，仍按会话文件算
        // 「用过」，否则会被自动隐藏 → 连「去开启」横幅都看不到（见 docs/0625-Qoder全家桶token计量/qoder-family-token-gate.md）。
        // （IDE 不受 gate，用过必有 token>0，本就进 keep，无需特判。）
        var keep = Set(allStats.filter { $0.token > 0 }.map { $0.provider })
        if QoderUsageEnvGate.isQoderCliPresent() || !qoderCreditDates.isEmpty { keep.insert("qoder-cli") }
        if QoderUsageEnvGate.isQwenWorkPresent() { keep.insert("qwen-work") }
        // 豆包工作只有积分、token 恒 0：装了就保留（开关关着时靠这一行挂「去开启」）
        doubaoWorkInstalled = DoubaoWorkEnv.isInstalled()
        if doubaoWorkInstalled || !doubaoCreditDates.isEmpty { keep.insert("doubao-work") }
        for state in orderedReadStates where state.needsAttention || ProviderPresence.isPresent(state.id) {
            keep.insert(state.id)
        }
        ProviderVisibilitySettings.shared.autoConfigureFirstRunIfNeeded(providerIdsToKeep: keep)
        // 每次刷新顺带扫一遍 Qoder 的 env 开关状态，驱动弹层/设置页横幅。
        QoderUsageStatus.shared.refresh()
        // 源文件已被删掉的解析结果：每次启动清一次（v0.3.49，见 `ScanCheckpointStore.prune`）
        if !prunedCheckpoints {
            prunedCheckpoints = true
            Task.detached(priority: .utility) {
                ScanCheckpointStore(directory: ScanCheckpointStore.sharedDirectory).prune()
            }
        }
        // 远程价目表每日条件拉取（内部 24h 节流 + ETag 304，非到期零开销；详见 RemotePricing）
        if UsageRuntime.allowsNetwork {
            Task.detached(priority: .utility) { await RemotePricing.shared.refreshIfNeeded() }
        }
        log("local done, total \(allStats.count) records")

        // 额度采集：跟随本次刷新（自动 10 分钟 / ⌘R 都会走到这），与 token 聚合并发、互不阻塞。
        if providerID == nil {
            Task { await RateLimitCoordinator.refreshEnabled(includingDoubao: false) }
        }
    }

    private func updateReadActivity() {
        let busy = readTickets.busyIDs
        isRefreshing = !busy.isEmpty
        scanProgress = isRefreshing ? (readStates.count - busy.count, readStates.count) : nil
    }

    /// 读取超过 `ScanContext.stallLimit` 没有进展：叫停它、界面给「无响应」，不再让它挡别的刷新（spec A4）。
    /// 读取权仍由它占着，直到卡住的那一步真正结束（见 `ProviderReadTickets.markStalled`）。
    private func markStalled(_ id: String, round: Int) {
        guard readStates[id]?.isRunning == true else { return }
        readTickets.markStalled(id)
        readWaits.removeValue(forKey: id)?.resume(nil)
        stallWatchdogs.removeValue(forKey: id)
        scanContexts[id]?.cancel()
        providerTasks[id]?.cancel()
        readStates[id]?.failure = .timedOut
        readStates[id]?.outcome = .failed
        readStates[id]?.finishedAt = Date()
        noteReadOutcome(id, failure: .timedOut)
        if let progress = scanContexts[id]?.snapshot() { readStates[id]?.progress = progress }
        readLifecycle.record(.providerFinished, round: round, provider: id,
                             outcome: .failed, failure: .timedOut)
        updateReadActivity()
    }

    /// 判过「无响应」的读取真正结束了（比如授权框终于被点了）：交还读取权；卡住期间有人要求重读，现在读
    private func releaseStalledRead(_ id: String, ticket: ProviderReadTickets.Ticket) {
        guard readTickets.isCurrent(id, ticket: ticket), readTickets.isStalled(id) else { return }
        providerTasks[id] = nil
        scanContexts[id] = nil
        readTickets.finish(id, ticket: ticket)
        updateReadActivity()
        if let retry = readTickets.takeRetryAfterFinish(id) {
            Task { await self.refresh(providerID: id, forceAccountRead: retry.forceAccountRead, trigger: retry.trigger) }
        }
    }

    private func publishLocalResult(id: String, ticket: ProviderReadTickets.Ticket,
                                    accountRevision: QuotaReadGenerations.Token? = nil) async {
        guard readTickets.isCurrent(id, ticket: ticket) else { return }
        await recomputeFromCache()
        let entries = await FileMtimeCache.shared.allEntries()
        guard readTickets.isCurrent(id, ticket: ticket) else { return }
        if let accountRevision, !RateLimitCoordinator.canCommitAccountRead(id, revision: accountRevision) { return }
        readStates[id]?.hasHistory = ProviderReadCompletion.hasLocalHistory(providerID: id, entries: entries)
    }

    func historicalTokenSummary(for provider: String) -> StatRecord? {
        guard provider != "doubao-work", recordedTokenProviders.contains(provider),
              readStates[provider]?.hasHistory == true else { return nil }
        return allStats.first { $0.provider == provider && $0.time == TimeWindow.all.id }
    }

    private func completeRead(_ result: ReadResult, round: Int) async {
        guard var state = readStates[result.id] else { return }
        state.progress = result.progress
        state.finishedAt = Date()
        let entries = await FileMtimeCache.shared.allEntries()
        if result.id == "qoder-cli" {
            let qoderEntries = entries.filter {
                $0.qoderCredits != nil || $0.details.contains { $0.provider == "qoder-cli" }
            }
            qoderHistoricalCredits = QoderCreditsAggregator.aggregate(entries: qoderEntries, window: .all).credits
        }
        let accountInvalidated = result.accountRevision.map {
            !RateLimitCoordinator.canCommitAccountRead(result.id, revision: $0)
        } ?? false
        let failure = accountInvalidated ? ScanFailure.cancelled : result.failure
        state.failure = failure
        let trusted = (!accountInvalidated && result.confirmedRemoteResult) || result.recordCount > 0
            || ProviderReadCompletion.hasLocalHistory(providerID: result.id, entries: entries)
        state.hasHistory = trusted || state.hasHistory
        state.hasQuotaResult = confirmedQuotaProviders.contains(result.id)
        let present = ProviderPresence.isPresent(result.id)
        let recordingEnabled: Bool? = present && failure == nil
            ? ProviderReadCompletion.recordingEnabled(for: result.id,
                qoder: { QoderUsageEnvGate.isQoderEnabled() },
                qwenWork: { QoderUsageEnvGate.isQwenWorkEnabled() })
            : nil
        state.outcome = ProviderReadCompletion.outcome(providerID: result.id,
            hasTrustedRecords: trusted || state.hasQuotaResult,
            failure: failure, isPresent: present,
            recordingEnabled: recordingEnabled)
        readStates[result.id] = state
        if detectionRecorded.insert(result.id).inserted {
            readLifecycle.record(.detected, round: round, provider: result.id, failure: result.failure)
        }
        readLifecycle.record(.providerFinished, round: round, provider: result.id,
                             outcome: state.outcome, failure: state.failure)
        noteReadOutcome(result.id, failure: failure)
    }

    /// 从 FileMtimeCache 全量聚合并 commit 到 UI(持久账本语义)。
    private func commitAggregation(providerIds: [String], log: (String) -> Void) async {
        let entries = await FileMtimeCache.shared.allEntries()
        let allDaily = entries.flatMap(\.records)
        recordedTokenProviders = Set(allDaily.map(\.provider))
        qoderCreditDates = Set(entries.compactMap(\.qoderCredits).flatMap(\.observations)
            .map { DailyAggregator.dateString(for: $0.timestamp) })
        let doubaoDetails = entries
            .filter { $0.filePath.hasPrefix(DoubaoWorkProvider.ledgerPrefix) }
            .flatMap(\.details)
        let doubaoAmounts = doubaoDetails.compactMap(\.nativeCost)
        doubaoHistoricalCredits = doubaoAmounts.isEmpty ? nil : doubaoAmounts.reduce(0, +)
        doubaoCreditDates = Set(doubaoDetails
            .filter { ($0.nativeCost ?? 0) > 0 }
            .map(\.date))
        if doubaoWorkInstalled || doubaoCreditDates.contains(DailyAggregator.dateString(for: Date())) {
            doubaoLocalUseDates = await DoubaoWorkLocalUseStore.shared.activeDates(
                openForegroundSince: DoubaoWorkForegroundTracker.shared.openSince)
        }
        let computed = DailyAggregator.aggregate(
            allDailyRecords: allDaily,
            details: entries.flatMap(\.details),
            providerIds: providerIds,
            weekStartMonday: TabSettings.shared.weekStartMonday,
            customRange: TabSettings.shared.customRange
        )
        self.allStats = computed
        // 首扫渐进期只显示已扫出数值的行（0709 §4）：首装 autoConfigure 要等全部扫完才跑，
        // 不过滤的话 12 行 0 值先闪现、随后被自动隐藏收走，视觉上一片跳动。
        if isFirstScan {
            self.stats = computed.filter { $0.time == window.id && $0.token > 0 }
        } else {
            self.stats = computed.filter { $0.time == window.id }
        }
    }

    /// 仅从内存缓存重新聚合（不扫盘）。用于 tab 配置变化（周起始/自定义区间）后即时刷新，秒回。
    func recomputeFromCache() async {
        await commitAggregation(providerIds: ProviderRegistry.all.map { $0.id }, log: { _ in })
    }

    /// 切窗口：纯走缓存，0ms
    func changeWindow(_ newWindow: TimeWindow) {
        guard newWindow != window else { return }
        window = newWindow
        self.stats = allStats.filter { $0.time == newWindow.id }
    }

    // MARK: - drill-in 详情

    /// 进入某 provider 详情页：切路由 + 异步懒加载明细（当前窗口）。
    func openDetail(_ providerId: String) {
        detailProviderId = providerId
        detail = nil
        Task { await loadDetail(providerId: providerId) }
    }

    /// 今日「仅有一个可展开 provider 有用量」时返回它的 id（打开弹层直接进今日详情用）；否则 nil。
    /// 判定：全量缓存里今日记录 ∩ 可见 ∩ token>0，恰好一个，且属于可展开集合。
    func soleTodayDetailProvider() -> String? {
        let visible = Set(ProviderVisibilitySettings.shared.visibleProviderIds())
        var providers = Set(
            allStats
                .filter { $0.time == TimeWindow.today.id && visible.contains($0.provider) && $0.token > 0 }
                .map { $0.provider }
        )
        if visible.contains("qoder-cli") && hasQoderCredits(in: .today) { providers.insert("qoder-cli") }
        if visible.contains("doubao-work") && hasDoubaoCredits(in: .today) { providers.insert("doubao-work") }
        // 门禁走声明表（v0.3.22）。此前这里还硬编码着 `["claude-code", "codex"]` ——
        // 比 UsageView 那处白名单还旧（OpenCode 早就能 drill-in 了却没加进来），
        // 正是「同一个门禁散在多处、加 provider 必漏」的活证据。
        guard providers.count == 1, let only = providers.first,
              ProviderDetailRegistry.isDrillable(only) else { return nil }
        return only
    }

    /// 返回列表态。
    func closeDetail() {
        detailProviderId = nil
        detail = nil
    }

    /// 详情页内切周期：切窗口（`window` 是同一个 @Published，返回列表时列表 tab 随之跟随）
    /// + 按新周期重载明细（`detail=nil` 先显示「统计中…」）。
    func changeWindowInDetail(_ newWindow: TimeWindow) {
        guard let pid = detailProviderId, newWindow != window else { return }
        changeWindow(newWindow)   // 更新 window + 列表 stats
        detail = nil
        Task { await loadDetail(providerId: pid) }
    }

    private func loadDetail(providerId: String) async {
        let win = window
        let weekStartMonday = TabSettings.shared.weekStartMonday
        // 扫描器由 provider 声明表给（`ProviderDetailSpec.swift`），不再手写 if/else 分派链。
        // ⚠️ `.claudeTranscript` 必须把根目录传下去 —— 重构前 ClaudeDetailScanner 的路径是写死的
        //    `~/.claude/projects`、完全无视 providerId，Cowork 一旦放开 drill-in 就会显示 Claude Code
        //    的数据（白名单恰好挡住、bug 尚未暴露）。
        guard let spec = ProviderDetailRegistry.spec(for: providerId) else { return }

        // ── v0.3.33：**所有 provider 一律先读持久明细账本** ────────────────────
        // 主扫盘已把「会话 / 模型 / 5 列拆分」落进账本，详情页不再实时重扫源日志。
        // 源被工具清理、被权限挡住（issue #8 的 Operation not permitted）、SQLite 被锁，
        // 都不影响展开——这正是本版要根治的「列表有量 / 详情空」。
        //
        // Never start source scanning from a detail view. Account refresh belongs to the
        // deduplicated coordinator; this view consumes only confirmed local snapshots.

        var d: ProviderDetail
        if providerId == "qoder-cli" {
            // 积分与 token 共用同一份持久账本快照；零 token 的积分请求也可以展示。
            d = QoderCreditsAggregator.aggregate(entries: await FileMtimeCache.shared.allEntries(),
                                                window: win, weekStartMonday: weekStartMonday)
        } else if await FileMtimeCache.shared.hasDetails(forProvider: providerId) {
            d = LedgerDetailAggregator.aggregate(
                providerId: providerId,
                details: await FileMtimeCache.shared.details(forProvider: providerId),
                window: win, weekStartMonday: weekStartMonday,
                costUnavailable: spec.costUnit == .unavailable)
        } else {
            // No second scan from a detail view: it could race cancellation and show a
            // different truth from the main list. The source status explains missing history.
            d = .empty(providerId: providerId, windowId: win.id)
        }
        if providerId == "qwen-work" {
            do {
                d = try await QwenWorkDetailScanner.shared.decorateWithCachedCredits(
                    d, ledgerDetails: await FileMtimeCache.shared.details(forProvider: providerId),
                    window: win, weekStartMonday: weekStartMonday)
            } catch {
                let failure = ScanFailure.classify(error)
                readStates[providerId]?.failure = failure
                if readStates[providerId]?.isRunning != true { readStates[providerId]?.outcome = .failed }
                d = ProviderDetail(providerId: d.providerId, windowId: d.windowId,
                    tokens: d.tokens, cost: d.cost, costAvailable: false,
                    sources: d.sources, models: d.models, sessions: d.sessions, credits: d.credits)
            }
        }
        // 豆包工作：会话副标题（日期 · 模型）+ 积分同步状态（Hero「截至 HH:mm」/「积分未开启」据此）
        if providerId == "doubao-work" {
            let status = await DoubaoWorkStore.shared.status()
            let enabled = RateLimitSettings.shared.isEnabled("doubao-work")
            d = DoubaoWorkDetail.decorated(
                d, details: await FileMtimeCache.shared.details(forProvider: providerId),
                window: win, weekStartMonday: weekStartMonday,
                costAvailable: enabled && status.error == nil && status.lastSyncAt != nil,
                costSyncedAt: status.lastSyncAt)
        }
        // 仅当用户仍停在同一 provider 详情页才 commit（防止快速来回切）
        guard detailProviderId == providerId, win == window else { return }
        detail = d
    }

    private func triggerJustRefreshedFlash() {
        justRefreshedTask?.cancel()
        justRefreshed = true
        justRefreshedTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            await MainActor.run {
                guard !Task.isCancelled else { return }
                self?.justRefreshed = false
            }
        }
    }
}

import Foundation

/// 把 5 个 provider 的所有 FileDailyRecord 平铺聚合 → 20 条 StatRecord 的 helper
public enum DailyAggregator {

    /// 本机当前时区的 yyyy-MM-dd 格式化器。
    /// 用 `TimeZone.current` 而非硬编码 Asia/Shanghai —— 「今日」按用户本地午夜切,
    /// 跨时区同事(非 +08)也能正确归日。数据里的时间戳已是绝对时刻(带 tz 或 unix ms),
    /// 转本地日界即可。
    private static let dayFmt: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        f.timeZone = .current
        return f
    }()

    /// 把 ts 转成本地时区的 "yyyy-MM-dd"
    public static func dateString(for date: Date) -> String {
        dayFmt.string(from: date)
    }

    /// 当前本地日期字符串
    public static var todayString: String {
        dayFmt.string(from: Date())
    }

    /// 计算 N 天前的日期字符串（含今天就是 0）
    public static func dayStringDaysAgo(_ days: Int, from now: Date = Date()) -> String {
        dayFmt.string(from: now.addingTimeInterval(TimeInterval(-days) * 86400))
    }

    /// 把所有 daily records 按 (provider, time) 聚合成 20 条 StatRecord
    ///
    /// - Parameters:
    ///   - allDailyRecords: 5 个 provider 平铺的所有 [FileDailyRecord]
    ///   - providerIds: 要包含的 provider id 列表（即使没数据也产出 0 token 记录，保证 UI 5 行不漏）
    ///   - details: 明细账本，只用来取每天的输出 token（命中率的分母要去掉输出）；token 总数仍以日记录为准
    ///   - now: 计算窗口的当前时间（测试可注入）
    public static func aggregate(
        allDailyRecords: [FileDailyRecord],
        details: [FileDetailRecord] = [],
        providerIds: [String],
        weekStartMonday: Bool = true,
        customRange: ClosedRange<Date>? = nil,
        now: Date = Date()
    ) -> [StatRecord] {
        let today = dayFmt.string(from: now)
        let yesterday = dayStringDaysAgo(1, from: now)
        let day7 = dayStringDaysAgo(6, from: now)   // 含今天 = 最近 7 天（6 天前到今天）
        let day30 = dayStringDaysAgo(29, from: now) // 含今天 = 最近 30 天
        let weekStart = weekStartDayString(weekStartMonday: weekStartMonday, from: now)
        let monthStart = monthStartDayString(from: now)
        // 自定义区间的日界串（含端点），未定义则 nil
        let customLoStr = customRange.map { dayFmt.string(from: $0.lowerBound) }
        let customHiStr = customRange.map { dayFmt.string(from: $0.upperBound) }

        // 按 (provider, date) 求和（token 与其中的缓存命中分量并行累加）
        var sumByProviderDate: [String: [String: Int]] = [:]
        var cachedByProviderDate: [String: [String: Int]] = [:]
        for r in allDailyRecords {
            sumByProviderDate[r.provider, default: [:]][r.date, default: 0] += r.token
            cachedByProviderDate[r.provider, default: [:]][r.date, default: 0] += r.cachedToken
        }

        var outputByProviderDate: [String: [String: Int]] = [:]
        for d in details { outputByProviderDate[d.provider, default: [:]][d.date, default: 0] += d.output }

        var out: [StatRecord] = []
        for pid in providerIds {
            let dailyMap = sumByProviderDate[pid] ?? [:]
            let cachedMap = cachedByProviderDate[pid] ?? [:]
            let outputMap = outputByProviderDate[pid] ?? [:]
            var todayTotal = 0, yestTotal = 0, weekTotal = 0, last7Total = 0, monthTotal = 0, last30Total = 0, allTotal = 0, customTotal = 0
            var todayCached = 0, yestCached = 0, weekCached = 0, last7Cached = 0, monthCached = 0, last30Cached = 0, allCached = 0, customCached = 0
            var todayOut = 0, yestOut = 0, weekOut = 0, last7Out = 0, monthOut = 0, last30Out = 0, allOut = 0, customOut = 0
            for (date, token) in dailyMap {
                let c = cachedMap[date] ?? 0
                let o = max(0, min(outputMap[date] ?? 0, token - c))   // 输出 ≤ 非缓存部分
                allTotal += token; allCached += c; allOut += o
                if date == today { todayTotal += token; todayCached += c; todayOut += o }
                if date == yesterday { yestTotal += token; yestCached += c; yestOut += o }
                if date >= weekStart { weekTotal += token; weekCached += c; weekOut += o }
                if date >= day7 { last7Total += token; last7Cached += c; last7Out += o }
                if date >= monthStart { monthTotal += token; monthCached += c; monthOut += o }
                if date >= day30 { last30Total += token; last30Cached += c; last30Out += o }
                if let lo = customLoStr, let hi = customHiStr, date >= lo, date <= hi {
                    customTotal += token; customCached += c; customOut += o
                }
            }
            out.append(StatRecord(provider: pid, time: "today", token: todayTotal, cachedToken: todayCached, outputToken: todayOut))
            out.append(StatRecord(provider: pid, time: "yesterday", token: yestTotal, cachedToken: yestCached, outputToken: yestOut))
            out.append(StatRecord(provider: pid, time: "thisWeek", token: weekTotal, cachedToken: weekCached, outputToken: weekOut))
            out.append(StatRecord(provider: pid, time: "last7Days", token: last7Total, cachedToken: last7Cached, outputToken: last7Out))
            out.append(StatRecord(provider: pid, time: "thisMonth", token: monthTotal, cachedToken: monthCached, outputToken: monthOut))
            out.append(StatRecord(provider: pid, time: "last30Days", token: last30Total, cachedToken: last30Cached, outputToken: last30Out))
            out.append(StatRecord(provider: pid, time: "all", token: allTotal, cachedToken: allCached, outputToken: allOut))
            if customRange != nil {
                out.append(StatRecord(provider: pid, time: "custom", token: customTotal, cachedToken: customCached, outputToken: customOut))
            }
        }
        return out
    }

    /// 本周起始日的日界串。`weekStartMonday` = true → 周一归零（firstWeekday=2），false → 周日（=1）。
    static func weekStartDayString(weekStartMonday: Bool, from now: Date = Date()) -> String {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = .current
        cal.firstWeekday = weekStartMonday ? 2 : 1
        let comps = cal.dateComponents([.yearForWeekOfYear, .weekOfYear], from: now)
        let start = cal.date(from: comps) ?? now
        return dayFmt.string(from: start)
    }

    /// 本月 1 号的日界串。
    static func monthStartDayString(from now: Date = Date()) -> String {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = .current
        let comps = cal.dateComponents([.year, .month], from: now)
        let start = cal.date(from: comps) ?? now
        return dayFmt.string(from: start)
    }

    /// 返回「某日界串是否落在窗口内」的判定闭包。
    /// 与 `aggregate` 完全一致的日界比较口径，供懒加载明细扫描器（`ClaudeDetailScanner`）
    /// 复用，保证详情合计与主行完全对得上。
    public static func windowPredicate(
        _ window: TimeWindow,
        weekStartMonday: Bool = true,
        now: Date = Date()
    ) -> (String) -> Bool {
        switch window {
        case .today:
            let today = dayFmt.string(from: now)
            return { $0 == today }
        case .yesterday:
            let y = dayStringDaysAgo(1, from: now)
            return { $0 == y }
        case .thisWeek:
            let s = weekStartDayString(weekStartMonday: weekStartMonday, from: now)
            return { $0 >= s }
        case .last7Days:
            let s = dayStringDaysAgo(6, from: now)
            return { $0 >= s }
        case .thisMonth:
            let s = monthStartDayString(from: now)
            return { $0 >= s }
        case .last30Days:
            let s = dayStringDaysAgo(29, from: now)
            return { $0 >= s }
        case .all:
            return { _ in true }
        case .custom(let r):
            let lo = dayFmt.string(from: r.lowerBound)
            let hi = dayFmt.string(from: r.upperBound)
            return { $0 >= lo && $0 <= hi }
        }
    }
}

// MARK: - 文件 mtime/size 读取 helper

public enum FileMetadata {
    /// 取文件的 (mtime, size)。文件不存在返回 nil
    public static func read(at path: String) -> (mtime: Date, size: Int)? {
        guard let attr = try? FileManager.default.attributesOfItem(atPath: path) else { return nil }
        guard let mtime = attr[.modificationDate] as? Date else { return nil }
        guard let size = attr[.size] as? Int else { return nil }
        return (mtime, size)
    }
}

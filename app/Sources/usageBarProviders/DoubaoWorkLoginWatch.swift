import Foundation

/// 豆包工作登录失效期间盯着它的 cookie 库：文件一变就重读一次，用户登录完不用再点（v0.3.50）。
///
/// 豆包工作登录后，新 cookie 先在它内存里，约每 32 秒才写一次文件（2026-12-08 实测 11 次更新，晚 1–24 秒进文件）。
/// usageBar 只能读文件：用户登录完立刻回来点刷新，读到的还是过期那份（12-07 实踩）。等文件变了再读才稳。
/// 只比修改时间，不读内容。
public struct DoubaoWorkLoginWatch: Sendable {
    /// 两次重读至少隔这么久：豆包工作开着但没登录时文件也会变，别每次都去问服务器
    public static let minimumInterval: TimeInterval = 10

    private var baseline: Date?
    private var lastTrigger: Date?

    /// `baseline` = 开始盯的那一刻文件的修改时间（那一版已经读过、确认是失效的）
    public init(baseline: Date?) {
        self.baseline = baseline
    }

    /// 新看到的修改时间 → 要不要重读。变了但离上次重读太近：先不记成基线，下一次再看，变化不会被漏掉。
    public mutating func shouldReread(modifiedAt: Date?, now: Date) -> Bool {
        guard let modifiedAt, modifiedAt != baseline else { return false }
        if let lastTrigger, now.timeIntervalSince(lastTrigger) < Self.minimumInterval { return false }
        baseline = modifiedAt
        lastTrigger = now
        return true
    }

    /// 豆包工作 cookie 库的修改时间；文件不在返回 nil
    public static func cookieModifiedAt(dataDirectory: URL = DoubaoWorkEnv.dataDirectory) -> Date? {
        let path = dataDirectory.appendingPathComponent("Default/Cookies").path
        return (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date
    }
}

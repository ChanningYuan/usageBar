import SwiftUI

/// 主列表和详情共用整轮用量的刷新时间。只有这行文字随时钟变化，不触发读取。
struct LastRefreshLabel: View {
    let last: Date

    var body: some View {
        TimelineView(.periodic(from: last, by: 1)) { context in
            Text(Self.label(last: last, now: context.date))
                .monospacedDigit()
        }
        .help("上次整体刷新：\(last.formatted(date: .numeric, time: .standard))")
    }

    static func label(last: Date, now: Date) -> String {
        let seconds = max(0, Int(now.timeIntervalSince(last)))
        switch seconds {
        case 0: return "刚刚刷新"
        case 1..<60: return "\(seconds) 秒前刷新"
        case 60..<3600: return "\(seconds / 60) 分钟前刷新"
        case 3600..<86400: return "\(seconds / 3600) 小时前刷新"
        default: return "\(seconds / 86400) 天前刷新"
        }
    }
}

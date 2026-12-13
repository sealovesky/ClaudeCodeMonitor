// App ↔ Widget 共享的快照模型
// App 端 SnapshotHTTPServer encode → Widget 端 SnapshotLoader decode

import Foundation

struct WidgetSnapshot: Codable, Sendable {
    let generatedAt: Date
    let usage: UsageSnapshot?
    /// 配额实际从 API 取到的时间；generatedAt 会随本地统计刷新而变，不能代表配额新旧
    let usageUpdatedAt: Date?
    let activity: ActivitySnapshot?
    let rateLimited: Bool
}

struct UsageSnapshot: Codable, Sendable {
    /// 5h session 配额百分比 (0..100)
    let fiveHourPct: Double
    let fiveHourResetsAt: Date?
    /// 7d 全模型配额
    let sevenDayPct: Double
    let sevenDayResetsAt: Date?
    /// 7d 按模型单独配额（模型名由 API 下发，如 "Fable"）
    let sevenDayModelPct: Double
    let sevenDayModelResetsAt: Date?
    let sevenDayModelName: String?
}

struct ActivitySnapshot: Codable, Sendable {
    let todayMessages: Int
    let todaySessions: Int
    let activeSessionCount: Int
    let last7Days: [DailyBar]
}

struct DailyBar: Codable, Sendable, Identifiable {
    let date: String      // "M/d"
    let messageCount: Int

    var id: String { date }
}

// MARK: - Loopback 配置

enum SnapshotLoopback {
    /// TeamMonitor 占用 53127，本项目用 53128 避免冲突
    static let port: UInt16 = 53128
    static let url: URL = URL(string: "http://127.0.0.1:53128/")!
}

// MARK: - Common usage thresholds

enum UsageThreshold {
    static let warning: Double = 80
    static let danger: Double = 95
}

// MARK: - Pace（按天解锁的配额上限）

/// 配额窗口按天切成 N 等份，到窗口内第 D 天为止累计可用 D/N。
/// 天边界取重置时刻本身而非午夜：每格严格 24h，窗口头尾不留零头。
enum UsagePace {
    static let weekDays = 7
    private static let day: TimeInterval = 24 * 3600

    /// 返回 0..100 的上限；最后一天返回 nil —— 那天剩余额度全部可用，上限没有意义
    static func dailyAllowance(resetsAt: Date?, days: Int = weekDays, now: Date = Date()) -> Double? {
        guard let resetsAt, days > 1 else { return nil }
        let elapsed = Double(days) * day - resetsAt.timeIntervalSince(now)
        let dayIndex = min(max(Int(floor(elapsed / day)) + 1, 1), days)
        guard dayIndex < days else { return nil }
        return Double(dayIndex) / Double(days) * 100
    }
}


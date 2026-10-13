import Foundation
import SwiftUI

@Observable
@MainActor
final class MonitorStore {
    // MARK: - Published State
    var statsCache: StatsCache?
    var projectStats: [ProjectStats] = []
    var activeSessionCount: Int = 0
    var totalUniqueSessionCount: Int = 0
    var totalUniqueDayCount: Int = 0
    var usageData: UsageData?
    var usageLoading: Bool = false
    var usageRateLimited: Bool = false
    var statsLoading: Bool = false

    // MARK: - Usage throttle
    /// 打开菜单栏触发的自动取数在此间隔内只调一次 API；手动刷新按钮不受此限制
    private let usageMinInterval: TimeInterval = 30 * 60
    private var lastUsageFetchAt: Date?
    /// 最近一次成功拿到配额的时间，UI 用来提示数据新旧
    var usageUpdatedAt: Date?
    /// 429 退避：此时刻之前不再发起请求（取 Retry-After 与 15 分钟的较大者）
    private var usageBackoffUntil: Date?

    // MARK: - Cached computed data (updated only on data reload)
    var latestActivity: DailyActivity?
    var latestActivityLabel: String = "Today"
    var cachedLast7Days: [DailyActivity] = []
    var cachedLast30Days: [DailyActivity] = []
    var cachedHourlyDistribution: [(hour: Int, count: Int)] = []
    var cachedModelBreakdown: [(name: String, tokens: Int)] = []

    // MARK: - Settings
    var greenThreshold: Int = Constants.greenThreshold
    var yellowThreshold: Int = Constants.yellowThreshold

    // MARK: - Computed (cheap)

    var todayMessages: Int { latestActivity?.messageCount ?? 0 }

    var menuBarColor: Color {
        let msgs = todayMessages
        if msgs < greenThreshold { return .green }
        if msgs < yellowThreshold { return .yellow }
        return .red
    }

    var totalDays: Int { totalUniqueDayCount }

    // MARK: - Actions

    func loadAll() {
        loadStats()
        loadProjects()
        countActiveSessions()
        loadUsage()
    }

    /// force 为 true 时跳过节流（手动刷新按钮），但 429 退避期内仍然不发请求
    func loadUsage(force: Bool = false) {
        if usageLoading { return }
        if let until = usageBackoffUntil, Date() < until {
            return
        }
        if !force,
           let last = lastUsageFetchAt,
           Date().timeIntervalSince(last) < usageMinInterval {
            return
        }
        lastUsageFetchAt = Date()
        usageLoading = true
        usageRateLimited = false
        Task {
            let result = await UsageAPI.fetch()
            switch result {
            case .success(let data):
                self.usageData = data
                self.usageUpdatedAt = Date()
                self.usageRateLimited = false
                self.usageBackoffUntil = nil
            case .rateLimited(let retryAfter):
                self.usageRateLimited = true
                self.usageBackoffUntil = Date().addingTimeInterval(max(retryAfter ?? 0, 15 * 60))
                // 保留旧数据不清空
            case .failure:
                if self.usageData == nil {
                    self.usageRateLimited = false
                }
                // 有旧数据则保留，无旧数据则保持 nil
            }
            self.usageLoading = false
        }
    }

    func loadStats() {
        statsLoading = true
        Task {
            let cache = await Task.detached { SessionParser.parse() }.value
            self.statsCache = cache
            self.rebuildCachedData()
            self.statsLoading = false
        }
    }

    func loadProjects() {
        Task {
            let summary = await Task.detached {
                let entries = HistoryParser.parse()
                return HistoryParser.aggregate(from: entries)
            }.value
            self.projectStats = summary.projects
            self.totalUniqueSessionCount = summary.uniqueSessionCount
            self.totalUniqueDayCount = summary.uniqueDayCount
        }
    }

    func countActiveSessions() {
        let dir = Constants.sessionEnvDir
        let fm = FileManager.default
        let count = (try? fm.contentsOfDirectory(atPath: dir.path))?.count ?? 0
        activeSessionCount = count
    }

    // MARK: - Cache Rebuild

    private func rebuildCachedData() {
        let todayStr = DateFormatters.dateOnly.string(from: Date())
        if let todayData = statsCache?.dailyActivity.first(where: { $0.date == todayStr }) {
            latestActivity = todayData
            latestActivityLabel = "Today"
        } else if let last = statsCache?.dailyActivity.last {
            latestActivity = last
            latestActivityLabel = last.shortDate
        } else {
            latestActivity = nil
            latestActivityLabel = "Today"
        }

        let calendar = Calendar.current
        let todayStart = calendar.startOfDay(for: Date())

        // Last 7 days
        if let weekAgo = calendar.date(byAdding: .day, value: -6, to: todayStart),
           let activities = statsCache?.dailyActivity {
            cachedLast7Days = activities.filter { activity in
                guard let date = activity.parsedDate else { return false }
                let day = calendar.startOfDay(for: date)
                return day >= weekAgo && day <= todayStart
            }
        } else {
            cachedLast7Days = []
        }

        // Last 30 days
        if let monthAgo = calendar.date(byAdding: .day, value: -29, to: todayStart),
           let activities = statsCache?.dailyActivity {
            cachedLast30Days = activities.filter { activity in
                guard let date = activity.parsedDate else { return false }
                let day = calendar.startOfDay(for: date)
                return day >= monthAgo && day <= todayStart
            }
        } else {
            cachedLast30Days = []
        }

        // Hourly distribution
        if let hourCounts = statsCache?.hourCounts {
            cachedHourlyDistribution = (0..<24).map { hour in
                (hour: hour, count: hourCounts[String(hour)] ?? 0)
            }
        } else {
            cachedHourlyDistribution = []
        }

        // Model breakdown (合并同名模型)
        if let usage = statsCache?.modelUsage {
            var merged: [String: Int] = [:]
            for (key, value) in usage {
                let name = ModelDisplay.simplify(key)
                merged[name, default: 0] += value.totalTokens
            }
            cachedModelBreakdown = merged
                .map { (name: $0.key, tokens: $0.value) }
                .sorted { $0.tokens > $1.tokens }
        } else {
            cachedModelBreakdown = []
        }
    }
}

import Foundation
import SwiftUI
import WidgetKit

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
    /// 取配额失败的原因；有值时界面明示，不拿旧快照冒充正常数据
    var usageError: String?
    var statsLoading: Bool = false

    // MARK: - Usage throttle
    /// 打开菜单栏触发的自动取数在此间隔内只调一次 API；手动刷新按钮不受此限制
    private let usageMinInterval: TimeInterval = 30 * 60
    private var lastUsageFetchAt: Date?
    /// 最近一次成功拿到配额的时间，UI 用来提示数据新旧
    var usageUpdatedAt: Date?
    /// 429 退避：此时刻之前不再发起请求（取 Retry-After 与 15 分钟的较大者）
    private var usageBackoffUntil: Date?

    // MARK: - Widget loopback
    private let httpServer = SnapshotHTTPServer()
    /// 定时器只刷本地统计（读 ~/.claude/ 文件，不联网）；配额只在打开菜单栏面板或点刷新时取
    private var localRefreshTimer: Timer?
    private let localRefreshInterval: TimeInterval = 30 * 60
    /// 上次运行落盘的配额，App 重启后本进程还没取到配额前，widget 先显示它
    private var persistedUsage: UsageSnapshot?
    private var persistedUsageUpdatedAt: Date?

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

    // MARK: - Init

    init() {
        if let saved = SnapshotStore.load() {
            persistedUsage = saved.usage
            persistedUsageUpdatedAt = saved.usageUpdatedAt
            httpServer.update(saved)
        }
        httpServer.start()
        loadLocal()
        localRefreshTimer = Timer.scheduledTimer(withTimeInterval: localRefreshInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.loadLocal() }
        }
    }

    // MARK: - Actions

    func loadAll() {
        loadLocal()
        loadProjects()
        loadUsage()
    }

    /// widget 需要的本地数据，不发网络请求
    private func loadLocal() {
        countActiveSessions()
        loadStats()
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
                self.usageError = nil
            case .rateLimited(let retryAfter):
                self.usageRateLimited = true
                self.usageBackoffUntil = Date().addingTimeInterval(max(retryAfter ?? 0, 15 * 60))
                // 保留旧数据不清空
            case .failure:
                self.usageRateLimited = false
                self.usageError = UsageAPI.lastError ?? "取配额失败"
            }
            self.usageLoading = false
            self.publishToWidget()
        }
    }

    func loadStats() {
        statsLoading = true
        Task {
            let cache = await Task.detached { SessionParser.parse() }.value
            self.statsCache = cache
            self.rebuildCachedData()
            self.statsLoading = false
            self.publishToWidget()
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

    // MARK: - Widget publish

    private func publishToWidget() {
        let snapshot = buildWidgetSnapshot()
        httpServer.update(snapshot)
        SnapshotStore.save(snapshot)
        WidgetCenter.shared.reloadAllTimelines()
    }

    private func buildWidgetSnapshot() -> WidgetSnapshot {
        let freshUsage = usageData.map { data in
            UsageSnapshot(
                fiveHourPct: data.session?.utilization ?? 0,
                fiveHourResetsAt: data.session.flatMap { Self.parseISO($0.resetsAt) },
                sevenDayPct: data.weekAll?.utilization ?? 0,
                sevenDayResetsAt: data.weekAll.flatMap { Self.parseISO($0.resetsAt) },
                sevenDayModelPct: data.weekModel?.utilization ?? 0,
                sevenDayModelResetsAt: data.weekModel.flatMap { Self.parseISO($0.resetsAt) },
                sevenDayModelName: data.weekModelName
            )
        }
        let last7 = cachedLast7Days.map { DailyBar(date: $0.shortDate, messageCount: $0.messageCount) }
        let activity = ActivitySnapshot(
            todayMessages: latestActivity?.messageCount ?? 0,
            todaySessions: latestActivity?.sessionCount ?? 0,
            activeSessionCount: activeSessionCount,
            last7Days: last7
        )
        return WidgetSnapshot(
            generatedAt: Date(),
            usage: freshUsage ?? persistedUsage,
            usageUpdatedAt: freshUsage != nil ? usageUpdatedAt : persistedUsageUpdatedAt,
            activity: activity,
            rateLimited: usageRateLimited
        )
    }

    private static func parseISO(_ s: String) -> Date? {
        let f1 = ISO8601DateFormatter()
        f1.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f1.date(from: s) { return d }
        let f2 = ISO8601DateFormatter()
        f2.formatOptions = [.withInternetDateTime]
        return f2.date(from: s)
    }
}

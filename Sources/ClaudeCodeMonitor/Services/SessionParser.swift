import Foundation

enum SessionParser {
    /// 扫描所有 session JSONL 文件，生成 StatsCache；只重新解析 size/mtime 变过的文件
    /// 应在后台线程调用
    static func parse() -> StatsCache {
        cache.withLock { entries in
            let files = collectJSONLFiles(at: Constants.projectsDir.path, fileManager: FileManager.default)

            var fresh: [String: SessionParseCache.Entry] = [:]
            var changed = files.count != entries.count
            for file in files {
                let path = file.url.path
                if let hit = entries[path], hit.size == file.size, hit.mtime == file.mtime {
                    fresh[path] = hit
                    continue
                }
                changed = true
                // 读取失败的文件不入缓存，下次重试
                guard let data = try? Data(contentsOf: file.url) else { continue }
                fresh[path] = SessionParseCache.Entry(size: file.size, mtime: file.mtime, stats: parseFile(data))
            }
            entries = fresh
            if changed { cache.persist(fresh) }

            return buildStatsCache(from: fresh.values.map(\.stats))
        }
    }

    private static let cache = SessionParseCache(utcOffset: localUTCOffsetSeconds)

    /// 单个文件内按 requestId 去重，跨文件不去重，所以按文件缓存再合并与整体扫描结果一致
    private static func parseFile(_ data: Data) -> FileStats {
        var stats = FileStats()
        guard let content = String(data: data, encoding: .utf8) else { return stats }

        // 暂存：requestId -> 最终 assistant 行（有 stop_reason 的）
        var finalAssistants: [String: AssistantEntry] = [:]
        var userLines: [UserEntry] = []

        content.enumerateLines { line, _ in
            // 快速预过滤
            guard line.contains("\"user\"") || line.contains("\"assistant\"") else { return }
            guard line.contains("\"message\"") else { return }

            // 跳过 sidechain
            if line.contains("\"isSidechain\":true") { return }

            guard let lineData = line.data(using: .utf8),
                  let json = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any]
            else { return }

            guard let type = json["type"] as? String else { return }
            guard let timestamp = json["timestamp"] as? String else { return }
            guard let sessionId = json["sessionId"] as? String else { return }

            let (dateStr, hour) = extractLocalDateAndHour(from: timestamp)

            if type == "user" {
                // 跳过 tool_result（工具返回结果，content 是数组且首元素 type=tool_result）
                if let message = json["message"] as? [String: Any],
                   let content = message["content"] as? [[String: Any]],
                   content.first?["type"] as? String == "tool_result" {
                    return
                }
                userLines.append(UserEntry(
                    sessionId: sessionId,
                    date: dateStr,
                    hour: hour
                ))
            } else if type == "assistant" {
                guard let message = json["message"] as? [String: Any] else { return }
                guard let requestId = json["requestId"] as? String else { return }

                let model = message["model"] as? String ?? "unknown"
                // Claude Code 本地伪造的 assistant 条目（API 错误、用户打断），没有真实 API 调用
                if model == "<synthetic>" { return }
                let stopReason = message["stop_reason"] as? String
                let usage = message["usage"] as? [String: Any]

                let inputTokens = usage?["input_tokens"] as? Int ?? 0
                let outputTokens = usage?["output_tokens"] as? Int ?? 0
                let cacheRead = usage?["cache_read_input_tokens"] as? Int ?? 0
                let cacheCreation = usage?["cache_creation_input_tokens"] as? Int ?? 0

                // 统计 tool_use
                var toolCallCount = 0
                if let content = message["content"] as? [[String: Any]] {
                    for block in content {
                        if block["type"] as? String == "tool_use" {
                            toolCallCount += 1
                        }
                    }
                }

                let entry = AssistantEntry(
                    requestId: requestId,
                    sessionId: sessionId,
                    date: dateStr,
                    hour: hour,
                    model: model,
                    stopReason: stopReason,
                    inputTokens: inputTokens,
                    outputTokens: outputTokens,
                    cacheRead: cacheRead,
                    cacheCreation: cacheCreation,
                    toolCallCount: toolCallCount
                )

                // 只保留有 stop_reason 的最终条目，或首次出现的条目
                if stopReason != nil {
                    finalAssistants[requestId] = entry
                } else if finalAssistants[requestId] == nil {
                    finalAssistants[requestId] = entry
                }
            }
        }

        // 处理 user 条目
        for user in userLines {
            stats.totalMessages += 1
            stats.sessionIds.insert(user.sessionId)
            stats.days[user.date, default: FileStats.Day()].messageCount += 1
            stats.days[user.date, default: FileStats.Day()].sessionIds.insert(user.sessionId)
            stats.hourCounts[user.hour, default: 0] += 1

            if stats.firstDate == nil || user.date < (stats.firstDate ?? "") {
                stats.firstDate = user.date
            }
        }

        // 处理去重后的 assistant 条目
        for (_, entry) in finalAssistants {
            stats.sessionIds.insert(entry.sessionId)
            stats.days[entry.date, default: FileStats.Day()].toolCallCount += entry.toolCallCount
            stats.days[entry.date, default: FileStats.Day()].sessionIds.insert(entry.sessionId)

            // 模型 token 累加
            stats.modelTokens[entry.model, default: FileStats.Tokens()].inputTokens += entry.inputTokens
            stats.modelTokens[entry.model, default: FileStats.Tokens()].outputTokens += entry.outputTokens
            stats.modelTokens[entry.model, default: FileStats.Tokens()].cacheRead += entry.cacheRead
            stats.modelTokens[entry.model, default: FileStats.Tokens()].cacheCreation += entry.cacheCreation

            if stats.firstDate == nil || entry.date < (stats.firstDate ?? "") {
                stats.firstDate = entry.date
            }
        }

        return stats
    }

    private static func buildStatsCache(from files: [FileStats]) -> StatsCache {
        var dayMap: [String: FileStats.Day] = [:]
        var modelTokens: [String: FileStats.Tokens] = [:]
        var hourCounts: [Int: Int] = [:]
        var totalMessages = 0
        var sessionIds: Set<String> = []
        var firstDate: String?

        for file in files {
            totalMessages += file.totalMessages
            sessionIds.formUnion(file.sessionIds)
            for (date, day) in file.days {
                dayMap[date, default: FileStats.Day()].messageCount += day.messageCount
                dayMap[date, default: FileStats.Day()].toolCallCount += day.toolCallCount
                dayMap[date, default: FileStats.Day()].sessionIds.formUnion(day.sessionIds)
            }
            for (model, t) in file.modelTokens {
                modelTokens[model, default: FileStats.Tokens()].inputTokens += t.inputTokens
                modelTokens[model, default: FileStats.Tokens()].outputTokens += t.outputTokens
                modelTokens[model, default: FileStats.Tokens()].cacheRead += t.cacheRead
                modelTokens[model, default: FileStats.Tokens()].cacheCreation += t.cacheCreation
            }
            for (hour, count) in file.hourCounts {
                hourCounts[hour, default: 0] += count
            }
            if let d = file.firstDate, firstDate == nil || d < (firstDate ?? "") {
                firstDate = d
            }
        }

        // 构造 StatsCache
        let dailyActivity = dayMap.keys.sorted().map { date -> DailyActivity in
            let acc = dayMap[date]!
            return DailyActivity(
                date: date,
                messageCount: acc.messageCount,
                sessionCount: acc.sessionIds.count,
                toolCallCount: acc.toolCallCount
            )
        }

        let modelUsage = modelTokens.reduce(into: [String: ModelUsage]()) { result, kv in
            result[kv.key] = ModelUsage(
                inputTokens: kv.value.inputTokens,
                outputTokens: kv.value.outputTokens,
                cacheReadInputTokens: kv.value.cacheRead,
                cacheCreationInputTokens: kv.value.cacheCreation,
                webSearchRequests: 0,
                costUSD: 0,
                contextWindow: 0,
                maxOutputTokens: 0
            )
        }

        let hourCountsDict = hourCounts.reduce(into: [String: Int]()) { result, kv in
            result[String(kv.key)] = kv.value
        }

        return StatsCache(
            version: 1,
            lastComputedDate: DateFormatters.dateOnly.string(from: Date()),
            dailyActivity: dailyActivity,
            dailyModelTokens: [],
            modelUsage: modelUsage,
            totalSessions: sessionIds.count,
            totalMessages: totalMessages,
            longestSession: nil,
            firstSessionDate: firstDate,
            hourCounts: hourCountsDict,
            totalSpeculationTimeSavedMs: nil
        )
    }

    // MARK: - Private

    private struct JSONLFile {
        let url: URL
        let size: Int
        let mtime: Double
    }

    /// 递归收集 JSONL 文件，跳过 subagents 子目录
    private static func collectJSONLFiles(at path: String, fileManager fm: FileManager) -> [JSONLFile] {
        var result: [JSONLFile] = []
        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
        guard let enumerator = fm.enumerator(
            at: URL(fileURLWithPath: path),
            includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles]
        ) else { return result }

        for case let fileURL as URL in enumerator {
            if fileURL.path.contains("/subagents/") {
                continue
            }
            if fileURL.pathExtension == "jsonl" {
                let values = try? fileURL.resourceValues(forKeys: Set(keys))
                result.append(JSONLFile(
                    url: fileURL,
                    size: values?.fileSize ?? -1,
                    mtime: values?.contentModificationDate?.timeIntervalSince1970 ?? -1
                ))
            }
        }
        return result
    }

    /// 本地时区偏移（秒），启动时计算一次
    private static let localUTCOffsetSeconds = TimeZone.current.secondsFromGMT()

    /// 从 ISO8601 UTC 时间戳提取本地日期和小时
    /// "2026-03-12T16:30:00.000Z" 在 UTC+8 → date="2026-03-13", hour=0
    private static func extractLocalDateAndHour(from timestamp: String) -> (date: String, hour: Int) {
        guard timestamp.count >= 19 else { return (String(timestamp.prefix(10)), 0) }

        // 快速解析 UTC 时间各分量
        let y = Int(timestamp[timestamp.startIndex..<timestamp.index(timestamp.startIndex, offsetBy: 4)]) ?? 2026
        let moStart = timestamp.index(timestamp.startIndex, offsetBy: 5)
        let mo = Int(timestamp[moStart..<timestamp.index(moStart, offsetBy: 2)]) ?? 1
        let dStart = timestamp.index(timestamp.startIndex, offsetBy: 8)
        let d = Int(timestamp[dStart..<timestamp.index(dStart, offsetBy: 2)]) ?? 1
        let hStart = timestamp.index(timestamp.startIndex, offsetBy: 11)
        let h = Int(timestamp[hStart..<timestamp.index(hStart, offsetBy: 2)]) ?? 0
        let mStart = timestamp.index(timestamp.startIndex, offsetBy: 14)
        let m = Int(timestamp[mStart..<timestamp.index(mStart, offsetBy: 2)]) ?? 0

        // UTC 总分钟 → 加本地偏移
        let offsetMinutes = localUTCOffsetSeconds / 60
        var localMinute = m + offsetMinutes % 60
        var localHour = h + offsetMinutes / 60
        if localMinute >= 60 { localMinute -= 60; localHour += 1 }
        if localMinute < 0 { localMinute += 60; localHour -= 1 }

        var localDay = d
        var localMonth = mo
        var localYear = y
        if localHour >= 24 {
            localHour -= 24
            localDay += 1
            let daysInMonth = Self.daysIn(month: localMonth, year: localYear)
            if localDay > daysInMonth { localDay = 1; localMonth += 1 }
            if localMonth > 12 { localMonth = 1; localYear += 1 }
        } else if localHour < 0 {
            localHour += 24
            localDay -= 1
            if localDay < 1 {
                localMonth -= 1
                if localMonth < 1 { localMonth = 12; localYear -= 1 }
                localDay = Self.daysIn(month: localMonth, year: localYear)
            }
        }

        let dateStr = String(format: "%04d-%02d-%02d", localYear, localMonth, localDay)
        return (dateStr, localHour)
    }

    private static func daysIn(month: Int, year: Int) -> Int {
        switch month {
        case 1, 3, 5, 7, 8, 10, 12: return 31
        case 4, 6, 9, 11: return 30
        case 2: return (year % 4 == 0 && (year % 100 != 0 || year % 400 == 0)) ? 29 : 28
        default: return 30
        }
    }
}

// MARK: - Internal Types

private struct UserEntry {
    let sessionId: String
    let date: String
    let hour: Int
}

private struct AssistantEntry {
    let requestId: String
    let sessionId: String
    let date: String
    let hour: Int
    let model: String
    let stopReason: String?
    let inputTokens: Int
    let outputTokens: Int
    let cacheRead: Int
    let cacheCreation: Int
    let toolCallCount: Int
}

/// 单个 JSONL 文件的聚合结果
struct FileStats: Codable, Sendable {
    struct Day: Codable, Sendable {
        var messageCount: Int = 0
        var sessionIds: Set<String> = []
        var toolCallCount: Int = 0
    }

    struct Tokens: Codable, Sendable {
        var inputTokens: Int = 0
        var outputTokens: Int = 0
        var cacheRead: Int = 0
        var cacheCreation: Int = 0
    }

    var days: [String: Day] = [:]
    var modelTokens: [String: Tokens] = [:]
    var hourCounts: [Int: Int] = [:]
    var totalMessages = 0
    var sessionIds: Set<String> = []
    var firstDate: String?
}

/// 按文件路径缓存解析结果并落盘；锁同时保证同一时刻只有一个 parse 在跑
final class SessionParseCache: @unchecked Sendable {
    struct Entry: Codable, Sendable {
        let size: Int
        let mtime: Double
        let stats: FileStats
    }

    private struct Stored: Codable {
        let version: Int
        let utcOffset: Int
        let entries: [String: Entry]
    }

    /// FileStats 结构或解析规则变化时递增，旧缓存整体作废
    private static let formatVersion = 1

    private static let fileURL: URL = {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("ClaudeCodeMonitor", isDirectory: true)
        return dir.appendingPathComponent("session-parse-cache.json")
    }()

    private let lock = NSLock()
    private let utcOffset: Int
    private var entries: [String: Entry]

    init(utcOffset: Int) {
        self.utcOffset = utcOffset
        // 日期/小时按本地时区算好后缓存，时区变了必须全部重算
        if let data = try? Data(contentsOf: Self.fileURL),
           let stored = try? JSONDecoder().decode(Stored.self, from: data),
           stored.version == Self.formatVersion,
           stored.utcOffset == utcOffset {
            entries = stored.entries
        } else {
            entries = [:]
        }
    }

    func withLock<T>(_ body: (inout [String: Entry]) -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body(&entries)
    }

    /// 在 withLock 内调用，传入新内容而不是读 self.entries（此时它正被 inout 独占访问）
    func persist(_ entries: [String: Entry]) {
        let stored = Stored(version: Self.formatVersion, utcOffset: utcOffset, entries: entries)
        guard let data = try? JSONEncoder().encode(stored) else { return }
        try? FileManager.default.createDirectory(at: Self.fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: Self.fileURL, options: .atomic)
    }
}

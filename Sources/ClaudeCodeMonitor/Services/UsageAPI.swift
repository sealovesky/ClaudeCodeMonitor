import Foundation
import os

struct UsageLimitInfo: Sendable {
    let utilization: Double
    let resetsAt: String

    var percentUsed: Int { Int(utilization) }

    var resetsAtDate: Date? {
        let f1 = ISO8601DateFormatter()
        f1.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f1.date(from: resetsAt) { return d }
        let f2 = ISO8601DateFormatter()
        f2.formatOptions = [.withInternetDateTime]
        return f2.date(from: resetsAt)
    }

    var resetsAtFormatted: String {
        guard let date = resetsAtDate else { return resetsAt }
        return formatResetDate(date)
    }

    private func formatResetDate(_ date: Date) -> String {
        // API 每次请求重算 resets_at，在整点前后抖动（19:59:59.8 / 20:00:00.3），
        // 截断到分钟会一会儿 3:59 一会儿 4:00，先四舍五入到整分
        let t = date.timeIntervalSinceReferenceDate
        let date = Date(timeIntervalSinceReferenceDate: (t / 60).rounded() * 60)
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US")
        let calendar = Calendar.current
        if calendar.isDateInToday(date) {
            df.dateFormat = "'today' h:mm a"
        } else if calendar.isDateInTomorrow(date) {
            df.dateFormat = "'tomorrow' h:mm a"
        } else {
            df.dateFormat = "MMM d, h:mm a"
        }
        return df.string(from: date)
    }
}

struct UsageData: Sendable {
    let session: UsageLimitInfo?      // five_hour
    let weekAll: UsageLimitInfo?      // seven_day
    let weekModel: UsageLimitInfo?    // limits[kind == weekly_scoped]，按模型的 weekly 限制
    let weekModelName: String?        // scope.model.display_name，如 "Fable"
}

enum UsageFetchResult: Sendable {
    case success(UsageData)
    case rateLimited(retryAfter: TimeInterval?)
    case failure
}

enum UsageAPI {
    /// 最近一次取凭据/请求失败的原因，供界面显示，避免静默回落到旧快照
    nonisolated(unsafe) private(set) static var lastError: String?

    private static let apiURL = "https://api.anthropic.com/api/oauth/usage"
    private static let log = Logger(subsystem: "com.sealovesky.ClaudeCodeMonitor", category: "UsageAPI")

    static func fetch() async -> UsageFetchResult {
        await doFetch()
    }

    private static func doFetch() async -> UsageFetchResult {
        guard let (token, source) = readAccessToken() else {
            log.warning("no usable token (all sources empty or expired)")
            return .failure
        }

        var request = URLRequest(url: URL(string: apiURL)!)
        request.httpMethod = "GET"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("claude-code/2.1.63", forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 5

        guard let (data, response) = try? await URLSession.shared.data(for: request),
              let httpResponse = response as? HTTPURLResponse
        else {
            log.warning("request failed (transport), token source: \(source, privacy: .public)")
            lastError = "网络请求失败"
            return .failure
        }

        log.info("status \(httpResponse.statusCode, privacy: .public), token source: \(source, privacy: .public), token suffix: \(String(token.suffix(6)), privacy: .public)")

        if httpResponse.statusCode == 429 {
            let retryAfter = (httpResponse.value(forHTTPHeaderField: "Retry-After"))
                .flatMap { TimeInterval($0) }
            log.warning("rate limited, Retry-After: \(retryAfter.map { "\($0)s" } ?? "none", privacy: .public)")
            return .rateLimited(retryAfter: retryAfter)
        }
        guard httpResponse.statusCode == 200 else {
            lastError = "API 返回 \(httpResponse.statusCode)（凭据来源：\(source)）"
            return .failure
        }

        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            lastError = "响应解析失败"
            return .failure
        }

        let (weekModel, weekModelName) = parseModelScopedLimit(json)
        return .success(UsageData(
            session: parseLimitInfo(json["five_hour"]),
            weekAll: parseLimitInfo(json["seven_day"]),
            weekModel: weekModel,
            weekModelName: weekModelName
        ))
    }

    /// 按模型的 weekly 限制：新版 API 放在 limits 数组（kind == "weekly_scoped"），
    /// 模型名从 scope.model.display_name 取；旧顶层字段 seven_day_sonnet/opus 作兜底
    private static func parseModelScopedLimit(_ json: [String: Any]) -> (UsageLimitInfo?, String?) {
        if let limits = json["limits"] as? [[String: Any]] {
            for limit in limits where limit["kind"] as? String == "weekly_scoped" {
                guard let percent = limit["percent"] as? Double,
                      let resetsAt = limit["resets_at"] as? String
                else { continue }
                let name = ((limit["scope"] as? [String: Any])?["model"] as? [String: Any])?["display_name"] as? String
                return (UsageLimitInfo(utilization: percent, resetsAt: resetsAt), name)
            }
        }
        if let legacy = parseLimitInfo(json["seven_day_sonnet"]) { return (legacy, "Sonnet") }
        if let legacy = parseLimitInfo(json["seven_day_opus"]) { return (legacy, "Opus") }
        return (nil, nil)
    }

    private static func parseLimitInfo(_ obj: Any?) -> UsageLimitInfo? {
        guard let dict = obj as? [String: Any],
              let utilization = dict["utilization"] as? Double,
              let resetsAt = dict["resets_at"] as? String
        else { return nil }
        return UsageLimitInfo(utilization: utilization, resetsAt: resetsAt)
    }

    // MARK: - Keychain

    /// expiresAt 为毫秒时间戳；留 60 秒余量，即将过期的 token 视为不可用
    private static func isUsable(expiresAtMillis: Double?) -> Bool {
        guard let ms = expiresAtMillis else { return true }  // 无过期信息则乐观使用
        return ms / 1000 > Date().timeIntervalSince1970 + 60
    }

    private static func readAccessToken() -> (token: String, source: String)? {
        lastError = nil
        if let found = findAccessToken() { return found }
        if lastError == nil { lastError = "未找到可用凭据（环境变量/文件/Keychain 均无）" }
        return nil
    }

    private static func findAccessToken() -> (token: String, source: String)? {
        // 1. 环境变量
        if let envToken = ProcessInfo.processInfo.environment["CLAUDE_CODE_OAUTH_TOKEN"] {
            return (envToken, "env")
        }

        // 2. 文件优先（不会触发系统授权弹窗）
        if let cred = readFromCredentialsFile(), isUsable(expiresAtMillis: cred.expiresAt) {
            return (cred.token, "file")
        }

        // 3. Keychain 每次直读，不做缓存：缓存只认过期不认账号，
        //    换号后旧 token 未到期前会一直命中，静默显示上一个账号的配额
        if let cred = readFromKeychain() {
            guard isUsable(expiresAtMillis: cred.expiresAt) else {
                lastError = "Keychain 中的 token 已过期"
                return nil
            }
            return (cred.token, "keychain")
        }

        return nil
    }

    private static func readFromKeychain() -> (token: String, expiresAt: Double?)? {
        // 使用 security CLI 读取 Keychain，避免 SecItemCopyMatching 触发系统授权弹窗
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        process.arguments = [
            "find-generic-password",
            "-s", "Claude Code-credentials",
            "-a", NSUserName(),
            "-w"
        ]

        let pipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = pipe
        process.standardError = errPipe

        do {
            try process.run()
        } catch {
            lastError = "security 无法启动: \(error.localizedDescription)"
            return nil
        }
        let outputData = pipe.fileHandleForReading.readDataToEndOfFile()
        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        guard process.terminationStatus == 0 else {
            let detail = String(data: errData, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            lastError = "security 退出码 \(process.terminationStatus)\(detail.isEmpty ? "" : ": \(detail)")"
            log.error("keychain read failed: \(lastError ?? "", privacy: .public)")
            return nil
        }

        guard let jsonString = String(data: outputData, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !jsonString.isEmpty
        else {
            lastError = "security 返回空内容"
            return nil
        }

        // security -w 直接返回明文 JSON
        return extractToken(from: Data(jsonString.utf8))
    }

    private static func readFromCredentialsFile() -> (token: String, expiresAt: Double?)? {
        let path = Constants.claudeDir.appendingPathComponent(".credentials.json")
        guard let data = try? Data(contentsOf: path) else { return nil }
        return extractToken(from: data)
    }

    private static func extractToken(from data: Data) -> (token: String, expiresAt: Double?)? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let oauth = json["claudeAiOauth"] as? [String: Any],
              let token = oauth["accessToken"] as? String
        else { return nil }
        return (token, oauth["expiresAt"] as? Double)
    }
}

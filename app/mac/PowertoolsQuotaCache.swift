import Foundation

/// 直接读取本机 `agy-powertools` 插件落盘的实时配额缓存（`quota-samples.json` 与 `account-timeline.json`），
/// 在 Antigravity 运行期间做到零子进程、毫秒级逐窗口同步 Gemini 与 Claude 额度；
/// 账号身份解析独立于样本新鲜度，避免同账号原子重写 timeline 时误清有效读数。
enum PowertoolsQuotaCache {
    static let defaultMaxAge: TimeInterval = 300

    enum Source: Equatable {
        case defaultLocation
        case directory(URL)
        case disabled
    }

    /// 当前活跃账号身份（与 quota-samples 是否新鲜/可读严格解耦）：
    /// - `verified`: `account-timeline.json` 明确给出当前活跃邮箱与本次激活时间 `sinceMs`（A→B→A 会产生新 `sinceMs`，同账号重写不变）。
    /// - `missing`: 未安装或无时间线文件（仅在单账号样本无歧义时退回临时作用域，不做跨重启持久化）。
    /// - `invalid`: 时间线文件损坏或无合法条目，禁止沿用或混拼任何账号数据。
    enum AccountIdentity: Equatable {
        case verified(email: String, sinceMs: Double)
        case missing
        case invalid

        var verifiedEmail: String? {
            if case .verified(let email, _) = self { return email }
            return nil
        }

        var anonymizedTag: String {
            switch self {
            case .verified(let email, let sinceMs):
                var hash: UInt64 = 14695981039346656037
                for b in email.utf8 {
                    hash ^= UInt64(b)
                    hash &*= 1099511628211
                }
                let clampedMs = (sinceMs.isFinite && sinceMs >= 0 && sinceMs <= PowertoolsQuotaCache.maxValidEpochMs)
                    ? Int64(sinceMs.rounded(.down))
                    : 0
                return String(format: "v:%08llx@%lld", hash & 0xFFFF_FFFF, clampedMs)
            case .missing:
                return "missing"
            case .invalid:
                return "invalid"
            }
        }
    }

    /// 合法毫秒时间戳上限（±8.64e15 为 JS Date 安全上界，严格落在 Int64 范围内防运行时溢出陷阱）
    static let maxValidEpochMs: Double = 8_640_000_000_000_000

    struct FileStat: Equatable {
        let mtime: Date
        let size: UInt64
        let inode: UInt64
    }

    struct FileFingerprint: Equatable {
        let samples: FileStat?
        let timeline: FileStat?
    }

    struct Snapshot {
        /// 本次读取时的账号身份结论
        let identity: AccountIdentity
        /// 当前快照归属的唯一账号标识（nil 仅表示旧版纯无账号前缀缓存）
        let scope: String?
        /// 逐窗口解析出的新鲜有效读数（保留真实 `lastAt` 观测时间，不伪造为读取时刻）
        let readings: [MenuQuotaWindow: MenuQuotaReading]
        /// 对应的结构化汇总载荷（供网页桌宠与兼容调用）
        let summary: [String: Any]
    }

    static func resolveSource(override: Source? = nil,
                              env: [String: String] = ProcessInfo.processInfo.environment) -> Source {
        if let override { return override }
        if let raw = env["CROSSPET_POWERTOOLS_QUOTA_DIR"] {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? .disabled : .directory(URL(fileURLWithPath: trimmed, isDirectory: true))
        }
        return .defaultLocation
    }

    static func cacheDirectory(source: Source? = nil,
                               env: [String: String] = ProcessInfo.processInfo.environment) -> URL? {
        switch resolveSource(override: source, env: env) {
        case .disabled:
            return nil
        case .directory(let url):
            return url
        case .defaultLocation:
            return FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent(".gemini/antigravity/plugin_data/agy-powertools", isDirectory: true)
        }
    }

    /// 用于把各环境的持久化缓存严格隔离开（测试目录与真实用户目录互不污染）
    static func cacheNamespace(source: Source? = nil,
                               env: [String: String] = ProcessInfo.processInfo.environment) -> String? {
        guard let dir = cacheDirectory(source: source, env: env) else { return nil }
        return dir.standardizedFileURL.path
    }

    /// 独立读取当前活跃账号身份（不依赖 `quota-samples.json` 是否存在、是否新鲜或是否正在写入）
    static func currentIdentity(source: Source? = nil,
                                env: [String: String] = ProcessInfo.processInfo.environment) -> AccountIdentity {
        guard let dir = cacheDirectory(source: source, env: env) else { return .missing }
        return loadTimelineIdentity(in: dir)
    }

    static func fingerprint(source: Source? = nil,
                            env: [String: String] = ProcessInfo.processInfo.environment) -> FileFingerprint? {
        guard let dir = cacheDirectory(source: source, env: env) else { return nil }
        return FileFingerprint(
            samples: fileStat(dir.appendingPathComponent("quota-samples.json")),
            timeline: fileStat(dir.appendingPathComponent("account-timeline.json"))
        )
    }

    /// 兼容调用：当且仅当 Gemini 5h 与本周双窗口齐全时返回格式化后的汇总字典。
    static func read(now: Date = Date(),
                     maxAge: TimeInterval = defaultMaxAge,
                     source: Source? = nil,
                     env: [String: String] = ProcessInfo.processInfo.environment) -> [String: Any]? {
        guard let snap = readSnapshot(now: now, maxAge: maxAge, source: source, env: env),
              snap.readings[.geminiFiveHour] != nil,
              snap.readings[.geminiWeekly] != nil else { return nil }
        return snap.summary
    }

    static func readSnapshot(now: Date = Date(),
                             maxAge: TimeInterval = defaultMaxAge,
                             source: Source? = nil,
                             env: [String: String] = ProcessInfo.processInfo.environment) -> Snapshot? {
        guard let dir = cacheDirectory(source: source, env: env) else { return nil }
        let identity = loadTimelineIdentity(in: dir)
        if case .invalid = identity { return nil }

        let samplesFile = dir.appendingPathComponent("quota-samples.json")
        guard let data = try? Data(contentsOf: samplesFile),
              let list = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]],
              !list.isEmpty else { return nil }

        struct ParsedSample {
            let scope: String?   // nil 表示旧版无账号前缀记录
            let bucket: String
            let left: Double
            let reset: Date
            let resetMs: Double
            let lastAt: Double
        }

        let nowMs = now.timeIntervalSince1970 * 1000.0
        let maxAgeMs = maxAge * 1000.0
        let supportedBuckets: Set<String> = ["gemini-5h", "gemini-weekly", "3p-5h", "3p-weekly"]

        var allScopedAccounts = Set<String>()
        var freshSamples: [ParsedSample] = []

        for item in list {
            guard let rawId = item["id"] as? String else { continue }
            let trimmedId = rawId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !trimmedId.isEmpty else { continue }

            let scope: String?
            let bucket: String
            if let sep = trimmedId.range(of: "::") {
                let email = String(trimmedId[..<sep.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
                let tail = String(trimmedId[sep.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !email.isEmpty, !tail.isEmpty else { continue }
                scope = email
                bucket = tail
                allScopedAccounts.insert(email)
            } else {
                scope = nil
                bucket = trimmedId
            }

            guard supportedBuckets.contains(bucket) else { continue }
            guard item["active"] as? Bool == true,
                  let resetMs = finiteDouble(item["resetTimeMs"]),
                  resetMs >= 0,
                  resetMs > nowMs,
                  resetMs <= maxValidEpochMs,
                  let lastAt = finiteDouble(item["lastAt"]),
                  lastAt >= 0,
                  lastAt <= maxValidEpochMs,
                  (nowMs - lastAt) >= -60_000,
                  (nowMs - lastAt) <= maxAgeMs,
                  let checkpoints = item["checkpoints"] as? [[String: Any]],
                  let latestCp = checkpoints.last,
                  let fraction = finiteDouble(latestCp["fraction"]),
                  (0.0...1.0).contains(fraction) else { continue }

            freshSamples.append(ParsedSample(
                scope: scope,
                bucket: bucket,
                left: fraction,
                reset: Date(timeIntervalSince1970: resetMs / 1000.0),
                resetMs: resetMs,
                lastAt: lastAt
            ))
        }

        guard !freshSamples.isEmpty else { return nil }

        // 先确定唯一账号归属，绝不允许跨账号混拼窗口，也绝不允许无前缀记录或切换前旧激活周期的样本冒充当前账号
        let selectedScope: String?
        let minSampleLastAtMs: Double?
        switch identity {
        case .verified(let activeEmail, let sinceMs):
            selectedScope = activeEmail
            minSampleLastAtMs = sinceMs
        case .invalid:
            return nil
        case .missing:
            minSampleLastAtMs = nil
            let hasUnscoped = freshSamples.contains { $0.scope == nil }
            if allScopedAccounts.count > 1 || (!allScopedAccounts.isEmpty && hasUnscoped) {
                return nil
            } else if let sole = allScopedAccounts.first {
                selectedScope = sole
            } else {
                selectedScope = nil
            }
        }

        func bestBucket(_ target: String) -> ParsedSample? {
            var best: ParsedSample?
            for sample in freshSamples where sample.bucket == target && sample.scope == selectedScope {
                if let floorMs = minSampleLastAtMs, sample.lastAt < floorMs { continue }
                if let cur = best {
                    if sample.lastAt > cur.lastAt || (sample.lastAt == cur.lastAt && sample.resetMs > cur.resetMs) {
                        best = sample
                    }
                } else {
                    best = sample
                }
            }
            return best
        }

        func observedDate(for sample: ParsedSample) -> Date {
            let raw = Date(timeIntervalSince1970: sample.lastAt / 1000.0)
            return raw > now ? now : raw
        }

        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime]

        var readings: [MenuQuotaWindow: MenuQuotaReading] = [:]
        var groups: [[String: Any]] = []

        var geminiBuckets: [[String: Any]] = []
        if let g5 = bestBucket("gemini-5h") {
            readings[.geminiFiveHour] = MenuQuotaReading(remaining: g5.left, resetsAt: g5.reset, sampledAt: observedDate(for: g5), stale: false)
            geminiBuckets.append(["window": "5h", "remainingFraction": g5.left, "resetTime": iso.string(from: g5.reset)])
        }
        if let gw = bestBucket("gemini-weekly") {
            readings[.geminiWeekly] = MenuQuotaReading(remaining: gw.left, resetsAt: gw.reset, sampledAt: observedDate(for: gw), stale: false)
            geminiBuckets.append(["window": "weekly", "remainingFraction": gw.left, "resetTime": iso.string(from: gw.reset)])
        }
        if !geminiBuckets.isEmpty {
            groups.append(["displayName": "Gemini Models", "buckets": geminiBuckets])
        }

        var claudeBuckets: [[String: Any]] = []
        if let c5 = bestBucket("3p-5h") {
            readings[.claudeFiveHour] = MenuQuotaReading(remaining: c5.left, resetsAt: c5.reset, sampledAt: observedDate(for: c5), stale: false)
            claudeBuckets.append(["window": "5h", "remainingFraction": c5.left, "resetTime": iso.string(from: c5.reset)])
        }
        if let cw = bestBucket("3p-weekly") {
            readings[.claudeWeekly] = MenuQuotaReading(remaining: cw.left, resetsAt: cw.reset, sampledAt: observedDate(for: cw), stale: false)
            claudeBuckets.append(["window": "weekly", "remainingFraction": cw.left, "resetTime": iso.string(from: cw.reset)])
        }
        if !claudeBuckets.isEmpty {
            groups.append(["displayName": "Claude and GPT models", "buckets": claudeBuckets])
        }

        guard !readings.isEmpty,
              let summary = App.antigravitySummary(["response": ["groups": groups]]) else { return nil }
        return Snapshot(identity: identity, scope: selectedScope, readings: readings, summary: summary)
    }

    private static func loadTimelineIdentity(in dir: URL) -> AccountIdentity {
        let timelineURL = dir.appendingPathComponent("account-timeline.json")
        guard FileManager.default.fileExists(atPath: timelineURL.path) else { return .missing }
        guard let data = try? Data(contentsOf: timelineURL),
              let entries = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            return .invalid
        }
        var best: (email: String, sinceMs: Double)?
        for entry in entries {
            // 与 agy-powertools 自身解析一致：跳过个别坏条目，而不是整份判废
            guard let raw = entry["email"] as? String,
                  let since = finiteDouble(entry["sinceMs"]),
                  since >= 0, since <= maxValidEpochMs else { continue }
            let email = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !email.isEmpty else { continue }
            if let cur = best {
                if since >= cur.sinceMs { best = (email, since) }
            } else {
                best = (email, since)
            }
        }
        guard let found = best else { return .invalid }
        return .verified(email: found.email, sinceMs: found.sinceMs)
    }

    private static func fileStat(_ url: URL) -> FileStat? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let mtime = attrs[.modificationDate] as? Date else { return nil }
        let size = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
        let inode = (attrs[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0
        return FileStat(mtime: mtime, size: size, inode: inode)
    }

    private static func finiteDouble(_ value: Any?) -> Double? {
        guard let num = value as? NSNumber, CFGetTypeID(num) != CFBooleanGetTypeID() else { return nil }
        let d = num.doubleValue
        return d.isFinite ? d : nil
    }
}

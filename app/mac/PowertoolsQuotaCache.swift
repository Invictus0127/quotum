import Darwin
import Foundation

/// 直接读取本机 `agy-powertools` 插件落盘的实时配额缓存（`quota-snapshots.json`、`quota-samples.json` 与 `account-timeline.json`），
/// 在 Antigravity 运行期间做到零子进程、毫秒级逐窗口同步 Gemini 与 Claude 额度：
/// 1. 优先结合 `quota-snapshots.json`（含满额无 `resetTimeMs` 的 100% 窗口及同周期额度回升快照）与 `quota-samples.json`；
/// 2. 解析 `quota-samples.json` 时严格对齐 `agy-powertools` 官方 `lastRecordedFraction` 语义：优先读取 `curve.last` 实时曲线点，
///    仅在 `curve` 缺失时回退 `checkpoints.last`（防止家庭组扩容/额度回升后 `checkpoints` 停留在旧低点导致周额度误显 1%）；
/// 3. 对齐 `CodexBar`：当同家族周额度已耗尽（0%）且 5 小时桶被上游设为 `disabled: true` 而未出现在快照中时，
///    自动标记该 5 小时窗口为 `blockedByWeeklyLimit`（0%，随周额度恢复），杜绝残留虚假的 `100% 当前满额`。
enum PowertoolsQuotaCache {
    static let defaultMaxAge: TimeInterval = 300

    enum Source: Equatable {
        case defaultLocation
        case directory(URL)
        case disabled
    }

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

    static let maxValidEpochMs: Double = 8_640_000_000_000_000

    struct FileStat: Equatable {
        let mtime: Date
        let size: UInt64
        let inode: UInt64
    }

    struct FileFingerprint: Equatable {
        let snapshots: FileStat?
        let samples: FileStat?
        let timeline: FileStat?
    }

    struct Snapshot {
        let identity: AccountIdentity
        let scope: String?
        let readings: [MenuQuotaWindow: MenuQuotaReading]
        let disabledWindows: [MenuQuotaWindow: Date]
        let summary: [String: Any]
    }

    static func resolveSource(override: Source? = nil,
                              env: [String: String] = ProcessInfo.processInfo.environment) -> Source {
        if let override { return override }
        if let raw = env["QUOTUM_POWERTOOLS_QUOTA_DIR"] {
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

    static func cacheNamespace(source: Source? = nil,
                               env: [String: String] = ProcessInfo.processInfo.environment) -> String? {
        guard let dir = cacheDirectory(source: source, env: env) else { return nil }
        return dir.standardizedFileURL.path
    }

    static func currentIdentity(source: Source? = nil,
                                env: [String: String] = ProcessInfo.processInfo.environment) -> AccountIdentity {
        guard let dir = cacheDirectory(source: source, env: env) else { return .missing }
        return loadTimelineIdentity(in: dir)
    }

    static func fingerprint(source: Source? = nil,
                            env: [String: String] = ProcessInfo.processInfo.environment) -> FileFingerprint? {
        guard let dir = cacheDirectory(source: source, env: env) else { return nil }
        return FileFingerprint(
            snapshots: fileStat(dir.appendingPathComponent("quota-snapshots.json")),
            samples: fileStat(dir.appendingPathComponent("quota-samples.json")),
            timeline: fileStat(dir.appendingPathComponent("account-timeline.json"))
        )
    }

    static func read(now: Date = Date(),
                     maxAge: TimeInterval = defaultMaxAge,
                     source: Source? = nil,
                     env: [String: String] = ProcessInfo.processInfo.environment) -> [String: Any]? {
        guard let snap = readSnapshot(now: now, maxAge: maxAge, source: source, env: env),
              snap.readings[.geminiFiveHour] != nil,
              snap.readings[.geminiWeekly] != nil else { return nil }
        return snap.summary
    }

    /// 对齐 `agy-powertools` 的 `lastRecordedFraction(entry)`：
    /// `curve` 记录真实实时剩余比例（包含家庭组扩容或周期内额度回升），`checkpoints` 仅记录单调下降的烧率估算点；
    /// 因此必须优先读取 `curve.last`，仅当 `curve` 无有效点时才回退 `checkpoints.last`。
    static func extractSampleFraction(_ item: [String: Any]) -> Double? {
        if let curve = item["curve"] as? [[String: Any]], !curve.isEmpty {
            for pt in curve.reversed() {
                if let frac = finiteDouble(pt["fraction"]), (0.0...1.0).contains(frac) {
                    return frac
                }
            }
        }
        if let checkpoints = item["checkpoints"] as? [[String: Any]],
           let latestCp = checkpoints.last,
           let frac = finiteDouble(latestCp["fraction"]),
           (0.0...1.0).contains(frac) {
            return frac
        }
        return nil
    }

    static func readSnapshot(now: Date = Date(),
                             maxAge: TimeInterval = defaultMaxAge,
                             source: Source? = nil,
                             env: [String: String] = ProcessInfo.processInfo.environment) -> Snapshot? {
        guard let dir = cacheDirectory(source: source, env: env) else { return nil }
        let identity = loadTimelineIdentity(in: dir)
        if case .invalid = identity { return nil }

        struct ParsedSample {
            let scope: String?   // nil 表示旧版无账号前缀记录
            let bucket: String
            let left: Double
            let reset: Date?
            let resetMs: Double
            let lastAt: Double
            let fromSnapshot: Bool
            let isDisabled: Bool
        }

        let nowMs = now.timeIntervalSince1970 * 1000.0
        let maxAgeMs = maxAge * 1000.0
        let supportedBuckets: Set<String> = ["gemini-5h", "gemini-weekly", "3p-5h", "3p-weekly"]

        var allScopedAccounts = Set<String>()
        var freshSamples: [ParsedSample] = []

        // 1. 读取 quota-snapshots.json（agy-powertools 每次任意桶额度变化或每 5 分钟落盘一次的完整账号快照）
        let snapshotsFile = dir.appendingPathComponent("quota-snapshots.json")
        if let snapData = readBoundedRegularFile(snapshotsFile),
           let snapRoot = try? JSONSerialization.jsonObject(with: snapData) as? [String: Any] {
            for (rawKey, rawVal) in snapRoot {
                guard let entry = rawVal as? [String: Any] else { continue }
                let emailSource = (entry["email"] as? String) ?? rawKey
                let email = emailSource.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                guard !email.isEmpty else { continue }
                guard let observedAt = finiteDouble(entry["observedAt"]),
                      observedAt > 0,
                      observedAt <= maxValidEpochMs,
                      (nowMs - observedAt) >= -60_000,
                      (nowMs - observedAt) <= maxAgeMs else { continue }

                var rawBuckets: [[String: Any]] = []
                if let flat = entry["buckets"] as? [[String: Any]], !flat.isEmpty {
                    rawBuckets = flat
                } else if let groups = entry["groups"] as? [[String: Any]] {
                    for g in groups {
                        if let gb = g["buckets"] as? [[String: Any]] {
                            rawBuckets.append(contentsOf: gb)
                        }
                    }
                }
                guard !rawBuckets.isEmpty else { continue }
                allScopedAccounts.insert(email)

                for b in rawBuckets {
                    guard let rawBucketId = (b["bucketId"] as? String) ?? (b["id"] as? String) else { continue }
                    let bucket = rawBucketId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    guard supportedBuckets.contains(bucket) else { continue }
                    if b["disabled"] as? Bool == true {
                        // B2 修复：保留快照中的 disabled 状态及其观测时间，防止 quota-samples.json 中更早的活跃样本越权覆盖更新的禁用状态
                        freshSamples.append(ParsedSample(
                            scope: email,
                            bucket: bucket,
                            left: 0.0,
                            reset: nil,
                            resetMs: 0,
                            lastAt: observedAt,
                            fromSnapshot: true,
                            isDisabled: true
                        ))
                        continue
                    }
                    guard let fraction = finiteDouble(b["remainingFraction"]),
                          (0.0...1.0).contains(fraction) else { continue }

                    var resetDate: Date? = nil
                    var effectiveResetMs: Double = 0
                    if let rMs = finiteDouble(b["resetTimeMs"]) ?? finiteDouble(b["resetAt"]), rMs > 0 {
                        guard rMs > nowMs, rMs <= maxValidEpochMs else { continue }
                        resetDate = Date(timeIntervalSince1970: rMs / 1000.0)
                        effectiveResetMs = rMs
                    } else {
                        // 满额且尚未触发计时的窗口（如未使用的 5h 桶）允许无 resetTimeMs
                        guard fraction >= 0.999 else { continue }
                    }

                    freshSamples.append(ParsedSample(
                        scope: email,
                        bucket: bucket,
                        left: fraction,
                        reset: resetDate,
                        resetMs: effectiveResetMs,
                        lastAt: observedAt,
                        fromSnapshot: true,
                        isDisabled: false
                    ))
                }
            }
        }

        // 2. 读取 quota-samples.json（提取实时 curve.last，补充两次快照落盘之间的毫秒级采样）
        let samplesFile = dir.appendingPathComponent("quota-samples.json")
        if let data = readBoundedRegularFile(samplesFile),
           let list = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]],
           !list.isEmpty {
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
                      let fraction = extractSampleFraction(item) else { continue }

                freshSamples.append(ParsedSample(
                    scope: scope,
                    bucket: bucket,
                    left: fraction,
                    reset: Date(timeIntervalSince1970: resetMs / 1000.0),
                    resetMs: resetMs,
                    lastAt: lastAt,
                    fromSnapshot: false,
                    isDisabled: false
                ))
            }
        }

        guard !freshSamples.isEmpty else { return nil }

        // 3. 严格确定唯一账号归属，绝不跨账号混拼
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
                    // 优先采纳观测时间更新的样本；同一毫秒内优先采纳完整快照（精度到 0.0001 且经过 sanitizeSnapshotGroups 校验）
                    if sample.lastAt > cur.lastAt
                        || (sample.lastAt == cur.lastAt && sample.fromSnapshot && !cur.fromSnapshot)
                        || (sample.lastAt == cur.lastAt && sample.fromSnapshot == cur.fromSnapshot && sample.resetMs > cur.resetMs) {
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
        var disabledWindows: [MenuQuotaWindow: Date] = [:]
        var groups: [[String: Any]] = []

        var geminiBuckets: [[String: Any]] = []
        let gwRaw = bestBucket("gemini-weekly")
        let gw = gwRaw.flatMap { $0.isDisabled ? nil : $0 }
        if let gwRaw, gwRaw.isDisabled {
            disabledWindows[.geminiWeekly] = observedDate(for: gwRaw)
        }
        let g5Raw = bestBucket("gemini-5h")
        // B2 修复：只要当前有效周期内周额度已归零（gw.left <= 0），同家族 5h 窗口一律受周限额封顶（0%，绑定周重置时间），
        // 绝不允许 quota-samples.json 中更早的未过期 5h 样本绕过封顶分支；若快照显式标记 5h disabled 且周未归零，记录带观测时间的 disabledWindows 供应用层清理旧内存读数。
        if let gw, gw.left <= 0 {
            readings[.geminiFiveHour] = MenuQuotaReading(
                remaining: 0.0,
                resetsAt: gw.reset,
                sampledAt: observedDate(for: gw),
                stale: false,
                blockedByWeeklyLimit: true
            )
            var dict: [String: Any] = ["id": "gemini-5h", "window": "5h", "disabled": true, "remainingFraction": 1.0]
            if let r = gw.reset { dict["resetTime"] = iso.string(from: r) }
            geminiBuckets.append(dict)
        } else if let g5 = g5Raw {
            if g5.isDisabled {
                disabledWindows[.geminiFiveHour] = observedDate(for: g5)
                geminiBuckets.append(["id": "gemini-5h", "window": "5h", "disabled": true])
            } else {
                readings[.geminiFiveHour] = MenuQuotaReading(remaining: g5.left, resetsAt: g5.reset, sampledAt: observedDate(for: g5), stale: false)
                var dict: [String: Any] = ["id": "gemini-5h", "window": "5h", "remainingFraction": g5.left]
                if let r = g5.reset { dict["resetTime"] = iso.string(from: r) }
                geminiBuckets.append(dict)
            }
        }
        if let gw {
            readings[.geminiWeekly] = MenuQuotaReading(remaining: gw.left, resetsAt: gw.reset, sampledAt: observedDate(for: gw), stale: false)
            var dict: [String: Any] = ["id": "gemini-weekly", "window": "weekly", "remainingFraction": gw.left]
            if let r = gw.reset { dict["resetTime"] = iso.string(from: r) }
            geminiBuckets.append(dict)
        } else if gwRaw?.isDisabled == true {
            geminiBuckets.append(["id": "gemini-weekly", "window": "weekly", "disabled": true])
        }
        if !geminiBuckets.isEmpty {
            groups.append(["displayName": "Gemini Models", "buckets": geminiBuckets])
        }

        var claudeBuckets: [[String: Any]] = []
        let cwRaw = bestBucket("3p-weekly")
        let cw = cwRaw.flatMap { $0.isDisabled ? nil : $0 }
        if let cwRaw, cwRaw.isDisabled {
            disabledWindows[.claudeWeekly] = observedDate(for: cwRaw)
        }
        let c5Raw = bestBucket("3p-5h")
        if let cw, cw.left <= 0 {
            readings[.claudeFiveHour] = MenuQuotaReading(
                remaining: 0.0,
                resetsAt: cw.reset,
                sampledAt: observedDate(for: cw),
                stale: false,
                blockedByWeeklyLimit: true
            )
            var dict: [String: Any] = ["id": "3p-5h", "window": "5h", "disabled": true, "remainingFraction": 1.0]
            if let r = cw.reset { dict["resetTime"] = iso.string(from: r) }
            claudeBuckets.append(dict)
        } else if let c5 = c5Raw {
            if c5.isDisabled {
                disabledWindows[.claudeFiveHour] = observedDate(for: c5)
                claudeBuckets.append(["id": "3p-5h", "window": "5h", "disabled": true])
            } else {
                readings[.claudeFiveHour] = MenuQuotaReading(remaining: c5.left, resetsAt: c5.reset, sampledAt: observedDate(for: c5), stale: false)
                var dict: [String: Any] = ["id": "3p-5h", "window": "5h", "remainingFraction": c5.left]
                if let r = c5.reset { dict["resetTime"] = iso.string(from: r) }
                claudeBuckets.append(dict)
            }
        }
        if let cw {
            readings[.claudeWeekly] = MenuQuotaReading(remaining: cw.left, resetsAt: cw.reset, sampledAt: observedDate(for: cw), stale: false)
            var dict: [String: Any] = ["id": "3p-weekly", "window": "weekly", "remainingFraction": cw.left]
            if let r = cw.reset { dict["resetTime"] = iso.string(from: r) }
            claudeBuckets.append(dict)
        } else if cwRaw?.isDisabled == true {
            claudeBuckets.append(["id": "3p-weekly", "window": "weekly", "disabled": true])
        }
        if !claudeBuckets.isEmpty {
            groups.append(["displayName": "Claude and GPT models", "buckets": claudeBuckets])
        }

        guard !readings.isEmpty || !disabledWindows.isEmpty else { return nil }
        let summary = App.antigravitySummary(["response": ["groups": groups]]) ?? [:]
        return Snapshot(identity: identity, scope: selectedScope, readings: readings, disabledWindows: disabledWindows, summary: summary)
    }

    private static func loadTimelineIdentity(in dir: URL) -> AccountIdentity {
        let timelineURL = dir.appendingPathComponent("account-timeline.json")
        guard FileManager.default.fileExists(atPath: timelineURL.path) else { return .missing }
        guard let data = readBoundedRegularFile(timelineURL),
              let entries = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            return .invalid
        }
        var best: (email: String, sinceMs: Double)?
        for entry in entries {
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

    /// R7 修复：仅以非阻塞方式读取常规文件且限制最大字节数（默认 8 MiB），防止 FIFO / 异常巨型文件拖垮主线程或耗尽内存
    static let maxCacheFileBytes = 8 * 1024 * 1024

    static func readBoundedRegularFile(_ url: URL, maxBytes: Int = maxCacheFileBytes) -> Data? {
        let fd = Darwin.open(url.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { _ = Darwin.close(fd) }
        var st = stat()
        guard Darwin.fstat(fd, &st) == 0 else { return nil }
        guard (st.st_mode & S_IFMT) == S_IFREG else { return nil }
        guard st.st_size >= 0 && st.st_size <= Int64(maxBytes) else { return nil }
        var data = Data()
        data.reserveCapacity(min(Int(st.st_size), maxBytes))
        var buf = [UInt8](repeating: 0, count: 32 * 1024)
        while true {
            let n = Darwin.read(fd, &buf, buf.count)
            if n > 0 {
                if data.count + n > maxBytes { return nil }
                data.append(contentsOf: buf[0..<n])
            } else if n == 0 {
                return data
            } else if errno == EINTR {
                continue
            } else {
                return nil
            }
        }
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

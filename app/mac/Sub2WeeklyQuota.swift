import Foundation
import Darwin

/// sub2 在单次上游请求后同时记下的 5 小时与 7 天窗口快照。
struct Sub2QuotaSnapshot: Equatable {
    let fiveHour: Sub2WeeklyQuota?
    let weekly: Sub2WeeklyQuota?
}

/// sub2 在上游请求后记下的单个速率限制窗口（5 小时或 7 天复用同一结构）。
struct Sub2WeeklyQuota: Equatable {
    static let maxValidEpochSeconds: Double = 8_640_000_000_000

    let used: Double
    let sampledAt: Date
    let resetsAt: Date

    init?(row: String) {
        let fields = row.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: "|", omittingEmptySubsequences: false)
        guard fields.count == 3, let used = Double(fields[0]), used.isFinite, (0...100).contains(used),
              let sample = Double(fields[1]), let reset = Double(fields[2]),
              sample.isFinite, reset.isFinite,
              sample > 0, sample <= Self.maxValidEpochSeconds,
              reset > sample, reset <= Self.maxValidEpochSeconds else { return nil }
        self.used = used
        self.sampledAt = Date(timeIntervalSince1970: sample)
        self.resetsAt = Date(timeIntervalSince1970: reset)
    }

    /// 解析 `minutes|used|sampled|reset` 多行查询结果，单次只读查询同时取回 5 小时（300）与本周（10080）。
    static func parseWindows(output: String) -> Sub2QuotaSnapshot? {
        let lines = output.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !lines.isEmpty else { return nil }
        var fiveHour: Sub2WeeklyQuota?
        var weekly: Sub2WeeklyQuota?
        for line in lines {
            let fields = line.split(separator: "|", omittingEmptySubsequences: false)
            guard fields.count == 4 else { return nil }
            let minutes = String(fields[0])
            let row = "\(fields[1])|\(fields[2])|\(fields[3])"
            guard let parsed = Sub2WeeklyQuota(row: row) else { return nil }
            switch minutes {
            case "300":
                guard fiveHour == nil else { return nil }
                fiveHour = parsed
            case "10080":
                guard weekly == nil else { return nil }
                weekly = parsed
            default:
                return nil
            }
        }
        guard fiveHour != nil || weekly != nil else { return nil }
        return Sub2QuotaSnapshot(fiveHour: fiveHour, weekly: weekly)
    }

    static func read(host: String) -> Sub2WeeklyQuota? {
        readWindows(host: host)?.weekly
    }

    static func readWindows(host: String) -> Sub2QuotaSnapshot? {
        var address = in_addr()
        guard inet_pton(AF_INET, host, &address) == 1 else { return nil }
        let query = """
            SELECT w.minutes,
                   w.used,
                   extract(epoch FROM (extra->>'codex_usage_updated_at')::timestamptz),
                   extract(epoch FROM (extra->>'codex_usage_updated_at')::timestamptz) + w.seconds::integer
              FROM accounts CROSS JOIN LATERAL (VALUES
                  (extra->>'codex_primary_window_minutes', extra->>'codex_primary_used_percent', extra->>'codex_primary_reset_after_seconds'),
                  (extra->>'codex_secondary_window_minutes', extra->>'codex_secondary_used_percent', extra->>'codex_secondary_reset_after_seconds')
              ) AS w(minutes, used, seconds)
             WHERE id=1 AND platform='openai' AND deleted_at IS NULL
               AND w.seconds ~ '^[0-9]+$'
               AND ((w.minutes='300' AND w.seconds::integer BETWEEN 1 AND 18000)
                 OR (w.minutes='10080' AND w.seconds::integer BETWEEN 1 AND 604800))
            """
        let remote = "timeout 12 docker exec -e 'PGOPTIONS=-c default_transaction_read_only=on -c statement_timeout=4000' sub2api-postgres psql -U sub2api -d sub2api -XqAt -v ON_ERROR_STOP=1 -c \"\(query)\""
        let args = ["-T", "-o", "BatchMode=yes", "-o", "PreferredAuthentications=publickey",
                    "-o", "StrictHostKeyChecking=yes", "-o", "ConnectTimeout=10",
                    "-o", "ForwardAgent=no", "-o", "ClearAllForwardings=yes",
                    "-o", "ServerAliveInterval=5", "-o", "ServerAliveCountMax=1",
                    // 不绑定网口、不另设 ProxyCommand：跟随系统路由（Surge 等增强/TUN 模式下自动走代理），有线、扩展坞、Wi-Fi 均可用
                    "-p", "22", "--", "root@\(host)", remote]
        let sem = DispatchSemaphore(value: 0)
        let lock = NSLock()
        var outcome: AgyQuotaSource.RunResult?
        AgyQuotaSource.runBounded(executable: "/usr/bin/ssh", arguments: args, timeout: 15, maxBytes: 64 * 1024) { res in
            lock.lock(); outcome = res; lock.unlock()
            sem.signal()
        }
        guard sem.wait(timeout: .now() + 18) == .success else { return nil }
        lock.lock(); let res = outcome; lock.unlock()
        guard let res, res.error == nil, res.exitCode == 0,
              let output = String(data: res.data, encoding: .utf8) else { return nil }
        return parseWindows(output: output)
    }

    var cacheRow: String { "\(used)|\(sampledAt.timeIntervalSince1970)|\(resetsAt.timeIntervalSince1970)" }

    /// 满额的首次读数、或重置前突然恢复的额度，需要两个不同时间的上游样本。
    func needsConfirmation(after previous: Self?, pending: Self?) -> Bool {
        if let previous {
            if used >= previous.used || sampledAt >= previous.resetsAt { return false }
        } else if used > 0 { return false }
        guard let pending, sampledAt > pending.sampledAt,
              abs(resetsAt.timeIntervalSince(pending.resetsAt)) < 90,
              used >= pending.used else { return true }
        return false
    }

    static func displayPercent(for sample: Sub2WeeklyQuota) -> Int {
        let left = max(0.0, min(1.0, (100.0 - sample.used) / 100.0))
        if sample.used <= 0 { return 100 }
        if sample.used >= 100 { return 0 }
        return max(0, min(99, Int((left * 100.0).rounded())))
    }

    static func badge(_ sample: Sub2WeeklyQuota?, warning: String?, now: Date) -> [String: Any] {
        badge(fiveHour: nil, weekly: sample, fiveWarning: nil, weeklyWarning: warning, now: now)
    }

    static func badge(fiveHour: Sub2WeeklyQuota?,
                      weekly: Sub2WeeklyQuota?,
                      fiveWarning: String?,
                      weeklyWarning: String?,
                      now: Date) -> [String: Any] {
        // 已过重置时刻的样本：额度已回满，按 100%（上次）继续显示，不退回「待同步」
        func roll(_ s: Sub2WeeklyQuota?, period: TimeInterval) -> (sample: Sub2WeeklyQuota?, rolled: Bool) {
            guard let s else { return (nil, false) }
            if s.resetsAt > now { return (s, false) }
            var next = s.resetsAt.timeIntervalSince1970 + period
            while next <= now.timeIntervalSince1970 { next += period }
            return (Sub2WeeklyQuota(row: "0|\(s.resetsAt.timeIntervalSince1970)|\(next)"), true)
        }
        let fiveRoll = roll(fiveHour, period: 5 * 3600)
        let weekRoll = roll(weekly, period: 7 * 86400)
        let validFive = fiveRoll.sample
        let validWeekly = weekRoll.sample
        guard validFive != nil || validWeekly != nil else {
            return ["text": "本周待同步", "note": weeklyWarning ?? fiveWarning ?? "等上游更新额度", "low": false]
        }

        var bars: [[String: Any]] = []
        var anyLow = false
        if let f = validFive {
            let pct = displayPercent(for: f)
            let left = Double(pct) / 100.0
            bars.append(["label": "5小时剩余", "left": left])
            if (100 - f.used) / 100 <= 0.1 { anyLow = true }
        }
        var weeklyPct: Int?
        if let w = validWeekly {
            let pct = displayPercent(for: w)
            weeklyPct = pct
            bars.append(["label": "本周剩余", "left": Double(pct) / 100.0])
            if (100 - w.used) / 100 <= 0.1 { anyLow = true }
        }

        let primarySample = validWeekly ?? validFive!
        let primaryWarning = validWeekly != nil ? weeklyWarning : fiveWarning
        let primaryRolled = validWeekly != nil ? weekRoll.rolled : fiveRoll.rolled
        let stale = primaryRolled || primaryWarning != nil || now.timeIntervalSince(primarySample.sampledAt) > 900
        let fmt = DateFormatter()
        fmt.dateFormat = "M/d HH:mm"
        let stamp = fmt.string(from: primarySample.sampledAt)
        fmt.dateFormat = "HH:mm"
        let note = primaryWarning.map { "\($0) · 上次采样 \(stamp)" } ?? "采样 \(stamp) · 同步 \(fmt.string(from: now))"
        let headline: String
        if let pct = weeklyPct {
            headline = "\(stale ? "上次" : "本周")剩余 \(pct)%"
        } else {
            let pct = displayPercent(for: validFive!)
            headline = "\(stale ? "上次" : "5小时")剩余 \(pct)%"
        }
        return ["text": headline, "low": anyLow, "bars": bars, "stale": stale, "note": note]
    }
}

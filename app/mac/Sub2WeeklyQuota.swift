import Foundation
import Darwin

/// sub2 在上游请求后记下的七天窗口。
struct Sub2WeeklyQuota {
    let used: Double
    let sampledAt: Date
    let resetsAt: Date

    init?(row: String) {
        let fields = row.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: "|", omittingEmptySubsequences: false)
        guard fields.count == 3, let used = Double(fields[0]), (0...100).contains(used),
              let sample = Double(fields[1]), let reset = Double(fields[2]),
              sample.isFinite, reset.isFinite, sample > 0, reset > sample else { return nil }
        self.used = used
        self.sampledAt = Date(timeIntervalSince1970: sample)
        self.resetsAt = Date(timeIntervalSince1970: reset)
    }

    static func read(host: String) -> Sub2WeeklyQuota? {
        var address = in_addr()
        guard inet_pton(AF_INET, host, &address) == 1 else { return nil }
        let query = """
            SELECT w.used,
                   extract(epoch FROM (extra->>'codex_usage_updated_at')::timestamptz),
                   extract(epoch FROM (extra->>'codex_usage_updated_at')::timestamptz) + w.seconds::integer
              FROM accounts CROSS JOIN LATERAL (VALUES
                  (extra->>'codex_primary_window_minutes', extra->>'codex_primary_used_percent', extra->>'codex_primary_reset_after_seconds'),
                  (extra->>'codex_secondary_window_minutes', extra->>'codex_secondary_used_percent', extra->>'codex_secondary_reset_after_seconds')
              ) AS w(minutes, used, seconds)
             WHERE id=1 AND platform='openai' AND deleted_at IS NULL
               AND w.minutes='10080' AND w.seconds::integer BETWEEN 1 AND 604800
            """
        let remote = "timeout 12 docker exec -e 'PGOPTIONS=-c default_transaction_read_only=on -c statement_timeout=4000' sub2api-postgres psql -U sub2api -d sub2api -XqAt -v ON_ERROR_STOP=1 -c \"\(query)\""
        let args = ["-T", "-o", "BatchMode=yes", "-o", "PreferredAuthentications=publickey",
                    "-o", "StrictHostKeyChecking=yes", "-o", "ConnectTimeout=10",
                    "-o", "ForwardAgent=no", "-o", "ClearAllForwardings=yes",
                    "-o", "ServerAliveInterval=5", "-o", "ServerAliveCountMax=1",
                    "-o", "ProxyCommand=/usr/bin/nc -b en0 -w 10 %h %p",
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
              let row = String(data: res.data, encoding: .utf8) else { return nil }
        return Sub2WeeklyQuota(row: row)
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

    static func badge(_ sample: Sub2WeeklyQuota?, warning: String?, now: Date) -> [String: Any] {
        guard let sample, sample.resetsAt > now else {
            return ["text": "本周待同步", "note": warning ?? "等上游更新本周额度", "low": false]
        }
        let left = (100 - sample.used) / 100
        let pct = sample.used == 0 ? 100 : min(99, Int((left * 100).rounded()))
        let stale = warning != nil || now.timeIntervalSince(sample.sampledAt) > 900
        let fmt = DateFormatter()
        fmt.dateFormat = "M/d HH:mm"
        let stamp = fmt.string(from: sample.sampledAt)
        fmt.dateFormat = "HH:mm"
        let note = warning.map { "\($0) · 上次采样 \(stamp)" } ?? "采样 \(stamp) · 同步 \(fmt.string(from: now))"
        return ["text": "\(stale ? "上次" : "本周")剩余 \(pct)%", "low": left <= 0.1,
                "bars": [["label": "本周剩余", "left": Double(pct) / 100]], "stale": stale, "note": note]
    }
}

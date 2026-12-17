import Darwin
import Foundation

/// sub2 在单次上游请求后同时记下的 5 小时与 7 天窗口快照。
struct Sub2QuotaSnapshot: Equatable {
    let fiveHour: Sub2WeeklyQuota?
    let weekly: Sub2WeeklyQuota?
}

/// sub2 远端查询的错误分类（对外仅暴露人话文案，绝不透出主机/端口/用户名等敏感细节）。
enum Sub2ErrorKind: Equatable {
    case invalidConfig
    case timeout
    case authFailed
    case hostUnreachable
    case remoteCommandFailed
    case noData

    var userFacingMessage: String {
        switch self {
        case .invalidConfig: return "远端服务配置格式有误"
        case .timeout: return "远端连接超时"
        case .authFailed: return "远端免密认证失败"
        case .hostUnreachable: return "无法连接远端服务"
        case .remoteCommandFailed: return "远端服务暂不可用"
        case .noData: return "远端暂无可用额度记录"
        }
    }
}

struct Sub2FetchResult: Equatable {
    let snapshot: Sub2QuotaSnapshot?
    let errorKind: Sub2ErrorKind?
    let stderrSummary: String?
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
        guard fields.count == 3,
              let rawUsed = Double(fields[0]), rawUsed.isFinite,
              let sample = Double(fields[1]), let reset = Double(fields[2]),
              sample.isFinite, reset.isFinite,
              sample > 0, sample <= Self.maxValidEpochSeconds,
              reset >= sample, reset <= Self.maxValidEpochSeconds else { return nil }
        self.used = max(0.0, min(100.0, rawUsed))
        self.sampledAt = Date(timeIntervalSince1970: sample)
        self.resetsAt = Date(timeIntervalSince1970: reset)
    }

    // MARK: SSH 参数安全校验（防选项注入，同时遵循 ~/.ssh/config 的 Port / User / IdentityFile）

    /// 校验 SSH 主机地址（允许 `~/.ssh/config` 别名、域名、IPv4 或 IPv6），禁止空白、非法字符或以 `-` 开头。
    static func validatedHost(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let host = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !host.isEmpty, host.count <= 253, !host.hasPrefix("-") else { return nil }
        for scalar in host.unicodeScalars {
            let v = scalar.value
            let ok = (v >= 0x30 && v <= 0x39) // 0-9
                || (v >= 0x41 && v <= 0x5A)   // A-Z
                || (v >= 0x61 && v <= 0x7A)   // a-z
                || v == 0x2E                  // .
                || v == 0x5F                  // _
                || v == 0x3A                  // :
                || v == 0x2D                  // -
            if !ok { return nil }
        }
        return host
    }

    /// 校验可选 SSH 登录用户名：空串视为未填（遵循 `~/.ssh/config`）；非空仅允许 `[A-Za-z0-9._-]` 且不能以 `-` 开头。
    static func validatedUser(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let user = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !user.isEmpty, user.count <= 64, !user.hasPrefix("-") else { return nil }
        for scalar in user.unicodeScalars {
            let v = scalar.value
            let ok = (v >= 0x30 && v <= 0x39)
                || (v >= 0x41 && v <= 0x5A)
                || (v >= 0x61 && v <= 0x7A)
                || v == 0x2E // .
                || v == 0x5F // _
                || v == 0x2D // -
            if !ok { return nil }
        }
        return user
    }

    static func isValidUserInput(_ raw: String?) -> Bool {
        let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty || validatedUser(trimmed) != nil
    }

    /// 校验可选 SSH 端口：空串视为未填（遵循 `~/.ssh/config`）；非空必须是 `1...65535` 合法纯数字整数。
    static func validatedPort(_ raw: String?) -> Int? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 5 else { return nil }
        guard trimmed.unicodeScalars.allSatisfy({ $0.value >= 0x30 && $0.value <= 0x39 }),
              let port = Int(trimmed), (1...65535).contains(port) else { return nil }
        return port
    }

    static func isValidPortInput(_ raw: String?) -> Bool {
        let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty || validatedPort(trimmed) != nil
    }

    /// 构造安全的 `/usr/bin/ssh` 参数：不硬编码 `-p 22` 与 `root@`，始终以 `--` 分隔选项与目标主机。
    static func sshArguments(host rawHost: String,
                             port: Int? = nil,
                             user rawUser: String? = nil,
                             remoteCommand: String) -> [String]? {
        guard let host = validatedHost(rawHost) else { return nil }
        let user: String?
        if let rawUser, !rawUser.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            guard let validUser = validatedUser(rawUser) else { return nil }
            user = validUser
        } else {
            user = nil
        }
        if let port, !(1...65535).contains(port) { return nil }

        var args = [
            "-T",
            "-o", "BatchMode=yes",
            "-o", "PreferredAuthentications=publickey",
            "-o", "StrictHostKeyChecking=yes",
            "-o", "ConnectTimeout=10",
            "-o", "ForwardAgent=no",
            "-o", "ClearAllForwardings=yes",
            "-o", "ServerAliveInterval=5",
            "-o", "ServerAliveCountMax=1"
        ]
        if let port {
            args += ["-p", "\(port)"]
        }
        let target = user.map { "\($0)@\(host)" } ?? host
        args += ["--", target, remoteCommand]
        return args
    }

    // MARK: 改进的只读 SQL 查询（自动选最新活跃可调度 OpenAI 账号，优先 codex_5h_* / codex_7d_* 并兼容 primary/secondary，允许 reset_after_seconds >= 0 及浮点）

    static let querySQL: String = """
        WITH acct AS (
          SELECT extra
            FROM accounts
           WHERE platform='openai' AND deleted_at IS NULL AND status='active' AND schedulable=true
           ORDER BY (CASE WHEN extra->>'codex_usage_updated_at' ~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}' THEN (extra->>'codex_usage_updated_at')::timestamptz END) DESC NULLS LAST, id ASC
           LIMIT 1
        ),
        win AS (
          SELECT w.minutes,
                 w.used,
                 extract(epoch FROM (acct.extra->>'codex_usage_updated_at')::timestamptz) AS sampled_epoch,
                 CASE
                   WHEN w.reset_at ~ '^[0-9]+(\\.[0-9]+)?$' THEN
                     CASE WHEN w.reset_at::double precision > 100000000000
                          THEN w.reset_at::double precision / 1000.0
                          ELSE w.reset_at::double precision END
                   WHEN w.reset_at ~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}' THEN extract(epoch FROM w.reset_at::timestamptz)
                   WHEN w.seconds ~ '^[0-9]+(\\.[0-9]+)?$' AND w.seconds::double precision BETWEEN 0 AND w.max_sec
                     THEN extract(epoch FROM (acct.extra->>'codex_usage_updated_at')::timestamptz) + w.seconds::double precision
                 END AS reset_epoch
            FROM acct CROSS JOIN LATERAL (VALUES
              ('300',
               COALESCE(NULLIF(acct.extra->>'codex_5h_used_percent',''),
                        CASE WHEN acct.extra->>'codex_primary_window_minutes'='300' THEN acct.extra->>'codex_primary_used_percent'
                             WHEN acct.extra->>'codex_secondary_window_minutes'='300' THEN acct.extra->>'codex_secondary_used_percent' END),
               NULLIF(acct.extra->>'codex_5h_reset_at',''),
               COALESCE(NULLIF(acct.extra->>'codex_5h_reset_after_seconds',''),
                        CASE WHEN acct.extra->>'codex_primary_window_minutes'='300' THEN acct.extra->>'codex_primary_reset_after_seconds'
                             WHEN acct.extra->>'codex_secondary_window_minutes'='300' THEN acct.extra->>'codex_secondary_reset_after_seconds' END),
               18000.0),
              ('10080',
               COALESCE(NULLIF(acct.extra->>'codex_7d_used_percent',''),
                        CASE WHEN acct.extra->>'codex_secondary_window_minutes'='10080' THEN acct.extra->>'codex_secondary_used_percent'
                             WHEN acct.extra->>'codex_primary_window_minutes'='10080' THEN acct.extra->>'codex_primary_used_percent' END),
               NULLIF(acct.extra->>'codex_7d_reset_at',''),
               COALESCE(NULLIF(acct.extra->>'codex_7d_reset_after_seconds',''),
                        CASE WHEN acct.extra->>'codex_secondary_window_minutes'='10080' THEN acct.extra->>'codex_secondary_reset_after_seconds'
                             WHEN acct.extra->>'codex_primary_window_minutes'='10080' THEN acct.extra->>'codex_primary_reset_after_seconds' END),
               604800.0)
            ) AS w(minutes, used, reset_at, seconds, max_sec)
           WHERE acct.extra->>'codex_usage_updated_at' ~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}'
             AND w.used ~ '^-?[0-9]+(\\.[0-9]+)?$'
        )
        SELECT minutes, used, sampled_epoch, reset_epoch
          FROM win
         WHERE reset_epoch IS NOT NULL
        """

    /// 纯 Swift 解析 `accounts.extra` 字典（与 `querySQL` 口径一致，便于单元测试覆盖字段优先级与边界）。
    static func parseExtra(_ extra: [String: Any]) -> Sub2QuotaSnapshot? {
        func stringVal(_ key: String) -> String? {
            guard let raw = extra[key] else { return nil }
            if let s = raw as? String {
                let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
                return t.isEmpty ? nil : t
            }
            if let n = raw as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() {
                return n.stringValue
            }
            return nil
        }
        func parseISO(_ stamp: String) -> Double? {
            if let d = (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(stamp))
                ?? (try? Date.ISO8601FormatStyle().parse(stamp)) {
                return d.timeIntervalSince1970
            }
            return nil
        }
        guard let updatedRaw = stringVal("codex_usage_updated_at"),
              let sampledEpoch = parseISO(updatedRaw) else { return nil }

        let primaryMins = stringVal("codex_primary_window_minutes")
        let secondaryMins = stringVal("codex_secondary_window_minutes")

        func buildWindow(targetMins: String,
                         directUsedKey: String,
                         directResetAtKey: String,
                         directResetSecKey: String,
                         maxSeconds: Double) -> Sub2WeeklyQuota? {
            let usedRaw: String? = stringVal(directUsedKey)
                ?? (primaryMins == targetMins ? stringVal("codex_primary_used_percent")
                    : (secondaryMins == targetMins ? stringVal("codex_secondary_used_percent") : nil))
            guard let usedRaw, let usedVal = Double(usedRaw), usedVal.isFinite else { return nil }

            let resetEpoch: Double?
            if let rawResetAt = stringVal(directResetAtKey) {
                if let num = Double(rawResetAt), num.isFinite {
                    resetEpoch = num > 100_000_000_000 ? (num / 1000.0) : num
                } else {
                    resetEpoch = parseISO(rawResetAt)
                }
            } else {
                let secRaw: String? = stringVal(directResetSecKey)
                    ?? (primaryMins == targetMins ? stringVal("codex_primary_reset_after_seconds")
                        : (secondaryMins == targetMins ? stringVal("codex_secondary_reset_after_seconds") : nil))
                if let secRaw, let sec = Double(secRaw), sec.isFinite, sec >= 0, sec <= maxSeconds {
                    resetEpoch = sampledEpoch + sec
                } else {
                    resetEpoch = nil
                }
            }
            guard let resetEpoch else { return nil }
            let clampedUsed = max(0.0, min(100.0, usedVal))
            return Sub2WeeklyQuota(row: "\(clampedUsed)|\(sampledEpoch)|\(resetEpoch)")
        }

        let five = buildWindow(targetMins: "300",
                               directUsedKey: "codex_5h_used_percent",
                               directResetAtKey: "codex_5h_reset_at",
                               directResetSecKey: "codex_5h_reset_after_seconds",
                               maxSeconds: 18_000)
        let week = buildWindow(targetMins: "10080",
                               directUsedKey: "codex_7d_used_percent",
                               directResetAtKey: "codex_7d_reset_at",
                               directResetSecKey: "codex_7d_reset_after_seconds",
                               maxSeconds: 604_800)
        guard five != nil || week != nil else { return nil }
        return Sub2QuotaSnapshot(fiveHour: five, weekly: week)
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

    static func classifyError(error: String?, exitCode: Int32?, stderr: String, stdoutEmpty: Bool) -> Sub2ErrorKind {
        let low = ((error ?? "") + " " + stderr).lowercased()
        if low.contains("timed out") || low.contains("timeout") || low.contains("超时") {
            return .timeout
        }
        if low.contains("permission denied") || low.contains("host key verification failed") || low.contains("authentication failed") {
            return .authFailed
        }
        if low.contains("could not resolve") || low.contains("no route to host") || low.contains("network is unreachable")
            || low.contains("connection refused") || low.contains("connection reset") || low.contains("connection closed") {
            return .hostUnreachable
        }
        if error != nil || (exitCode != nil && exitCode != 0) {
            return .remoteCommandFailed
        }
        return stdoutEmpty ? .noData : .remoteCommandFailed
    }

    static func read(host: String, port: Int? = nil, user: String? = nil) -> Sub2WeeklyQuota? {
        readWindows(host: host, port: port, user: user)?.weekly
    }

    static func readWindows(host: String, port: Int? = nil, user: String? = nil) -> Sub2QuotaSnapshot? {
        readWindowsDetailed(host: host, port: port, user: user).snapshot
    }

    static func readWindowsDetailed(host: String, port: Int? = nil, user: String? = nil) -> Sub2FetchResult {
        let remote = "timeout 12 docker exec -e 'PGOPTIONS=-c default_transaction_read_only=on -c statement_timeout=4000' sub2api-postgres psql -U sub2api -d sub2api -XqAt -v ON_ERROR_STOP=1 -c \"\(querySQL)\""
        guard let args = sshArguments(host: host, port: port, user: user, remoteCommand: remote) else {
            return Sub2FetchResult(snapshot: nil, errorKind: .invalidConfig, stderrSummary: "SSH 配置参数校验未通过")
        }
        let sem = DispatchSemaphore(value: 0)
        let lock = NSLock()
        var outcome: AgyQuotaSource.RunResult?
        AgyQuotaSource.runBounded(executable: "/usr/bin/ssh", arguments: args, timeout: 15, maxBytes: 64 * 1024) { res in
            lock.lock(); outcome = res; lock.unlock()
            sem.signal()
        }
        guard sem.wait(timeout: .now() + 18) == .success else {
            return Sub2FetchResult(snapshot: nil, errorKind: .timeout, stderrSummary: "等待远端命令返回超时")
        }
        lock.lock(); let res = outcome; lock.unlock()
        guard let res else {
            return Sub2FetchResult(snapshot: nil, errorKind: .remoteCommandFailed, stderrSummary: nil)
        }
        var sensitives: [String] = [host]
        if let user, !user.isEmpty { sensitives.append(user) }
        if let port { sensitives.append(String(port)) }
        let rawStderr = res.stderrText
        let sanitizedStderr = App.sanitizeLogSummary(rawStderr, sensitiveLiterals: sensitives)
        let summaryOrNil = sanitizedStderr.isEmpty ? nil : sanitizedStderr

        if res.error == nil, res.exitCode == 0, let output = String(data: res.data, encoding: .utf8) {
            if let snap = parseWindows(output: output) {
                return Sub2FetchResult(snapshot: snap, errorKind: nil, stderrSummary: nil)
            }
            let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
            return Sub2FetchResult(snapshot: nil, errorKind: trimmed.isEmpty ? .noData : .remoteCommandFailed, stderrSummary: summaryOrNil)
        }
        let kind = classifyError(error: res.error, exitCode: res.exitCode, stderr: rawStderr, stdoutEmpty: res.data.isEmpty)
        return Sub2FetchResult(snapshot: nil, errorKind: kind, stderrSummary: summaryOrNil ?? res.error)
    }

    var cacheRow: String { "\(used)|\(sampledAt.timeIntervalSince1970)|\(resetsAt.timeIntervalSince1970)" }

    /// 新周期（重置时间推进超过 90 秒）或非 0 有效读数直接采纳；
    /// 仅对首次 `0%` 或同周期内突降为 `0%` 做双样本防抖，避免低频流量长期卡在「等上游确认额度」。
    func needsConfirmation(after previous: Self?, pending: Self?) -> Bool {
        if used > 0 { return false }
        if let previous {
            if previous.used <= 0
                || sampledAt >= previous.resetsAt
                || resetsAt > previous.resetsAt.addingTimeInterval(90) {
                return false
            }
        }
        guard let pending, sampledAt > pending.sampledAt,
              abs(resetsAt.timeIntervalSince(pending.resetsAt)) < 90,
              used >= pending.used else { return true }
        return false
    }

    static func displayPercent(for sample: Sub2WeeklyQuota) -> Int {
        let clampedUsed = max(0.0, min(100.0, sample.used))
        if clampedUsed <= 0 { return 100 }
        if clampedUsed >= 100 { return 0 }
        let left = (100.0 - clampedUsed) / 100.0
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
        let stamp = MenuQuotaWindow.formatConfirmedTime(primarySample.sampledAt, now: now)
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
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

import Darwin
import Foundation

/// sub2 在单次上游请求后同时记下的 5 小时与 7 天窗口快照。
struct Sub2QuotaSnapshot: Equatable {
    let fiveHour: Sub2WeeklyQuota?
    let weekly: Sub2WeeklyQuota?
    /// 远端选定账号的非敏感纯数字标识（用于同连接切换账号时隔离双窗缓存，绝不含邮箱/凭据/主机）
    let accountId: String?

    init(fiveHour: Sub2WeeklyQuota?, weekly: Sub2WeeklyQuota?, accountId: String? = nil) {
        self.fiveHour = fiveHour
        self.weekly = weekly
        self.accountId = accountId
    }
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
    /// 纯白名单结构化错误分类（用于写入日志；绝不携带任何原始或脱敏后的子进程输出文本）
    let errorCategory: SubprocessErrorCategory?
    let exitCode: Int32?
    let durationMs: Int

    init(snapshot: Sub2QuotaSnapshot?,
         errorKind: Sub2ErrorKind?,
         errorCategory: SubprocessErrorCategory? = nil,
         exitCode: Int32? = nil,
         durationMs: Int = 0) {
        self.snapshot = snapshot
        self.errorKind = errorKind
        self.errorCategory = errorCategory
        self.exitCode = exitCode
        self.durationMs = durationMs
    }
}

/// sub2 在上游请求后记下的单个速率限制窗口（5 小时或 7 天复用同一结构）。
struct Sub2WeeklyQuota: Equatable {
    static let maxValidEpochSeconds: Double = 8_640_000_000_000

    /// 严格公历 ISO-8601 时间戳正则（无反斜杠、校验大小月与闰年 2/29、合法时分秒及 `Z` / `±00:00..±14:00` 合法时区），
    /// 在 PostgreSQL `::timestamptz` 强转前兜底，防止单条脏数据或 `+23:59` 非法时区令整条 SQL 报错。
    static let strictISOTimestampRegex =
        "^((19[7-9][0-9]|2[0-9]{3})-((0[13578]|1[02])-(0[1-9]|[12][0-9]|3[01])|(0[469]|11)-(0[1-9]|[12][0-9]|30)|02-(0[1-9]|1[0-9]|2[0-8]))|(19(7[26]|8[048]|9[26])|2[0-9](0[48]|[2468][048]|[13579][26])|2[048]00)-02-29)[T ]([01][0-9]|2[0-3]):[0-5][0-9]:[0-5][0-9]([.][0-9]{1,9})?(Z|[+-]((0[0-9]|1[0-3]):?[0-5][0-9]|14:?00))?$"

    /// 百分比数值正则（限制整数与小数位数，防超长数字强转 `double precision` / `numeric` 溢出报错）
    static let strictPercentNumberRegex = "^-?[0-9]{1,6}([.][0-9]{1,12})?$"
    /// Unix 秒/毫秒时间戳正则（限制 1~15 位整数，防 400 位超长整数强转溢出）
    static let strictEpochNumberRegex = "^[0-9]{1,15}([.][0-9]{1,6})?$"
    /// 剩余重置秒数正则（限制 1~9 位非负整数，防超长整数强转溢出）
    static let strictDurationNumberRegex = "^[0-9]{1,9}([.][0-9]{1,6})?$"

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

    /// 校验远端选定账号的非敏感纯数字标识（仅允许 ASCII 数字 `0-9`，绝不接受邮箱/主机/凭据等文本）。
    static func validatedAccountId(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 32,
              trimmed.unicodeScalars.allSatisfy({ $0.value >= 0x30 && $0.value <= 0x39 }) else {
            return nil
        }
        return trimmed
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

    // MARK: 健壮的只读 SQL 查询
    // - 先对所有活跃可调度 OpenAI 候选账号逐行计算经过完整校验（合法 sampled_at、合法 used_percent、合法 reset_at 且 reset_at >= sampled_at）的 valid_5h / valid_7d
    // - 过滤掉双窗全无效的残缺账号（WHERE valid_5h IS NOT NULL OR valid_7d IS NOT NULL），再按完整度优先级 + 最新采样时间 + id 确定性 LIMIT 1，保持双窗同源
    // - 所有 `::timestamptz` 与 `::double precision` 强转前均先通过单分支 CASE + 严格长度/范围正则校验，避开 PG AND 不短路与超长数字/非法时区报错
    // - 5 小时与 7 天双窗口独立解析、字段级回退（300: direct -> primary -> secondary；10080: direct -> secondary -> primary），与 Swift `parseExtra` 优先级完全一致

    static let querySQL: String = """
        WITH candidates AS (
          SELECT id,
                 extra,
                 CASE
                   WHEN extra->>'codex_usage_updated_at' ~ '\(strictISOTimestampRegex)'
                   THEN extract(epoch FROM (extra->>'codex_usage_updated_at')::timestamptz)
                 END AS sampled_epoch
            FROM accounts
           WHERE platform='openai' AND deleted_at IS NULL AND status='active' AND schedulable=true
        ),
        raw_win AS (
          SELECT c.id,
                 w.minutes,
                 c.sampled_epoch,
                 COALESCE(
                   CASE WHEN w.direct_used ~ '\(strictPercentNumberRegex)' THEN w.direct_used END,
                   CASE WHEN w.fb1_used ~ '\(strictPercentNumberRegex)' THEN w.fb1_used END,
                   CASE WHEN w.fb2_used ~ '\(strictPercentNumberRegex)' THEN w.fb2_used END
                 ) AS used,
                 CASE
                   WHEN w.direct_reset_at ~ '\(strictEpochNumberRegex)' THEN
                     CASE WHEN w.direct_reset_at::double precision > 100000000000
                          THEN w.direct_reset_at::double precision / 1000.0
                          ELSE w.direct_reset_at::double precision END
                   WHEN w.direct_reset_at ~ '\(strictISOTimestampRegex)' THEN
                     extract(epoch FROM w.direct_reset_at::timestamptz)
                 END AS direct_reset_epoch,
                 CASE WHEN w.direct_sec ~ '\(strictDurationNumberRegex)' THEN w.direct_sec::double precision END AS direct_sec_num,
                 CASE WHEN w.fb1_sec ~ '\(strictDurationNumberRegex)' THEN w.fb1_sec::double precision END AS fb1_sec_num,
                 CASE WHEN w.fb2_sec ~ '\(strictDurationNumberRegex)' THEN w.fb2_sec::double precision END AS fb2_sec_num,
                 w.max_sec
            FROM candidates c CROSS JOIN LATERAL (VALUES
              ('300',
               c.extra->>'codex_5h_used_percent',
               CASE WHEN c.extra->>'codex_primary_window_minutes'='300' THEN c.extra->>'codex_primary_used_percent' END,
               CASE WHEN c.extra->>'codex_secondary_window_minutes'='300' THEN c.extra->>'codex_secondary_used_percent' END,
               c.extra->>'codex_5h_reset_at',
               c.extra->>'codex_5h_reset_after_seconds',
               CASE WHEN c.extra->>'codex_primary_window_minutes'='300' THEN c.extra->>'codex_primary_reset_after_seconds' END,
               CASE WHEN c.extra->>'codex_secondary_window_minutes'='300' THEN c.extra->>'codex_secondary_reset_after_seconds' END,
               18000.0),
              ('10080',
               c.extra->>'codex_7d_used_percent',
               CASE WHEN c.extra->>'codex_secondary_window_minutes'='10080' THEN c.extra->>'codex_secondary_used_percent' END,
               CASE WHEN c.extra->>'codex_primary_window_minutes'='10080' THEN c.extra->>'codex_primary_used_percent' END,
               c.extra->>'codex_7d_reset_at',
               c.extra->>'codex_7d_reset_after_seconds',
               CASE WHEN c.extra->>'codex_secondary_window_minutes'='10080' THEN c.extra->>'codex_secondary_reset_after_seconds' END,
               CASE WHEN c.extra->>'codex_primary_window_minutes'='10080' THEN c.extra->>'codex_primary_reset_after_seconds' END,
               604800.0)
            ) AS w(minutes, direct_used, fb1_used, fb2_used, direct_reset_at, direct_sec, fb1_sec, fb2_sec, max_sec)
           WHERE c.sampled_epoch IS NOT NULL
             AND c.sampled_epoch > 0
             AND c.sampled_epoch <= 8640000000000.0
             AND c.sampled_epoch <= extract(epoch FROM (NOW() + INTERVAL '60 seconds'))
        ),
        resolved_win AS (
          SELECT id,
                 minutes,
                 used,
                 sampled_epoch,
                 CASE
                   WHEN direct_reset_epoch IS NOT NULL
                    AND direct_reset_epoch >= sampled_epoch
                    AND direct_reset_epoch <= 8640000000000.0
                   THEN direct_reset_epoch
                   ELSE sampled_epoch + COALESCE(
                     CASE WHEN direct_sec_num BETWEEN 0 AND max_sec THEN direct_sec_num END,
                     CASE WHEN fb1_sec_num BETWEEN 0 AND max_sec THEN fb1_sec_num END,
                     CASE WHEN fb2_sec_num BETWEEN 0 AND max_sec THEN fb2_sec_num END
                   )
                 END AS reset_epoch
            FROM raw_win
           WHERE used IS NOT NULL
        ),
        valid_win AS (
          SELECT id, minutes, used, sampled_epoch, reset_epoch
            FROM resolved_win
           WHERE reset_epoch IS NOT NULL
             AND reset_epoch >= sampled_epoch
             AND reset_epoch <= 8640000000000.0
        ),
        acct_summary AS (
          SELECT id,
                 MAX(sampled_epoch) AS sampled_epoch,
                 MAX(CASE WHEN minutes='300' THEN used END) AS valid_5h,
                 MAX(CASE WHEN minutes='10080' THEN used END) AS valid_7d
            FROM valid_win
           GROUP BY id
        ),
        picked AS (
          SELECT id
            FROM acct_summary
           WHERE valid_5h IS NOT NULL OR valid_7d IS NOT NULL
           ORDER BY
             CASE
               WHEN valid_5h IS NOT NULL AND valid_7d IS NOT NULL THEN 0
               WHEN valid_7d IS NOT NULL THEN 1
               ELSE 2
             END ASC,
             sampled_epoch DESC NULLS LAST,
             id ASC
           LIMIT 1
        )
        SELECT v.minutes, v.used, v.sampled_epoch, v.reset_epoch, v.id
          FROM valid_win v
          JOIN picked p ON p.id = v.id
         ORDER BY CASE WHEN v.minutes='300' THEN 0 ELSE 1 END ASC
        """

    /// 纯 Swift 解析 `accounts.extra` 字典（与 `querySQL` 优先级与字段级回退口径 100% 一致）：
    /// - 5h 与 7d 彼此独立校验、独立回退、独立产出；
    /// - 当某窗口直接字段缺失、格式非法或 `reset_at < sampledAt` 时，自动按优先级回退到 `reset_after_seconds` / `primary` / `secondary`；
    /// - 单窗口异常或过期绝不拖累另一个有效窗口。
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
        func finiteDouble(_ key: String) -> Double? {
            guard let raw = stringVal(key), let v = Double(raw), v.isFinite else { return nil }
            return v
        }
        func parseISO(_ stamp: String) -> Double? {
            if let d = (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(stamp))
                ?? (try? Date.ISO8601FormatStyle().parse(stamp)) {
                return d.timeIntervalSince1970
            }
            return nil
        }
        guard let updatedRaw = stringVal("codex_usage_updated_at"),
              let sampledEpoch = parseISO(updatedRaw),
              sampledEpoch.isFinite, sampledEpoch > 0, sampledEpoch <= maxValidEpochSeconds else { return nil }

        let primaryMins = stringVal("codex_primary_window_minutes")
        let secondaryMins = stringVal("codex_secondary_window_minutes")

        func buildWindow(targetMins: String,
                         directUsedKey: String,
                         directResetAtKey: String,
                         directResetSecKey: String,
                         preferSecondaryFallback: Bool,
                         maxSeconds: Double) -> Sub2WeeklyQuota? {
            let fallbackSlots: [(mins: String?, usedKey: String, secKey: String)] = preferSecondaryFallback
                ? [
                    (secondaryMins, "codex_secondary_used_percent", "codex_secondary_reset_after_seconds"),
                    (primaryMins, "codex_primary_used_percent", "codex_primary_reset_after_seconds")
                ]
                : [
                    (primaryMins, "codex_primary_used_percent", "codex_primary_reset_after_seconds"),
                    (secondaryMins, "codex_secondary_used_percent", "codex_secondary_reset_after_seconds")
                ]

            // 1. used_percent：优先直接字段，直接字段缺失或非法时回退匹配窗口的 primary/secondary
            var resolvedUsed = finiteDouble(directUsedKey)
            if resolvedUsed == nil {
                for slot in fallbackSlots where slot.mins == targetMins {
                    if let v = finiteDouble(slot.usedKey) {
                        resolvedUsed = v
                        break
                    }
                }
            }
            guard let usedVal = resolvedUsed else { return nil }

            // 2. resetEpoch：优先直接 reset_at（须合法且 >= sampledEpoch）；无效或过期时自动回退至 reset_after_seconds（直接 -> primary/secondary）
            var resolvedResetEpoch: Double? = nil
            if let rawResetAt = stringVal(directResetAtKey) {
                let candidate: Double?
                if let num = Double(rawResetAt), num.isFinite {
                    candidate = num > 100_000_000_000 ? (num / 1000.0) : num
                } else {
                    candidate = parseISO(rawResetAt)
                }
                if let candidate,
                   candidate.isFinite,
                   candidate >= sampledEpoch,
                   candidate <= maxValidEpochSeconds {
                    resolvedResetEpoch = candidate
                }
            }
            if resolvedResetEpoch == nil {
                let secCandidates: [Double?] = [finiteDouble(directResetSecKey)]
                    + fallbackSlots.compactMap { slot in
                        slot.mins == targetMins ? finiteDouble(slot.secKey) : nil
                    }
                for candidate in secCandidates {
                    if let sec = candidate, sec.isFinite, sec >= 0, sec <= maxSeconds {
                        let epoch = sampledEpoch + sec
                        if epoch.isFinite && epoch >= sampledEpoch && epoch <= maxValidEpochSeconds {
                            resolvedResetEpoch = epoch
                            break
                        }
                    }
                }
            }
            guard let resetEpoch = resolvedResetEpoch else { return nil }
            let clampedUsed = max(0.0, min(100.0, usedVal))
            return Sub2WeeklyQuota(row: "\(clampedUsed)|\(sampledEpoch)|\(resetEpoch)")
        }

        let five = buildWindow(targetMins: "300",
                               directUsedKey: "codex_5h_used_percent",
                               directResetAtKey: "codex_5h_reset_at",
                               directResetSecKey: "codex_5h_reset_after_seconds",
                               preferSecondaryFallback: false,
                               maxSeconds: 18_000)
        let week = buildWindow(targetMins: "10080",
                               directUsedKey: "codex_7d_used_percent",
                               directResetAtKey: "codex_7d_reset_at",
                               directResetSecKey: "codex_7d_reset_after_seconds",
                               preferSecondaryFallback: true,
                               maxSeconds: 604_800)
        guard five != nil || week != nil else { return nil }
        return Sub2QuotaSnapshot(fiveHour: five, weekly: week)
    }

    /// 解析 `minutes|used|sampled|reset[|accountId]` 多行查询结果，5 小时（300）与本周（10080）彼此独立解析：
    /// - 单行异常、过期（`reset < sampled`）或重复仅使对应窗口失效，绝不吞掉另一正常窗口；
    /// - 若包含第 5 列非敏感数字账号 `id`，仅接受纯数字；若同一快照内多行账号 `id` 不一致则整体拒收以防跨号混拼；
    /// - 当 `requireAccountId == true` 时（例如 `querySQL` 固定输出 5 列场景），严格拒收无 `accountId` 的匿名 4 列结果。
    static func parseWindows(output: String, requireAccountId: Bool = false) -> Sub2QuotaSnapshot? {
        let lines = output.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !lines.isEmpty else { return nil }
        var fiveHour: Sub2WeeklyQuota?
        var weekly: Sub2WeeklyQuota?
        var fiveHourAmbiguous = false
        var weeklyAmbiguous = false
        var hasSeenAccount = false
        var seenAccountId: String?

        for line in lines {
            let fields = line.split(separator: "|", omittingEmptySubsequences: false)
            guard fields.count == 4 || fields.count == 5 else { continue }
            let lineAccountId: String?
            if fields.count == 5 {
                guard let aid = validatedAccountId(String(fields[4])) else { continue }
                lineAccountId = aid
            } else {
                guard !requireAccountId else { return nil }
                lineAccountId = nil
            }
            let minutes = String(fields[0]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard minutes == "300" || minutes == "10080" else { continue }
            let row = "\(fields[1])|\(fields[2])|\(fields[3])"
            guard let parsed = Sub2WeeklyQuota(row: row) else { continue }
            if hasSeenAccount {
                if seenAccountId != lineAccountId { return nil }
            } else {
                hasSeenAccount = true
                seenAccountId = lineAccountId
            }
            switch minutes {
            case "300":
                if fiveHour != nil || fiveHourAmbiguous {
                    fiveHour = nil
                    fiveHourAmbiguous = true
                } else {
                    fiveHour = parsed
                }
            case "10080":
                if weekly != nil || weeklyAmbiguous {
                    weekly = nil
                    weeklyAmbiguous = true
                } else {
                    weekly = parsed
                }
            default:
                continue
            }
        }
        guard fiveHour != nil || weekly != nil else { return nil }
        return Sub2QuotaSnapshot(fiveHour: fiveHour, weekly: weekly, accountId: seenAccountId)
    }

    static func classifyError(error: String?, exitCode: Int32?, stderr: String, stdoutEmpty: Bool) -> Sub2ErrorKind {
        let low = ((error ?? "") + " " + stderr).lowercased()
        if low.contains("timed out") || low.contains("timeout") || low.contains("超时") {
            return .timeout
        }
        if low.contains("permission denied") || low.contains("host key verification failed") || low.contains("authentication failed") {
            return .authFailed
        }
        if low.contains("could not resolve") || low.contains("nodename nor servname")
            || low.contains("no route to host") || low.contains("network is unreachable")
            || low.contains("connection refused") || low.contains("connection reset") || low.contains("connection closed") {
            return .hostUnreachable
        }
        if error != nil || (exitCode != nil && exitCode != 0) {
            return .remoteCommandFailed
        }
        return stdoutEmpty ? .noData : .remoteCommandFailed
    }

    /// 仅在内存中把子进程错误与 stderr 映射为固定白名单日志枚举（严禁输出任何原始字符）。
    static func classifyErrorCategory(error: String?,
                                      exitCode: Int32?,
                                      stderr: String,
                                      stdoutEmpty: Bool,
                                      parseFailed: Bool = false) -> SubprocessErrorCategory {
        let low = ((error ?? "") + " " + stderr).lowercased()
        if low.contains("timed out") || low.contains("timeout") || low.contains("超时") {
            return .sshTimeout
        }
        if low.contains("permission denied") || low.contains("host key verification failed") || low.contains("authentication failed") {
            return .sshAuthFailed
        }
        if low.contains("connection refused") {
            return .sshConnectionRefused
        }
        if low.contains("could not resolve") || low.contains("nodename nor servname") {
            return .sshHostUnresolved
        }
        if low.contains("no route to host") || low.contains("network is unreachable")
            || low.contains("connection reset") || low.contains("connection closed") {
            return .sshNetworkUnreachable
        }
        if low.contains("psql:") || low.contains("postgresql") || low.contains("sqlstate")
            || low.contains("statement timeout") || low.contains("syntax error")
            || low.contains("docker") {
            return .psqlQueryFailed
        }
        if error != nil {
            return .processLaunchFailed
        }
        if let exitCode, exitCode != 0 {
            return .nonzeroExit
        }
        if parseFailed {
            return .invalidOutput
        }
        return stdoutEmpty ? .noData : .unknownError
    }

    static func read(host: String, port: Int? = nil, user: String? = nil) -> Sub2WeeklyQuota? {
        readWindows(host: host, port: port, user: user)?.weekly
    }

    static func readWindows(host: String, port: Int? = nil, user: String? = nil) -> Sub2QuotaSnapshot? {
        readWindowsDetailed(host: host, port: port, user: user).snapshot
    }

    static func readWindowsDetailed(host: String, port: Int? = nil, user: String? = nil) -> Sub2FetchResult {
        let started = Date()
        let remote = "timeout 12 docker exec -e 'PGOPTIONS=-c default_transaction_read_only=on -c statement_timeout=4000' sub2api-postgres psql -U sub2api -d sub2api -XqAt -v ON_ERROR_STOP=1 -c \"\(querySQL)\""
        guard let args = sshArguments(host: host, port: port, user: user, remoteCommand: remote) else {
            return Sub2FetchResult(snapshot: nil, errorKind: .invalidConfig, errorCategory: .invalidConfig, exitCode: nil, durationMs: 0)
        }
        let sem = DispatchSemaphore(value: 0)
        let lock = NSLock()
        var outcome: AgyQuotaSource.RunResult?
        AgyQuotaSource.runBounded(executable: "/usr/bin/ssh", arguments: args, timeout: 15, maxBytes: 64 * 1024) { res in
            lock.lock(); outcome = res; lock.unlock()
            sem.signal()
        }
        guard sem.wait(timeout: .now() + 18) == .success else {
            let ms = Int(Date().timeIntervalSince(started) * 1000)
            return Sub2FetchResult(snapshot: nil, errorKind: .timeout, errorCategory: .processTimeout, exitCode: nil, durationMs: ms)
        }
        let ms = Int(Date().timeIntervalSince(started) * 1000)
        lock.lock(); let res = outcome; lock.unlock()
        guard let res else {
            return Sub2FetchResult(snapshot: nil, errorKind: .remoteCommandFailed, errorCategory: .unknownError, exitCode: nil, durationMs: ms)
        }
        // stderr 仅在内存中匹配分类，绝不传出或落盘
        let rawStderr = res.stderrText

        if res.error == nil, res.exitCode == 0, let output = String(data: res.data, encoding: .utf8) {
            if let snap = parseWindows(output: output, requireAccountId: true) {
                return Sub2FetchResult(snapshot: snap, errorKind: nil, errorCategory: nil, exitCode: 0, durationMs: ms)
            }
            let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
            let isEmpty = trimmed.isEmpty
            return Sub2FetchResult(
                snapshot: nil,
                errorKind: isEmpty ? .noData : .remoteCommandFailed,
                errorCategory: isEmpty ? .noData : .invalidOutput,
                exitCode: 0,
                durationMs: ms
            )
        }
        let kind = classifyError(error: res.error, exitCode: res.exitCode, stderr: rawStderr, stdoutEmpty: res.data.isEmpty)
        let category = classifyErrorCategory(error: res.error, exitCode: res.exitCode, stderr: rawStderr, stdoutEmpty: res.data.isEmpty)
        return Sub2FetchResult(snapshot: nil, errorKind: kind, errorCategory: category, exitCode: res.exitCode, durationMs: ms)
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
        // 已过重置时刻的样本：额度已过重置点，本地推算回满（100%），严格保留真实 sampledAt，不伪造成重置时刻采样
        func roll(_ s: Sub2WeeklyQuota?, period: TimeInterval) -> (sample: Sub2WeeklyQuota?, rolled: Bool) {
            guard let s else { return (nil, false) }
            if s.resetsAt > now { return (s, false) }
            var next = s.resetsAt.timeIntervalSince1970 + period
            while next <= now.timeIntervalSince1970 { next += period }
            return (Sub2WeeklyQuota(row: "0|\(s.sampledAt.timeIntervalSince1970)|\(next)"), true)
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
        let note: String
        if primaryRolled {
            note = primaryWarning.map { "已过重置点，待刷新确认（\($0) · 上次采样 \(stamp)）" }
                ?? "已过重置点，待刷新确认 · 上次采样 \(stamp)"
        } else {
            note = primaryWarning.map { "\($0) · 上次采样 \(stamp)" } ?? "采样 \(stamp) · 同步 \(fmt.string(from: now))"
        }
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

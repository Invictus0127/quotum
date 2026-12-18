import Foundation

@main
struct WeeklyQuotaTest {
    static func main() {
        // 1. needsConfirmation：新周期与非 0 有效读数直接采纳；同周期突降 0% 与首次 0% 做双样本防抖
        let last = Sub2WeeklyQuota(row: "35|1000|2000")!
        let zero = Sub2WeeklyQuota(row: "0|1100|2002")!
        let repeated = Sub2WeeklyQuota(row: "0|1100|2002")!
        let confirmed = Sub2WeeklyQuota(row: "0|1160|2000")!
        let advancedCycle = Sub2WeeklyQuota(row: "0|1160|4000")!
        let newWeek = Sub2WeeklyQuota(row: "0|2001|606801")!
        let nonZeroDrop = Sub2WeeklyQuota(row: "12.5|1100|2000")!

        precondition(zero.needsConfirmation(after: last, pending: nil))
        precondition(repeated.needsConfirmation(after: last, pending: zero))
        precondition(!confirmed.needsConfirmation(after: last, pending: zero))
        precondition(!advancedCycle.needsConfirmation(after: last, pending: nil))
        precondition(!newWeek.needsConfirmation(after: last, pending: nil))
        precondition(!nonZeroDrop.needsConfirmation(after: last, pending: nil))
        precondition(!nonZeroDrop.needsConfirmation(after: nil, pending: nil))
        precondition(zero.needsConfirmation(after: nil, pending: nil))
        precondition(Sub2WeeklyQuota(row: "35|1000|2000\n0|1000|2000") == nil)

        // 2. reset_after_seconds == 0（reset == sampled）、浮点解析与百分比 [0, 100] 夹紧
        let zeroReset = Sub2WeeklyQuota(row: "100|1000.5|1000.5")
        precondition(zeroReset != nil && zeroReset!.used == 100 && zeroReset!.resetsAt == zeroReset!.sampledAt)
        let overUsed = Sub2WeeklyQuota(row: "118.4|1000|2000")!
        precondition(overUsed.used == 100 && Sub2WeeklyQuota.displayPercent(for: overUsed) == 0)
        let underUsed = Sub2WeeklyQuota(row: "-5.2|1000|2000")!
        precondition(underUsed.used == 0 && Sub2WeeklyQuota.displayPercent(for: underUsed) == 100)

        // 3. badge 显示与诚实过期推算（不篡改 sampledAt 为 resetsAt，明确提示已过重置点待确认）
        let now = Date(timeIntervalSince1970: 1150)
        let held = Sub2WeeklyQuota.badge(last, warning: "等待上游确认额度", now: now)
        precondition(held["text"] as? String == "上次剩余 65%")
        let fractional = Sub2WeeklyQuota(row: "0.1|1100|2000")!
        let display = Sub2WeeklyQuota.badge(fractional, warning: nil, now: now)
        precondition(display["text"] as? String == "本周剩余 99%")
        precondition((display["bars"] as? [[String: Any]])?.first?["left"] as? Double == 0.99)
        let expired = Sub2WeeklyQuota.badge(last, warning: nil, now: newWeek.sampledAt)
        precondition(expired["text"] as? String == "上次剩余 100%")
        precondition(expired["stale"] as? Bool == true)
        let expiredNote = expired["note"] as? String ?? ""
        let expectedRealStamp = MenuQuotaWindow.formatConfirmedTime(last.sampledAt, now: newWeek.sampledAt)
        precondition(expiredNote.contains("已过重置点，待刷新确认") && expiredNote.contains(expectedRealStamp),
                     "rolled-over badge note must be honest and keep real sampledAt, got: \(expiredNote)")
        let neverSampled = Sub2WeeklyQuota.badge(nil, warning: nil, now: now)
        precondition(neverSampled["text"] as? String == "本周待同步")
        let full = Sub2WeeklyQuota.badge(newWeek, warning: nil, now: newWeek.sampledAt)
        precondition(full["text"] as? String == "本周剩余 100%")

        // 4. 5 小时 + 本周双窗口独立解析（Blocker 4：单窗口异常/过期/重复不得拖累另一正常窗口）
        let bothOut = "300|100|1000|15306\n10080|16.4|1000|602106.5\n"
        let snap = Sub2WeeklyQuota.parseWindows(output: bothOut)!
        precondition(snap.fiveHour?.used == 100 && snap.weekly?.used == 16.4)
        precondition(Sub2WeeklyQuota.displayPercent(for: snap.fiveHour!) == 0)
        precondition(Sub2WeeklyQuota.displayPercent(for: snap.weekly!) == 84)
        let bothBadge = Sub2WeeklyQuota.badge(fiveHour: snap.fiveHour, weekly: snap.weekly, fiveWarning: nil, weeklyWarning: nil, now: Date(timeIntervalSince1970: 1100))
        let bothBars = bothBadge["bars"] as? [[String: Any]] ?? []
        precondition(bothBars.count == 2)
        precondition(bothBars[0]["label"] as? String == "5小时剩余" && bothBars[0]["left"] as? Double == 0.0)
        precondition(bothBars[1]["label"] as? String == "本周剩余" && bothBars[1]["left"] as? Double == 0.84)
        precondition(bothBadge["low"] as? Bool == true)
        precondition(Sub2WeeklyQuota.parseWindows(output: "300|10|1000|2000\n300|20|1000|2000\n") == nil)
        precondition(Sub2WeeklyQuota.parseWindows(output: "999|10|1000|2000\n") == nil)
        precondition(Sub2WeeklyQuota(row: "10|1000|1e30") == nil)

        // Blocker 4 回归：5h 过期（reset < sampled）但 7d 正常 -> 保留 7d
        let fiveExpiredWeekOk = Sub2WeeklyQuota.parseWindows(output: "300|25|2000|1500\n10080|32|2000|602000\n")!
        precondition(fiveExpiredWeekOk.fiveHour == nil && fiveExpiredWeekOk.weekly?.used == 32)
        // 7d 过期（reset < sampled）但 5h 正常 -> 保留 5h
        let weekExpiredFiveOk = Sub2WeeklyQuota.parseWindows(output: "300|40|2000|18000\n10080|32|2000|1999\n")!
        precondition(weekExpiredFiveOk.fiveHour?.used == 40 && weekExpiredFiveOk.weekly == nil)
        // 5h 行格式损坏或重复，但 7d 正常 -> 仅作废 5h，保留 7d
        let corruptFiveWeekOk = Sub2WeeklyQuota.parseWindows(output: "300|NaN|2000\n10080|18|2000|500000\n")!
        precondition(corruptFiveWeekOk.fiveHour == nil && corruptFiveWeekOk.weekly?.used == 18)
        let dupFiveWeekOk = Sub2WeeklyQuota.parseWindows(output: "300|10|1000|2000\n300|20|1000|2000\n10080|27|1000|500000\n")!
        precondition(dupFiveWeekOk.fiveHour == nil && dupFiveWeekOk.weekly?.used == 27)
        // 含未知周期行 + 正常 7d -> 跳过未知行，保留 7d
        let unknownAndWeek = Sub2WeeklyQuota.parseWindows(output: "999|10|1000|2000\n10080|45|1000|500000\n")!
        precondition(unknownAndWeek.fiveHour == nil && unknownAndWeek.weekly?.used == 45 && unknownAndWeek.accountId == nil)

        // R3：5 列带非敏感纯数字账号 ID 输出解析与防跨号混拼校验
        precondition(Sub2WeeklyQuota.validatedAccountId("42") == "42")
        precondition(Sub2WeeklyQuota.validatedAccountId(" 10086 ") == "10086")
        precondition(Sub2WeeklyQuota.validatedAccountId("") == nil)
        precondition(Sub2WeeklyQuota.validatedAccountId("-1") == nil)
        precondition(Sub2WeeklyQuota.validatedAccountId("user@example.com") == nil)
        precondition(Sub2WeeklyQuota.validatedAccountId("acct_123") == nil)
        precondition(Sub2WeeklyQuota.validatedAccountId(String(repeating: "9", count: 33)) == nil)

        let snapWithId = Sub2WeeklyQuota.parseWindows(output: "300|22|1000|15000|101\n10080|48|1000|600000|101\n")!
        precondition(snapWithId.accountId == "101" && snapWithId.fiveHour?.used == 22 && snapWithId.weekly?.used == 48)
        // 同快照两行 accountId 冲突 -> 整体拒收，绝不混拼
        precondition(Sub2WeeklyQuota.parseWindows(output: "300|22|1000|15000|101\n10080|48|1000|600000|202\n") == nil)
        // 混合 4 列与 5 列输出 -> 整体拒收
        precondition(Sub2WeeklyQuota.parseWindows(output: "300|22|1000|15000\n10080|48|1000|600000|101\n") == nil)
        // 非纯数字敏感文本作第 5 列 -> 该行忽略，绝不污染 accountId
        let badIdOneLine = Sub2WeeklyQuota.parseWindows(output: "300|22|1000|15000|secret@example.com\n10080|48|1000|600000|101\n")!
        precondition(badIdOneLine.fiveHour == nil && badIdOneLine.weekly?.used == 48 && badIdOneLine.accountId == "101")
        // requireAccountId == true 时严格拒收匿名 4 列结果（单窗/双窗/混拼），仅接受带合法数字第 5 列
        precondition(Sub2WeeklyQuota.parseWindows(output: "300|22|1000|15000\n", requireAccountId: true) == nil)
        precondition(Sub2WeeklyQuota.parseWindows(output: "300|22|1000|15000\n10080|48|1000|600000\n", requireAccountId: true) == nil)
        precondition(Sub2WeeklyQuota.parseWindows(output: "300|22|1000|15000\n10080|48|1000|600000|42\n", requireAccountId: true) == nil)
        let reqIdOk = Sub2WeeklyQuota.parseWindows(output: "300|22|1000|15000|42\n10080|48|1000|600000|42\n", requireAccountId: true)!
        precondition(reqIdOk.accountId == "42" && reqIdOk.fiveHour?.used == 22 && reqIdOk.weekly?.used == 48)

        // 5. SSH host / user / port 校验与防参数注入（绝不硬编码 -p 22 或 root@，始终含 -- 分隔符）
        precondition(Sub2WeeklyQuota.validatedHost("my-vps_01.example.com") == "my-vps_01.example.com")
        precondition(Sub2WeeklyQuota.validatedHost("198.51.100.10") == "198.51.100.10")
        precondition(Sub2WeeklyQuota.validatedHost("2001:db8::1") == "2001:db8::1")
        precondition(Sub2WeeklyQuota.validatedHost("-oProxyCommand=id") == nil)
        precondition(Sub2WeeklyQuota.validatedHost("host name") == nil)
        precondition(Sub2WeeklyQuota.validatedHost("user@host") == nil)
        precondition(Sub2WeeklyQuota.validatedHost("host;rm -rf /") == nil)
        precondition(Sub2WeeklyQuota.validatedHost("") == nil)

        precondition(Sub2WeeklyQuota.validatedUser("deploy_1") == "deploy_1")
        precondition(Sub2WeeklyQuota.validatedUser("-baduser") == nil)
        precondition(Sub2WeeklyQuota.validatedUser("user@host") == nil)
        precondition(Sub2WeeklyQuota.isValidUserInput(""))
        precondition(!Sub2WeeklyQuota.isValidUserInput("-o"))

        precondition(Sub2WeeklyQuota.validatedPort("2222") == 2222)
        precondition(Sub2WeeklyQuota.validatedPort("0") == nil)
        precondition(Sub2WeeklyQuota.validatedPort("65536") == nil)
        precondition(Sub2WeeklyQuota.validatedPort("abc") == nil)
        precondition(Sub2WeeklyQuota.validatedPort("") == nil)
        precondition(Sub2WeeklyQuota.isValidPortInput(""))
        precondition(Sub2WeeklyQuota.isValidPortInput("443"))
        precondition(!Sub2WeeklyQuota.isValidPortInput("-22"))

        let defaultArgs = Sub2WeeklyQuota.sshArguments(host: "vps-alias", port: nil, user: nil, remoteCommand: "echo ok")!
        precondition(!defaultArgs.contains("-p"))
        precondition(!defaultArgs.contains(where: { $0.contains("root@") }))
        let dashIdx = defaultArgs.firstIndex(of: "--")!
        precondition(defaultArgs[dashIdx + 1] == "vps-alias")
        precondition(defaultArgs[dashIdx + 2] == "echo ok")

        let customArgs = Sub2WeeklyQuota.sshArguments(host: "example.test", port: 2222, user: "ops", remoteCommand: "echo ok")!
        let pIdx = customArgs.firstIndex(of: "-p")!
        precondition(customArgs[pIdx + 1] == "2222")
        let customDashIdx = customArgs.firstIndex(of: "--")!
        precondition(customArgs[customDashIdx + 1] == "ops@example.test")

        precondition(Sub2WeeklyQuota.sshArguments(host: "-oProxyCommand=sh", port: nil, user: nil, remoteCommand: "id") == nil)
        precondition(Sub2WeeklyQuota.sshArguments(host: "example.test", port: 0, user: nil, remoteCommand: "id") == nil)
        precondition(Sub2WeeklyQuota.sshArguments(host: "example.test", port: 2222, user: "-root", remoteCommand: "id") == nil)

        // 6. SQL 选号健壮性（先逐候选算 valid_5h/valid_7d，过滤双窗全无效账号后再 LIMIT 1）、严格 ISO 时区与数值长度正则及 accounts.extra 字段级独立回退
        let sql = Sub2WeeklyQuota.querySQL
        precondition(!sql.contains("id=1"))
        precondition(!sql.contains("\\"), "querySQL should avoid backslashes so double-quoted SSH psql -c stays shell-safe")
        precondition(sql.contains("WITH candidates AS"))
        precondition(sql.contains("platform='openai'"))
        precondition(sql.contains("status='active'"))
        precondition(sql.contains("schedulable=true"))
        precondition(sql.contains("AS valid_5h"))
        precondition(sql.contains("AS valid_7d"))
        precondition(sql.contains("WHERE valid_5h IS NOT NULL OR valid_7d IS NOT NULL"))
        precondition(sql.contains("LIMIT 1"))
        precondition(sql.contains("JOIN picked"))
        precondition(sql.contains("NULLS LAST"))
        precondition(sql.contains("codex_5h_used_percent"))
        precondition(sql.contains("codex_5h_reset_at"))
        precondition(sql.contains("codex_7d_used_percent"))
        precondition(sql.contains("codex_7d_reset_at"))
        precondition(sql.contains("codex_primary_used_percent"))
        precondition(sql.contains("codex_secondary_used_percent"))
        precondition(sql.contains("BETWEEN 0 AND"))
        precondition(sql.contains("NOW() + INTERVAL '60 seconds'"), "R2: querySQL must exclude future >60s samples")
        precondition(sql.contains("SELECT v.minutes, v.used, v.sampled_epoch, v.reset_epoch, v.id"), "R3: querySQL must emit non-sensitive numeric account id")
        precondition(sql.contains(Sub2WeeklyQuota.strictISOTimestampRegex))
        precondition(sql.contains(Sub2WeeklyQuota.strictPercentNumberRegex))
        precondition(sql.contains(Sub2WeeklyQuota.strictEpochNumberRegex))
        precondition(sql.contains(Sub2WeeklyQuota.strictDurationNumberRegex))

        // 严格公历 ISO 正则单测：合法时间与合法时区（Z / ±00:00..±14:00）通过，非法日期/非法时区全部拦截
        let isoRegex = try! NSRegularExpression(pattern: Sub2WeeklyQuota.strictISOTimestampRegex)
        func matchesISO(_ s: String) -> Bool {
            isoRegex.firstMatch(in: s, range: NSRange(s.startIndex..<s.endIndex, in: s)) != nil
        }
        precondition(matchesISO("2026-12-17T09:00:00Z"))
        precondition(matchesISO("2026-12-17T09:00:00.123456+08:00"))
        precondition(matchesISO("2026-12-17 09:00:00-0500"))
        precondition(matchesISO("2026-12-17T09:00:00+13:59"))
        precondition(matchesISO("2026-12-17T09:00:00-13:59"))
        precondition(matchesISO("2026-12-17T09:00:00+14:00"))
        precondition(matchesISO("2026-12-17T09:00:00-14:00"))
        precondition(matchesISO("2026-12-17T09:00:00+1400"))
        precondition(matchesISO("2024-02-29T23:59:59Z")) // 闰年 2/29
        precondition(matchesISO("2000-02-29T00:00:00Z")) // 整四百年闰年 2/29
        precondition(!matchesISO("2026-12-17T09:00:00+14:01")) // 超出 +14:00 边界拒绝
        precondition(!matchesISO("2026-12-17T09:00:00+14:59")) // 超出 +14:00 边界拒绝
        precondition(!matchesISO("2026-12-17T09:00:00+15:00")) // 非法时区拒绝
        precondition(!matchesISO("2026-12-17T09:00:00+23:59")) // 非法时区 +23:59 拒绝
        precondition(!matchesISO("2026-12-17T09:00:00-23:59")) // 非法时区 -23:59 拒绝
        precondition(!matchesISO("2026-02-29T00:00:00Z")) // 非闰年 2/29 拒绝
        precondition(!matchesISO("2100-02-29T00:00:00Z")) // 非闰年 2100 拒绝
        precondition(!matchesISO("2026-04-31T00:00:00Z")) // 4 月无 31 日
        precondition(!matchesISO("2026-99-99T00:00:00Z")) // 非法月日
        precondition(!matchesISO("2026-12-17T25:00:00Z")) // 非法小时
        precondition(!matchesISO("2026-12-17 garbage"))   // 脏后缀
        precondition(!matchesISO("0000-01-01T00:00:00Z")) // 年份越界

        // 数值字符串长度上限正则单测（防 400 位超长数字强转 double precision / numeric 溢出报错）
        let pctRegex = try! NSRegularExpression(pattern: Sub2WeeklyQuota.strictPercentNumberRegex)
        let epochRegex = try! NSRegularExpression(pattern: Sub2WeeklyQuota.strictEpochNumberRegex)
        let durRegex = try! NSRegularExpression(pattern: Sub2WeeklyQuota.strictDurationNumberRegex)
        func matches(_ re: NSRegularExpression, _ s: String) -> Bool {
            re.firstMatch(in: s, range: NSRange(s.startIndex..<s.endIndex, in: s)) != nil
        }
        let big400 = String(repeating: "9", count: 400)
        precondition(matches(pctRegex, "0") && matches(pctRegex, "-5.2") && matches(pctRegex, "118.456789"))
        precondition(!matches(pctRegex, big400) && !matches(pctRegex, "1234567") && !matches(pctRegex, "NaN"))
        precondition(matches(epochRegex, "1765962000") && matches(epochRegex, "1765962000000") && matches(epochRegex, "1765962000.5"))
        precondition(!matches(epochRegex, big400) && !matches(epochRegex, "1234567890123456") && !matches(epochRegex, "-100"))
        precondition(matches(durRegex, "0") && matches(durRegex, "18000") && matches(durRegex, "604800.5"))
        precondition(!matches(durRegex, big400) && !matches(durRegex, "1234567890") && !matches(durRegex, "-1"))

        // 优先读 codex_5h_* / codex_7d_*
        let directExtra: [String: Any] = [
            "codex_usage_updated_at": "2026-12-17T09:00:00Z",
            "codex_5h_used_percent": "15.5",
            "codex_5h_reset_at": "2026-12-17T12:00:00Z",
            "codex_7d_used_percent": "54",
            "codex_7d_reset_at": "2026-12-19T05:23:00Z",
            "codex_primary_window_minutes": "300",
            "codex_primary_used_percent": "99",
            "codex_secondary_window_minutes": "10080",
            "codex_secondary_used_percent": "99"
        ]
        let directSnap = Sub2WeeklyQuota.parseExtra(directExtra)!
        precondition(directSnap.fiveHour?.used == 15.5)
        precondition(directSnap.weekly?.used == 54)

        // 兜底兼容 primary / secondary + reset_after_seconds == 0 与浮点秒数
        let fallbackExtra: [String: Any] = [
            "codex_usage_updated_at": "2026-12-17T09:00:00Z",
            "codex_primary_window_minutes": "300",
            "codex_primary_used_percent": "105",
            "codex_primary_reset_after_seconds": "0",
            "codex_secondary_window_minutes": "10080",
            "codex_secondary_used_percent": "22.5",
            "codex_secondary_reset_after_seconds": "12345.5"
        ]
        let fbSnap = Sub2WeeklyQuota.parseExtra(fallbackExtra)!
        precondition(fbSnap.fiveHour?.used == 100)
        precondition(fbSnap.fiveHour?.resetsAt == fbSnap.fiveHour?.sampledAt)
        precondition(fbSnap.weekly?.used == 22.5)
        precondition(abs(fbSnap.weekly!.resetsAt.timeIntervalSince(fbSnap.weekly!.sampledAt) - 12345.5) < 0.01)

        // Blocker 4 回归：单窗口字段级回退（direct used 非法 / direct reset_at 无效或早于 sampledAt -> 回退 primary/secondary + reset_after_seconds）
        let fieldFallbackExtra: [String: Any] = [
            "codex_usage_updated_at": "2026-12-17T09:00:00Z",
            "codex_5h_used_percent": "not-a-number",
            "codex_5h_reset_at": "2026-12-17T08:00:00Z", // 早于 sampledAt -> 视为无效并回退
            "codex_primary_window_minutes": "300",
            "codex_primary_used_percent": "33",
            "codex_primary_reset_after_seconds": "7200",
            "codex_7d_used_percent": "42",
            "codex_7d_reset_at": "bad-timestamp", // 非法格式 -> 回退至 secondary reset_after_seconds
            "codex_secondary_window_minutes": "10080",
            "codex_secondary_reset_after_seconds": "86400"
        ]
        let ffSnap = Sub2WeeklyQuota.parseExtra(fieldFallbackExtra)!
        precondition(ffSnap.fiveHour?.used == 33)
        precondition(abs(ffSnap.fiveHour!.resetsAt.timeIntervalSince(ffSnap.fiveHour!.sampledAt) - 7200) < 0.01)
        precondition(ffSnap.weekly?.used == 42)
        precondition(abs(ffSnap.weekly!.resetsAt.timeIntervalSince(ffSnap.weekly!.sampledAt) - 86400) < 0.01)

        // Blocker 4 回归：5h 彻底过期且无可用回退时，7d 仍照常产出
        let partialExtra: [String: Any] = [
            "codex_usage_updated_at": "2026-12-17T09:00:00Z",
            "codex_5h_used_percent": "50",
            "codex_5h_reset_at": "2026-12-17T07:00:00Z", // resetsAt < sampledAt，无回退
            "codex_7d_used_percent": "20",
            "codex_7d_reset_at": "2026-12-20T09:00:00Z"
        ]
        let partialSnap = Sub2WeeklyQuota.parseExtra(partialExtra)!
        precondition(partialSnap.fiveHour == nil && partialSnap.weekly?.used == 20)

        // Risk 4 回归：统一 SQL 与 Swift 窗口优先级（7d 优先 secondary 再 primary；5h 优先 primary 再 secondary）
        let prioExtra: [String: Any] = [
            "codex_usage_updated_at": "2026-12-17T09:00:00Z",
            "codex_primary_window_minutes": "10080",
            "codex_primary_used_percent": "11",
            "codex_primary_reset_after_seconds": "1000",
            "codex_secondary_window_minutes": "10080",
            "codex_secondary_used_percent": "77",
            "codex_secondary_reset_after_seconds": "2000"
        ]
        let prioSnap = Sub2WeeklyQuota.parseExtra(prioExtra)!
        precondition(prioSnap.weekly?.used == 77, "7d fallback priority must check secondary before primary to match SQL")

        // 7. 错误分类与纯白名单日志枚举（Blocker 1）
        precondition(Sub2WeeklyQuota.classifyError(error: "同步超时", exitCode: nil, stderr: "", stdoutEmpty: true) == .timeout)
        precondition(Sub2WeeklyQuota.classifyError(error: nil, exitCode: 255, stderr: "Connection timed out during banner exchange", stdoutEmpty: true) == .timeout)
        precondition(Sub2WeeklyQuota.classifyError(error: nil, exitCode: 255, stderr: "Permission denied (publickey).", stdoutEmpty: true) == .authFailed)
        precondition(Sub2WeeklyQuota.classifyError(error: nil, exitCode: 255, stderr: "ssh: Could not resolve hostname example", stdoutEmpty: true) == .hostUnreachable)
        precondition(Sub2WeeklyQuota.classifyError(error: nil, exitCode: 0, stderr: "", stdoutEmpty: true) == .noData)

        let secretStderr = #"{"access_token":"tok_json_secret_999"} Authorization: Basic dXNlcjpwYXNzMTIz Cookie: sid=aaa_secret; csrf=bbb_secret; session=ccc_secret "#
        precondition(Sub2WeeklyQuota.classifyErrorCategory(error: nil, exitCode: 255, stderr: secretStderr + "Connection timed out", stdoutEmpty: true) == .sshTimeout)
        precondition(Sub2WeeklyQuota.classifyErrorCategory(error: nil, exitCode: 255, stderr: secretStderr + "Permission denied (publickey)", stdoutEmpty: true) == .sshAuthFailed)
        precondition(Sub2WeeklyQuota.classifyErrorCategory(error: nil, exitCode: 255, stderr: secretStderr + "Connection refused", stdoutEmpty: true) == .sshConnectionRefused)
        precondition(Sub2WeeklyQuota.classifyErrorCategory(error: nil, exitCode: 255, stderr: secretStderr + "Could not resolve hostname hidden-host", stdoutEmpty: true) == .sshHostUnresolved)
        precondition(Sub2WeeklyQuota.classifyErrorCategory(error: nil, exitCode: 1, stderr: secretStderr + "psql: error: syntax error", stdoutEmpty: true) == .psqlQueryFailed)
        precondition(Sub2WeeklyQuota.classifyErrorCategory(error: nil, exitCode: 2, stderr: secretStderr, stdoutEmpty: true) == .nonzeroExit)
        precondition(Sub2WeeklyQuota.classifyErrorCategory(error: nil, exitCode: 0, stderr: secretStderr, stdoutEmpty: false, parseFailed: true) == .invalidOutput)

        print("PASS weekly & 5h independent parsing, field fallback, SSH anti-injection, SQL/ISO regex safety, honest rollover & whitelist error classification")
    }
}

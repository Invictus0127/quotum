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
        // 重置时间已推进超过 90 秒的新周期（如重置卡或提前滚窗）直接采纳
        precondition(!advancedCycle.needsConfirmation(after: last, pending: nil))
        precondition(!newWeek.needsConfirmation(after: last, pending: nil))
        // 非 0 有效读数直接采纳，不卡死在等上游确认
        precondition(!nonZeroDrop.needsConfirmation(after: last, pending: nil))
        precondition(!nonZeroDrop.needsConfirmation(after: nil, pending: nil))
        // 首次 0% 仍需双样本确认
        precondition(zero.needsConfirmation(after: nil, pending: nil))
        precondition(Sub2WeeklyQuota(row: "35|1000|2000\n0|1000|2000") == nil)

        // 2. reset_after_seconds == 0（reset == sampled）、浮点解析与百分比 [0, 100] 夹紧
        let zeroReset = Sub2WeeklyQuota(row: "100|1000.5|1000.5")
        precondition(zeroReset != nil && zeroReset!.used == 100 && zeroReset!.resetsAt == zeroReset!.sampledAt)
        let overUsed = Sub2WeeklyQuota(row: "118.4|1000|2000")!
        precondition(overUsed.used == 100 && Sub2WeeklyQuota.displayPercent(for: overUsed) == 0)
        let underUsed = Sub2WeeklyQuota(row: "-5.2|1000|2000")!
        precondition(underUsed.used == 0 && Sub2WeeklyQuota.displayPercent(for: underUsed) == 100)

        // 3. badge 显示与跨天时间校验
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
        let neverSampled = Sub2WeeklyQuota.badge(nil, warning: nil, now: now)
        precondition(neverSampled["text"] as? String == "本周待同步")
        let full = Sub2WeeklyQuota.badge(newWeek, warning: nil, now: newWeek.sampledAt)
        precondition(full["text"] as? String == "本周剩余 100%")

        // 4. 5 小时 + 本周双窗口输出解析与边界校验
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

        // 未填端口/用户时：不含 -p、不含 root@、含 -- 分隔符
        let defaultArgs = Sub2WeeklyQuota.sshArguments(host: "vps-alias", port: nil, user: nil, remoteCommand: "echo ok")!
        precondition(!defaultArgs.contains("-p"))
        precondition(!defaultArgs.contains(where: { $0.contains("root@") }))
        let dashIdx = defaultArgs.firstIndex(of: "--")!
        precondition(defaultArgs[dashIdx + 1] == "vps-alias")
        precondition(defaultArgs[dashIdx + 2] == "echo ok")

        // 显式填端口与用户时：带 -p <port> 与 <user>@<host>
        let customArgs = Sub2WeeklyQuota.sshArguments(host: "example.test", port: 2222, user: "ops", remoteCommand: "echo ok")!
        let pIdx = customArgs.firstIndex(of: "-p")!
        precondition(customArgs[pIdx + 1] == "2222")
        let customDashIdx = customArgs.firstIndex(of: "--")!
        precondition(customArgs[customDashIdx + 1] == "ops@example.test")

        // 非法参数拒绝构造
        precondition(Sub2WeeklyQuota.sshArguments(host: "-oProxyCommand=sh", port: nil, user: nil, remoteCommand: "id") == nil)
        precondition(Sub2WeeklyQuota.sshArguments(host: "example.test", port: 0, user: nil, remoteCommand: "id") == nil)
        precondition(Sub2WeeklyQuota.sshArguments(host: "example.test", port: 2222, user: "-root", remoteCommand: "id") == nil)

        // 6. SQL 与 accounts.extra 字段优先级兼容校验
        let sql = Sub2WeeklyQuota.querySQL
        precondition(!sql.contains("id=1"))
        precondition(sql.contains("platform='openai'"))
        precondition(sql.contains("status='active'"))
        precondition(sql.contains("schedulable=true"))
        precondition(sql.contains("codex_5h_used_percent"))
        precondition(sql.contains("codex_5h_reset_at"))
        precondition(sql.contains("codex_7d_used_percent"))
        precondition(sql.contains("codex_7d_reset_at"))
        precondition(sql.contains("codex_primary_used_percent"))
        precondition(sql.contains("codex_secondary_used_percent"))
        precondition(sql.contains("BETWEEN 0 AND"))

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
        precondition(fbSnap.fiveHour?.used == 100) // clamped from 105
        precondition(fbSnap.fiveHour?.resetsAt == fbSnap.fiveHour?.sampledAt) // 0 seconds accepted
        precondition(fbSnap.weekly?.used == 22.5)
        precondition(abs(fbSnap.weekly!.resetsAt.timeIntervalSince(fbSnap.weekly!.sampledAt) - 12345.5) < 0.01)

        // 7. 错误分类校验
        precondition(Sub2WeeklyQuota.classifyError(error: "同步超时", exitCode: nil, stderr: "", stdoutEmpty: true) == .timeout)
        precondition(Sub2WeeklyQuota.classifyError(error: nil, exitCode: 255, stderr: "Connection timed out during banner exchange", stdoutEmpty: true) == .timeout)
        precondition(Sub2WeeklyQuota.classifyError(error: nil, exitCode: 255, stderr: "Permission denied (publickey).", stdoutEmpty: true) == .authFailed)
        precondition(Sub2WeeklyQuota.classifyError(error: nil, exitCode: 255, stderr: "ssh: Could not resolve hostname example", stdoutEmpty: true) == .hostUnreachable)
        precondition(Sub2WeeklyQuota.classifyError(error: nil, exitCode: 0, stderr: "", stdoutEmpty: true) == .noData)

        print("PASS weekly & 5h samples, SSH anti-injection, SQL/field compat, reset_after_seconds>=0, needsConfirmation, clamping & error classification")
    }
}

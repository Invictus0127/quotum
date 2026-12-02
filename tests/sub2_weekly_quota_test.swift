import Foundation

@main
struct WeeklyQuotaTest {
    static func main() {
        let last = Sub2WeeklyQuota(row: "35|1000|2000")!
        let zero = Sub2WeeklyQuota(row: "0|1100|2002")!
        let repeated = Sub2WeeklyQuota(row: "0|1100|2002")!
        let confirmed = Sub2WeeklyQuota(row: "0|1160|2000")!
        let otherCycle = Sub2WeeklyQuota(row: "0|1160|4000")!
        let newWeek = Sub2WeeklyQuota(row: "0|2001|606801")!
        precondition(zero.needsConfirmation(after: last, pending: nil))
        precondition(repeated.needsConfirmation(after: last, pending: zero))
        precondition(otherCycle.needsConfirmation(after: last, pending: zero))
        precondition(!confirmed.needsConfirmation(after: last, pending: zero))
        precondition(!newWeek.needsConfirmation(after: last, pending: nil))
        precondition(zero.needsConfirmation(after: nil, pending: nil))
        precondition(Sub2WeeklyQuota(row: "35|1000|2000\n0|1000|2000") == nil)
        let now = Date(timeIntervalSince1970: 1150)
        let held = Sub2WeeklyQuota.badge(last, warning: "等上游确认额度", now: now)
        precondition(held["text"] as? String == "上次剩余 65%")
        let fractional = Sub2WeeklyQuota(row: "0.1|1100|2000")!
        let display = Sub2WeeklyQuota.badge(fractional, warning: nil, now: now)
        precondition(display["text"] as? String == "本周剩余 99%")
        precondition((display["bars"] as? [[String: Any]])?.first?["left"] as? Double == 0.99)
        let expired = Sub2WeeklyQuota.badge(last, warning: nil, now: newWeek.sampledAt)
        // 过了重置时刻：额度已回满，按「上次剩余 100%」继续显示，不退回待同步
        precondition(expired["text"] as? String == "上次剩余 100%")
        precondition(expired["stale"] as? Bool == true)
        let neverSampled = Sub2WeeklyQuota.badge(nil, warning: nil, now: now)
        precondition(neverSampled["text"] as? String == "本周待同步")
        let full = Sub2WeeklyQuota.badge(newWeek, warning: nil, now: newWeek.sampledAt)
        precondition(full["text"] as? String == "本周剩余 100%")

        // 5 小时 + 本周双窗口解析与边界校验
        let bothOut = "300|100|1000|15306\n10080|16|1000|602106\n"
        let snap = Sub2WeeklyQuota.parseWindows(output: bothOut)!
        precondition(snap.fiveHour?.used == 100 && snap.weekly?.used == 16)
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

        print("PASS weekly & 5h samples, transient zero, distinct observations, real reset and badge rounding")
    }
}

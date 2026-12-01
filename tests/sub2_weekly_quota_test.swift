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
        precondition(expired["text"] as? String == "本周待同步")
        let full = Sub2WeeklyQuota.badge(newWeek, warning: nil, now: newWeek.sampledAt)
        precondition(full["text"] as? String == "本周剩余 100%")
        print("PASS weekly samples, transient zero, distinct observations, real reset and badge rounding")
    }
}

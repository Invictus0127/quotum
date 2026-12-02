import Foundation

enum MenuQuotaProvider: Equatable {
    case gemini
    case claude
    case gpt
}

struct MenuQuotaBarItem: Equatable {
    let provider: MenuQuotaProvider
    /// `nil` 表示该品牌开关已开启但暂缺有效读数（顶部菜单栏固定保留品牌位并显示 `--`，绝不无声消失）
    let percent: Int?
    let stale: Bool
}

enum MenuQuotaWindow: String, CaseIterable {
    case geminiFiveHour = "Gemini 5 小时"
    case geminiWeekly = "Gemini 本周"
    case claudeFiveHour = "Claude 5 小时"
    case claudeWeekly = "Claude 本周"
    case codexFiveHour = "GPT 5 小时"
    case codexWeekly = "GPT 本周"

    var preference: String { isAntigravity ? "agyQuota" : "gptQuota" }

    var provider: MenuQuotaProvider {
        switch self {
        case .geminiFiveHour, .geminiWeekly: return .gemini
        case .claudeFiveHour, .claudeWeekly: return .claude
        case .codexFiveHour, .codexWeekly: return .gpt
        }
    }

    var isAntigravity: Bool {
        switch self {
        case .geminiFiveHour, .geminiWeekly, .claudeFiveHour, .claudeWeekly: return true
        case .codexFiveHour, .codexWeekly: return false
        }
    }

    /// 读数是否仍在当前周期内。无倒计时读数（满额、尚未开始计时）不会因为时间流逝失效，
    /// 只会被新读数覆盖或因账号切换被清空——菜单栏一旦拿到过数就一直显示，不再掉回 `--`。
    func isFresh(_ reading: MenuQuotaReading?, now: Date = Date()) -> Bool {
        guard let reading else { return false }
        if let reset = reading.resetsAt {
            return reset > now
        }
        return true
    }

    func percent(for reading: MenuQuotaReading?, now: Date = Date()) -> Int? {
        guard let reading = reading?.rolledOver(now: now),
              reading.remaining.isFinite, (0...1).contains(reading.remaining) else { return nil }
        return max(0, min(100, Int((reading.remaining * 100).rounded())))
    }

    func resetDescription(for reading: MenuQuotaReading?, now: Date = Date()) -> String? {
        guard let reading = reading?.rolledOver(now: now), let reset = reading.resetsAt else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .autoupdatingCurrent
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.calendar = calendar
        fmt.timeZone = calendar.timeZone
        if calendar.isDate(reset, inSameDayAs: now) {
            fmt.dateFormat = "'今天' HH:mm"
        } else if let tomorrow = calendar.date(byAdding: .day, value: 1, to: now), calendar.isDate(reset, inSameDayAs: tomorrow) {
            fmt.dateFormat = "'明天' HH:mm"
        } else {
            fmt.dateFormat = "M/d HH:mm"
        }
        return fmt.string(from: reset) + " 重置"
    }

    func title(for reading: MenuQuotaReading?, now: Date = Date()) -> String {
        guard let reading = reading?.rolledOver(now: now), let percent = percent(for: reading, now: now) else {
            return "\(rawValue)　待同步"
        }
        let value = "\(rawValue)　\(reading.stale ? "上次 " : "")\(percent)%"
        guard let resetText = resetDescription(for: reading, now: now) else {
            return value
        }
        return "\(value) · \(resetText)"
    }

    /// 顶部菜单栏周额度结构化条目：按 Gemini → Claude（反重力）→ GPT（Sub2/Codex）顺序输出。
    /// 只要对应开关开启，始终保留该品牌图标位置；有效读数展示百分比，暂缺/过期/待确认时以 `nil` 渲染 `--`。
    static func statusBarItems(readings: [MenuQuotaWindow: MenuQuotaReading],
                               enabled: [MenuQuotaWindow],
                               now: Date = Date()) -> [MenuQuotaBarItem] {
        var items: [MenuQuotaBarItem] = []
        let weeklyOrder: [(MenuQuotaWindow, MenuQuotaProvider)] = [
            (.geminiWeekly, .gemini),
            (.claudeWeekly, .claude),
            (.codexWeekly, .gpt)
        ]
        for (window, provider) in weeklyOrder {
            guard enabled.contains(window) else { continue }
            let reading = readings[window]?.rolledOver(now: now)
            let pct = window.percent(for: reading, now: now)
            items.append(MenuQuotaBarItem(provider: provider, percent: pct, stale: pct != nil ? (reading?.stale ?? false) : false))
        }
        return items
    }

    /// 菜单栏顶部纯文本摘要（用于无障碍朗读、Tooltip 与测试校验）：仅展示已开启的周额度，等距平铺无竖线。
    static func statusBarSummary(readings: [MenuQuotaWindow: MenuQuotaReading],
                                 enabled: [MenuQuotaWindow],
                                 now: Date = Date()) -> String {
        let items = statusBarItems(readings: readings, enabled: enabled, now: now)
        return items.map { item -> String in
            let label: String
            switch item.provider {
            case .gemini: label = "Gemini"
            case .claude: label = "Claude"
            case .gpt: label = "GPT"
            }
            let val = item.percent.map { "\($0)%" } ?? "--"
            return "\(label) \(val)"
        }.joined(separator: "  ")
    }
}

struct MenuQuotaReading {
    /// 满额无倒计时读数的后台静默续期阈值（只触发后台补查，不影响显示）
    static let noResetProactiveRefreshAge: TimeInterval = 24 * 60
    let remaining: Double
    let resetsAt: Date?
    var sampledAt: Date = Date()
    var stale: Bool

    /// 已过重置时刻的读数：额度已经回满，转成「100%、无倒计时、待确认」继续显示，而不是清空成 `--`。
    func rolledOver(now: Date) -> MenuQuotaReading {
        guard let reset = resetsAt, reset <= now else { return self }
        return MenuQuotaReading(remaining: 1.0, resetsAt: nil, sampledAt: min(reset, now), stale: true)
    }
}

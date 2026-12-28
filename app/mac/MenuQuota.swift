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

/// 本机 Codex 返回非常规周期窗口（非 5 小时且非本周，如 1 小时 / 24 小时 / 14 天）时的动态条目
struct CodexExtraReading: Equatable {
    let durationMins: Int?
    let reading: MenuQuotaReading

    var title: String {
        if let mins = durationMins, mins > 0 {
            return "GPT \(MenuQuotaWindow.formatDurationLabel(minutes: mins))"
        }
        return "GPT 当前周期"
    }

    func rolledOver(now: Date) -> CodexExtraReading {
        CodexExtraReading(durationMins: durationMins, reading: reading.rolledOver(now: now))
    }
}

enum MenuQuotaWindow: String, CaseIterable {
    case geminiFiveHour = "Gemini 5 小时"
    case geminiWeekly = "Gemini 本周"
    case claudeFiveHour = "Claude 5 小时"
    case claudeWeekly = "Claude 本周"
    case codexFiveHour = "GPT 5 小时"
    case codexWeekly = "GPT 本周"

    /// 固定「5 小时」标签严格精确匹配 300 分钟窗口
    static let fiveHourDurationMins = 300
    /// 固定「本周」标签严格精确匹配 10080 分钟（7 天）窗口
    static let weeklyDurationMins = 10080

    /// 按真实窗口分钟数生成准确中文周期文案，杜绝把 4 小时 / 6 小时 / 24 小时 / 14 天冒充为「5 小时」或「本周」
    static func formatDurationLabel(minutes: Int) -> String {
        guard minutes > 0 else { return "当前周期" }
        if minutes == fiveHourDurationMins { return "5 小时" }
        if minutes == weeklyDurationMins { return "本周" }
        if minutes == 1440 { return "24 小时" }
        if minutes > 1440 && minutes % 1440 == 0 {
            return "\(minutes / 1440) 天"
        }
        if minutes >= 60 && minutes % 60 == 0 {
            return "\(minutes / 60) 小时"
        }
        if minutes > 60 {
            return "\(minutes / 60) 小时 \(minutes % 60) 分钟"
        }
        return "\(minutes) 分钟"
    }

    var preference: String {
        switch self {
        case .geminiFiveHour, .geminiWeekly: return "geminiQuota"
        case .claudeFiveHour, .claudeWeekly: return "claudeQuota"
        case .codexFiveHour, .codexWeekly: return "gptQuota"
        }
    }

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

    /// 兼容历史 `agyQuota` 总开关：若尚未设置独立 `geminiQuota` / `claudeQuota` 键，则无缝回退读取 `agyQuota`。
    func isEnabled(in store: UserDefaults = defaults) -> Bool {
        switch self {
        case .geminiFiveHour, .geminiWeekly:
            if store.object(forKey: "geminiQuota") != nil {
                return store.bool(forKey: "geminiQuota")
            }
            return store.bool(forKey: "agyQuota")
        case .claudeFiveHour, .claudeWeekly:
            if store.object(forKey: "claudeQuota") != nil {
                return store.bool(forKey: "claudeQuota")
            }
            return store.bool(forKey: "agyQuota")
        case .codexFiveHour, .codexWeekly:
            return store.bool(forKey: "gptQuota")
        }
    }

    func displayTitle(for reading: MenuQuotaReading?) -> String {
        if !isAntigravity, let mins = reading?.windowDurationMins, mins > 0 {
            return "GPT \(Self.formatDurationLabel(minutes: mins))"
        }
        return rawValue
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

    static func percentValue(for reading: MenuQuotaReading?, now: Date = Date()) -> Int? {
        guard let reading = reading?.rolledOver(now: now),
              reading.remaining.isFinite else { return nil }
        let clamped = max(0.0, min(1.0, reading.remaining))
        return max(0, min(100, Int((clamped * 100).rounded())))
    }

    func percent(for reading: MenuQuotaReading?, now: Date = Date()) -> Int? {
        Self.percentValue(for: reading, now: now)
    }

    /// 跨天时间格式化：今日显示 `HH:mm`，非今日显示 `MM/dd HH:mm`，避免把几天前的缓存误导成当天读数。
    static func formatConfirmedTime(_ date: Date,
                                    now: Date = Date(),
                                    timeZone: TimeZone = .autoupdatingCurrent) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.calendar = calendar
        fmt.timeZone = timeZone
        fmt.dateFormat = calendar.isDate(date, inSameDayAs: now) ? "HH:mm" : "MM/dd HH:mm"
        return fmt.string(from: date)
    }

    static func formatResetDescription(for reading: MenuQuotaReading?, now: Date = Date()) -> String? {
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

    func resetDescription(for reading: MenuQuotaReading?, now: Date = Date()) -> String? {
        Self.formatResetDescription(for: reading, now: now)
    }

    func title(for reading: MenuQuotaReading?, now: Date = Date()) -> String {
        let label = displayTitle(for: reading)
        guard let reading = reading?.rolledOver(now: now), let percent = percent(for: reading, now: now) else {
            return "\(label)　待同步"
        }
        let value = "\(label)　\(reading.stale ? "上次 " : "")\(percent)%"
        if reading.blockedByWeeklyLimit {
            if let resetText = resetDescription(for: reading, now: now) {
                return "\(value) · 本周已用尽（\(resetText)）"
            }
            return "\(value) · 本周已用尽"
        }
        guard let resetText = resetDescription(for: reading, now: now) else {
            return value
        }
        return "\(value) · \(resetText)"
    }

    /// 顶部菜单栏周额度结构化条目：按 Gemini → Claude（反重力）→ GPT（本机 Codex）顺序输出。
    /// 只要对应开关开启，始终保留该品牌图标位置；仅采纳真正的周窗口读数，暂缺/过期/非周周期时以 `nil` 渲染 `--`。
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
            let rawReading = readings[window]
            if window == .codexWeekly,
               let mins = rawReading?.windowDurationMins,
               mins != weeklyDurationMins {
                items.append(MenuQuotaBarItem(provider: provider, percent: nil, stale: false))
                continue
            }
            let reading = rawReading?.rolledOver(now: now)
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

    /// S-02 修复：菜单栏 Tooltip 与辅助功能朗读摘要，明确区分本地推算满额（待确认）与陈旧历史缓存（上次 xx%），不增加菜单栏视觉宽度。
    static func statusBarAccessibilitySummary(readings: [MenuQuotaWindow: MenuQuotaReading],
                                              enabled: [MenuQuotaWindow],
                                              now: Date = Date()) -> String {
        let weeklyOrder: [(MenuQuotaWindow, String)] = [
            (.geminiWeekly, "Gemini"),
            (.claudeWeekly, "Claude"),
            (.codexWeekly, "GPT")
        ]
        return weeklyOrder.compactMap { window, label -> String? in
            guard enabled.contains(window) else { return nil }
            let rawReading = readings[window]
            if window == .codexWeekly,
               let mins = rawReading?.windowDurationMins,
               mins != weeklyDurationMins {
                return "\(label) --"
            }
            let reading = rawReading?.rolledOver(now: now)
            guard let pct = window.percent(for: reading, now: now) else {
                return "\(label) --"
            }
            if reading?.rolledOverFromReset == true {
                return "\(label) \(pct)%（待确认）"
            }
            if reading?.stale == true {
                return "\(label) 上次 \(pct)%"
            }
            return "\(label) \(pct)%"
        }.joined(separator: "  ")
    }
}

struct MenuQuotaReading: Equatable {
    /// 满额无倒计时读数的后台静默续期阈值（只触发后台补查，不影响显示）
    static let noResetProactiveRefreshAge: TimeInterval = 24 * 60
    /// R2 修复：含倒计时读数的最大新鲜采样年龄（略大于 Powertools 300s 缓存上限），超时后主动触发后台恢复而非空等 15 分钟
    static let staleSampleRefreshAge: TimeInterval = 360
    let remaining: Double
    let resetsAt: Date?
    var sampledAt: Date = Date()
    var stale: Bool
    var windowDurationMins: Int? = nil
    /// `true` 表示当前 100% 满额是由本地跨过 `resetsAt` 自动推算得出，而非上游再次确认
    var rolledOverFromReset: Bool = false
    /// `true` 表示同家族本周额度已耗尽（0%），上游因此将该 5 小时窗口置为 `disabled: true`（受周限额封顶，随周额度重置恢复）
    var blockedByWeeklyLimit: Bool = false

    /// 已过重置时刻的读数：本地推算回满（100%、无倒计时、待刷新确认），
    /// 严禁把 `sampledAt` 篡改为 `resetsAt` 伪装成“上次确认”。
    func rolledOver(now: Date) -> MenuQuotaReading {
        guard let reset = resetsAt, reset <= now else { return self }
        return MenuQuotaReading(
            remaining: 1.0,
            resetsAt: nil,
            sampledAt: sampledAt,
            stale: true,
            windowDurationMins: windowDurationMins,
            rolledOverFromReset: true,
            blockedByWeeklyLimit: false
        )
    }
}

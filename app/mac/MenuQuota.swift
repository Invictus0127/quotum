import Foundation

enum MenuQuotaProvider: Equatable {
    case gemini
    case claude
    case gpt
}

struct MenuQuotaBarItem: Equatable {
    let provider: MenuQuotaProvider
    let percent: Int
    let stale: Bool
}

enum MenuQuotaWindow: String, CaseIterable {
    case geminiFiveHour = "Gemini 5 小时"
    case geminiWeekly = "Gemini 本周"
    case claudeFiveHour = "Claude 5 小时"
    case claudeWeekly = "Claude 本周"
    case codexWeekly = "GPT 本周"

    var preference: String { self == .codexWeekly ? "gptQuota" : "agyQuota" }

    var provider: MenuQuotaProvider {
        switch self {
        case .geminiFiveHour, .geminiWeekly: return .gemini
        case .claudeFiveHour, .claudeWeekly: return .claude
        case .codexWeekly: return .gpt
        }
    }

    var isAntigravity: Bool { self != .codexWeekly }

    func isFresh(_ reading: MenuQuotaReading?, now: Date = Date()) -> Bool {
        guard let reading else { return false }
        if let reset = reading.resetsAt {
            return reset > now
        }
        return now.timeIntervalSince(reading.sampledAt) < MenuQuotaReading.noResetLifetime
    }

    func percent(for reading: MenuQuotaReading?, now: Date = Date()) -> Int? {
        guard let reading, isFresh(reading, now: now),
              reading.remaining.isFinite, (0...1).contains(reading.remaining) else { return nil }
        return max(0, min(100, Int((reading.remaining * 100).rounded())))
    }

    func resetDescription(for reading: MenuQuotaReading?, now: Date = Date()) -> String? {
        guard let reading, isFresh(reading, now: now), let reset = reading.resetsAt else { return nil }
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
        guard let reading, let percent = percent(for: reading, now: now) else {
            return "\(rawValue)　待同步"
        }
        let value = "\(rawValue)　\(reading.stale ? "上次 " : "")\(percent)%"
        guard let resetText = resetDescription(for: reading, now: now) else {
            return value
        }
        return "\(value) · \(resetText)"
    }

    /// 顶部菜单栏周额度结构化条目：按 Gemini → Claude（反重力）→ GPT（Sub2/Codex）顺序输出。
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
            guard enabled.contains(window),
                  let reading = readings[window],
                  let pct = window.percent(for: reading, now: now) else { continue }
            items.append(MenuQuotaBarItem(provider: provider, percent: pct, stale: reading.stale))
        }
        return items
    }

    /// 菜单栏顶部纯文本摘要（用于无障碍朗读、Tooltip 与测试校验）：仅展示三家周额度，等距平铺无竖线。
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
            return "\(label) \(item.percent)%"
        }.joined(separator: "  ")
    }
}

struct MenuQuotaReading {
    static let noResetLifetime: TimeInterval = 30 * 60
    /// 满额无倒计时读数的提前静默续期阈值（到期前 6 分钟后台刷新，避免菜单栏图标闪烁消失）
    static let noResetProactiveRefreshAge: TimeInterval = 24 * 60
    let remaining: Double
    let resetsAt: Date?
    var sampledAt: Date = Date()
    var stale: Bool
}

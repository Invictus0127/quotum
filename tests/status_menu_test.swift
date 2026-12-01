import Cocoa
import Darwin

@main
struct StatusMenuTest {
    @MainActor
    static func main() {
        _ = NSApplication.shared
        func preferences(gemini: Bool, codex: Bool, hidden: Bool) {
            defaults.setVolatileDomain(["agyQuota": gemini, "gptQuota": codex, "userHidden": hidden],
                                       forName: UserDefaults.argumentDomain)
        }
        preferences(gemini: true, codex: true, hidden: true)
        let app = App()
        func titles(full: Bool = false) -> [String] {
            app.buildStatusMenu(full: full).items.map(\.title)
        }
        let initial = titles()
        precondition(initial.prefix(6) == [
            "剩余额度",
            "Gemini 5 小时　待同步",
            "Gemini 本周　待同步",
            "Claude 5 小时　待同步",
            "Claude 本周　待同步",
            "GPT 本周　待同步"
        ])
        precondition(initial.contains("显示桌宠") && !initial.contains("隐藏桌宠"))
        precondition(!initial.contains("读取 Gemini 额度"))
        precondition(titles(full: true).contains("退出 CrossPet"))

        app.updateMenuQuota(.geminiWeekly, remaining: 0)
        app.updateMenuQuota(.geminiFiveHour, remaining: 1)
        app.updateMenuQuota(.claudeWeekly, remaining: 1)
        app.updateMenuQuota(.claudeFiveHour, remaining: 1)
        app.updateMenuQuota(.codexWeekly, remaining: 0.43)
        app.updateMenuQuota(.codexWeekly, remaining: nil, stale: true)
        let sampled = titles()
        precondition(sampled.contains("Gemini 本周　0%"))
        precondition(sampled.contains("Gemini 5 小时　100%"))
        precondition(sampled.contains("Claude 本周　100%"))
        precondition(sampled.contains("GPT 本周　上次 43%"))

        // S2: statusBarItems / statusBarSummary 仅展示三家周额度，等距平铺无竖线，并渲染品牌图标图
        let allItems = MenuQuotaWindow.statusBarItems(readings: app.menuQuotaReadings, enabled: app.enabledQuotaWindows())
        precondition(allItems == [
            MenuQuotaBarItem(provider: .gemini, percent: 0, stale: false),
            MenuQuotaBarItem(provider: .claude, percent: 100, stale: false),
            MenuQuotaBarItem(provider: .gpt, percent: 43, stale: true)
        ])
        let allBar = MenuQuotaWindow.statusBarSummary(readings: app.menuQuotaReadings, enabled: app.enabledQuotaWindows())
        precondition(allBar == "Gemini 0%  Claude 100%  GPT 43%")
        let barImg = QuotaBrandIcons.statusBarImage(items: allItems)
        precondition(barImg != nil && barImg!.size.width > 80 && barImg!.size.height == 18)
        precondition(QuotaBrandIcons.statusBarImage(items: []) == nil)
        // 非法图标尺寸安全兜底
        precondition(QuotaBrandIcons.iconImage(for: .claude, size: 0).size.width == 13)
        precondition(QuotaBrandIcons.iconImage(for: .gemini, size: -5).size.width == 13)
        precondition(QuotaBrandIcons.iconImage(for: .gpt, size: .nan).size.width == 13)

        let agyOnly = MenuQuotaWindow.statusBarSummary(readings: app.menuQuotaReadings, enabled: [.geminiWeekly, .claudeWeekly])
        precondition(agyOnly == "Gemini 0%  Claude 100%")
        let weekOnly = MenuQuotaWindow.statusBarSummary(readings: app.menuQuotaReadings, enabled: [.geminiWeekly])
        precondition(weekOnly == "Gemini 0%")
        let fiveOnly = MenuQuotaWindow.statusBarSummary(readings: app.menuQuotaReadings, enabled: [.geminiFiveHour, .claudeFiveHour])
        precondition(fiveOnly.isEmpty)
        let codexOnly = MenuQuotaWindow.statusBarSummary(readings: app.menuQuotaReadings, enabled: [.codexWeekly])
        precondition(codexOnly == "GPT 43%")

        // R1: 无 reset 的缓存受 noResetLifetime 约束，不会永不过期
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        let noResetReading = MenuQuotaReading(remaining: 0.6, resetsAt: nil, sampledAt: t0, stale: false)
        precondition(MenuQuotaWindow.geminiFiveHour.isFresh(noResetReading, now: t0.addingTimeInterval(600)))
        precondition(!MenuQuotaWindow.geminiFiveHour.isFresh(noResetReading, now: t0.addingTimeInterval(MenuQuotaReading.noResetLifetime)))

        app.updateMenuQuota(.codexWeekly, remaining: 0.43, resetsAt: .distantPast)
        precondition(titles().contains("GPT 本周　待同步"))

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .autoupdatingCurrent
        func localDate(day: Int, hour: Int, minute: Int) -> Date {
            calendar.date(from: DateComponents(year: 2099, month: 11, day: day, hour: hour, minute: minute))!
        }
        let now = localDate(day: 25, hour: 20, minute: 0)
        let cases: [(MenuQuotaWindow, Date, String, String)] = [
            (.geminiWeekly, localDate(day: 30, hour: 9, minute: 8), "11/30 09:08", "11/30 09:08"),
            (.geminiFiveHour, localDate(day: 25, hour: 23, minute: 45), "今天 23:45", "11/25 23:45"),
            (.codexWeekly, localDate(day: 26, hour: 0, minute: 5), "明天 00:05", "11/26 00:05")
        ]
        for (window, reset, relative, absolute) in cases {
            app.updateMenuQuota(window, remaining: 0.43, resetsAt: reset, sampledAt: now, stale: false, now: now)
            let retained = app.menuQuotaReadings[window]
            precondition(window.title(for: retained, now: now) == "\(window.rawValue)　43% · \(relative) 重置")
            precondition(window.title(for: retained, now: reset) == "\(window.rawValue)　待同步")
            precondition(MenuQuotaWindow.statusBarSummary(readings: [window: retained!], enabled: [window], now: reset).isEmpty)
            precondition(titles().contains("\(window.rawValue)　43% · \(absolute) 重置"))
        }
        checkOpenMenuUpdates(app, reset: localDate(day: 26, hour: 0, minute: 5))
        checkGeminiParsingAndValidation()
        checkSingleWindowExpiryAndPopover(now: now, soon: localDate(day: 25, hour: 21, minute: 0), later: localDate(day: 30, hour: 9, minute: 0))
        checkCodexToggleGenerationIsolation()
        checkAgyProcessLifecycle()
        checkAppTurnEndFollowUpAfterTimeout()
        checkHiddenLightweightLifecycle()
        checkPowertoolsCacheAndAgyTickThrottle()

        preferences(gemini: false, codex: true, hidden: false)
        app.updateMenuQuota(.geminiWeekly, remaining: 0.85)
        precondition(app.menuQuotaReadings[.geminiWeekly] == nil)
        precondition(!titles().contains(where: { $0.hasPrefix("Gemini") }))
        let visible = App().buildStatusMenu(full: false)
        precondition(visible.item(withTitle: "隐藏桌宠")?.action == #selector(App.toggleHidden))
        precondition(visible.item(withTitle: "将桌宠带到最前")?.action == #selector(App.bringToFront))
        preferences(gemini: false, codex: false, hidden: false)
        precondition(titles().contains("尚未开启额度显示"))
        print("PASS all quota menu, parser validation, single-window expiry, generation isolation, popover states, and bounded CLI lifecycle tests")
    }

    @MainActor
    static func checkOpenMenuUpdates(_ app: App, reset: Date) {
        let menu = app.buildStatusMenu(full: false)
        let item = NSStatusItem()
        app.statusItem = item
        item.menu = menu
        for window in [MenuQuotaWindow.geminiFiveHour, .geminiWeekly] {
            let row = menu.items.first { $0.identifier?.rawValue == window.rawValue }!
            app.updateMenuQuota(window, remaining: 0.09, resetsAt: reset)
            precondition(row.title == "\(window.rawValue)　9% · 11/26 00:05 重置")
            app.updateMenuQuota(window, remaining: nil, stale: true)
            precondition(row.title == "\(window.rawValue)　上次 9% · 11/26 00:05 重置")
            app.updateMenuQuota(window, remaining: 0.72, resetsAt: reset)
            precondition(row.title == "\(window.rawValue)　72% · 11/26 00:05 重置")
        }
        app.updateMenuQuota(.codexWeekly, remaining: nil, stale: true)
        precondition(menu.item(withTitle: "GPT 本周　上次 43% · 11/26 00:05 重置") != nil)
        menu.delegate?.menuDidClose?(menu)
        precondition(item.menu == nil)
    }

    @MainActor
    static func checkGeminiParsingAndValidation() {
        let whole = "2026-11-25T15:42:01Z"
        let fraction = "2026-11-25T23:42:01.123456789+08:00"
        let epoch = Int(ISO8601DateFormatter().date(from: whole)!.timeIntervalSince1970)
        let buckets: [[String: Any]] = [
            ["window": "5h", "remainingFraction": 0.25, "resetTime": whole],
            ["window": "weekly", "remainingFraction": 0.5, "resetTime": fraction]
        ]
        let summary = App.antigravityParse(["response": ["groups": [["displayName": "Gemini Models", "buckets": buckets]]]])
        let bars = summary?["bars"] as? [[String: Any]] ?? []
        precondition(bars.compactMap { $0["label"] as? String } == ["Gemini 5小时", "Gemini 本周"])
        precondition(bars.compactMap { $0["reset"] as? Int } == [epoch, epoch])

        let zhSummary = App.antigravityParse(["response": ["groups": [["displayName": "Gemini 模型", "buckets": buckets]]]])
        let zhBars = zhSummary?["bars"] as? [[String: Any]] ?? []
        precondition(zhBars.compactMap { $0["label"] as? String } == ["Gemini 5小时", "Gemini 本周"])

        // R10: 显式断言 snake_case 比例值，避免误解析为 0 通过测试
        let cliBuckets: [[String: Any]] = [
            ["window": "weekly", "remaining_fraction": 0.1976, "reset_time": fraction],
            ["window": "5h", "remaining_fraction": 0.7372, "reset_time": whole]
        ]
        let claudeFullBuckets: [[String: Any]] = [
            ["window": "weekly", "remaining_fraction": 1, "reset_time": "1970-01-01T00:00:00Z"],
            ["window": "5h", "remaining_fraction": 1, "reset_time": "1970-01-01T00:00:00Z"]
        ]
        let cliSummary = App.antigravityParse(["status": "SUCCESS", "command": ["name": "usage", "data": ["groups": [
            ["name": "Gemini Models", "buckets": cliBuckets],
            ["name": "Claude and GPT models", "buckets": claudeFullBuckets]
        ]]]])
        let cliBars = cliSummary?["bars"] as? [[String: Any]] ?? []
        precondition(cliBars.compactMap { $0["label"] as? String } == ["Gemini 5小时", "Gemini 本周", "Claude/GPT 5小时", "Claude/GPT 本周"])
        precondition(cliBars[0]["reset"] as? Int == epoch && cliBars[1]["reset"] as? Int == epoch)
        // 1970-01-01T00:00:00Z 满额占位时间必须转为 nil（不写入 reset），避免误判为已过期
        precondition(cliBars[2]["reset"] == nil && cliBars[3]["reset"] == nil)
        precondition(abs((cliBars[0]["left"] as? Double ?? -1) - 0.7372) < 1e-6)
        precondition(abs((cliBars[1]["left"] as? Double ?? -1) - 0.1976) < 1e-6)
        precondition(abs((cliBars[2]["left"] as? Double ?? -1) - 1.0) < 1e-6)
        precondition(abs((cliBars[3]["left"] as? Double ?? -1) - 1.0) < 1e-6)

        // B2: 畸形数值 / 超大浮点 / 布尔 / 字符串 / null 绝不崩溃，也不会误当 0%
        let malformed: [[String: Any]] = [
            ["window": "5h", "remaining_fraction": 1e308, "reset_time": whole],
            ["window": "weekly", "remaining_fraction": -0.5, "reset_time": whole],
            ["window": "5h", "remaining_fraction": 1.5, "reset_time": whole],
            ["window": "weekly", "remaining_fraction": "bad", "reset_time": whole],
            ["window": "5h", "remaining_fraction": true, "reset_time": whole],
            ["window": "weekly", "remaining_fraction": NSNull(), "reset_time": whole]
        ]
        precondition(App.antigravityParse(["command": ["data": ["groups": [["name": "Gemini Models", "buckets": malformed]]]]]) == nil)

        // 1970-01-01T00:00:00Z + 满额才置 nil；非零毫秒（0.5s）、非满额（0.5）或 1999-12-31 均原样保留
        precondition(App.normalizedAntigravityReset(Date(timeIntervalSince1970: 0), remaining: 1.0) == nil)
        precondition(App.normalizedAntigravityReset(Date(timeIntervalSince1970: 0.5), remaining: 1.0) == Date(timeIntervalSince1970: 0.5))
        precondition(App.normalizedAntigravityReset(Date(timeIntervalSince1970: 0), remaining: 0.5) != nil)
        let y1999 = Date(timeIntervalSince1970: 946_598_400)
        precondition(App.normalizedAntigravityReset(y1999, remaining: 1.0) == y1999)
        precondition(App.normalizedAntigravityReset(y1999, remaining: 0.5) == y1999)

        let badLegacy: [String: Any] = ["label": "Gemini Pro", "quotaInfo": ["remainingFraction": 1e308, "resetTime": fraction]]
        precondition(App.antigravityParse(["userStatus": ["cascadeModelConfigData": ["clientModelConfigs": [badLegacy]]]]) == nil)

        let model: [String: Any] = ["label": "Gemini Pro", "quotaInfo": ["remainingFraction": 0.5, "resetTime": fraction]]
        let legacy = App.antigravityParse(["userStatus": ["cascadeModelConfigData": ["clientModelConfigs": [model]]]])
        precondition((legacy?["text"] as? String)?.hasSuffix(" 重置") == true)
    }

    @MainActor
    static func checkSingleWindowExpiryAndPopover(now: Date, soon: Date, later: Date) {
        // R1/R2: 两个 Gemini 窗口中仅 5 小时过期、周额度仍有效
        var toggled = 0
        let view = QuotaPopoverView(onTogglePet: { toggled += 1 }, onOpenSettings: {})
        let partialReadings: [MenuQuotaWindow: MenuQuotaReading] = [
            .geminiFiveHour: MenuQuotaReading(remaining: 0.12, resetsAt: soon, sampledAt: now, stale: false),
            .geminiWeekly: MenuQuotaReading(remaining: 0.20, resetsAt: later, sampledAt: now, stale: false)
        ]
        let afterFiveExpired = soon.addingTimeInterval(1)
        // 顶部摘要仅显示周额度，不展示 5 小时且不受 5 小时过期影响
        precondition(MenuQuotaWindow.statusBarSummary(readings: partialReadings,
                                                      enabled: [.geminiFiveHour, .geminiWeekly],
                                                      now: now) == "Gemini 20%")
        precondition(MenuQuotaWindow.statusBarSummary(readings: partialReadings,
                                                      enabled: [.geminiFiveHour, .geminiWeekly],
                                                      now: afterFiveExpired) == "Gemini 20%")
        // 弹层不可再亮绿点「刚刚更新」，必须诚实标示「部分窗口待同步」
        view.update(windows: [.geminiFiveHour, .geminiWeekly],
                    readings: partialReadings,
                    petHidden: true,
                    agySyncState: .ok,
                    now: afterFiveExpired)
        precondition(view.freshnessLabel.stringValue == "部分窗口待同步")
        precondition(view.togglePetButton.title == "显示桌宠")
        view.togglePetButton.performClick(nil)
        precondition(toggled == 1)

        // 混合新鲜与沿用读数 -> 「部分沿用上次」
        view.update(windows: [.geminiFiveHour, .codexWeekly],
                    readings: [
                        .geminiFiveHour: MenuQuotaReading(remaining: 0.74, resetsAt: later, sampledAt: now, stale: false),
                        .codexWeekly: MenuQuotaReading(remaining: 0.35, resetsAt: later, sampledAt: now.addingTimeInterval(-120), stale: true)
                    ],
                    petHidden: false,
                    agySyncState: .ok,
                    now: now)
        precondition(view.freshnessLabel.stringValue == "部分沿用上次")
        precondition(view.togglePetButton.title == "隐藏桌宠")

        // 全部启用窗口都新鲜且非 stale -> 「刚刚更新」
        view.update(windows: [.geminiFiveHour],
                    readings: [.geminiFiveHour: MenuQuotaReading(remaining: 0.8, resetsAt: later, sampledAt: now, stale: false)],
                    petHidden: false,
                    agySyncState: .ok,
                    now: now)
        precondition(view.freshnessLabel.stringValue == "刚刚更新")

        // R1/R10: 真实调用 purgeExpiredQuotaDisplay 校验发给桌宠网页的载荷——剔除过期的 5 小时，同时保留周额度与 Argon 池
        let app = App()
        defaults.setVolatileDomain(["agyQuota": true, "gptQuota": false, "userHidden": true],
                                   forName: UserDefaults.argumentDomain)
        app.lastAgyRawQuota = [
            "text": "Gemini 5小时 剩余 12% ｜ Argon 本周 剩余 46%",
            "bars": [
                ["label": "Gemini 5小时", "group": "Gemini", "left": 0.12, "reset": Int(soon.timeIntervalSince1970)],
                ["label": "Gemini 本周", "group": "Gemini", "left": 0.20, "reset": Int(later.timeIntervalSince1970)],
                ["label": "Argon 本周", "group": "Argon", "left": 0.46, "reset": Int(later.timeIntervalSince1970)]
            ]
        ]
        app.menuQuotaReadings = partialReadings
        app.purgeExpiredQuotaDisplay(now: afterFiveExpired)
        precondition(app.menuQuotaReadings[.geminiFiveHour] == nil && app.menuQuotaReadings[.geminiWeekly] != nil)
        let sent = app.quotaCode["gemini|setQuota"]?.code ?? ""
        precondition(sent.contains("Gemini 本周") && sent.contains("Argon 本周") && !sent.contains("Gemini 5小时"))

        // 当全部 Gemini 窗口都过期、仅剩 Argon 池时，text 与 bars 均不能残留过期 Gemini 文本
        let afterWeekExpired = later.addingTimeInterval(1)
        app.lastAgyRawQuota = [
            "text": "Gemini 5小时 剩余 12% ｜ Argon 本周 剩余 46%",
            "bars": [
                ["label": "Gemini 5小时", "group": "Gemini", "left": 0.12, "reset": Int(soon.timeIntervalSince1970)],
                ["label": "Gemini 本周", "group": "Gemini", "left": 0.20, "reset": Int(later.timeIntervalSince1970)],
                ["label": "Argon 本周", "group": "Argon", "left": 0.46, "reset": Int(later.addingTimeInterval(3600).timeIntervalSince1970)]
            ]
        ]
        app.purgeExpiredQuotaDisplay(now: afterWeekExpired)
        let sentArgonOnly = app.quotaCode["gemini|setQuota"]?.code ?? ""
        precondition(sentArgonOnly.contains("Argon 本周") && !sentArgonOnly.contains("Gemini"))
        defaults.setVolatileDomain(["agyQuota": true, "gptQuota": true, "userHidden": true],
                                   forName: UserDefaults.argumentDomain)
    }

    @MainActor
    static func checkCodexToggleGenerationIsolation() {
        // R7/R10: 真实调用 toggleGPTQuota() 关掉再打开，验证推进 codexRequestGen、拒收旧回调并登记补偿刷新
        // 注意：argumentDomain 优先级高于 defaults.set，测试写操作时移除该键的 volatile 覆盖
        defaults.setVolatileDomain(["agyQuota": false, "userHidden": true],
                                   forName: UserDefaults.argumentDomain)
        defaults.set(true, forKey: "gptQuota")
        defer {
            defaults.removeObject(forKey: "gptQuota")
            defaults.setVolatileDomain(["agyQuota": true, "gptQuota": true, "userHidden": true],
                                       forName: UserDefaults.argumentDomain)
        }
        let app = App()
        app.codexInFlight = true
        let staleGen = app.codexRequestGen

        app.toggleGPTQuota() // 关
        precondition(!defaults.bool(forKey: "gptQuota"))
        precondition(app.codexRequestGen == staleGen &+ 1)
        app.toggleGPTQuota() // 开（此时旧请求仍在途 -> 登记 codexPendingFollowUp）
        precondition(defaults.bool(forKey: "gptQuota"))
        precondition(app.codexRequestGen == staleGen &+ 2)
        precondition(app.codexPendingFollowUp)

        // 暂不发起真实外部查询，验证旧代次回调被拒收（不污染读数）
        app.codexPendingFollowUp = false
        let fakeWeekly: [String: Any] = ["primary": ["windowDurationMins": 10080, "usedPercent": 80, "resetsAt": Date().addingTimeInterval(3600).timeIntervalSince1970]]
        app.applyCodex(rateLimits: fakeWeekly, error: nil, ms: 100, gen: staleGen)
        precondition(app.menuQuotaReadings[.codexWeekly] == nil)
        precondition(!app.codexInFlight)
    }

    static func waitUntilIdle(timeout: TimeInterval = 5.0) {
        let deadline = Date().addingTimeInterval(timeout)
        while AgyQuotaSource.isBusy && Date() < deadline { usleep(25_000) }
        precondition(!AgyQuotaSource.isBusy, "AgyQuotaSource stayed busy past deadline")
    }

    static func checkAgyProcessLifecycle() {
        let tmp = URL(fileURLWithPath: "/tmp/crosspet-agy-test-\(getpid())", isDirectory: true)
        try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        func makeScript(_ name: String, _ body: String) -> String {
            let url = tmp.appendingPathComponent(name)
            try! ("#!/bin/sh\n" + body + "\n").write(to: url, atomically: true, encoding: .utf8)
            chmod(url.path, 0o755)
            return url.path
        }

        // 1. 正常 JSON 响应
        let okBin = makeScript("ok.sh", #"printf '{"status":"SUCCESS","command":{"name":"usage","data":{"groups":[{"name":"Gemini Models","buckets":[{"window":"5h","remaining_fraction":0.82,"reset_time":"2099-11-25T12:00:00Z"}]}]}}}\n'"#)
        let sem1 = DispatchSemaphore(value: 0)
        var okObj: Any?
        var okErr: String?
        AgyQuotaSource.queryLive(binary: okBin, timeout: 5) { obj, err, _ in okObj = obj; okErr = err; sem1.signal() }
        precondition(sem1.wait(timeout: .now() + 5) == .success)
        precondition(okErr == nil && okObj != nil)
        waitUntilIdle()

        // 2. 非零退出码
        let failBin = makeScript("fail.sh", "exit 2")
        let sem2 = DispatchSemaphore(value: 0)
        var failErr: String?
        AgyQuotaSource.queryLive(binary: failBin, timeout: 5) { _, err, _ in failErr = err; sem2.signal() }
        precondition(sem2.wait(timeout: .now() + 5) == .success)
        precondition(failErr != nil)
        waitUntilIdle()

        // 3. 输出超上限被拦截且完全清理后再进入下一用例
        let bigBin = makeScript("big.sh", "head -c 20000 /dev/zero | tr '\\0' 'a'")
        let sem3 = DispatchSemaphore(value: 0)
        var bigErr: String?
        AgyQuotaSource.queryLive(binary: bigBin, timeout: 5, maxBytes: 4096) { _, err, _ in bigErr = err; sem3.signal() }
        precondition(sem3.wait(timeout: .now() + 5) == .success)
        precondition(bigErr == "额度输出超出上限")
        waitUntilIdle()

        // 4. B1 + R4: 忽略 SIGTERM 的卡死进程：超时报错 + 期间禁止叠加 + SIGKILL 确认进程死亡后 onIdle 恰好触发一次补查
        let pidFile = tmp.appendingPathComponent("hang.pid").path
        let hangBin = makeScript("hang.sh", "trap '' TERM\necho $$ > '\(pidFile)'\nexec /bin/sleep 30")
        let sem4 = DispatchSemaphore(value: 0)
        let semFollowUp = DispatchSemaphore(value: 0)
        let lock = NSLock()
        var hangErr: String?
        var followUpCount = 0
        var followUpObj: Any?

        AgyQuotaSource.queryLive(
            binary: hangBin,
            timeout: 1.5,
            onIdle: {
                lock.lock(); followUpCount += 1; lock.unlock()
                // 在真正退出回收之后立即补查一次正常 CLI，验证不会撞锁且只补查一次
                AgyQuotaSource.queryLive(binary: okBin, timeout: 5) { obj, err, _ in
                    precondition(err == nil && obj != nil)
                    lock.lock(); followUpObj = obj; lock.unlock()
                    semFollowUp.signal()
                }
            }
        ) { _, err, _ in
            hangErr = err
            sem4.signal()
        }
        precondition(sem4.wait(timeout: .now() + 4) == .success)
        precondition(hangErr == "同步超时")

        // 宽限期内进程仍存活，必须拒绝并发叠加
        let semOverlap = DispatchSemaphore(value: 0)
        var overlapErr: String?
        AgyQuotaSource.queryLive(binary: okBin, timeout: 5) { _, err, _ in overlapErr = err; semOverlap.signal() }
        precondition(semOverlap.wait(timeout: .now() + 2) == .success)
        precondition(overlapErr == "上次同步仍在收尾")

        // 等待 SIGKILL 确认退出 -> onIdle 补查完成
        precondition(semFollowUp.wait(timeout: .now() + 6) == .success)
        waitUntilIdle()
        lock.lock()
        let count = followUpCount
        let obj = followUpObj
        lock.unlock()
        precondition(count == 1 && obj != nil)

        // R10: 强制断言 PID 文件存在且进程已真正死亡（严格验证 errno == ESRCH）
        let pidStr = try! String(contentsOfFile: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        let pid = Int32(pidStr) ?? 0
        precondition(pid > 0, "hang.pid missing or invalid")
        errno = 0
        let aliveRes = Darwin.kill(pid, 0)
        precondition(aliveRes != 0 && errno == ESRCH, "hanging child survived SIGKILL cleanup (errno=\(errno))")
    }

    @MainActor
    static func checkAppTurnEndFollowUpAfterTimeout() {
        // R4/R10: 端到端测试 App.refreshAntigravityQuota(.now) 超时宽限期内到达 .turnEnd，
        // 在 SIGKILL 真正退出后通过 onIdle -> consumePendingAgyFollowUp 恰好补查一次并落盘真实读数。
        waitUntilIdle()
        let tmp = URL(fileURLWithPath: "/tmp/crosspet-app-followup-\(getpid())", isDirectory: true)
        try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer {
            unsetenv("CROSSPET_AGY_BIN")
            unsetenv("CROSSPET_POWERTOOLS_QUOTA_DIR")
            AgyQuotaSource.resetCacheForTesting()
            try? FileManager.default.removeItem(at: tmp)
        }

        let countFile = tmp.appendingPathComponent("calls").path
        let scriptURL = tmp.appendingPathComponent("flaky-agy.sh")
        let script = """
        #!/bin/sh
        n=0
        [ -f '\(countFile)' ] && n=$(cat '\(countFile)')
        n=$((n + 1))
        echo "$n" > '\(countFile)'
        if [ "$n" -eq 1 ]; then
          trap '' TERM
          exec /bin/sleep 30
        fi
        printf '{"status":"SUCCESS","command":{"name":"usage","data":{"groups":[{"name":"Gemini Models","buckets":[{"window":"5h","remaining_fraction":0.82,"reset_time":"2099-11-25T12:00:00Z"},{"window":"weekly","remaining_fraction":0.44,"reset_time":"2099-12-01T12:00:00Z"}]}]}}}\n'
        """
        try! script.write(to: scriptURL, atomically: true, encoding: .utf8)
        chmod(scriptURL.path, 0o755)
        setenv("CROSSPET_AGY_BIN", scriptURL.path, 1)
        setenv("CROSSPET_POWERTOOLS_QUOTA_DIR", "", 1)
        AgyQuotaSource.resetCacheForTesting()

        defaults.setVolatileDomain(["agyQuota": true, "gptQuota": false, "userHidden": true],
                                   forName: UserDefaults.argumentDomain)
        let app = App()
        app.refreshAntigravityQuota(.now, timeout: 1.2)

        // 泵主线程直到第一次超时回调完成，此时仍处于 2s SIGTERM->SIGKILL 宽限期
        let timeoutDeadline = Date().addingTimeInterval(3.5)
        while app.agyInFlight && Date() < timeoutDeadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.03))
        }
        precondition(!app.agyInFlight)
        precondition(AgyQuotaSource.isBusy)

        // 宽限期内触发 .turnEnd：必须仅置 agyPendingFollowUp 而不叠加启动进程
        app.refreshAntigravityQuota(.turnEnd)
        precondition(app.agyPendingFollowUp)

        // 泵主线程直到 SIGKILL 完成退出 -> onIdle 触发补查 -> 第二次请求成功写入 82% / 44%
        let followDeadline = Date().addingTimeInterval(6.0)
        while app.menuQuotaReadings[.geminiFiveHour] == nil && Date() < followDeadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
        waitUntilIdle()
        // 再短暂泵一下主队列确认没有多余的第三次调用
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))

        let calls = Int((try? String(contentsOfFile: countFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)) ?? "0") ?? 0
        precondition(calls == 2, "expected exactly 2 CLI calls (1 timeout + 1 follow-up), got \(calls)")
        precondition(!app.agyPendingFollowUp)
        precondition(MenuQuotaWindow.geminiFiveHour.percent(for: app.menuQuotaReadings[.geminiFiveHour]) == 82)
        precondition(MenuQuotaWindow.geminiWeekly.percent(for: app.menuQuotaReadings[.geminiWeekly]) == 44)
        defaults.setVolatileDomain(["agyQuota": true, "gptQuota": true, "userHidden": true],
                                   forName: UserDefaults.argumentDomain)
    }

    @MainActor
    static func checkHiddenLightweightLifecycle() {
        defaults.setVolatileDomain(["agyQuota": true, "gptQuota": true],
                                   forName: UserDefaults.argumentDomain)
        defaults.set(true, forKey: "userHidden")
        defer {
            defaults.removeObject(forKey: "userHidden")
            defaults.setVolatileDomain(["agyQuota": true, "gptQuota": true, "userHidden": true],
                                       forName: UserDefaults.argumentDomain)
        }
        let app = App()
        app.launched = true
        precondition(app.userHidden)
        precondition(app.panel == nil && app.web == nil && !app.ready)

        // 隐藏态下调用依赖窗口的方法均不得崩溃，且不偷偷创建窗口或 WebKit
        app.updateClickThrough()
        app.applyLayer()
        app.applyHiddenState()
        app.updatePageHidden()
        app.pushSettings()
        app.resetPosition()
        app.reload()
        app.syncPetTimers()
        precondition(app.panel == nil && app.web == nil && app.clickThroughTimer == nil && app.runningTimer == nil)
        let hiddenFullMenu = app.buildStatusMenu(full: true).items.map(\.title)
        precondition(!hiddenFullMenu.contains("摸摸头") && !hiddenFullMenu.contains("集合！") && !hiddenFullMenu.contains("回到右下角"))
        precondition(hiddenFullMenu.contains("显示桌宠") && hiddenFullMenu.contains("设置…") && hiddenFullMenu.contains("退出 CrossPet"))

        // 切回显示 -> 按需创建主窗口与 WebView，并推进窗口代次
        let gen0 = app.petWindowGeneration
        app.setUserHidden(false)
        precondition(!app.userHidden)
        precondition(app.panel != nil && app.web != nil)
        precondition(app.petWindowGeneration == gen0 &+ 1)
        precondition(app.clickThroughTimer != nil && app.runningTimer != nil)
        let shownFullMenu = app.buildStatusMenu(full: true).items.map(\.title)
        precondition(shownFullMenu.contains("摸摸头") && shownFullMenu.contains("集合！"))

        // 再次隐藏 -> 彻底销毁窗口、WebView 与高频定时器，再次推进窗口代次，并保留菜单栏额度数据
        let gen1 = app.petWindowGeneration
        app.updateMenuQuota(.geminiWeekly, remaining: 0.66)
        app.setUserHidden(true)
        precondition(app.userHidden)
        precondition(app.panel == nil && app.web == nil && !app.ready)
        precondition(app.petWindowGeneration == gen1 &+ 1)
        precondition(app.clickThroughTimer == nil && app.runningTimer == nil && app.occlusionObserver == nil)
        precondition(MenuQuotaWindow.geminiWeekly.percent(for: app.menuQuotaReadings[.geminiWeekly]) == 66)

        // 清理测试定时器
        app.timer?.invalidate()
        app.timer = nil
    }

    @MainActor
    static func checkPowertoolsCacheAndAgyTickThrottle() {
        // 1. Gemini 降频节流规则：活跃 5 分钟（295s）、空闲 15 分钟（895s）
        precondition(!App.agyTickDue(since: 200, busyAgo: 60))
        precondition(App.agyTickDue(since: 295, busyAgo: 60))
        precondition(!App.agyTickDue(since: 600, busyAgo: nil))
        precondition(!App.agyTickDue(since: 600, busyAgo: 700))
        precondition(App.agyTickDue(since: 895, busyAgo: nil))

        // 2. PowertoolsQuotaCache：多账号隔离 + 过滤过期记录 + 双窗口齐全命中零 CLI 调用 + 缺窗口回退
        let tmp = URL(fileURLWithPath: "/tmp/crosspet-pt-cache-\(getpid())", isDirectory: true)
        try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        let sentinel = tmp.appendingPathComponent("should-not-run.sh")
        let countFile = tmp.appendingPathComponent("cli-calls").path
        try! "#!/bin/sh\necho 1 >> '\(countFile)'\nexit 1\n".write(to: sentinel, atomically: true, encoding: .utf8)
        chmod(sentinel.path, 0o755)

        setenv("CROSSPET_POWERTOOLS_QUOTA_DIR", tmp.path, 1)
        setenv("CROSSPET_AGY_BIN", sentinel.path, 1)
        AgyQuotaSource.resetCacheForTesting()
        defer {
            unsetenv("CROSSPET_POWERTOOLS_QUOTA_DIR")
            unsetenv("CROSSPET_AGY_BIN")
            AgyQuotaSource.resetCacheForTesting()
            try? FileManager.default.removeItem(at: tmp)
        }

        let now = Date()
        let nowMs = now.timeIntervalSince1970 * 1000.0
        let timeline: [[String: Any]] = [
            ["email": "old@example.com", "sinceMs": 1000],
            ["email": "active@example.com", "sinceMs": 2000]
        ]
        try! JSONSerialization.data(withJSONObject: timeline).write(to: tmp.appendingPathComponent("account-timeline.json"))

        let samples: [[String: Any]] = [
            // 旧账号数据（即使更新时间更近也应被账号时间线过滤）
            ["id": "old@example.com::gemini-5h", "active": true, "resetTimeMs": nowMs + 3600_000, "lastAt": nowMs - 1_000,
             "checkpoints": [["atMs": nowMs - 1_000, "fraction": 0.11]]],
            ["id": "old@example.com::gemini-weekly", "active": true, "resetTimeMs": nowMs + 86400_000, "lastAt": nowMs - 1_000,
             "checkpoints": [["atMs": nowMs - 1_000, "fraction": 0.22]]],
            // 无账号前缀记录（即使更新时间更近，在存在精确账号记录时也绝不能覆盖精确匹配账号）
            ["id": "gemini-5h", "active": true, "resetTimeMs": nowMs + 7200_000, "lastAt": nowMs - 500,
             "checkpoints": [["atMs": nowMs - 500, "fraction": 0.05]]],
            ["id": "gemini-weekly", "active": true, "resetTimeMs": nowMs + 172800_000, "lastAt": nowMs - 500,
             "checkpoints": [["atMs": nowMs - 500, "fraction": 0.06]]],
            // 当前账号的已过期周期
            ["id": "active@example.com::gemini-5h", "active": true, "resetTimeMs": nowMs - 10_000, "lastAt": nowMs - 50_000,
             "checkpoints": [["atMs": nowMs - 50_000, "fraction": 0.33]]],
            // 当前账号的新鲜有效 5h + weekly
            ["id": "active@example.com::gemini-5h", "active": true, "resetTimeMs": nowMs + 7200_000, "lastAt": nowMs - 20_000,
             "checkpoints": [["atMs": nowMs - 20_000, "fraction": 0.86]]],
            ["id": "active@example.com::gemini-weekly", "active": true, "resetTimeMs": nowMs + 172800_000, "lastAt": nowMs - 20_000,
             "checkpoints": [["atMs": nowMs - 20_000, "fraction": 0.66]]]
        ]
        try! JSONSerialization.data(withJSONObject: samples).write(to: tmp.appendingPathComponent("quota-samples.json"))

        defaults.setVolatileDomain(["agyQuota": true, "gptQuota": false, "userHidden": true],
                                   forName: UserDefaults.argumentDomain)
        let app = App()
        // 首次未知 scope 时，绝不复用之前遗留的 Claude 满额读数（必须清空并允许补查）
        app.updateMenuQuotas([
            (.claudeFiveHour, 1.0, nil, now, false),
            (.claudeWeekly, 1.0, nil, now, false)
        ], now: now)
        let firstUnknownCovered = app.syncAntigravityFromPowertoolsCache(now: now)
        precondition(!firstUnknownCovered && app.menuQuotaReadings[.claudeWeekly] == nil)
        precondition(MenuQuotaWindow.geminiFiveHour.percent(for: app.menuQuotaReadings[.geminiFiveHour]) == 86)
        precondition(MenuQuotaWindow.geminiWeekly.percent(for: app.menuQuotaReadings[.geminiWeekly]) == 66)

        // 已确认同一账号（hasPowertoolsLastScope == true 且 scope 一致）并经 CLI 确认满额 100% 后，后续仅 Gemini 更新零 CLI 命中，且不污染 agyLiveAt
        let priorLiveAt = now.addingTimeInterval(-600)
        app.agyLiveAt = priorLiveAt
        app.updateMenuQuotas([
            (.claudeFiveHour, 1.0, nil, now, false),
            (.claudeWeekly, 1.0, nil, now, false)
        ], now: now)
        app.refreshAntigravityQuota(.now)
        precondition(MenuQuotaWindow.geminiFiveHour.percent(for: app.menuQuotaReadings[.geminiFiveHour]) == 86)
        precondition(MenuQuotaWindow.geminiWeekly.percent(for: app.menuQuotaReadings[.geminiWeekly]) == 66)
        precondition(MenuQuotaWindow.claudeWeekly.percent(for: app.menuQuotaReadings[.claudeWeekly]) == 100)
        precondition(app.agyLiveAt == priorLiveAt, "cache hit must not overwrite agyLiveAt CLI throttle timestamp")
        precondition(!FileManager.default.fileExists(atPath: countFile), "same confirmed scope with fresh full claude must not spawn agy CLI")

        // 满额 Claude 满 24 分钟（未满 30 分钟过期）时：菜单栏仍可见 100%，但 sync 返回 false 以便后台提前静默续期不消失
        let agingTime = now.addingTimeInterval(-MenuQuotaReading.noResetProactiveRefreshAge - 60)
        app.updateMenuQuotas([
            (.claudeFiveHour, 1.0, nil, agingTime, false),
            (.claudeWeekly, 1.0, nil, agingTime, false)
        ], now: now)
        let agingCovered = app.syncAntigravityFromPowertoolsCache(now: now)
        precondition(!agingCovered, "aging no-reset full reading (>= 24m) must trigger proactive refresh before 30m expiry")
        precondition(MenuQuotaWindow.claudeWeekly.percent(for: app.menuQuotaReadings[.claudeWeekly], now: now) == 100, "Claude 100% must remain visible during proactive refresh")

        // 当 quota-samples 同时包含 3p-5h / 3p-weekly（Claude 已开始消耗）-> 一次性零进程更新全部 4 个窗口
        let bothPools = samples + [
            ["id": "active@example.com::3p-5h", "active": true, "resetTimeMs": nowMs + 7200_000, "lastAt": nowMs - 10_000,
             "checkpoints": [["atMs": nowMs - 10_000, "fraction": 0.92]]],
            ["id": "active@example.com::3p-weekly", "active": true, "resetTimeMs": nowMs + 172800_000, "lastAt": nowMs - 10_000,
             "checkpoints": [["atMs": nowMs - 10_000, "fraction": 0.78]]]
        ]
        try! JSONSerialization.data(withJSONObject: bothPools).write(to: tmp.appendingPathComponent("quota-samples.json"))
        app.refreshAntigravityQuota(.now)
        precondition(MenuQuotaWindow.claudeFiveHour.percent(for: app.menuQuotaReadings[.claudeFiveHour]) == 92)
        precondition(MenuQuotaWindow.claudeWeekly.percent(for: app.menuQuotaReadings[.claudeWeekly]) == 78)
        precondition(!FileManager.default.fileExists(atPath: countFile), "both gemini+claude cached must not spawn agy CLI")

        // 当只有 3p-weekly 降到 40% 而 3p-5h 暂无样本时：必须立即展示 40%，且不视为完全覆盖（需返回 false 允许限频补查）
        let claudeWeeklyOnly = samples + [
            ["id": "active@example.com::3p-weekly", "active": true, "resetTimeMs": nowMs + 172800_000, "lastAt": nowMs - 5_000,
             "checkpoints": [["atMs": nowMs - 5_000, "fraction": 0.40]]]
        ]
        try! JSONSerialization.data(withJSONObject: claudeWeeklyOnly).write(to: tmp.appendingPathComponent("quota-samples.json"))
        let partialCovered = app.syncAntigravityFromPowertoolsCache(now: now)
        precondition(!partialCovered, "missing 3p-5h with non-full reading must not claim fullyCovered")
        precondition(MenuQuotaWindow.claudeWeekly.percent(for: app.menuQuotaReadings[.claudeWeekly]) == 40)

        // 无时间线文件且缓存账号从 soloA 变成 soloB：即使 timeline 两次都是 nil，也必须按 scope 识别切换并清除旧 Claude 读数
        try? FileManager.default.removeItem(at: tmp.appendingPathComponent("account-timeline.json"))
        let soloASamples: [[String: Any]] = [
            ["id": "soloa@example.com::gemini-5h", "active": true, "resetTimeMs": nowMs + 7200_000, "lastAt": nowMs - 5_000,
             "checkpoints": [["atMs": nowMs - 5_000, "fraction": 0.90]]],
            ["id": "soloa@example.com::gemini-weekly", "active": true, "resetTimeMs": nowMs + 172800_000, "lastAt": nowMs - 5_000,
             "checkpoints": [["atMs": nowMs - 5_000, "fraction": 0.80]]],
            ["id": "soloa@example.com::3p-5h", "active": true, "resetTimeMs": nowMs + 7200_000, "lastAt": nowMs - 5_000,
             "checkpoints": [["atMs": nowMs - 5_000, "fraction": 0.70]]],
            ["id": "soloa@example.com::3p-weekly", "active": true, "resetTimeMs": nowMs + 172800_000, "lastAt": nowMs - 5_000,
             "checkpoints": [["atMs": nowMs - 5_000, "fraction": 0.60]]]
        ]
        try! JSONSerialization.data(withJSONObject: soloASamples).write(to: tmp.appendingPathComponent("quota-samples.json"))
        precondition(app.syncAntigravityFromPowertoolsCache(now: now))
        precondition(MenuQuotaWindow.claudeWeekly.percent(for: app.menuQuotaReadings[.claudeWeekly]) == 60)

        let soloBGeminiOnly: [[String: Any]] = [
            ["id": "solob@example.com::gemini-5h", "active": true, "resetTimeMs": nowMs + 7200_000, "lastAt": nowMs - 4_000,
             "checkpoints": [["atMs": nowMs - 4_000, "fraction": 0.55]]],
            ["id": "solob@example.com::gemini-weekly", "active": true, "resetTimeMs": nowMs + 172800_000, "lastAt": nowMs - 4_000,
             "checkpoints": [["atMs": nowMs - 4_000, "fraction": 0.45]]]
        ]
        try! JSONSerialization.data(withJSONObject: soloBGeminiOnly).write(to: tmp.appendingPathComponent("quota-samples.json"))
        let switchedCovered = app.syncAntigravityFromPowertoolsCache(now: now)
        precondition(!switchedCovered, "scope switch without new claude must not reuse old account claude")
        precondition(MenuQuotaWindow.geminiWeekly.percent(for: app.menuQuotaReadings[.geminiWeekly]) == 45)
        precondition(app.menuQuotaReadings[.claudeWeekly] == nil && app.menuQuotaReadings[.claudeFiveHour] == nil)

        // 缺少其中一个有效窗口（例如 5h 刚重置满 100% 未写入新样本）-> 必须返回 nil 交给 CLI 兜底
        let partialSamples: [[String: Any]] = [
            ["id": "active@example.com::gemini-weekly", "active": true, "resetTimeMs": nowMs + 172800_000, "lastAt": nowMs - 10_000,
             "checkpoints": [["atMs": nowMs - 10_000, "fraction": 0.66]]]
        ]
        try! JSONSerialization.data(withJSONObject: partialSamples).write(to: tmp.appendingPathComponent("quota-samples.json"))
        precondition(PowertoolsQuotaCache.read(now: now, source: .directory(tmp)) == nil)

        // 时间线损坏 -> 无论样本是否带账号前缀，都无条件返回 nil
        try! "{broken json".write(to: tmp.appendingPathComponent("account-timeline.json"), atomically: true, encoding: .utf8)
        try! JSONSerialization.data(withJSONObject: samples).write(to: tmp.appendingPathComponent("quota-samples.json"))
        precondition(PowertoolsQuotaCache.read(now: now, source: .directory(tmp)) == nil)
        let unscopedOnlySamples: [[String: Any]] = [
            ["id": "gemini-5h", "active": true, "resetTimeMs": nowMs + 7200_000, "lastAt": nowMs - 5_000,
             "checkpoints": [["atMs": nowMs - 5_000, "fraction": 0.88]]],
            ["id": "gemini-weekly", "active": true, "resetTimeMs": nowMs + 172800_000, "lastAt": nowMs - 5_000,
             "checkpoints": [["atMs": nowMs - 5_000, "fraction": 0.77]]]
        ]
        try! JSONSerialization.data(withJSONObject: unscopedOnlySamples).write(to: tmp.appendingPathComponent("quota-samples.json"))
        precondition(PowertoolsQuotaCache.read(now: now, source: .directory(tmp)) == nil)

        // 时间线有效但切换到账号 B，而文件里只有无前缀旧样本 -> 绝不可拿无前缀旧样本冒充 B，必须返回 nil
        try! JSONSerialization.data(withJSONObject: [["email": "b@example.com", "sinceMs": 3000]]).write(to: tmp.appendingPathComponent("account-timeline.json"))
        precondition(PowertoolsQuotaCache.read(now: now, source: .directory(tmp)) == nil)

        // 时间线缺失 + 双账号各有一个新鲜窗口 -> 绝不可跨账号混拼，必须返回 nil
        try? FileManager.default.removeItem(at: tmp.appendingPathComponent("account-timeline.json"))
        let mixedAccountSamples: [[String: Any]] = [
            ["id": "a@example.com::gemini-5h", "active": true, "resetTimeMs": nowMs + 7200_000, "lastAt": nowMs - 5_000,
             "checkpoints": [["atMs": nowMs - 5_000, "fraction": 0.80]]],
            ["id": "b@example.com::gemini-weekly", "active": true, "resetTimeMs": nowMs + 172800_000, "lastAt": nowMs - 5_000,
             "checkpoints": [["atMs": nowMs - 5_000, "fraction": 0.50]]]
        ]
        try! JSONSerialization.data(withJSONObject: mixedAccountSamples).write(to: tmp.appendingPathComponent("quota-samples.json"))
        precondition(PowertoolsQuotaCache.read(now: now, source: .directory(tmp)) == nil)

        // 时间线缺失 + 唯一单账号双窗口 -> 正常命中
        let soleAccountSamples: [[String: Any]] = [
            ["id": "solo@example.com::gemini-5h", "active": true, "resetTimeMs": nowMs + 7200_000, "lastAt": nowMs - 5_000,
             "checkpoints": [["atMs": nowMs - 5_000, "fraction": 0.91]]],
            ["id": "solo@example.com::gemini-weekly", "active": true, "resetTimeMs": nowMs + 172800_000, "lastAt": nowMs - 5_000,
             "checkpoints": [["atMs": nowMs - 5_000, "fraction": 0.77]]]
        ]
        try! JSONSerialization.data(withJSONObject: soleAccountSamples).write(to: tmp.appendingPathComponent("quota-samples.json"))
        let soleParsed = PowertoolsQuotaCache.read(now: now, source: .directory(tmp))
        let soleBars = soleParsed?["bars"] as? [[String: Any]] ?? []
        precondition(soleBars.count == 2)
        precondition(abs((soleBars[0]["left"] as? Double ?? 0) - 0.91) < 1e-6)
        precondition(abs((soleBars[1]["left"] as? Double ?? 0) - 0.77) < 1e-6)

        // 显式禁用模式（env 为空字符串）绝不读取宿主机真实缓存
        precondition(PowertoolsQuotaCache.read(now: now, source: .disabled) == nil)
        precondition(PowertoolsQuotaCache.resolveSource(env: ["CROSSPET_POWERTOOLS_QUOTA_DIR": ""]) == .disabled)

        defaults.setVolatileDomain(["agyQuota": true, "gptQuota": true, "userHidden": true],
                                   forName: UserDefaults.argumentDomain)
    }
}

import Cocoa
import Darwin

@main
struct StatusMenuTest {
    @MainActor
    static func main() {
        // 全程在独立临时偏好域运行单测，绝不污染本机生产 io.github.quotum UserDefaults；创建失败直接 fatalError 绝不回退 standard
        let testDefaultsSuite = "io.github.quotum.test.\(UUID().uuidString)"
        guard UserDefaults(suiteName: testDefaultsSuite) != nil else {
            fatalError("failed to create isolated UserDefaults suite: \(testDefaultsSuite)")
        }
        setenv("QUOTUM_TEST_DEFAULTS_SUITE", testDefaultsSuite, 1)
        defer {
            defaults.removePersistentDomain(forName: testDefaultsSuite)
            UserDefaults.standard.removePersistentDomain(forName: testDefaultsSuite)
            let plistPath = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Preferences/\(testDefaultsSuite).plist")
            try? FileManager.default.removeItem(at: plistPath)
            unsetenv("QUOTUM_TEST_DEFAULTS_SUITE")
        }
        guard defaults !== UserDefaults.standard else {
            fatalError("tests must run against isolated UserDefaults suite, refusing to touch UserDefaults.standard")
        }

        _ = NSApplication.shared
        // 隔离单元测试日志，避免污染宿主机真实的 ~/Library/Logs/Quotum.log
        let testLogFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("quotum-test-\(UUID().uuidString).log")
        setenv("QUOTUM_LOG_FILE", testLogFile.path, 1)
        defer { try? FileManager.default.removeItem(at: testLogFile) }
        func preferences(gemini: Bool, claude: Bool? = nil, codex: Bool) {
            var dict: [String: Any] = ["agyQuota": gemini || (claude ?? gemini), "gptQuota": codex]
            if let claude {
                dict["geminiQuota"] = gemini
                dict["claudeQuota"] = claude
            }
            defaults.setVolatileDomain(dict, forName: UserDefaults.argumentDomain)
        }
        preferences(gemini: true, codex: true)
        let app = App()
        func menuTitles() -> [String] {
            app.buildStatusMenu().items.filter { !$0.isSeparatorItem }.map(\.title)
        }
        let initialMenu = menuTitles()
        precondition(initialMenu == [
            "立即刷新",
            "显示 Gemini 额度",
            "显示 Claude 额度",
            "显示 GPT 额度",
            "开机自动启动",
            "偏好设置…",
            "退出"
        ])
        precondition(!initialMenu.contains("显示桌宠") && !initialMenu.contains("隐藏桌宠"))

        app.updateMenuQuota(.geminiWeekly, remaining: 0)
        app.updateMenuQuota(.geminiFiveHour, remaining: 1)
        app.updateMenuQuota(.claudeWeekly, remaining: 1)
        app.updateMenuQuota(.claudeFiveHour, remaining: 1)
        app.updateMenuQuota(.codexFiveHour, remaining: 0.25)
        app.updateMenuQuota(.codexWeekly, remaining: 0.43)
        app.updateMenuQuota(.codexWeekly, remaining: nil, stale: true)
        precondition(MenuQuotaWindow.geminiWeekly.title(for: app.menuQuotaReadings[.geminiWeekly]) == "Gemini 本周　0%")
        precondition(MenuQuotaWindow.geminiFiveHour.title(for: app.menuQuotaReadings[.geminiFiveHour]) == "Gemini 5 小时　100%")
        precondition(MenuQuotaWindow.claudeWeekly.title(for: app.menuQuotaReadings[.claudeWeekly]) == "Claude 本周　100%")
        precondition(MenuQuotaWindow.codexFiveHour.title(for: app.menuQuotaReadings[.codexFiveHour]) == "GPT 5 小时　25%")
        precondition(MenuQuotaWindow.codexWeekly.title(for: app.menuQuotaReadings[.codexWeekly]) == "GPT 本周　上次 43%")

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
        // 官方彩色矢量图标像素级渲染校验（深/浅色均非空、色彩通道与官方色相吻合、且均为非模板彩色图）
        func renderBitmap(_ image: NSImage, appearance: NSAppearance.Name) -> NSBitmapImageRep {
            let pxW = max(1, Int((image.size.width * 2).rounded()))
            let pxH = max(1, Int((image.size.height * 2).rounded()))
            let rep = NSBitmapImageRep(
                bitmapDataPlanes: nil,
                pixelsWide: pxW,
                pixelsHigh: pxH,
                bitsPerSample: 8,
                samplesPerPixel: 4,
                hasAlpha: true,
                isPlanar: false,
                colorSpaceName: .calibratedRGB,
                bytesPerRow: 0,
                bitsPerPixel: 0
            )!
            rep.size = image.size
            NSAppearance(named: appearance)?.performAsCurrentDrawingAppearance {
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
                image.draw(in: NSRect(origin: .zero, size: image.size))
                NSGraphicsContext.restoreGraphicsState()
            }
            return rep
        }
        func opaquePixels(_ rep: NSBitmapImageRep) -> [(r: CGFloat, g: CGFloat, b: CGFloat)] {
            var list: [(CGFloat, CGFloat, CGFloat)] = []
            for y in 0..<rep.pixelsHigh {
                for x in 0..<rep.pixelsWide {
                    guard let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB), c.alphaComponent > 0.6 else { continue }
                    list.append((c.redComponent, c.greenComponent, c.blueComponent))
                }
            }
            return list
        }
        for appearance in [NSAppearance.Name.darkAqua, NSAppearance.Name.aqua] {
            let gemImg = QuotaBrandIcons.iconImage(for: .gemini, size: 16)
            precondition(!gemImg.isTemplate)
            let gemPx = opaquePixels(renderBitmap(gemImg, appearance: appearance))
            precondition(gemPx.count > 120)
            // Google Gemini 官方四色：必须同时包含蓝主导像素与红/黄/绿主导像素（非单色）
            precondition(gemPx.contains { $0.b > $0.r + 0.2 })
            precondition(gemPx.contains { $0.r > $0.b + 0.2 })
            precondition(gemPx.contains { $0.g > $0.b + 0.15 })

            let claudeImg = QuotaBrandIcons.iconImage(for: .claude, size: 16)
            precondition(!claudeImg.isTemplate)
            let claudePx = opaquePixels(renderBitmap(claudeImg, appearance: appearance))
            precondition(claudePx.count > 120)
            precondition(claudePx.allSatisfy { $0.r > $0.g && $0.g > $0.b })

            let gptImg = QuotaBrandIcons.iconImage(for: .gpt, size: 16)
            precondition(!gptImg.isTemplate)
            let gptPx = opaquePixels(renderBitmap(gptImg, appearance: appearance))
            precondition(gptPx.count > 120)
            precondition(gptPx.allSatisfy { $0.g > $0.r && $0.g > $0.b })

            precondition(opaquePixels(renderBitmap(barImg!, appearance: appearance)).count > 300)
        }

        let agyOnly = MenuQuotaWindow.statusBarSummary(readings: app.menuQuotaReadings, enabled: [.geminiWeekly, .claudeWeekly])
        precondition(agyOnly == "Gemini 0%  Claude 100%")
        let weekOnly = MenuQuotaWindow.statusBarSummary(readings: app.menuQuotaReadings, enabled: [.geminiWeekly])
        precondition(weekOnly == "Gemini 0%")
        let fiveOnly = MenuQuotaWindow.statusBarSummary(readings: app.menuQuotaReadings, enabled: [.geminiFiveHour, .claudeFiveHour, .codexFiveHour])
        precondition(fiveOnly.isEmpty)
        let codexOnly = MenuQuotaWindow.statusBarSummary(readings: app.menuQuotaReadings, enabled: [.codexFiveHour, .codexWeekly])
        precondition(codexOnly == "GPT 43%")

        // R1: 无 reset 的读数（满额未开始计时）不随时间失效，菜单栏一直显示，直到新读数覆盖或账号切换
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        let noResetReading = MenuQuotaReading(remaining: 0.6, resetsAt: nil, sampledAt: t0, stale: false)
        precondition(MenuQuotaWindow.geminiFiveHour.isFresh(noResetReading, now: t0.addingTimeInterval(600)))
        precondition(MenuQuotaWindow.geminiFiveHour.isFresh(noResetReading, now: t0.addingTimeInterval(86400 * 3)))

        // 已过重置时刻的样本：额度已回满，按「上次 100%」继续显示，不掉回待同步
        app.updateMenuQuota(.codexWeekly, remaining: 0.43, resetsAt: .distantPast)
        precondition(MenuQuotaWindow.codexWeekly.title(for: app.menuQuotaReadings[.codexWeekly]) == "GPT 本周　上次 100%")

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
        for (window, reset, relative, _) in cases {
            app.updateMenuQuota(window, remaining: 0.43, resetsAt: reset, sampledAt: now, stale: false, now: now)
            let retained = app.menuQuotaReadings[window]
            precondition(window.title(for: retained, now: now) == "\(window.rawValue)　43% · \(relative) 重置")
            precondition(window.title(for: retained, now: reset) == "\(window.rawValue)　上次 100%")
            let expiredBar = MenuQuotaWindow.statusBarSummary(readings: [window: retained!], enabled: [window], now: reset)
            if window == .geminiFiveHour {
                precondition(expiredBar.isEmpty)
            } else {
                let expectedBrand = window == .codexWeekly ? "GPT 100%" : "Gemini 100%"
                precondition(expiredBar == expectedBrand)
            }
        }
        checkMenuCleanupAndDelegate(app)
        checkGeminiParsingAndValidation()
        checkSingleWindowExpiryAndPopover(now: now, soon: localDate(day: 25, hour: 21, minute: 0), later: localDate(day: 30, hour: 9, minute: 0))
        checkCodexToggleGenerationIsolation()
        checkAgyProcessLifecycle()
        checkAppTurnEndFollowUpAfterTimeout()
        checkNativeMenuBarAndPreferencesLifecycle()
        checkPowertoolsCacheAndAgyTickThrottle()
        checkPersistenceRetryIdentityAndLockScenarios()
        checkAgyPreflightWakeQuietAndCooldown()
        checkReopenGuardAndGptEnhancements(logFile: testLogFile)
        checkFirstAuditBlockersAndRisks()

        preferences(gemini: false, claude: false, codex: true)
        app.updateMenuQuota(.geminiWeekly, remaining: 0.85)
        precondition(app.menuQuotaReadings[.geminiWeekly] == nil)
        precondition(app.enabledQuotaWindows() == [.codexFiveHour, .codexWeekly])
        preferences(gemini: false, claude: false, codex: false)
        precondition(app.enabledQuotaWindows().isEmpty)
        print("PASS all pure-native menu bar, GPT Sub2/Codex, preferences, parser validation, popover states, and bounded CLI lifecycle tests")
    }

    @MainActor
    static func checkMenuCleanupAndDelegate(_ app: App) {
        let menu = app.buildStatusMenu()
        let item = NSStatusItem()
        app.statusItem = item
        item.menu = menu
        precondition(menu.item(withTitle: "立即刷新")?.action == #selector(App.refreshAllNow))
        precondition(menu.item(withTitle: "显示 Gemini 额度")?.action == #selector(App.toggleGeminiQuota))
        precondition(menu.item(withTitle: "显示 Claude 额度")?.action == #selector(App.toggleClaudeQuota))
        precondition(menu.item(withTitle: "显示 GPT 额度")?.action == #selector(App.toggleGPTQuota))
        precondition(menu.item(withTitle: "开机自动启动")?.action == #selector(App.toggleLogin))
        precondition(menu.item(withTitle: "偏好设置…")?.action == #selector(App.openPreferences))
        precondition(menu.item(withTitle: "退出")?.action == #selector(App.quit))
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
        var refreshed = 0
        var openedPrefs = 0
        var quitted = 0
        let view = QuotaPopoverView(
            onRefreshNow: { refreshed += 1 },
            onOpenPreferences: { openedPrefs += 1 },
            onQuit: { quitted += 1 }
        )
        let partialReadings: [MenuQuotaWindow: MenuQuotaReading] = [
            .geminiFiveHour: MenuQuotaReading(remaining: 0.12, resetsAt: soon, sampledAt: now, stale: false),
            .geminiWeekly: MenuQuotaReading(remaining: 0.20, resetsAt: later, sampledAt: now, stale: false)
        ]
        let afterFiveExpired = soon.addingTimeInterval(1)
        precondition(MenuQuotaWindow.statusBarSummary(readings: partialReadings,
                                                      enabled: [.geminiFiveHour, .geminiWeekly],
                                                      now: now) == "Gemini 20%")
        precondition(MenuQuotaWindow.statusBarSummary(readings: partialReadings,
                                                      enabled: [.geminiFiveHour, .geminiWeekly],
                                                      now: afterFiveExpired) == "Gemini 20%")
        // 弹层不可再亮绿点「刚刚更新」：5 小时已过重置时刻，按满额待确认显示 -> 「部分沿用上次记录」
        view.update(windows: [.geminiFiveHour, .geminiWeekly],
                    readings: partialReadings,
                    agySyncState: .ok,
                    now: afterFiveExpired)
        precondition(view.freshnessLabel.stringValue == "部分沿用上次记录")
        precondition(view.refreshButton.title == "立即刷新")
        precondition(view.preferencesButton.title == "偏好设置…")
        precondition(view.quitButton.title == "退出")
        view.refreshButton.performClick(nil)
        view.preferencesButton.performClick(nil)
        view.quitButton.performClick(nil)
        precondition(refreshed == 1 && openedPrefs == 1 && quitted == 1)

        // 混合新鲜与沿用读数 -> 「部分沿用上次记录」
        view.update(windows: [.geminiFiveHour, .codexWeekly],
                    readings: [
                        .geminiFiveHour: MenuQuotaReading(remaining: 0.74, resetsAt: later, sampledAt: now, stale: false),
                        .codexWeekly: MenuQuotaReading(remaining: 0.35, resetsAt: later, sampledAt: now.addingTimeInterval(-120), stale: true)
                    ],
                    agySyncState: .ok,
                    gptSyncState: .ok,
                    now: now)
        precondition(view.freshnessLabel.stringValue == "部分沿用上次记录")

        // 全部启用窗口都新鲜且非 stale -> 「刚刚更新」
        view.update(windows: [.geminiFiveHour],
                    readings: [.geminiFiveHour: MenuQuotaReading(remaining: 0.8, resetsAt: later, sampledAt: now, stale: false)],
                    agySyncState: .ok,
                    now: now)
        precondition(view.freshnessLabel.stringValue == "刚刚更新")

        // 仅开启 GPT 且失败无读数 -> 顶部状态直接体现 GPT 人话错误，不永远显示正在同步
        view.update(windows: [.codexFiveHour, .codexWeekly],
                    readings: [:],
                    agySyncState: .idle,
                    gptSyncState: .failed("需先登录本机 Codex"),
                    now: now)
        precondition(view.freshnessLabel.stringValue == "需先登录本机 Codex")

        // purgeExpiredQuotaDisplay 校验：过了重置时刻的 5 小时回满 100%（待确认），周额度保持
        let app = App()
        defaults.setVolatileDomain(["agyQuota": true, "gptQuota": false],
                                   forName: UserDefaults.argumentDomain)
        app.menuQuotaReadings = partialReadings
        app.purgeExpiredQuotaDisplay(now: afterFiveExpired)
        let rolledFive = app.menuQuotaReadings[.geminiFiveHour]
        precondition(rolledFive?.remaining == 1.0 && rolledFive?.stale == true && rolledFive?.resetsAt == nil)
        precondition(app.menuQuotaReadings[.geminiWeekly]?.remaining == 0.20)

        let afterWeekExpired = later.addingTimeInterval(1)
        app.purgeExpiredQuotaDisplay(now: afterWeekExpired)
        precondition(app.menuQuotaReadings[.geminiWeekly]?.remaining == 1.0 && app.menuQuotaReadings[.geminiWeekly]?.stale == true)
        defaults.setVolatileDomain(["agyQuota": true, "gptQuota": true],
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
        let tmp = URL(fileURLWithPath: "/tmp/quotum-agy-test-\(getpid())", isDirectory: true)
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
        let tmp = URL(fileURLWithPath: "/tmp/quotum-app-followup-\(getpid())", isDirectory: true)
        try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer {
            unsetenv("QUOTUM_AGY_BIN")
            unsetenv("QUOTUM_POWERTOOLS_QUOTA_DIR")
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
        setenv("QUOTUM_AGY_BIN", scriptURL.path, 1)
        setenv("QUOTUM_POWERTOOLS_QUOTA_DIR", "", 1)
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

        // 宽限期内触发 .turnEnd：必须保留 .turnEnd 原因且在 onIdle 后仍受 30s 重试退避保护，绝不绕过预算立刻二次冷启动
        app.refreshAntigravityQuota(.turnEnd)
        precondition(app.agyPendingFollowUpWhy == .turnEnd)
        waitUntilIdle()
        RunLoop.main.run(until: Date().addingTimeInterval(0.15))
        let callsAfterTurnEnd = Int((try? String(contentsOfFile: countFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)) ?? "0") ?? 0
        precondition(callsAfterTurnEnd == 1, "passive .turnEnd after timeout must obey retry backoff, got \(callsAfterTurnEnd)")
        precondition(!app.agyPendingFollowUp)

        // 再模拟一次超时宽限期内收到显式 .now（例如切号/手动唤醒）：SIGKILL 回收后由 onIdle 恰好补查一次并落盘 82% / 44%
        try! "0\n".write(toFile: countFile, atomically: true, encoding: .utf8)
        app.refreshAntigravityQuota(.now, timeout: 1.2)
        let timeoutDeadline2 = Date().addingTimeInterval(3.5)
        while app.agyInFlight && Date() < timeoutDeadline2 {
            RunLoop.main.run(until: Date().addingTimeInterval(0.03))
        }
        precondition(!app.agyInFlight && AgyQuotaSource.isBusy)
        app.refreshAntigravityQuota(.now)
        precondition(app.agyPendingFollowUpWhy == .now)

        let followDeadline = Date().addingTimeInterval(6.0)
        while app.menuQuotaReadings[.geminiFiveHour] == nil && Date() < followDeadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
        waitUntilIdle()
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))

        let calls = Int((try? String(contentsOfFile: countFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)) ?? "0") ?? 0
        precondition(calls == 2, "expected exactly 2 CLI calls (1 timeout + 1 explicit .now follow-up), got \(calls)")
        precondition(!app.agyPendingFollowUp)
        precondition(MenuQuotaWindow.geminiFiveHour.percent(for: app.menuQuotaReadings[.geminiFiveHour]) == 82)
        precondition(MenuQuotaWindow.geminiWeekly.percent(for: app.menuQuotaReadings[.geminiWeekly]) == 44)
        defaults.setVolatileDomain(["agyQuota": true, "gptQuota": true, "userHidden": true],
                                   forName: UserDefaults.argumentDomain)
    }

    @MainActor
    static func checkNativeMenuBarAndPreferencesLifecycle() {
        let suiteName = "io.github.quotum.test.prefs.\(UUID().uuidString)"
        let store = UserDefaults(suiteName: suiteName)!
        defer { store.removePersistentDomain(forName: suiteName) }

        // 1. 兼容历史 agyQuota 总开关，并支持 Gemini / Claude 独立开关
        store.set(true, forKey: "agyQuota")
        store.set(true, forKey: "gptQuota")
        precondition(MenuQuotaWindow.geminiWeekly.isEnabled(in: store))
        precondition(MenuQuotaWindow.claudeWeekly.isEnabled(in: store))
        precondition(MenuQuotaWindow.codexWeekly.isEnabled(in: store))

        store.set(false, forKey: "claudeQuota")
        precondition(MenuQuotaWindow.geminiWeekly.isEnabled(in: store))
        precondition(!MenuQuotaWindow.claudeWeekly.isEnabled(in: store))

        // 2. GPT 来源模式选择：auto / sub2 / codex 解析校验
        precondition(App.resolveGptChannel(in: store) == .codex) // auto + 未填 host -> 本机 Codex

        let app = App()
        // 非法配置必须被拒绝，返回人话错误
        precondition(app.saveGptPreferences(mode: .auto, hostInput: "-oProxyCommand=id", portInput: "", userInput: "", store: store, triggerRefresh: false) != nil)
        precondition(app.saveGptPreferences(mode: .auto, hostInput: "vps-alias", portInput: "99999", userInput: "", store: store, triggerRefresh: false) != nil)
        precondition(app.saveGptPreferences(mode: .auto, hostInput: "vps-alias", portInput: "", userInput: "-root", store: store, triggerRefresh: false) != nil)

        // 合法别名 + 留空端口/用户：auto 走 sub2 且 port/user 为 nil（尊重 ~/.ssh/config）
        precondition(app.saveGptPreferences(mode: .auto, hostInput: "vps-alias", portInput: "", userInput: "", store: store, triggerRefresh: false) == nil)
        precondition(App.resolveGptChannel(in: store) == .sub2(host: "vps-alias", port: nil, user: nil))

        // 切到 codex 模式：即使保留了 sub2QuotaHost，也严格走本机 Codex
        precondition(app.saveGptPreferences(mode: .codex, hostInput: "vps-alias", portInput: "2222", userInput: "ops", store: store, triggerRefresh: false) == nil)
        precondition(App.resolveGptChannel(in: store) == .codex)

        // 切到 sub2 模式且清空 host：返回 .sub2MissingHost，不静默回退
        precondition(app.saveGptPreferences(mode: .sub2, hostInput: "", portInput: "", userInput: "", store: store, triggerRefresh: false) == nil)
        precondition(App.resolveGptChannel(in: store) == .sub2MissingHost)

        // 切回 sub2 + 显式端口与用户
        precondition(app.saveGptPreferences(mode: .sub2, hostInput: "relay.example.test", portInput: "2222", userInput: "ops", store: store, triggerRefresh: false) == nil)
        precondition(App.resolveGptChannel(in: store) == .sub2(host: "relay.example.test", port: 2222, user: "ops"))

        // 3. 原生偏好设置窗口单例复用：连续打开不重复创建
        app.openPreferences()
        let firstController = app.preferencesController
        let firstWindow = firstController?.window
        precondition(firstController != nil && firstWindow != nil)
        app.openPreferences()
        precondition(app.preferencesController === firstController && app.preferencesController?.window === firstWindow)
        firstWindow?.close()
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
        let tmp = URL(fileURLWithPath: "/tmp/quotum-pt-cache-\(getpid())", isDirectory: true)
        try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        let sentinel = tmp.appendingPathComponent("should-not-run.sh")
        let countFile = tmp.appendingPathComponent("cli-calls").path
        try! "#!/bin/sh\necho 1 >> '\(countFile)'\nexit 1\n".write(to: sentinel, atomically: true, encoding: .utf8)
        chmod(sentinel.path, 0o755)

        setenv("QUOTUM_POWERTOOLS_QUOTA_DIR", tmp.path, 1)
        setenv("QUOTUM_AGY_BIN", sentinel.path, 1)
        AgyQuotaSource.resetCacheForTesting()
        defer {
            unsetenv("QUOTUM_POWERTOOLS_QUOTA_DIR")
            unsetenv("QUOTUM_AGY_BIN")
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
        precondition(PowertoolsQuotaCache.resolveSource(env: ["QUOTUM_POWERTOOLS_QUOTA_DIR": ""]) == .disabled)

        defaults.setVolatileDomain(["agyQuota": true, "gptQuota": true, "userHidden": true],
                                   forName: UserDefaults.argumentDomain)
    }

    /// 6 大线上回归验收场景（对照 6.2a 审查清单）：
    /// 1. 同账号确认满额后 15s 重启且首次 CLI 超时：立即恢复「上次确认 100%」，超时不清零，30s 后退避自动补齐
    /// 2. 从未确认 Claude 仅收到 Gemini：顶部固定保留 `Claude --` 绝不消失，GPT stale 不掩盖缺数
    /// 3. 同账号 timeline 原子重写不清数、samples 半写不清数、真实切号 A->B（含在途）与 A->B->A 严格隔离
    /// 4. 部分/空 bars CLI 响应不删旧 Claude、慢 CLI 不回退较新 Powertools、新消耗 3p 立即取代旧满额 100%
    /// 5. 第 24 分钟真实调度器触发续查（绕过 295/895s 节流）、第 30 分钟到期后顶部固定显示 `Claude --`
    /// 6. 开关快速关开拒绝旧代次回调 + `SingleInstanceLock` 阻塞双实例启动
    @MainActor
    static func checkPersistenceRetryIdentityAndLockScenarios() {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("quotum-recovery-\(UUID().uuidString)", isDirectory: true)
        try! FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        setenv("QUOTUM_POWERTOOLS_QUOTA_DIR", tmp.path, 1)
        defer { unsetenv("QUOTUM_POWERTOOLS_QUOTA_DIR") }

        let fakeBin = tmp.appendingPathComponent("fake-agy.sh")
        let fakeCount = tmp.appendingPathComponent("fake-agy.count")
        let script = """
        #!/bin/sh
        echo hit >> "\(fakeCount.path)"
        echo '{"status":"SUCCESS","command":{"name":"usage","data":{"groups":[{"name":"Gemini Models","buckets":[{"window":"5h","remaining_fraction":0.9,"reset_time":"2099-12-08T06:00:21Z"},{"window":"weekly","remaining_fraction":0.94,"reset_time":"2099-12-08T06:00:21Z"}]},{"name":"Claude and GPT models","buckets":[{"window":"5h","remaining_fraction":1,"reset_time":"1970-01-01T00:00:00Z"},{"window":"weekly","remaining_fraction":1,"reset_time":"1970-01-01T00:00:00Z"}]}]}}}'
        """
        try! script.write(to: fakeBin, atomically: true, encoding: .utf8)
        try! FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeBin.path)
        setenv("QUOTUM_AGY_BIN", fakeBin.path, 1)
        defer { unsetenv("QUOTUM_AGY_BIN") }

        let now = Date()
        let nowMs = now.timeIntervalSince1970 * 1000.0
        let accountA = "alpha@example.com"
        let accountB = "beta@example.com"

        func writeTimeline(_ entries: [[String: Any]]) {
            let url = tmp.appendingPathComponent("account-timeline.json")
            let data = try! JSONSerialization.data(withJSONObject: entries)
            try! data.write(to: url, options: .atomic)
        }

        func writeSamples(_ entries: [[String: Any]]) {
            let url = tmp.appendingPathComponent("quota-samples.json")
            let data = try! JSONSerialization.data(withJSONObject: entries)
            try! data.write(to: url, options: .atomic)
        }

        func geminiOnlySamples(email: String, fiveLeft: Double, weekLeft: Double, ageSec: Double = 10) -> [[String: Any]] {
            let t = nowMs - ageSec * 1000.0
            return [
                ["id": "\(email)::gemini-5h", "active": true, "resetTimeMs": nowMs + 7200_000, "lastAt": t,
                 "checkpoints": [["atMs": t, "fraction": fiveLeft]]],
                ["id": "\(email)::gemini-weekly", "active": true, "resetTimeMs": nowMs + 172800_000, "lastAt": t,
                 "checkpoints": [["atMs": t, "fraction": weekLeft]]]
            ]
        }

        func fullCliSummary(g5: Double, gw: Double, c5: Double?, cw: Double?, nowRef: Date) -> [String: Any] {
            let iso = ISO8601DateFormatter()
            iso.formatOptions = [.withInternetDateTime]
            var groups: [[String: Any]] = [
                ["name": "Gemini Models", "buckets": [
                    ["window": "5h", "remaining_fraction": g5, "reset_time": iso.string(from: nowRef.addingTimeInterval(7200))],
                    ["window": "weekly", "remaining_fraction": gw, "reset_time": iso.string(from: nowRef.addingTimeInterval(172800))]
                ]]
            ]
            var claudeBuckets: [[String: Any]] = []
            if let c5 { claudeBuckets.append(["window": "5h", "remaining_fraction": c5, "reset_time": "1970-01-01T00:00:00Z"]) }
            if let cw { claudeBuckets.append(["window": "weekly", "remaining_fraction": cw, "reset_time": "1970-01-01T00:00:00Z"]) }
            if !claudeBuckets.isEmpty {
                groups.append(["name": "Claude and GPT models", "buckets": claudeBuckets])
            }
            return App.antigravityParse(["status": "SUCCESS", "command": ["name": "usage", "data": ["groups": groups]]])!
        }

        defaults.setVolatileDomain(["agyQuota": true, "gptQuota": true, "userHidden": true],
                                   forName: UserDefaults.argumentDomain)

        // --- 场景 2：从未确认过 Claude，仅收到 Gemini -> 顶部固定保留 Claude --，不猜 100%，GPT stale 不掩盖缺数 ---
        writeTimeline([["email": accountA, "sinceMs": 10_000]])
        writeSamples(geminiOnlySamples(email: accountA, fiveLeft: 0.89, weekLeft: 0.94))
        let freshApp = App()
        let covered0 = freshApp.syncAntigravityFromPowertoolsCache(now: now)
        precondition(!covered0)
        precondition(freshApp.menuQuotaReadings[.claudeWeekly] == nil, "never infer Claude 100% when never confirmed")
        let barWithMissingClaude = MenuQuotaWindow.statusBarSummary(
            readings: freshApp.menuQuotaReadings,
            enabled: [.geminiWeekly, .claudeWeekly, .codexWeekly],
            now: now
        )
        precondition(barWithMissingClaude == "Gemini 94%  Claude --  GPT --", "brand icons must stay pinned as --")
        let barImgMissing = QuotaBrandIcons.statusBarImage(
            items: MenuQuotaWindow.statusBarItems(readings: freshApp.menuQuotaReadings, enabled: [.geminiWeekly, .claudeWeekly], now: now)
        )
        precondition(barImgMissing != nil && barImgMissing!.size.width > 50)

        // B2 回归：agy-powertools 非原子写入时读到空/半截时间线，10 秒内不得清空显示或判为切号
        let timelineURL = tmp.appendingPathComponent("account-timeline.json")
        try! Data().write(to: timelineURL)
        let (blipIdentity, blipSwitched) = freshApp.reconcileAntigravityIdentity(now: now.addingTimeInterval(1))
        precondition(!blipSwitched && blipIdentity.verifiedEmail == accountA, "transient empty timeline must keep identity")
        precondition(MenuQuotaWindow.geminiWeekly.percent(for: freshApp.menuQuotaReadings[.geminiWeekly], now: now) == 94,
                     "transient empty timeline must not blank readings")
        try! "[{\"email\":\"alpha@exa".write(to: timelineURL, atomically: false, encoding: .utf8)
        _ = freshApp.syncAntigravityFromPowertoolsCache(now: now.addingTimeInterval(2))
        precondition(freshApp.menuQuotaReadings[.geminiWeekly] != nil, "half-written timeline must not blank readings")
        writeTimeline([["email": accountA, "sinceMs": 10_000]])
        let (healed, healedSwitched) = freshApp.reconcileAntigravityIdentity(now: now.addingTimeInterval(3))
        precondition(!healedSwitched && healed.verifiedEmail == accountA && freshApp.agyIdentityBadSince == nil)
        // 单条坏条目被跳过，不整份判废
        writeTimeline([["email": accountA, "sinceMs": 10_000], ["email": 42, "sinceMs": "bad"]])
        precondition(PowertoolsQuotaCache.currentIdentity().verifiedEmail == accountA)
        writeTimeline([["email": accountA, "sinceMs": 10_000]])

        // GPT stale 与 Gemini fresh 同时存在但 Claude 缺数 -> 顶栏状态绝不能被「部分沿用上次记录」掩盖
        let popView = QuotaPopoverView(onRefreshNow: {}, onOpenPreferences: {}, onQuit: {})
        popView.update(
            windows: [.geminiFiveHour, .geminiWeekly, .claudeFiveHour, .claudeWeekly, .codexWeekly],
            readings: [
                .geminiFiveHour: MenuQuotaReading(remaining: 0.89, resetsAt: now.addingTimeInterval(7200), sampledAt: now, stale: false),
                .geminiWeekly: MenuQuotaReading(remaining: 0.94, resetsAt: now.addingTimeInterval(172800), sampledAt: now, stale: false),
                .codexWeekly: MenuQuotaReading(remaining: 1.0, resetsAt: now.addingTimeInterval(172800), sampledAt: now.addingTimeInterval(-300), stale: true)
            ],
            agySyncState: .failed("同步超时"),
            gptSyncState: .ok,
            now: now
        )
        precondition(popView.freshnessLabel.stringValue == "部分同步受阻")

        // --- 场景 1：同账号确认满额后 15s 重启 + 首次 CLI 超时 + 30s 自动退避恢复 ---
        let idA1 = PowertoolsQuotaCache.AccountIdentity.verified(email: accountA, sinceMs: 10_000)
        let cliStartedA1 = now.addingTimeInterval(-6)
        let cliFull = fullCliSummary(g5: 0.89, gw: 0.94, c5: 1.0, cw: 1.0, nowRef: now)
        freshApp.applyAntigravityQuota(cliFull, state: .ok, note: "", gen: freshApp.agyRequestGen,
                                       why: .now, cliStartedAt: cliStartedA1,
                                       checkMidFlightSwitch: true, startedIdentity: idA1,
                                       startedHadScope: true, startedScope: accountA, now: now)
        precondition(MenuQuotaWindow.claudeWeekly.percent(for: freshApp.menuQuotaReadings[.claudeWeekly], now: now) == 100)
        precondition(freshApp.menuQuotaReadings[.claudeWeekly]?.stale == false)

        // 15 秒后新实例重启（Antigravity 运行中刷新了最新的 Gemini 磁盘样本，但仍无 Claude 样本）：
        // 立即可见 Claude 100%（标 stale 且保留原保守观测时刻 cliStartedA1，不伪造新时间戳），Gemini 为实时 live
        let tRestart = now.addingTimeInterval(15)
        let tRestartMs = tRestart.timeIntervalSince1970 * 1000.0
        writeSamples([
            ["id": "\(accountA)::gemini-5h", "active": true, "resetTimeMs": tRestartMs + 7200_000, "lastAt": tRestartMs - 2_000,
             "checkpoints": [["atMs": tRestartMs - 2_000, "fraction": 0.89]]],
            ["id": "\(accountA)::gemini-weekly", "active": true, "resetTimeMs": tRestartMs + 172800_000, "lastAt": tRestartMs - 2_000,
             "checkpoints": [["atMs": tRestartMs - 2_000, "fraction": 0.94]]]
        ])
        let restartedApp = App()
        let restartCovered = restartedApp.syncAntigravityFromPowertoolsCache(now: tRestart)
        precondition(!restartCovered, "restored stale Claude must still trigger verification CLI")
        precondition(MenuQuotaWindow.claudeWeekly.percent(for: restartedApp.menuQuotaReadings[.claudeWeekly], now: tRestart) == 100)
        precondition(restartedApp.menuQuotaReadings[.claudeWeekly]?.stale == true)
        precondition(abs((restartedApp.menuQuotaReadings[.claudeWeekly]?.sampledAt.timeIntervalSince(cliStartedA1) ?? 999)) < 1.0)

        // 模拟重启后首次 CLI 超时（25s 后）：Claude 100% 不被清空，Gemini 仍保鲜，并设 30s 退避
        let tTimeout = tRestart.addingTimeInterval(25)
        restartedApp.agyLiveAt = tRestart
        restartedApp.applyAntigravityQuota(nil, state: .failed("同步超时"), note: "同步超时",
                                           gen: restartedApp.agyRequestGen, why: .now,
                                           cliStartedAt: tRestart, checkMidFlightSwitch: true,
                                           startedIdentity: idA1, startedHadScope: true, startedScope: accountA, now: tTimeout)
        precondition(MenuQuotaWindow.claudeWeekly.percent(for: restartedApp.menuQuotaReadings[.claudeWeekly], now: tTimeout) == 100,
                     "single CLI timeout must never wipe restored Claude 100%")
        precondition(restartedApp.menuQuotaReadings[.geminiWeekly]?.stale == false,
                     "Gemini backed by fresh powertools cache stays live on CLI timeout")
        precondition(restartedApp.agyConsecutiveFailures == 1)
        precondition(abs(restartedApp.agyNextRetryAt.timeIntervalSince(tTimeout) - 30) < 0.5)
        precondition(App.agyRetryBackoff(failures: 1) == 30)
        precondition(App.agyRetryBackoff(failures: 2) == 120)
        precondition(App.agyRetryBackoff(failures: 3) == 300)
        precondition(App.agyRetryBackoff(failures: 5) == 900)

        // --- 场景 3：同账号 timeline 原子重写、samples 半写、真实切号 A->B（含在途）、以及 A->B->A ---
        // 3a: 同账号原子重写 timeline（mtime/inode 改变但 email+sinceMs 相同）-> 绝不误清 Claude
        restartedApp.applyAntigravityQuota(cliFull, state: .ok, note: "", gen: restartedApp.agyRequestGen,
                                           why: .tick, cliStartedAt: tTimeout.addingTimeInterval(30),
                                           checkMidFlightSwitch: true, startedIdentity: idA1,
                                           startedHadScope: true, startedScope: accountA, now: tTimeout.addingTimeInterval(35))
        precondition(restartedApp.menuQuotaReadings[.claudeWeekly]?.stale == false)
        writeTimeline([["email": accountA, "sinceMs": 10_000]]) // 新原子文件（新 inode / mtime）
        let afterRewriteCovered = restartedApp.syncAntigravityFromPowertoolsCache(now: tTimeout.addingTimeInterval(36), onlyIfFileChanged: true)
        precondition(afterRewriteCovered, "same-account timeline atomic rewrite must keep Claude 100% covered")
        precondition(MenuQuotaWindow.claudeWeekly.percent(for: restartedApp.menuQuotaReadings[.claudeWeekly], now: tTimeout.addingTimeInterval(36)) == 100)

        // 3b: quota-samples.json 写入中半截损坏 -> 同账号下绝不误清 Claude
        try! "{half-written".write(to: tmp.appendingPathComponent("quota-samples.json"), atomically: true, encoding: .utf8)
        _ = restartedApp.syncAntigravityFromPowertoolsCache(now: tTimeout.addingTimeInterval(37))
        precondition(MenuQuotaWindow.claudeWeekly.percent(for: restartedApp.menuQuotaReadings[.claudeWeekly], now: tTimeout.addingTimeInterval(37)) == 100)
        writeSamples(geminiOnlySamples(email: accountA, fiveLeft: 0.89, weekLeft: 0.94))

        // 3c: CLI 在途期间发生真实切号 A->B -> 立刻清旧并丢弃 A 的迟到回调
        let genBeforeSwitch = restartedApp.agyRequestGen
        restartedApp.agyInFlight = true
        writeTimeline([["email": accountA, "sinceMs": 10_000], ["email": accountB, "sinceMs": 20_000]])
        _ = restartedApp.syncAntigravityFromPowertoolsCache(now: tTimeout.addingTimeInterval(40), onlyIfFileChanged: true)
        precondition(restartedApp.menuQuotaReadings[.claudeWeekly] == nil, "switch A->B during agyInFlight must immediately clear A")
        precondition(restartedApp.agyRequestGen != genBeforeSwitch)
        // A 的旧回调到达时必须被丢弃，且触发针对新账号 B 的补偿刷新
        restartedApp.applyAntigravityQuota(cliFull, state: .ok, note: "", gen: genBeforeSwitch,
                                           why: .tick, cliStartedAt: tTimeout.addingTimeInterval(38),
                                           checkMidFlightSwitch: true, startedIdentity: idA1,
                                           startedHadScope: true, startedScope: accountA, now: tTimeout.addingTimeInterval(41))
        precondition(restartedApp.menuQuotaReadings[.claudeWeekly] == nil, "late A callback must never leak into B")
        let switchDeadline = Date().addingTimeInterval(5)
        while (restartedApp.agyInFlight || AgyQuotaSource.isBusy) && Date() < switchDeadline {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.05))
        }
        precondition(!restartedApp.agyInFlight && !AgyQuotaSource.isBusy)
        try? FileManager.default.removeItem(at: fakeCount)

        // 3d: A->B->A（A 的新 sinceMs 大于上一轮 A 样本的 lastAt）-> 既不复用旧持久化缓存，也绝不读取上一轮 A 的旧磁盘样本
        let reenterSinceMs = (tTimeout.addingTimeInterval(44).timeIntervalSince1970 * 1000.0).rounded()
        writeTimeline([
            ["email": accountA, "sinceMs": 10_000],
            ["email": accountB, "sinceMs": 20_000],
            ["email": accountA, "sinceMs": reenterSinceMs]
        ])
        // 磁盘上仍留着上一轮 A（lastAt < reenterSinceMs）的样本 -> 必须被 sinceMs 下界过滤掉
        precondition(PowertoolsQuotaCache.readSnapshot(now: tTimeout.addingTimeInterval(45)) == nil,
                     "samples older than verified account sinceMs must be excluded on A->B->A")
        let appBackToA = App()
        _ = appBackToA.syncAntigravityFromPowertoolsCache(now: tTimeout.addingTimeInterval(45))
        precondition(appBackToA.menuQuotaReadings[.claudeWeekly] == nil, "A->B->A with new activation epoch must not reuse old A cache")
        precondition(appBackToA.menuQuotaReadings[.geminiWeekly] == nil, "A->B->A must not read pre-switch A samples")

        // 3e: 异常超大 sinceMs（超出 Int64 范围）-> 必须判为 .invalid 且不触发 Int64 溢出崩溃
        writeTimeline([["email": accountA, "sinceMs": 1e30]])
        let badIdentity = PowertoolsQuotaCache.currentIdentity()
        precondition(badIdentity == .invalid && badIdentity.anonymizedTag == "invalid")
        writeTimeline([
            ["email": accountA, "sinceMs": 10_000],
            ["email": accountB, "sinceMs": 20_000],
            ["email": accountA, "sinceMs": reenterSinceMs]
        ])

        // --- 场景 4：部分 CLI 响应不删旧 Claude、真实在途慢 CLI 不回退较新 Powertools、新消耗 3p 立即取代旧满额 ---
        let idA2 = PowertoolsQuotaCache.AccountIdentity.verified(email: accountA, sinceMs: reenterSinceMs)
        _ = appBackToA.reconcileAntigravityIdentity(now: tTimeout.addingTimeInterval(46))
        appBackToA.applyAntigravityQuota(cliFull, state: .ok, note: "", gen: appBackToA.agyRequestGen,
                                         why: .now, cliStartedAt: tTimeout.addingTimeInterval(45),
                                         checkMidFlightSwitch: true, startedIdentity: idA2,
                                         startedHadScope: true, startedScope: accountA, now: tTimeout.addingTimeInterval(46))
        precondition(MenuQuotaWindow.claudeWeekly.percent(for: appBackToA.menuQuotaReadings[.claudeWeekly], now: tTimeout.addingTimeInterval(46)) == 100)

        // 部分响应：只返回 Gemini，缺失 Claude -> 保留旧 Claude 100% 并标 stale + 记入 notReported，不硬删
        let geminiOnlyCLI = fullCliSummary(g5: 0.88, gw: 0.93, c5: nil, cw: nil, nowRef: tTimeout.addingTimeInterval(50))
        appBackToA.applyAntigravityQuota(geminiOnlyCLI, state: .ok, note: "", gen: appBackToA.agyRequestGen,
                                         why: .tick, cliStartedAt: tTimeout.addingTimeInterval(49),
                                         checkMidFlightSwitch: true, startedIdentity: idA2,
                                         startedHadScope: true, startedScope: accountA, now: tTimeout.addingTimeInterval(50))
        precondition(MenuQuotaWindow.claudeWeekly.percent(for: appBackToA.menuQuotaReadings[.claudeWeekly], now: tTimeout.addingTimeInterval(50)) == 100)
        precondition(appBackToA.menuQuotaReadings[.claudeWeekly]?.stale == true)
        precondition(appBackToA.agyNotReportedWindows.contains(.claudeWeekly))

        // 真实在途慢 CLI 时序：CLI 在 tSlowStart 发起（agyInFlight == true），期间磁盘写入更新的 94%（lastAt = tSlowStart + 5s）；
        // 在途轮询被 agyInFlight 跳过未先入内存，随后 tSlowStart + 10s 慢 CLI 返回旧 93% -> 提交时必须直接采纳 94% 且不倒退！
        let tSlowStart = tTimeout.addingTimeInterval(52)
        let tDiskNewer = tSlowStart.addingTimeInterval(5)
        let tSlowReturn = tSlowStart.addingTimeInterval(10)
        let newerPowertoolsMs = tDiskNewer.timeIntervalSince1970 * 1000.0
        appBackToA.agyInFlight = true
        writeSamples([
            ["id": "\(accountA)::gemini-5h", "active": true, "resetTimeMs": newerPowertoolsMs + 7200_000, "lastAt": newerPowertoolsMs,
             "checkpoints": [["atMs": newerPowertoolsMs, "fraction": 0.90]]],
            ["id": "\(accountA)::gemini-weekly", "active": true, "resetTimeMs": newerPowertoolsMs + 172800_000, "lastAt": newerPowertoolsMs,
             "checkpoints": [["atMs": newerPowertoolsMs, "fraction": 0.94]]]
        ])
        // 模拟在途 2s 轮询（返回 false，不入内存）
        precondition(!appBackToA.syncAntigravityFromPowertoolsCache(now: tDiskNewer, onlyIfFileChanged: true))
        let slowOlderCLI = fullCliSummary(g5: 0.88, gw: 0.93, c5: 1.0, cw: 1.0, nowRef: tSlowReturn)
        appBackToA.applyAntigravityQuota(slowOlderCLI, state: .ok, note: "", gen: appBackToA.agyRequestGen,
                                         why: .tick, cliStartedAt: tSlowStart,
                                         checkMidFlightSwitch: true, startedIdentity: idA2,
                                         startedHadScope: true, startedScope: accountA, now: tSlowReturn)
        precondition(MenuQuotaWindow.geminiWeekly.percent(for: appBackToA.menuQuotaReadings[.geminiWeekly], now: tSlowReturn) == 94,
                     "in-flight slower CLI must adopt fresher disk Powertools sample (94%) instead of regressing to 93%")
        precondition(MenuQuotaWindow.claudeWeekly.percent(for: appBackToA.menuQuotaReadings[.claudeWeekly], now: tSlowReturn) == 100)
        // 后续轮询也不应把 94% 拒绝或回退
        precondition(appBackToA.syncAntigravityFromPowertoolsCache(now: tSlowReturn.addingTimeInterval(1)))
        precondition(MenuQuotaWindow.geminiWeekly.percent(for: appBackToA.menuQuotaReadings[.geminiWeekly], now: tSlowReturn.addingTimeInterval(1)) == 94)

        // 失败分支：磁盘只有更老快照时绝不可覆盖内存中较新的读数；且下一次缓存轮询也不能因读数已标 stale 而倒退回旧 94%
        let tFailCheck = tSlowReturn.addingTimeInterval(2)
        appBackToA.updateMenuQuota(.geminiWeekly, remaining: 0.95, resetsAt: tFailCheck.addingTimeInterval(172800), sampledAt: tFailCheck, stale: false, now: tFailCheck)
        appBackToA.applyAntigravityQuota(nil, state: .failed("同步超时"), note: "同步超时", gen: appBackToA.agyRequestGen,
                                         why: .tick, cliStartedAt: tFailCheck, checkMidFlightSwitch: true,
                                         startedIdentity: idA2, startedHadScope: true, startedScope: accountA, now: tFailCheck.addingTimeInterval(1))
        precondition(MenuQuotaWindow.geminiWeekly.percent(for: appBackToA.menuQuotaReadings[.geminiWeekly], now: tFailCheck.addingTimeInterval(1)) == 95,
                     "failure fallback must not regress newer reading with older Powertools snapshot")
        precondition(appBackToA.menuQuotaReadings[.geminiWeekly]?.stale == true)
        _ = appBackToA.syncAntigravityFromPowertoolsCache(now: tFailCheck.addingTimeInterval(1.5))
        precondition(MenuQuotaWindow.geminiWeekly.percent(for: appBackToA.menuQuotaReadings[.geminiWeekly], now: tFailCheck.addingTimeInterval(1.5)) == 95,
                     "subsequent Powertools sync must not overwrite newer stale reading with older disk sample (94%)")

        // 新消耗的 3p 样本（0.85）必须立即取代旧满额 100%；且当慢 CLI 仅返回 Gemini（缺报 Claude）但磁盘已有新 3p 时直接采纳 85% 而不误标缺报
        let tConsumed = tFailCheck.addingTimeInterval(2)
        let consumedMs = tConsumed.timeIntervalSince1970 * 1000.0
        writeSamples([
            ["id": "\(accountA)::gemini-5h", "active": true, "resetTimeMs": consumedMs + 7200_000, "lastAt": consumedMs,
             "checkpoints": [["atMs": consumedMs, "fraction": 0.90]]],
            ["id": "\(accountA)::gemini-weekly", "active": true, "resetTimeMs": consumedMs + 172800_000, "lastAt": consumedMs,
             "checkpoints": [["atMs": consumedMs, "fraction": 0.94]]],
            ["id": "\(accountA)::3p-5h", "active": true, "resetTimeMs": consumedMs + 7200_000, "lastAt": consumedMs,
             "checkpoints": [["atMs": consumedMs, "fraction": 0.85]]],
            ["id": "\(accountA)::3p-weekly", "active": true, "resetTimeMs": consumedMs + 172800_000, "lastAt": consumedMs,
             "checkpoints": [["atMs": consumedMs, "fraction": 0.85]]]
        ])
        let partialMissingClaudeCLI = fullCliSummary(g5: 0.88, gw: 0.93, c5: nil, cw: nil, nowRef: tConsumed.addingTimeInterval(1))
        appBackToA.applyAntigravityQuota(partialMissingClaudeCLI, state: .ok, note: "", gen: appBackToA.agyRequestGen,
                                         why: .tick, cliStartedAt: tConsumed.addingTimeInterval(-2),
                                         checkMidFlightSwitch: true, startedIdentity: idA2,
                                         startedHadScope: true, startedScope: accountA, now: tConsumed.addingTimeInterval(1))
        precondition(MenuQuotaWindow.claudeWeekly.percent(for: appBackToA.menuQuotaReadings[.claudeWeekly], now: tConsumed.addingTimeInterval(1)) == 85,
                     "partial CLI omitting Claude must adopt fresh same-account 3p sample from disk")
        precondition(!appBackToA.agyNotReportedWindows.contains(.claudeWeekly))
        precondition(appBackToA.agyNextRetryAt == .distantPast)

        // 4d: 内存仍对齐 A 但磁盘时间线已切到 B（模拟间隙切号）-> 以 B 身份到达的部分回调必须因内存身份不匹配被拒绝，绝不把 A 写入 B 的磁盘缓存
        let idB2 = PowertoolsQuotaCache.AccountIdentity.verified(email: accountB, sinceMs: consumedMs + 500)
        writeTimeline([
            ["email": accountA, "sinceMs": reenterSinceMs],
            ["email": accountB, "sinceMs": consumedMs + 500]
        ])
        let genWhileAlignedA = appBackToA.agyRequestGen
        appBackToA.applyAntigravityQuota(partialMissingClaudeCLI, state: .ok, note: "", gen: genWhileAlignedA,
                                         why: .tick, cliStartedAt: tConsumed.addingTimeInterval(1),
                                         checkMidFlightSwitch: true, startedIdentity: idB2,
                                         startedHadScope: true, startedScope: accountB, now: tConsumed.addingTimeInterval(2))
        let bCheckApp = App()
        _ = bCheckApp.reconcileAntigravityIdentity(now: tConsumed.addingTimeInterval(3))
        precondition(bCheckApp.menuQuotaReadings[.claudeWeekly] == nil, "A memory must never be persisted under B identity across switch gap")
        // 恢复回 A2 身份继续 4e 测试
        writeTimeline([
            ["email": accountA, "sinceMs": 10_000],
            ["email": accountB, "sinceMs": 20_000],
            ["email": accountA, "sinceMs": reenterSinceMs]
        ])
        _ = appBackToA.reconcileAntigravityIdentity(now: tConsumed.addingTimeInterval(3))
        let deadlineGap = Date().addingTimeInterval(5)
        while (appBackToA.agyInFlight || AgyQuotaSource.isBusy) && Date() < deadlineGap {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.05))
        }

        // 4f: 超范围 resetTimeMs（1e30）与负值 resetTimeMs（含同输入对照组）、以及缓存中超范围 resetsAt 均必须被拒绝且不触发 Int 转换崩溃
        writeSamples([
            ["id": "\(accountA)::gemini-5h", "active": true, "resetTimeMs": 1e30, "lastAt": consumedMs,
             "checkpoints": [["atMs": consumedMs, "fraction": 0.90]]]
        ])
        precondition(PowertoolsQuotaCache.readSnapshot(now: tConsumed.addingTimeInterval(4)) == nil,
                     "out-of-range resetTimeMs must be rejected")
        writeTimeline([["email": accountA, "sinceMs": 0]])
        writeSamples([
            ["id": "\(accountA)::gemini-5h", "active": true, "resetTimeMs": 0.0, "lastAt": 0.0,
             "checkpoints": [["atMs": 0.0, "fraction": 0.90]]]
        ])
        precondition(PowertoolsQuotaCache.readSnapshot(now: Date(timeIntervalSince1970: -10)) != nil,
                     "control case: resetTimeMs == 0 should be accepted when now < 0")
        writeSamples([
            ["id": "\(accountA)::gemini-5h", "active": true, "resetTimeMs": -5000.0, "lastAt": 0.0,
             "checkpoints": [["atMs": 0.0, "fraction": 0.90]]]
        ])
        precondition(PowertoolsQuotaCache.readSnapshot(now: Date(timeIntervalSince1970: -10)) == nil,
                     "negative resetTimeMs must be rejected even when now < 1970")
        writeTimeline([
            ["email": accountA, "sinceMs": 10_000],
            ["email": accountB, "sinceMs": 20_000],
            ["email": accountA, "sinceMs": reenterSinceMs]
        ])

        // 4g: 更老但已通过 sinceMs 的 3p 磁盘样本（reenterSinceMs < lastAt < 刚确认的满额 100% sampledAt）在部分 CLI 缺报时绝不可覆盖较新的 100%
        let tOlder3p = tConsumed.addingTimeInterval(4)
        let older3pMs = tOlder3p.addingTimeInterval(-3).timeIntervalSince1970 * 1000.0
        precondition(older3pMs > reenterSinceMs)
        writeSamples([
            ["id": "\(accountA)::3p-weekly", "active": true, "resetTimeMs": older3pMs + 172800_000, "lastAt": older3pMs,
             "checkpoints": [["atMs": older3pMs, "fraction": 0.65]]]
        ])
        precondition(PowertoolsQuotaCache.readSnapshot(now: tOlder3p)?.readings[.claudeWeekly] != nil,
                     "disk 3p sample must pass sinceMs filter to actually exercise monotonic comparison")
        appBackToA.updateMenuQuota(.claudeWeekly, remaining: 1.0, resetsAt: nil, sampledAt: tOlder3p, stale: false, now: tOlder3p)
        appBackToA.applyAntigravityQuota(partialMissingClaudeCLI, state: .ok, note: "", gen: appBackToA.agyRequestGen,
                                         why: .tick, cliStartedAt: tOlder3p.addingTimeInterval(-2),
                                         checkMidFlightSwitch: true, startedIdentity: idA2,
                                         startedHadScope: true, startedScope: accountA, now: tOlder3p.addingTimeInterval(1))
        precondition(MenuQuotaWindow.claudeWeekly.percent(for: appBackToA.menuQuotaReadings[.claudeWeekly], now: tOlder3p.addingTimeInterval(1)) == 100,
                     "older 3p disk sample must never override newer confirmed full 100% Claude reading")
        precondition(appBackToA.menuQuotaReadings[.claudeWeekly]?.stale == true)

        // 4h: 较新内存 95%（stale）在 CLI 返回较慢值或较老已过期窗口时，绝不可被磁盘更老（但通过 sinceMs）的 94% 覆盖或被慢 CLI 删除
        appBackToA.updateMenuQuota(.geminiWeekly, remaining: 0.95, resetsAt: tOlder3p.addingTimeInterval(172800), sampledAt: tOlder3p, stale: true, now: tOlder3p)
        writeSamples([
            ["id": "\(accountA)::gemini-weekly", "active": true, "resetTimeMs": older3pMs + 172800_000, "lastAt": older3pMs,
             "checkpoints": [["atMs": older3pMs, "fraction": 0.94]]]
        ])
        precondition(PowertoolsQuotaCache.readSnapshot(now: tOlder3p)?.readings[.geminiWeekly] != nil,
                     "disk 94% sample must pass sinceMs filter to actually exercise monotonic comparison")
        let slowOverDiskCLI = fullCliSummary(g5: 0.90, gw: 0.93, c5: 1.0, cw: 1.0, nowRef: tOlder3p.addingTimeInterval(1))
        appBackToA.applyAntigravityQuota(slowOverDiskCLI, state: .ok, note: "", gen: appBackToA.agyRequestGen,
                                         why: .tick, cliStartedAt: tOlder3p.addingTimeInterval(-60),
                                         checkMidFlightSwitch: true, startedIdentity: idA2,
                                         startedHadScope: true, startedScope: accountA, now: tOlder3p.addingTimeInterval(1))
        precondition(MenuQuotaWindow.geminiWeekly.percent(for: appBackToA.menuQuotaReadings[.geminiWeekly], now: tOlder3p.addingTimeInterval(1)) == 95,
                     "older disk 94% (even if newer than slow CLI) must not overwrite newer in-memory 95%")
        let slowExpiredCLI = App.antigravityParse(["status": "SUCCESS", "command": ["name": "usage", "data": ["groups": [
            ["name": "Gemini Models", "buckets": [
                ["window": "weekly", "remaining_fraction": 0.1, "reset_time": "2020-01-01T00:00:00Z"]
            ]]
        ]]]])!
        appBackToA.applyAntigravityQuota(slowExpiredCLI, state: .ok, note: "", gen: appBackToA.agyRequestGen,
                                         why: .tick, cliStartedAt: tOlder3p.addingTimeInterval(-60),
                                         checkMidFlightSwitch: true, startedIdentity: idA2,
                                         startedHadScope: true, startedScope: accountA, now: tOlder3p.addingTimeInterval(1))
        precondition(MenuQuotaWindow.geminiWeekly.percent(for: appBackToA.menuQuotaReadings[.geminiWeekly], now: tOlder3p.addingTimeInterval(1)) == 95,
                     "slow CLI returning old expired reset must not delete newer in-memory 95%")
        let badCacheKey: String = {
            let nsPath = tmp.standardizedFileURL.path
            var h: UInt64 = 14695981039346656037
            for b in nsPath.utf8 { h ^= UInt64(b); h &*= 1099511628211 }
            return String(format: "agyVerifiedQuotaCache.v1.%016llx", h)
        }()
        let badCachePayload: [String: Any] = [
            "version": 2, "emailDigest": App().agyEmailDigest(accountA.lowercased()), "sinceMs": reenterSinceMs,
            "windows": ["geminiWeekly": ["remaining": 0.8, "sampledAt": tConsumed.timeIntervalSince1970, "resetsAt": 1e30]]
        ]
        defaults.set(try! JSONSerialization.data(withJSONObject: badCachePayload), forKey: badCacheKey)
        let badCacheApp = App()
        _ = badCacheApp.reconcileAntigravityIdentity(now: tConsumed.addingTimeInterval(4))
        precondition(badCacheApp.menuQuotaReadings[.geminiWeekly] == nil, "out-of-range cached resetsAt must be ignored without Int trap")

        // 4e: CLI 返回全部窗口均已过期重置且无新磁盘样本 -> 必须清除持久化缓存（重启不复活）并设有限冷却（不每 30s 狂刷）
        try? FileManager.default.removeItem(at: tmp.appendingPathComponent("quota-samples.json"))
        let tRevoke = tConsumed.addingTimeInterval(10)
        let expiredCLI = App.antigravityParse(["status": "SUCCESS", "command": ["name": "usage", "data": ["groups": [
            ["name": "Gemini Models", "buckets": [
                ["window": "5h", "remaining_fraction": 0.2, "reset_time": "2020-01-01T00:00:00Z"],
                ["window": "weekly", "remaining_fraction": 0.2, "reset_time": "2020-01-01T00:00:00Z"]
            ]],
            ["name": "Claude and GPT models", "buckets": [
                ["window": "5h", "remaining_fraction": 0.2, "reset_time": "2020-01-01T00:00:00Z"],
                ["window": "weekly", "remaining_fraction": 0.2, "reset_time": "2020-01-01T00:00:00Z"]
            ]]
        ]]]])!
        appBackToA.applyAntigravityQuota(expiredCLI, state: .ok, note: "", gen: appBackToA.agyRequestGen,
                                         why: .tick, cliStartedAt: tRevoke.addingTimeInterval(-2),
                                         checkMidFlightSwitch: true, startedIdentity: idA2,
                                         startedHadScope: true, startedScope: accountA, now: tRevoke)
        // 过了重置时刻：旧的 20% 绝不保留，按满额 100%（待确认）继续显示，且设有限冷却补查
        precondition(appBackToA.menuQuotaReadings[.claudeWeekly]?.remaining == 1.0 && appBackToA.menuQuotaReadings[.claudeWeekly]?.stale == true)
        precondition(appBackToA.agyNextRetryAt > tRevoke, "cleared expired windows must set bounded cooldown instead of .distantPast")
        let afterRevokeApp = App()
        _ = afterRevokeApp.reconcileAntigravityIdentity(now: tRevoke.addingTimeInterval(1))
        precondition(afterRevokeApp.menuQuotaReadings[.claudeWeekly].map { $0.remaining == 1.0 } ?? true, "restart must never resurrect the pre-reset 20% reading")

        // --- 场景 5：第 24 分钟真实调度器触发续查（绕过 295/895s 节流），同时 Claude 保持可见 ---
        try? FileManager.default.removeItem(at: fakeCount)
        let t24Base = Date()
        let t24Ms = t24Base.timeIntervalSince1970 * 1000.0
        writeTimeline([["email": accountA, "sinceMs": 40_000]])
        writeSamples([
            ["id": "\(accountA)::gemini-5h", "active": true, "resetTimeMs": t24Ms + 7200_000, "lastAt": t24Ms - 5_000,
             "checkpoints": [["atMs": t24Ms - 5_000, "fraction": 0.90]]],
            ["id": "\(accountA)::gemini-weekly", "active": true, "resetTimeMs": t24Ms + 172800_000, "lastAt": t24Ms - 5_000,
             "checkpoints": [["atMs": t24Ms - 5_000, "fraction": 0.94]]]
        ])
        let schedApp = App()
        _ = schedApp.syncAntigravityFromPowertoolsCache(now: t24Base)
        let sampled24mAgo = t24Base.addingTimeInterval(-MenuQuotaReading.noResetProactiveRefreshAge - 10)
        schedApp.updateMenuQuotas([
            (.claudeFiveHour, 1.0, nil, sampled24mAgo, false),
            (.claudeWeekly, 1.0, nil, sampled24mAgo, false)
        ], now: t24Base)
        // 故意把 agyLiveAt 设在仅 120 秒前（小于 295/895s 普通节流），验证 24 分钟提前续期不受健康节流阻挡
        schedApp.agyLiveAt = t24Base.addingTimeInterval(-120)
        schedApp.agyNextRetryAt = .distantPast
        schedApp.refreshAntigravityQuota(.tick, now: t24Base)
        precondition(schedApp.agyInFlight, "24-min proactive renewal must launch CLI on .tick even within 295/895s window")
        let deadline = Date().addingTimeInterval(5)
        while (schedApp.agyInFlight || AgyQuotaSource.isBusy) && Date() < deadline {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.05))
        }
        precondition(!schedApp.agyInFlight && !AgyQuotaSource.isBusy)
        let hits = (try? String(contentsOf: fakeCount, encoding: .utf8))?.split(separator: "\n").count ?? 0
        precondition(hits == 1, "expected exactly 1 proactive renewal CLI call, got \(hits)")
        precondition(MenuQuotaWindow.claudeWeekly.percent(for: schedApp.menuQuotaReadings[.claudeWeekly]) == 100)

        // --- 场景 6：真实开关 OFF -> ON 拒绝旧代次回调 + SingleInstanceLock 互斥与失败分支校验 ---
        defaults.setVolatileDomain(["gptQuota": true], forName: UserDefaults.argumentDomain)
        let savedAgyPref = defaults.object(forKey: "agyQuota")
        let savedGemPref = defaults.object(forKey: "geminiQuota")
        let savedClaPref = defaults.object(forKey: "claudeQuota")
        defaults.set(true, forKey: "agyQuota")
        defaults.set(true, forKey: "geminiQuota")
        defaults.set(true, forKey: "claudeQuota")
        defer {
            if let savedAgyPref { defaults.set(savedAgyPref, forKey: "agyQuota") } else { defaults.removeObject(forKey: "agyQuota") }
            if let savedGemPref { defaults.set(savedGemPref, forKey: "geminiQuota") } else { defaults.removeObject(forKey: "geminiQuota") }
            if let savedClaPref { defaults.set(savedClaPref, forKey: "claudeQuota") } else { defaults.removeObject(forKey: "claudeQuota") }
        }
        try? FileManager.default.removeItem(at: fakeCount)
        let toggleApp = App()
        let oldGen = toggleApp.agyRequestGen
        toggleApp.setGeminiQuota(false)
        toggleApp.setClaudeQuota(false)
        precondition(!toggleApp.anyAntigravityQuotaEnabled)
        precondition(!toggleApp.agyInFlight)
        toggleApp.setClaudeQuota(true) // ON（gen 推进 + 实际拉起 1 次 CLI）
        precondition(toggleApp.claudeQuotaEnabled && !toggleApp.geminiQuotaEnabled)
        precondition(toggleApp.agyRequestGen >= oldGen + 3)
        let deadline2 = Date().addingTimeInterval(5)
        while (toggleApp.agyInFlight || AgyQuotaSource.isBusy) && Date() < deadline2 {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.05))
        }
        let toggleHits = (try? String(contentsOf: fakeCount, encoding: .utf8))?.split(separator: "\n").count ?? 0
        precondition(toggleHits == 1, "OFF->ON must spawn exactly 1 CLI, got \(toggleHits)")
        toggleApp.updateMenuQuota(.claudeWeekly, remaining: 0.77, resetsAt: Date().addingTimeInterval(3600))
        toggleApp.applyAntigravityQuota(cliFull, state: .ok, note: "", gen: oldGen, now: Date())
        precondition(MenuQuotaWindow.claudeWeekly.percent(for: toggleApp.menuQuotaReadings[.claudeWeekly]) == 77,
                     "stale callback from before toggle must be rejected by agyRequestGen")

        // SingleInstanceLock：第二个持锁者返回 .alreadyRunning；非法不可创建路径返回 .failed（绝不放行）；释放后可再次获取
        let lockFile = tmp.appendingPathComponent("instance.lock")
        SingleInstanceLock.release()
        precondition(SingleInstanceLock.acquire(at: lockFile) == .acquired)
        let secondFD = Darwin.open(lockFile.path, O_RDWR)
        precondition(secondFD >= 0)
        precondition(!SingleInstanceLock.tryLockFD(secondFD), "second lock holder must fail while first holds flock")
        Darwin.close(secondFD)
        SingleInstanceLock.release()
        // 把一个普通文件当作父目录来构造 open/mkdir 必败路径
        let badLockPath = lockFile.appendingPathComponent("nested.lock")
        let badResult = SingleInstanceLock.acquire(at: badLockPath)
        if case .failed = badResult {} else {
            preconditionFailure("lock open failure must return .failed instead of failing open, got \(badResult)")
        }
        let thirdFD = Darwin.open(lockFile.path, O_RDWR)
        precondition(thirdFD >= 0 && SingleInstanceLock.tryLockFD(thirdFD))
        SingleInstanceLock.unlockFD(thirdFD)
        Darwin.close(thirdFD)

        // GPT 5 小时 + 本周双窗同步（Sub2 + 本地 Codex + 单窗过期清理）
        let gptTestHost = "127.0.0.1"
        let tGpt = Date()
        defaults.setVolatileDomain(["agyQuota": true, "gptQuota": true, "userHidden": true, "sub2QuotaHost": gptTestHost],
                                   forName: UserDefaults.argumentDomain)
        defer {
            defaults.removeObject(forKey: "sub2FiveHourVerified." + gptTestHost)
            defaults.removeObject(forKey: "sub2WeeklyVerified." + gptTestHost)
        }
        let gptApp = App()
        let sub2Snap = Sub2QuotaSnapshot(
            fiveHour: Sub2WeeklyQuota(row: "100|\(tGpt.timeIntervalSince1970 - 30)|\(tGpt.timeIntervalSince1970 + 3600)")!,
            weekly: Sub2WeeklyQuota(row: "16|\(tGpt.timeIntervalSince1970 - 30)|\(tGpt.timeIntervalSince1970 + 500000)")!
        )
        gptApp.applySub2Quota(sub2Snap, host: gptTestHost, gen: gptApp.codexRequestGen, now: tGpt)
        precondition(MenuQuotaWindow.codexFiveHour.percent(for: gptApp.menuQuotaReadings[.codexFiveHour], now: tGpt) == 0)
        precondition(MenuQuotaWindow.codexWeekly.percent(for: gptApp.menuQuotaReadings[.codexWeekly], now: tGpt) == 84)
        // 仅 5 小时过了重置时刻：5 小时回满为 100%，本周保留 84%
        gptApp.purgeExpiredQuotaDisplay(now: tGpt.addingTimeInterval(3605))
        precondition(MenuQuotaWindow.codexFiveHour.percent(for: gptApp.menuQuotaReadings[.codexFiveHour], now: tGpt.addingTimeInterval(3605)) == 100)
        precondition(MenuQuotaWindow.codexWeekly.percent(for: gptApp.menuQuotaReadings[.codexWeekly], now: tGpt.addingTimeInterval(3605)) == 84)
        // 本地 Codex 模式同步 5 小时（300m）与本周（10080m）
        defaults.setVolatileDomain(["agyQuota": true, "gptQuota": true, "userHidden": true],
                                   forName: UserDefaults.argumentDomain)
        gptApp.applyCodex(rateLimits: [
            "primary": ["windowDurationMins": 300, "usedPercent": 35, "resetsAt": tGpt.timeIntervalSince1970 + 7200],
            "secondary": ["windowDurationMins": 10080, "usedPercent": 20, "resetsAt": tGpt.timeIntervalSince1970 + 500000]
        ], error: nil, ms: 120)
        precondition(MenuQuotaWindow.codexFiveHour.percent(for: gptApp.menuQuotaReadings[.codexFiveHour], now: tGpt) == 65)
        precondition(MenuQuotaWindow.codexWeekly.percent(for: gptApp.menuQuotaReadings[.codexWeekly], now: tGpt) == 80)

        // 清理测试命名空间写入的 defaults 缓存键
        let nsPath = tmp.standardizedFileURL.path
        var nsHash: UInt64 = 14695981039346656037
        for b in nsPath.utf8 { nsHash ^= UInt64(b); nsHash &*= 1099511628211 }
        defaults.removeObject(forKey: String(format: "agyVerifiedQuotaCache.v1.%016llx", nsHash))
        defaults.setVolatileDomain(["agyQuota": true, "gptQuota": true, "userHidden": true],
                                   forName: UserDefaults.argumentDomain)
    }

    /// 回归测试：防止唤醒断网触发 agy 交互式 OAuth 弹窗，并避免 1970 占位时间导致每 2 分钟高频冷启动
    @MainActor
    static func checkAgyPreflightWakeQuietAndCooldown() {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("quotum-preflight-\(UUID().uuidString)", isDirectory: true)
        try! FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer {
            AgyQuotaSource.resetCacheForTesting()
            try? FileManager.default.removeItem(at: tmp)
        }

        // 1. shouldRunPreflight 规则校验
        precondition(AgyQuotaSource.shouldRunPreflight(for: "/Applications/Gemini.app/Contents/Helpers/agy", env: [:]))
        precondition(!AgyQuotaSource.shouldRunPreflight(for: "/tmp/fake-agy.sh", env: [:]))
        precondition(!AgyQuotaSource.shouldRunPreflight(for: "/Applications/Gemini.app/Contents/Helpers/agy", env: ["QUOTUM_AGY_BIN": "/tmp/fake-agy.sh"]))
        precondition(!AgyQuotaSource.shouldRunPreflight(for: "/Applications/Gemini.app/Contents/Helpers/agy", env: ["QUOTUM_AGY_SKIP_PREFLIGHT": "1"]))
        precondition(AgyQuotaSource.shouldRunPreflight(for: "/tmp/fake-agy.sh", env: ["QUOTUM_AGY_FORCE_PREFLIGHT": "1"]))

        // 2. 预检失败（模拟刚唤醒断网）：绝不启动 agy 子进程，返回“等待网络恢复”并释放锁
        let hitFile = tmp.appendingPathComponent("hit.txt")
        let envFile = tmp.appendingPathComponent("env.txt")
        let scriptPath = tmp.appendingPathComponent("env-check.sh")
        let script = """
        #!/bin/sh
        echo hit >> "\(hitFile.path)"
        printf 'CI=%s\\nNO_BROWSER=%s\\n' "$CI" "$NO_BROWSER" > "\(envFile.path)"
        echo '{"status":"SUCCESS","command":{"name":"usage","data":{"groups":[{"name":"Gemini Models","buckets":[{"window":"5h","remaining_fraction":0.8,"reset_time":"2099-12-08T06:00:21Z"},{"window":"weekly","remaining_fraction":0.8,"reset_time":"2099-12-08T06:00:21Z"}]},{"name":"Claude and GPT models","buckets":[{"window":"5h","remaining_fraction":0.37,"reset_time":"1970-01-01T00:00:00Z"},{"window":"weekly","remaining_fraction":0.24,"reset_time":"2099-12-09T08:28:38Z"}]}]}}}'
        """
        try! script.write(to: scriptPath, atomically: true, encoding: .utf8)
        chmod(scriptPath.path, 0o755)

        AgyQuotaSource.preflightProbe = { cb in cb(false) }
        let semOff = DispatchSemaphore(value: 0)
        let semOffIdle = DispatchSemaphore(value: 0)
        var offObj: Any?
        var offErr: String?
        var offIdleCalled = false
        AgyQuotaSource.queryLive(binary: scriptPath.path, timeout: 5, onIdle: {
            offIdleCalled = true
            semOffIdle.signal()
        }) { obj, err, _ in
            offObj = obj; offErr = err; semOff.signal()
        }
        precondition(semOff.wait(timeout: .now() + 3) == .success)
        precondition(semOffIdle.wait(timeout: .now() + 3) == .success)
        waitUntilIdle()
        precondition(offObj == nil && offErr == "等待网络恢复")
        precondition(offIdleCalled)
        precondition(!FileManager.default.fileExists(atPath: hitFile.path), "offline preflight must NOT spawn agy")

        // 3. 预检通过：正常执行并注入 CI=true 与 NO_BROWSER=1
        AgyQuotaSource.preflightProbe = { cb in cb(true) }
        let semOn = DispatchSemaphore(value: 0)
        var onObj: Any?
        var onErr: String?
        AgyQuotaSource.queryLive(binary: scriptPath.path, timeout: 5) { obj, err, _ in
            onObj = obj; onErr = err; semOn.signal()
        }
        precondition(semOn.wait(timeout: .now() + 5) == .success)
        waitUntilIdle()
        precondition(onErr == nil && onObj != nil)
        let capturedEnv = (try? String(contentsOf: envFile, encoding: .utf8)) ?? ""
        precondition(capturedEnv.contains("CI=true") && capturedEnv.contains("NO_BROWSER=1"),
                     "agy subprocess must receive CI=true and NO_BROWSER=1, got: \(capturedEnv)")
        AgyQuotaSource.preflightProbe = nil

        // 4. 唤醒静默窗：刚唤醒 20s 内 .tick 绝不拉起 CLI；静默窗过期后允许恢复
        setenv("QUOTUM_POWERTOOLS_QUOTA_DIR", "", 1)
        setenv("QUOTUM_AGY_BIN", scriptPath.path, 1)
        defer {
            unsetenv("QUOTUM_POWERTOOLS_QUOTA_DIR")
            unsetenv("QUOTUM_AGY_BIN")
        }
        defaults.setVolatileDomain(["agyQuota": true, "gptQuota": false, "userHidden": true],
                                   forName: UserDefaults.argumentDomain)
        let wakeApp = App()
        let tWake = Date()
        wakeApp.scheduleAntigravityPostWakeRefresh(delay: 20, now: tWake)
        defer {
            wakeApp.agyWakeWorkItem?.cancel()
            wakeApp.agyWakeWorkItem = nil
        }
        precondition(wakeApp.agyWakeQuietUntil >= tWake.addingTimeInterval(19.5))
        wakeApp.refreshAntigravityQuota(.tick, now: tWake.addingTimeInterval(5))
        precondition(!wakeApp.agyInFlight, ".tick inside wake quiet window must not launch agy")

        // 5. CLI 成功返回但含 1970-01-01 占位非满额窗口时，空闲按 900s、活跃按 300s 冷却（不再每 120s 高频冷启动）
        let parsed = App.antigravityParse(onObj!)!
        let tNow = Date()
        wakeApp.agyBusyAt = nil
        wakeApp.applyAntigravityQuota(parsed, state: .ok, note: "", gen: wakeApp.agyRequestGen, why: .tick, cliStartedAt: tNow, now: tNow)
        precondition(abs(wakeApp.agyNextRetryAt.timeIntervalSince(tNow) - 900) < 1.0,
                     "idle post-success recovery cooldown should be 900s, got \(wakeApp.agyNextRetryAt.timeIntervalSince(tNow))")
        wakeApp.agyBusyAt = tNow.addingTimeInterval(-60)
        wakeApp.applyAntigravityQuota(parsed, state: .ok, note: "", gen: wakeApp.agyRequestGen, why: .tick, cliStartedAt: tNow, now: tNow)
        precondition(abs(wakeApp.agyNextRetryAt.timeIntervalSince(tNow) - 300) < 1.0,
                     "busy post-success recovery cooldown should be 300s, got \(wakeApp.agyNextRetryAt.timeIntervalSince(tNow))")
    }

    /// 回归与新增能力测试：reopen 防误弹 + 跨天时间格式化 + 纯白名单日志零泄露 + Codex 真实周期与动态展示 + 持久化缓存 + GPT 独立错误态
    @MainActor
    static func checkReopenGuardAndGptEnhancements(logFile: URL) {
        // 1. reopen 过滤（保留 297551a 保护语义）：后台静默拉起绝不弹额度面板；前台双击允许弹出
        precondition(!App.shouldShowPopoverOnReopen(isActive: false))
        precondition(App.shouldShowPopoverOnReopen(isActive: true))

        // 2. 跨天时间格式化：今日 HH:mm，非今日 MM/dd HH:mm
        let tz = TimeZone(secondsFromGMT: 8 * 3600)!
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = tz
        let dNow = cal.date(from: DateComponents(year: 2026, month: 12, day: 17, hour: 17, minute: 40))!
        let dSameDay = cal.date(from: DateComponents(year: 2026, month: 12, day: 17, hour: 9, minute: 5))!
        let dCrossDay = cal.date(from: DateComponents(year: 2026, month: 12, day: 14, hour: 15, minute: 51))!
        precondition(MenuQuotaWindow.formatConfirmedTime(dSameDay, now: dNow, timeZone: tz) == "09:05")
        precondition(MenuQuotaWindow.formatConfirmedTime(dCrossDay, now: dNow, timeZone: tz) == "12/14 15:51")

        // 3. Blocker 1：向真实子进程 stderr 注入 JSON access_token / Authorization Basic / 多段 Cookie，断言落盘日志零残留
        let secretTmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("quotum-secret-stderr-\(UUID().uuidString)", isDirectory: true)
        try! FileManager.default.createDirectory(at: secretTmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: secretTmp) }

        let fakeSecretCodex = secretTmp.appendingPathComponent("fake-secret-codex.sh")
        let fakeSecretScript = """
        #!/bin/sh
        printf '{"access_token":"tok_json_secret_999","refresh_token":"ref_secret_888"}\\n' >&2
        printf 'Authorization: Basic dXNlcjpwYXNzMTIz\\n' >&2
        printf 'Cookie: sid=aaa_secret; csrf=bbb_secret; session=ccc_secret\\n' >&2
        printf 'RAW_STDERR_MARKER_XYZ authentication required\\n' >&2
        exit 42
        """
        try! fakeSecretScript.write(to: fakeSecretCodex, atomically: true, encoding: .utf8)
        chmod(fakeSecretCodex.path, 0o755)

        let semSecret = DispatchSemaphore(value: 0)
        var secretRl: [String: Any]?
        var secretErr: String?
        var secretCat: SubprocessErrorCategory?
        var secretExit: Int32?
        var secretMs = 0
        CodexQuotaSource.queryLiveDetailed(binary: fakeSecretCodex.path, timeout: 5) { rl, err, cat, code, ms in
            secretRl = rl; secretErr = err; secretCat = cat; secretExit = code; secretMs = ms
            semSecret.signal()
        }
        precondition(semSecret.wait(timeout: .now() + 5) == .success)
        precondition(secretRl == nil && secretCat == .codexAuthRequired)

        defaults.setVolatileDomain(["agyQuota": false, "gptQuota": true, "gptQuotaSourceMode": "codex"],
                                   forName: UserDefaults.argumentDomain)
        let logApp = App()
        logApp.applyCodex(rateLimits: secretRl,
                          error: secretErr,
                          errorCategory: secretCat,
                          exitCode: secretExit,
                          ms: secretMs,
                          gen: logApp.codexRequestGen,
                          now: dNow)
        precondition(logApp.gptSyncState == .failed("需先登录本机 Codex"))

        // 同时触发 Sub2 失败结构化日志
        defaults.setVolatileDomain(["agyQuota": false, "gptQuota": true, "gptQuotaSourceMode": "sub2", "sub2QuotaHost": "secret-host.internal"],
                                   forName: UserDefaults.argumentDomain)
        let sub2FailCat = Sub2WeeklyQuota.classifyErrorCategory(
            error: nil,
            exitCode: 255,
            stderr: #"{"access_token":"tok_json_secret_999"} Authorization: Basic dXNlcjpwYXNzMTIz Cookie: sid=aaa_secret; csrf=bbb_secret Permission denied (publickey)"#,
            stdoutEmpty: true
        )
        precondition(sub2FailCat == .sshAuthFailed)
        logApp.applySub2QuotaResult(
            Sub2FetchResult(snapshot: nil, errorKind: .authFailed, errorCategory: sub2FailCat, exitCode: 255, durationMs: 88),
            host: "secret-host.internal",
            port: nil,
            user: nil,
            gen: logApp.codexRequestGen,
            now: dNow
        )

        App.logQueue.sync {}
        let loggedContent = (try? String(contentsOf: logFile, encoding: .utf8)) ?? ""
        for forbidden in [
            "access_token", "tok_json_secret_999", "ref_secret_888",
            "Authorization", "Basic", "dXNlcjpwYXNzMTIz",
            "Cookie", "aaa_secret", "bbb_secret", "ccc_secret",
            "RAW_STDERR_MARKER_XYZ", "secret-host.internal"
        ] {
            precondition(!loggedContent.contains(forbidden),
                         "log file must NEVER contain subprocess/secret text '\(forbidden)', got:\n\(loggedContent)")
        }
        precondition(loggedContent.contains("[codex] status=failed category=codex_auth_required"),
                     "expected whitelist codex structured log, got:\n\(loggedContent)")
        precondition(loggedContent.contains("[sub2] status=failed category=ssh_auth_failed exit=255 ms=88"),
                     "expected whitelist sub2 structured log, got:\n\(loggedContent)")

        // 4. Blocker 1（二审收严）：本机 Codex 固定标签严格精确匹配 300 / 10080 分钟；其余一切时长（240/360/9900/10260/60/1440/20160）全部归入 others 按真实时长渲染
        precondition(MenuQuotaWindow.formatDurationLabel(minutes: 60) == "1 小时")
        precondition(MenuQuotaWindow.formatDurationLabel(minutes: 240) == "4 小时")
        precondition(MenuQuotaWindow.formatDurationLabel(minutes: 300) == "5 小时")
        precondition(MenuQuotaWindow.formatDurationLabel(minutes: 360) == "6 小时")
        precondition(MenuQuotaWindow.formatDurationLabel(minutes: 1440) == "24 小时")
        precondition(MenuQuotaWindow.formatDurationLabel(minutes: 9900) == "165 小时")
        precondition(MenuQuotaWindow.formatDurationLabel(minutes: 10080) == "本周")
        precondition(MenuQuotaWindow.formatDurationLabel(minutes: 10260) == "171 小时")
        precondition(MenuQuotaWindow.formatDurationLabel(minutes: 20160) == "14 天")

        // 300m + 20160m（14 天）：fiveHour 匹配 300m，weekly 必须为 nil，20160m 落在 others 并标注「GPT 14 天」
        let extLong = CodexQuotaSource.extractWindows(from: [
            "primary": ["windowDurationMins": 300, "usedPercent": -8, "resetsAt": 2_000_000_000],
            "secondary": ["windowDurationMins": 20160, "usedPercent": 112.5, "resetsAt": 2_000_500_000]
        ])
        precondition(extLong.fiveHour?.usedPercent == 0 && extLong.fiveHour?.remaining == 1.0)
        precondition(extLong.weekly == nil, "14-day (20160m) window must NOT impersonate weekly")
        precondition(extLong.others.count == 1)
        precondition(extLong.others[0].usedPercent == 100 && extLong.others[0].remaining == 0.0)
        precondition(extLong.others[0].displayTitle == "GPT 14 天")

        // 300m + 1440m（24 小时）：fiveHour 匹配 300m，weekly 必须为 nil，1440m 落在 others 并标注「GPT 24 小时」
        let extDaily = CodexQuotaSource.extractWindows(from: [
            "primary": ["windowDurationMins": 300, "usedPercent": 25, "resetsAt": 2_000_000_000],
            "secondary": ["windowDurationMins": 1440, "usedPercent": 60, "resetsAt": 2_000_100_000]
        ])
        precondition(extDaily.fiveHour?.usedPercent == 25)
        precondition(extDaily.weekly == nil, "24h (1440m) window must NOT impersonate weekly")
        precondition(extDaily.others.count == 1 && extDaily.others[0].usedPercent == 60)
        precondition(extDaily.others[0].displayTitle == "GPT 24 小时")

        // 60m（1 小时）+ 1440m（24 小时）：两者均不塞入 5 小时 / 本周槽位
        let extHourlyDaily = CodexQuotaSource.extractWindows(from: [
            "primary": ["windowDurationMins": 60, "usedPercent": 15, "resetsAt": 2_000_000_000],
            "secondary": ["windowDurationMins": 1440, "usedPercent": 45, "resetsAt": 2_000_100_000]
        ])
        precondition(extHourlyDaily.fiveHour == nil && extHourlyDaily.weekly == nil)
        precondition(extHourlyDaily.others.map(\.displayTitle) == ["GPT 1 小时", "GPT 24 小时"])

        // 严格精确匹配校验：仅 300 -> 5h、10080 -> 本周；240/360/9900/10260 全部归入 others 按真实时长显示
        let extExact = CodexQuotaSource.extractWindows(from: [
            "primary": ["windowDurationMins": 300, "usedPercent": 10],
            "secondary": ["windowDurationMins": 10080, "usedPercent": 20]
        ])
        precondition(extExact.fiveHour?.windowDurationMins == 300 && extExact.weekly?.windowDurationMins == 10080 && extExact.others.isEmpty)

        let extNearLow = CodexQuotaSource.extractWindows(from: [
            "primary": ["windowDurationMins": 240, "usedPercent": 10],
            "secondary": ["windowDurationMins": 9900, "usedPercent": 20]
        ])
        precondition(extNearLow.fiveHour == nil && extNearLow.weekly == nil)
        precondition(extNearLow.others.map(\.displayTitle) == ["GPT 4 小时", "GPT 165 小时"])

        let extNearHigh = CodexQuotaSource.extractWindows(from: [
            "primary": ["windowDurationMins": 360, "usedPercent": 15],
            "secondary": ["windowDurationMins": 10260, "usedPercent": 25]
        ])
        precondition(extNearHigh.fiveHour == nil && extNearHigh.weekly == nil)
        precondition(extNearHigh.others.map(\.displayTitle) == ["GPT 6 小时", "GPT 171 小时"])

        // 非 10080 时长即便强行放入 .codexWeekly 读数，状态栏也绝不冒充本周百分比
        let fakeWeeklyReadings: [MenuQuotaWindow: MenuQuotaReading] = [
            .codexWeekly: MenuQuotaReading(remaining: 0.8, resetsAt: dNow.addingTimeInterval(3600), sampledAt: dNow, stale: false, windowDurationMins: 9900)
        ]
        precondition(MenuQuotaWindow.statusBarSummary(readings: fakeWeeklyReadings, enabled: [.codexWeekly], now: dNow) == "GPT --")

        // 应用 300m + 1440m 到 App：菜单栏周额度保持 GPT --（不把 24h 误当本周），弹层动态展示 GPT 5 小时 + GPT 24 小时
        defaults.setVolatileDomain(["agyQuota": false, "gptQuota": true, "gptQuotaSourceMode": "codex"],
                                   forName: UserDefaults.argumentDomain)
        let cycleApp = App()
        cycleApp.applyCodex(rateLimits: [
            "primary": ["windowDurationMins": 300, "usedPercent": 25, "resetsAt": dNow.addingTimeInterval(3600).timeIntervalSince1970],
            "secondary": ["windowDurationMins": 1440, "usedPercent": 60, "resetsAt": dNow.addingTimeInterval(50000).timeIntervalSince1970]
        ], error: nil, ms: 80, gen: cycleApp.codexRequestGen, now: dNow)
        precondition(cycleApp.menuQuotaReadings[.codexFiveHour]?.remaining == 0.75)
        precondition(cycleApp.menuQuotaReadings[.codexWeekly] == nil)
        precondition(cycleApp.codexExtraReadings.count == 1 && cycleApp.codexExtraReadings[0].title == "GPT 24 小时")
        precondition(MenuQuotaWindow.statusBarSummary(readings: cycleApp.menuQuotaReadings, enabled: cycleApp.enabledQuotaWindows(), now: dNow) == "GPT --")

        func allTextFields(in view: NSView) -> [String] {
            var texts: [String] = []
            if let tf = view as? NSTextField { texts.append(tf.stringValue) }
            for sub in view.subviews { texts.append(contentsOf: allTextFields(in: sub)) }
            return texts
        }
        let cyclePop = QuotaPopoverView(onRefreshNow: {}, onOpenPreferences: {}, onQuit: {})
        cyclePop.update(
            windows: [.codexFiveHour, .codexWeekly],
            readings: cycleApp.menuQuotaReadings,
            codexExtraReadings: cycleApp.codexExtraReadings,
            agySyncState: .idle,
            gptSyncState: cycleApp.gptSyncState,
            now: dNow
        )
        let cycleTexts = allTextFields(in: cyclePop)
        precondition(cycleTexts.contains("GPT 5 小时") && cycleTexts.contains("75%"))
        precondition(cycleTexts.contains("GPT 24 小时") && cycleTexts.contains("40%"))
        precondition(!cycleTexts.contains("GPT 本周"), "24h window must NOT render a fake GPT 本周 row, got: \(cycleTexts)")

        // 5. CodexQuotaSource 二进制优先级：PATH / Homebrew / usr-local 正式版 > ChatGPT.app 内嵌版
        let bundledPath = "/Applications/ChatGPT.app/Contents/Resources/codex-cli/bin/codex"
        let brewPath = "/opt/homebrew/bin/codex"
        let customPath = "/custom/bin/codex"
        let pickedFromPath = CodexQuotaSource.resolveBinary(
            env: ["PATH": "/custom/bin:/usr/bin"],
            homeDir: "/tmp/home",
            isExecutable: { $0 == customPath || $0 == brewPath || $0 == bundledPath },
            shellLookup: { nil }
        )
        precondition(pickedFromPath == customPath)
        let pickedFromBrew = CodexQuotaSource.resolveBinary(
            env: ["PATH": "/usr/bin"],
            homeDir: "/tmp/home",
            isExecutable: { $0 == brewPath || $0 == bundledPath },
            shellLookup: { nil }
        )
        precondition(pickedFromBrew == brewPath)
        let pickedBundledLast = CodexQuotaSource.resolveBinary(
            env: ["PATH": "/usr/bin"],
            homeDir: "/tmp/home",
            isExecutable: { $0 == bundledPath },
            shellLookup: { nil }
        )
        precondition(pickedBundledLast == bundledPath)

        // 6. CodexQuotaSource UserDefaults 跨重启持久化缓存 v2（含非常规周期 extras）
        let cacheSuite = "io.github.quotum.test.codexcache.\(UUID().uuidString)"
        guard let cacheStore = UserDefaults(suiteName: cacheSuite) else {
            fatalError("failed to create isolated cacheStore: \(cacheSuite)")
        }
        defer { cacheStore.removePersistentDomain(forName: cacheSuite) }
        let tCache = Date()
        CodexQuotaSource.saveCachedReadings(
            fiveHour: MenuQuotaReading(remaining: 0.75, resetsAt: tCache.addingTimeInterval(3600), sampledAt: tCache.addingTimeInterval(-120), stale: false, windowDurationMins: 300),
            weekly: MenuQuotaReading(remaining: 0.46, resetsAt: tCache.addingTimeInterval(86400), sampledAt: tCache.addingTimeInterval(-120), stale: false, windowDurationMins: 10080),
            extras: [
                CodexExtraReading(durationMins: 1440, reading: MenuQuotaReading(remaining: 0.40, resetsAt: tCache.addingTimeInterval(43200), sampledAt: tCache.addingTimeInterval(-120), stale: false, windowDurationMins: 1440))
            ],
            store: cacheStore,
            now: tCache
        )
        let restoredState = CodexQuotaSource.loadCachedState(store: cacheStore, now: tCache)
        precondition(MenuQuotaWindow.codexFiveHour.percent(for: restoredState.windows[.codexFiveHour], now: tCache) == 75)
        precondition(MenuQuotaWindow.codexWeekly.percent(for: restoredState.windows[.codexWeekly], now: tCache) == 46)
        precondition(restoredState.windows[.codexWeekly]?.stale == true)
        precondition(restoredState.extras.count == 1 && restoredState.extras[0].title == "GPT 24 小时" && restoredState.extras[0].reading.stale == true)

        // 7. Codex 扩展人话错误映射（未登录 / 离线 / 超时 / 不支持 / 空窗口）
        precondition(CodexQuotaSource.humanErrorMessage(from: "codex account authentication required") == "需先登录本机 Codex")
        precondition(CodexQuotaSource.humanErrorMessage(from: "401 unauthorized: not logged in") == "需先登录本机 Codex")
        precondition(CodexQuotaSource.humanErrorMessage(from: "没找到 codex 程序") == "未找到本机 Codex")
        precondition(CodexQuotaSource.humanErrorMessage(from: "超时（15 秒没回）") == "本机 Codex 响应超时")
        precondition(CodexQuotaSource.humanErrorMessage(from: "request ETIMEDOUT") == "本机 Codex 响应超时")
        precondition(CodexQuotaSource.humanErrorMessage(from: "fetch failed: ENOTFOUND api.openai.com") == "本机 Codex 网络未连接")
        precondition(CodexQuotaSource.humanErrorMessage(from: "method not found") == "当前本机 Codex 版本不支持额度查询")
        precondition(CodexQuotaSource.humanErrorMessage(from: "Codex 服务没给额度") == "未获取到有效额度窗口")

        // 8. runBounded stderr 捕获测试（仅用于内存分类）
        let semErr = DispatchSemaphore(value: 0)
        var capturedStderr = ""
        AgyQuotaSource.runBounded(executable: "/bin/sh", arguments: ["-c", "echo err-tail >&2; exit 2"], timeout: 5) { res in
            capturedStderr = res.stderrText
            semErr.signal()
        }
        precondition(semErr.wait(timeout: .now() + 5) == .success)
        precondition(capturedStderr.contains("err-tail"))

        // 9. Popover 渲染带错误态的 GPT 沿用记录与无读数错误文案
        let pop = QuotaPopoverView(onRefreshNow: {}, onOpenPreferences: {}, onQuit: {})
        pop.update(
            windows: [.codexFiveHour, .codexWeekly],
            readings: [
                .codexWeekly: MenuQuotaReading(remaining: 0.46, resetsAt: dNow.addingTimeInterval(86400), sampledAt: dCrossDay, stale: true)
            ],
            agySyncState: .idle,
            gptSyncState: .failed("远端连接超时"),
            now: dNow
        )
        let texts = allTextFields(in: pop)
        precondition(texts.contains(where: { $0.contains("远端连接超时，暂显上次记录（12/14 15:51）") }),
                     "expected cross-day stale error subtitle, got: \(texts)")
        precondition(texts.contains("远端连接超时"), "expected missing 5h row to show GPT error, got: \(texts)")
    }

    /// 一审 Blocker 2 及 4 项关键边界风险专项回归测试
    @MainActor
    static func checkFirstAuditBlockersAndRisks() {
        let now = Date()

        // === Blocker 2：远端目标缓存键完整连接身份隔离 + 仅 user==nil && port==nil 允许兼容历史旧键 ===
        precondition(App.sub2CacheScope(host: "MyVPS.Example", port: nil, user: nil) == "@myvps.example:ssh-config")
        precondition(App.sub2CacheScope(host: "MyVPS.Example", port: 2222, user: nil) == "@myvps.example:2222")
        precondition(App.sub2CacheScope(host: "MyVPS.Example", port: nil, user: "ops") == "ops@myvps.example:ssh-config")
        precondition(App.sub2CacheScope(host: "MyVPS.Example", port: 2222, user: "ops") == "ops@myvps.example:2222")

        let legacyHost = "legacy-box.test"
        let isoSuite = "io.github.quotum.test.sub2scope.\(UUID().uuidString)"
        guard let isoStore = UserDefaults(suiteName: isoSuite) else {
            fatalError("failed to create isolated isoStore: \(isoSuite)")
        }
        defer { isoStore.removePersistentDomain(forName: isoSuite) }
        isoStore.set(true, forKey: "gptQuota")
        isoStore.set("sub2", forKey: "gptQuotaSourceMode")
        isoStore.set(legacyHost, forKey: "sub2QuotaHost")
        let legacySample = Sub2WeeklyQuota(row: "30|\(now.timeIntervalSince1970 - 60)|\(now.timeIntervalSince1970 + 7200)")!
        isoStore.set(legacySample.cacheRow, forKey: "sub2FiveHourVerified." + legacyHost)
        isoStore.set(legacySample.cacheRow, forKey: "sub2WeeklyVerified." + legacyHost)

        // (host, nil, nil) 允许一次性回退兼容读取历史旧键
        let appLegacy = App()
        defaults.setVolatileDomain(["gptQuota": true], forName: UserDefaults.argumentDomain)
        appLegacy.restoreCachedGptQuota(now: now, store: isoStore)
        precondition(MenuQuotaWindow.codexWeekly.percent(for: appLegacy.menuQuotaReadings[.codexWeekly], now: now) == 70)

        // 显式指定 port 时绝不回读仅含 <host> 的旧键
        isoStore.set("2222", forKey: "sub2QuotaPort")
        let appWithPort = App()
        appWithPort.restoreCachedGptQuota(now: now, store: isoStore)
        precondition(appWithPort.menuQuotaReadings[.codexFiveHour] == nil && appWithPort.menuQuotaReadings[.codexWeekly] == nil,
                     "explicit port must NEVER read host-only legacy cache")

        // 显式指定 user 时绝不回读仅含 <host> 的旧键
        isoStore.removeObject(forKey: "sub2QuotaPort")
        isoStore.set("alice", forKey: "sub2QuotaUser")
        let appWithUser = App()
        appWithUser.restoreCachedGptQuota(now: now, store: isoStore)
        precondition(appWithUser.menuQuotaReadings[.codexFiveHour] == nil && appWithUser.menuQuotaReadings[.codexWeekly] == nil,
                     "explicit user must NEVER read host-only legacy cache")

        // 同主机不同 user 完全隔离，且 user 不匹配的回调被拒绝
        let snapAlice = Sub2QuotaSnapshot(
            fiveHour: Sub2WeeklyQuota(row: "20|\(now.timeIntervalSince1970 - 30)|\(now.timeIntervalSince1970 + 3600)")!,
            weekly: Sub2WeeklyQuota(row: "10|\(now.timeIntervalSince1970 - 30)|\(now.timeIntervalSince1970 + 500000)")!
        )
        defaults.setVolatileDomain([
            "gptQuota": true, "gptQuotaSourceMode": "sub2",
            "sub2QuotaHost": "multi-user.test", "sub2QuotaPort": "2200", "sub2QuotaUser": "alice"
        ], forName: UserDefaults.argumentDomain)
        let appUserIso = App()
        appUserIso.applySub2QuotaResult(
            Sub2FetchResult(snapshot: snapAlice, errorKind: nil),
            host: "multi-user.test", port: 2200, user: "alice", gen: appUserIso.codexRequestGen, now: now
        )
        precondition(MenuQuotaWindow.codexWeekly.percent(for: appUserIso.menuQuotaReadings[.codexWeekly], now: now) == 90)
        // 切到 bob：绝不串读 alice 的缓存，且延迟到达的 alice 回调被拒收
        defaults.setVolatileDomain([
            "gptQuota": true, "gptQuotaSourceMode": "sub2",
            "sub2QuotaHost": "multi-user.test", "sub2QuotaPort": "2200", "sub2QuotaUser": "bob"
        ], forName: UserDefaults.argumentDomain)
        let appBob = App()
        appBob.restoreCachedGptQuota(now: now)
        precondition(appBob.menuQuotaReadings[.codexWeekly] == nil, "bob must not read alice's cached quota")
        appBob.applySub2QuotaResult(
            Sub2FetchResult(snapshot: snapAlice, errorKind: nil),
            host: "multi-user.test", port: 2200, user: "alice", gen: appBob.codexRequestGen, now: now
        )
        precondition(appBob.menuQuotaReadings[.codexWeekly] == nil, "callback for alice must be rejected when active user is bob")

        // === Risk 1：先验代次再释放 inFlight / 消费 pending；Gemini & Claude 单关不互吞；GPT 快关快开真实补查 ===
        // 1a. 旧代次 Sub2/Codex 回调晚到，绝不得提前清空新一代请求的 codexInFlight
        defaults.setVolatileDomain(["agyQuota": false, "gptQuota": true, "gptQuotaSourceMode": "codex"],
                                   forName: UserDefaults.argumentDomain)
        let genApp = App()
        genApp.codexRequestGen = 10
        genApp.codexActiveInFlightGen = 10
        let staleCodexGen: UInt64 = 10
        // 新一代请求已发起（gen=11）
        genApp.codexRequestGen = 11
        genApp.codexActiveInFlightGen = 11
        genApp.codexPendingFollowUp = true
        // 旧代次 gen=10 回调晚到
        genApp.applyCodex(rateLimits: nil, error: "超时", ms: 100, gen: staleCodexGen, now: now)
        precondition(genApp.codexInFlight && genApp.codexActiveInFlightGen == 11,
                     "stale callback must NOT clear newer request's codexInFlight")
        precondition(genApp.codexPendingFollowUp, "stale callback must NOT consume pending follow-up while newer request is active")

        // 1b. 旧代次 Antigravity 回调晚到，绝不得提前清空新一代请求的 agyInFlight
        defaults.setVolatileDomain(["agyQuota": true, "geminiQuota": true, "claudeQuota": true, "gptQuota": false],
                                   forName: UserDefaults.argumentDomain)
        let agyGenApp = App()
        agyGenApp.agyRequestGen = 20
        agyGenApp.agyActiveInFlightGen = 20
        let staleAgyGen: UInt64 = 20
        agyGenApp.agyRequestGen = 21
        agyGenApp.agyActiveInFlightGen = 21
        agyGenApp.agyPendingFollowUpWhy = .now
        agyGenApp.applyAntigravityQuota(nil, state: .failed("err"), note: "err", gen: staleAgyGen, now: now)
        precondition(agyGenApp.agyInFlight && agyGenApp.agyActiveInFlightGen == 21,
                     "stale agy callback must NOT clear newer request's agyInFlight")
        precondition(agyGenApp.agyPendingFollowUpWhy == .now)

        // 1c. Gemini 与 Claude 同开且在途同步，关闭 Gemini 时 Claude 照常收到在途结果并结束同步态（绝不卡在 syncing）
        defaults.setVolatileDomain(["gptQuota": false], forName: UserDefaults.argumentDomain)
        defaults.set(true, forKey: "geminiQuota")
        defaults.set(true, forKey: "claudeQuota")
        defaults.set(true, forKey: "agyQuota")
        setenv("QUOTUM_POWERTOOLS_QUOTA_DIR", "", 1)
        defer { unsetenv("QUOTUM_POWERTOOLS_QUOTA_DIR") }
        let dualApp = App()
        dualApp.agyRequestGen = 30
        dualApp.agyActiveInFlightGen = 30
        dualApp.agySyncState = .syncing
        let inFlightGen = dualApp.agyRequestGen
        dualApp.setGeminiQuota(false) // 仅关 Gemini，Claude 仍开
        precondition(!dualApp.geminiQuotaEnabled && dualApp.claudeQuotaEnabled)
        precondition(dualApp.agyRequestGen == inFlightGen, "disabling one Antigravity platform must not invalidate shared in-flight request")
        let sharedCliPayload = App.antigravityParse(["status": "SUCCESS", "command": ["name": "usage", "data": ["groups": [
            ["name": "Gemini Models", "buckets": [
                ["window": "5h", "remaining_fraction": 0.8, "reset_time": "2099-12-08T06:00:21Z"],
                ["window": "weekly", "remaining_fraction": 0.7, "reset_time": "2099-12-09T06:00:21Z"]
            ]],
            ["name": "Claude and GPT models", "buckets": [
                ["window": "5h", "remaining_fraction": 0.65, "reset_time": "2099-12-08T06:00:21Z"],
                ["window": "weekly", "remaining_fraction": 0.55, "reset_time": "2099-12-09T06:00:21Z"]
            ]]
        ]]]])!
        dualApp.applyAntigravityQuota(sharedCliPayload, state: .ok, note: "", gen: inFlightGen, now: now)
        precondition(dualApp.agySyncState == .ok, "Claude must finish syncing after Gemini was disabled")
        precondition(dualApp.menuQuotaReadings[.geminiWeekly] == nil)
        precondition(MenuQuotaWindow.claudeWeekly.percent(for: dualApp.menuQuotaReadings[.claudeWeekly], now: now) == 55)

        // 1d. GPT 快关快开的真实补查回归测试：在途 gen=1 时先关再开，gen=1 结束后自动触发补查拉取真实新读数
        let fakeCodexPath = FileManager.default.currentDirectoryPath + "/tests/fake_codex.py"
        if FileManager.default.isExecutableFile(atPath: fakeCodexPath) {
            setenv("QUOTUM_CODEX_BIN", fakeCodexPath, 1)
            setenv("FAKE_CODEX_MODE", "ok", 1)
            defer {
                unsetenv("QUOTUM_CODEX_BIN")
                unsetenv("FAKE_CODEX_MODE")
                CodexQuotaSource.cachedBinary = nil
            }
            CodexQuotaSource.cachedBinary = nil
            defaults.setVolatileDomain(["agyQuota": false, "gptQuotaSourceMode": "codex"], forName: UserDefaults.argumentDomain)
            defaults.set(true, forKey: "gptQuota")
            let toggleGptApp = App()
            toggleGptApp.codexRequestGen = 50
            toggleGptApp.codexActiveInFlightGen = 50
            let oldInFlightGen: UInt64 = 50
            toggleGptApp.setGPTQuota(false)
            toggleGptApp.setGPTQuota(true)
            precondition(toggleGptApp.codexPendingFollowUp)
            // 旧请求 gen=50 结束 -> 丢弃旧数据，但释放 inFlight 并立刻拉起补查请求
            toggleGptApp.applyCodex(
                rateLimits: ["primary": ["windowDurationMins": 10080, "usedPercent": 99]],
                error: nil,
                ms: 50,
                gen: oldInFlightGen,
                now: now
            )
            let dl = Date().addingTimeInterval(6)
            while (toggleGptApp.codexInFlight || toggleGptApp.menuQuotaReadings[.codexWeekly] == nil) && Date() < dl {
                RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.05))
            }
            precondition(!toggleGptApp.codexInFlight)
            // fake_codex.py "ok" mode 返回 primary 300m used=3% (剩 97%)、secondary 10080m used=40% (剩 60%)
            precondition(MenuQuotaWindow.codexFiveHour.percent(for: toggleGptApp.menuQuotaReadings[.codexFiveHour]) == 97,
                         "expected follow-up codex fetch to populate 97% 5h quota")
            precondition(MenuQuotaWindow.codexWeekly.percent(for: toggleGptApp.menuQuotaReadings[.codexWeekly]) == 60,
                         "expected follow-up codex fetch to populate 60% weekly quota")
        }

        // === Risk 2：LSUIElement 隐藏 Edit 主菜单快捷键 + 切换开关不清空未保存草稿 + GPT 关闭时保存仅提示「已保存」 ===
        App.installMainMenuIfNeeded()
        let allMenuItems = (NSApp.mainMenu?.items ?? []).flatMap { $0.submenu?.items ?? [] }
        let editKeys = Set(allMenuItems.map(\.keyEquivalent))
        for k in ["z", "Z", "x", "c", "v", "a"] {
            precondition(editKeys.contains(k), "LSUIElement mainMenu must contain Edit shortcut '\(k)'")
        }

        defaults.setVolatileDomain([:], forName: UserDefaults.argumentDomain)
        defaults.set(true, forKey: "geminiQuota")
        defaults.set(true, forKey: "claudeQuota")
        defaults.set(false, forKey: "gptQuota")
        defaults.set("auto", forKey: "gptQuotaSourceMode")
        defaults.removeObject(forKey: "sub2QuotaHost")
        defaults.removeObject(forKey: "sub2QuotaPort")
        defaults.removeObject(forKey: "sub2QuotaUser")

        let prefApp = App()
        let prefCtrl = PreferencesWindowController(app: prefApp)
        prefApp.preferencesController = prefCtrl
        // 用户输入草稿但未点保存
        prefCtrl.sourcePopup.selectItem(at: GptSourceMode.allCases.firstIndex(of: .sub2)!)
        prefCtrl.hostField.stringValue = "draft-vps.example"
        prefCtrl.portField.stringValue = "2222"
        prefCtrl.userField.stringValue = "deploy"
        // 切换平台开关不得清空未保存草稿或模式选择
        prefApp.setGPTQuota(true)
        prefApp.setGPTQuota(false)
        prefApp.setGeminiQuota(false)
        precondition(prefCtrl.hostField.stringValue == "draft-vps.example", "toggling platform must NOT wipe host draft")
        precondition(prefCtrl.portField.stringValue == "2222", "toggling platform must NOT wipe port draft")
        precondition(prefCtrl.userField.stringValue == "deploy", "toggling platform must NOT wipe user draft")
        precondition(prefCtrl.sourcePopup.indexOfSelectedItem == GptSourceMode.allCases.firstIndex(of: .sub2)!)
        // GPT 关闭状态下保存：仅提示「已保存」，不显示「正在刷新…」
        prefCtrl.saveAndRefreshTapped()
        precondition(prefCtrl.statusLabel.stringValue == "已保存",
                     "saving while GPT is OFF must show '已保存', got: \(prefCtrl.statusLabel.stringValue)")

        // === Risk 3：过期推算满额不篡改 sampledAt 且诚实提示 + Codex 空窗口判错 ===
        let tz = TimeZone(secondsFromGMT: 8 * 3600)!
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = tz
        let tSample = cal.date(from: DateComponents(year: 2026, month: 12, day: 17, hour: 10, minute: 15))!
        let tReset = cal.date(from: DateComponents(year: 2026, month: 12, day: 17, hour: 15, minute: 0))!
        let tAfterReset = cal.date(from: DateComponents(year: 2026, month: 12, day: 17, hour: 16, minute: 30))!
        let preReset = MenuQuotaReading(remaining: 0.4, resetsAt: tReset, sampledAt: tSample, stale: false)
        let rolled = preReset.rolledOver(now: tAfterReset)
        precondition(rolled.remaining == 1.0 && rolled.resetsAt == nil && rolled.stale == true && rolled.rolledOverFromReset == true)
        precondition(rolled.sampledAt == tSample, "rolledOver must preserve real sampledAt and NEVER fabricate resetsAt as sampledAt")

        let rollPop = QuotaPopoverView(onRefreshNow: {}, onOpenPreferences: {}, onQuit: {})
        rollPop.update(
            windows: [.geminiWeekly],
            readings: [.geminiWeekly: preReset],
            agySyncState: .ok,
            gptSyncState: .idle,
            now: tAfterReset
        )
        func collectTexts(_ view: NSView) -> [String] {
            var res: [String] = []
            if let tf = view as? NSTextField { res.append(tf.stringValue) }
            for sub in view.subviews { res.append(contentsOf: collectTexts(sub)) }
            return res
        }
        let rollTexts = collectTexts(rollPop)
        let expectedSampleText = MenuQuotaWindow.formatConfirmedTime(tSample, now: tAfterReset)
        precondition(rollTexts.contains(where: { $0.contains("已过重置点，待刷新确认") && $0.contains(expectedSampleText) }),
                     "rolled-over popover subtitle must be honest with real sampledAt, got: \(rollTexts)")

        // Codex 返回空窗口字典时不得当作成功，应判错并保留旧读数（标 stale）
        defaults.setVolatileDomain(["agyQuota": false, "gptQuota": true, "gptQuotaSourceMode": "codex"],
                                   forName: UserDefaults.argumentDomain)
        let emptyWinApp = App()
        emptyWinApp.applyCodex(rateLimits: [
            "primary": ["windowDurationMins": 300, "usedPercent": 20, "resetsAt": now.addingTimeInterval(3600).timeIntervalSince1970],
            "secondary": ["windowDurationMins": 10080, "usedPercent": 30, "resetsAt": now.addingTimeInterval(500000).timeIntervalSince1970]
        ], error: nil, ms: 40, gen: emptyWinApp.codexRequestGen, now: now)
        precondition(emptyWinApp.gptSyncState == .ok)
        emptyWinApp.applyCodex(rateLimits: [:], error: nil, ms: 30, gen: emptyWinApp.codexRequestGen, now: now.addingTimeInterval(5))
        precondition(emptyWinApp.gptSyncState == .failed("未获取到有效额度窗口"),
                     "empty Codex rateLimits must be treated as failure, got: \(emptyWinApp.gptSyncState)")
        precondition(MenuQuotaWindow.codexWeekly.percent(for: emptyWinApp.menuQuotaReadings[.codexWeekly]) == 70)
        precondition(emptyWinApp.menuQuotaReadings[.codexWeekly]?.stale == true)

        checkSecondAuditBlockersAndRisks()
    }

    /// 二审剩余阻塞项（Blocker 1）与轻量风险（Antigravity 全关重开排队补查、测试偏好域前缀强校验）专项回归测试
    @MainActor
    static func checkSecondAuditBlockersAndRisks() {
        let now = Date()

        // === 1. Blocker 1：codexQuotaCache.v2 读写校验 + 冷启动忽略并自动清理无时长 v1 旧缓存 ===
        let v2Suite = "io.github.quotum.test.codexv2.\(UUID().uuidString)"
        guard let v2Store = UserDefaults(suiteName: v2Suite) else {
            fatalError("failed to create isolated v2Store: \(v2Suite)")
        }
        defer { v2Store.removePersistentDomain(forName: v2Suite) }

        // 1a. 写入无 windowDurationMins 的旧版 v1 缓存 -> 冷启动读取必须忽略并从 UserDefaults 彻底删除
        let legacyV1Payload: [String: Any] = [
            "version": 1,
            "windows": [
                "fiveHour": ["remaining": 0.65, "sampledAt": now.addingTimeInterval(-60).timeIntervalSince1970, "resetsAt": now.addingTimeInterval(3600).timeIntervalSince1970],
                "weekly": ["remaining": 0.42, "sampledAt": now.addingTimeInterval(-60).timeIntervalSince1970, "resetsAt": now.addingTimeInterval(86400).timeIntervalSince1970]
            ]
        ]
        v2Store.set(try! JSONSerialization.data(withJSONObject: legacyV1Payload), forKey: CodexQuotaSource.legacyV1CacheDefaultsKey)
        precondition(v2Store.object(forKey: CodexQuotaSource.legacyV1CacheDefaultsKey) != nil)
        let afterV1Read = CodexQuotaSource.loadCachedState(store: v2Store, now: now)
        precondition(afterV1Read.windows.isEmpty && afterV1Read.extras.isEmpty,
                     "legacy v1 cache without verified duration must NEVER restore into 5h/weekly")
        precondition(v2Store.object(forKey: CodexQuotaSource.legacyV1CacheDefaultsKey) == nil,
                     "legacy v1 cache key must be removed on cold-start load")

        // 1b. 即使 v2 缓存中出现缺 windowDurationMins 或非 300/10080 时长条目，也不得恢复进 5h/本周固定槽位
        let tamperedV2Payload: [String: Any] = [
            "version": 2,
            "windows": [
                "fiveHour": ["remaining": 0.5, "sampledAt": now.addingTimeInterval(-30).timeIntervalSince1970], // 缺失时长 -> 必须丢弃
                "weekly": ["remaining": 0.3, "sampledAt": now.addingTimeInterval(-30).timeIntervalSince1970, "windowDurationMins": 9900] // 非 10080 -> 归入 others
            ]
        ]
        v2Store.set(try! JSONSerialization.data(withJSONObject: tamperedV2Payload), forKey: CodexQuotaSource.cacheDefaultsKey)
        let tamperedRead = CodexQuotaSource.loadCachedState(store: v2Store, now: now)
        precondition(tamperedRead.windows.isEmpty, "missing-duration or non-10080 entries must not populate fixed slots")
        precondition(tamperedRead.extras.count == 1 && tamperedRead.extras[0].title == "GPT 165 小时")

        // 1c. saveCachedReadings 写 v2、携带真实时长，并顺带清理残留 v1；无时长读数不写入固定槽位
        v2Store.set(try! JSONSerialization.data(withJSONObject: legacyV1Payload), forKey: CodexQuotaSource.legacyV1CacheDefaultsKey)
        CodexQuotaSource.saveCachedReadings(
            fiveHour: MenuQuotaReading(remaining: 0.88, resetsAt: now.addingTimeInterval(3600), sampledAt: now.addingTimeInterval(-20), stale: false, windowDurationMins: 300),
            weekly: MenuQuotaReading(remaining: 0.62, resetsAt: now.addingTimeInterval(86400), sampledAt: now.addingTimeInterval(-20), stale: false, windowDurationMins: 10080),
            extras: [
                CodexExtraReading(durationMins: 360, reading: MenuQuotaReading(remaining: 0.55, resetsAt: now.addingTimeInterval(7200), sampledAt: now.addingTimeInterval(-20), stale: false, windowDurationMins: 360))
            ],
            store: v2Store,
            now: now
        )
        precondition(v2Store.object(forKey: CodexQuotaSource.legacyV1CacheDefaultsKey) == nil)
        let savedV2Data = v2Store.data(forKey: CodexQuotaSource.cacheDefaultsKey)!
        let savedV2Root = try! JSONSerialization.jsonObject(with: savedV2Data) as! [String: Any]
        precondition((savedV2Root["version"] as? NSNumber)?.intValue == 2)
        let v2Restored = CodexQuotaSource.loadCachedState(store: v2Store, now: now)
        precondition(MenuQuotaWindow.codexFiveHour.percent(for: v2Restored.windows[.codexFiveHour], now: now) == 88)
        precondition(v2Restored.windows[.codexFiveHour]?.windowDurationMins == 300)
        precondition(MenuQuotaWindow.codexWeekly.percent(for: v2Restored.windows[.codexWeekly], now: now) == 62)
        precondition(v2Restored.windows[.codexWeekly]?.windowDurationMins == 10080)
        precondition(v2Restored.extras.count == 1 && v2Restored.extras[0].title == "GPT 6 小时")

        // === 2. 轻量风险 1：Antigravity 在途期间全关 Gemini+Claude 再立刻重开其一，自动排队补查不卡死 ===
        let ptTmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("quotum-pt-reopen-\(UUID().uuidString)")
        try! FileManager.default.createDirectory(at: ptTmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: ptTmpDir) }
        let nowMs = now.timeIntervalSince1970 * 1000.0
        let ptTimeline: [[String: Any]] = [
            ["email": "reopen@example.com", "sinceMs": 2000]
        ]
        try! JSONSerialization.data(withJSONObject: ptTimeline).write(to: ptTmpDir.appendingPathComponent("account-timeline.json"))
        let ptSamples: [[String: Any]] = [
            ["id": "reopen@example.com::gemini-5h", "active": true, "resetTimeMs": nowMs + 3600_000, "lastAt": nowMs - 5_000,
             "checkpoints": [["atMs": nowMs - 5_000, "fraction": 0.91]]],
            ["id": "reopen@example.com::gemini-weekly", "active": true, "resetTimeMs": nowMs + 86400_000, "lastAt": nowMs - 5_000,
             "checkpoints": [["atMs": nowMs - 5_000, "fraction": 0.83]]],
            ["id": "reopen@example.com::3p-5h", "active": true, "resetTimeMs": nowMs + 3600_000, "lastAt": nowMs - 5_000,
             "checkpoints": [["atMs": nowMs - 5_000, "fraction": 0.76]]],
            ["id": "reopen@example.com::3p-weekly", "active": true, "resetTimeMs": nowMs + 86400_000, "lastAt": nowMs - 5_000,
             "checkpoints": [["atMs": nowMs - 5_000, "fraction": 0.64]]]
        ]
        try! JSONSerialization.data(withJSONObject: ptSamples).write(to: ptTmpDir.appendingPathComponent("quota-samples.json"))
        setenv("QUOTUM_POWERTOOLS_QUOTA_DIR", ptTmpDir.path, 1)
        defer { unsetenv("QUOTUM_POWERTOOLS_QUOTA_DIR") }

        // 2a. 全关后立刻重开 Gemini
        defaults.setVolatileDomain(["gptQuota": false], forName: UserDefaults.argumentDomain)
        defaults.set(true, forKey: "geminiQuota")
        defaults.set(true, forKey: "claudeQuota")
        defaults.set(true, forKey: "agyQuota")
        let reopenGeminiApp = App()
        reopenGeminiApp.agyRequestGen = 40
        reopenGeminiApp.agyActiveInFlightGen = 40
        reopenGeminiApp.agySyncState = .syncing
        let staleGenA: UInt64 = 40
        reopenGeminiApp.setGeminiQuota(false)
        reopenGeminiApp.setClaudeQuota(false)
        precondition(reopenGeminiApp.agyRequestGen == 41 && reopenGeminiApp.agyActiveInFlightGen == 40)
        reopenGeminiApp.setGeminiQuota(true)
        precondition(reopenGeminiApp.agyPendingFollowUpWhy == .now,
                     "re-enabling Gemini while stale agy request is in-flight must enqueue follow-up refresh")
        precondition(reopenGeminiApp.agySyncState == .syncing)
        // 旧代次 gen=40 结束 -> 丢弃旧结果，立即消费 pending 补查并从隔离缓存/新请求落地最新 83% 读数
        reopenGeminiApp.applyAntigravityQuota(nil, state: .failed("stale"), note: "stale", gen: staleGenA, now: now)
        precondition(!reopenGeminiApp.agyPendingFollowUp, "pending follow-up must be consumed once stale in-flight completes")
        precondition(reopenGeminiApp.agySyncState == .ok, "Gemini must recover from syncing after stale in-flight ends")
        precondition(MenuQuotaWindow.geminiWeekly.percent(for: reopenGeminiApp.menuQuotaReadings[.geminiWeekly], now: now) == 83)

        // 2b. 全关后立刻重开 Claude
        defaults.set(true, forKey: "geminiQuota")
        defaults.set(true, forKey: "claudeQuota")
        defaults.set(true, forKey: "agyQuota")
        let reopenClaudeApp = App()
        reopenClaudeApp.agyRequestGen = 60
        reopenClaudeApp.agyActiveInFlightGen = 60
        reopenClaudeApp.agySyncState = .syncing
        let staleGenB: UInt64 = 60
        reopenClaudeApp.setGeminiQuota(false)
        reopenClaudeApp.setClaudeQuota(false)
        reopenClaudeApp.setClaudeQuota(true)
        precondition(reopenClaudeApp.agyPendingFollowUpWhy == .now,
                     "re-enabling Claude while stale agy request is in-flight must enqueue follow-up refresh")
        reopenClaudeApp.applyAntigravityQuota(nil, state: .failed("stale"), note: "stale", gen: staleGenB, now: now)
        precondition(!reopenClaudeApp.agyPendingFollowUp)
        precondition(reopenClaudeApp.agySyncState == .ok)
        precondition(MenuQuotaWindow.claudeWeekly.percent(for: reopenClaudeApp.menuQuotaReadings[.claudeWeekly], now: now) == 64)

        // === 3. 轻量风险 3：QUOTUM_TEST_DEFAULTS_SUITE 前缀强校验（仅允许 io.github.quotum.test.<non-empty>） ===
        precondition(resolveAppDefaults(env: [:]) === UserDefaults.standard)
        precondition(resolveAppDefaults(env: ["QUOTUM_TEST_DEFAULTS_SUITE": ""]) === UserDefaults.standard)
        precondition(resolveAppDefaults(env: ["QUOTUM_TEST_DEFAULTS_SUITE": "   "]) === UserDefaults.standard)
        precondition(resolveAppDefaults(env: ["QUOTUM_TEST_DEFAULTS_SUITE": "io.github.quotum"]) === UserDefaults.standard)
        precondition(resolveAppDefaults(env: ["QUOTUM_TEST_DEFAULTS_SUITE": "io.github.quotum.test."]) === UserDefaults.standard)
        precondition(resolveAppDefaults(env: ["QUOTUM_TEST_DEFAULTS_SUITE": "com.apple.finder"]) === UserDefaults.standard)
        let validPrefixSuite = "io.github.quotum.test.guard.\(UUID().uuidString)"
        let resolvedValid = resolveAppDefaults(env: ["QUOTUM_TEST_DEFAULTS_SUITE": validPrefixSuite])
        precondition(resolvedValid !== UserDefaults.standard)
        resolvedValid.removePersistentDomain(forName: validPrefixSuite)

        checkThirdAuditBlockersAndRisks()
    }

    /// 三审阻塞项（B3 无损正整数校验禁小数截断）与风险项（R3 Sub2 同连接切号隔离双窗缓存正反对照）专项回归测试
    @MainActor
    static func checkThirdAuditBlockersAndRisks() {
        let now = Date()

        // === 1. B3：strictPositiveInt 边界 + 实时解析与 v2 缓存恢复双路径拦截 300.5 / 10080.5 / true ===
        precondition(CodexQuotaSource.strictPositiveInt(1) == 1)
        precondition(CodexQuotaSource.strictPositiveInt(NSNumber(value: 1)) == 1)
        precondition(CodexQuotaSource.strictPositiveInt(300) == 300)
        precondition(CodexQuotaSource.strictPositiveInt(10080) == 10080)
        precondition(CodexQuotaSource.strictPositiveInt(Int.max) == Int.max)
        precondition(CodexQuotaSource.strictPositiveInt(NSNumber(value: 300.0)) == 300)
        precondition(CodexQuotaSource.strictPositiveInt(NSNumber(value: 10080.0)) == 10080)
        precondition(CodexQuotaSource.strictPositiveInt(300.5) == nil)
        precondition(CodexQuotaSource.strictPositiveInt(10080.5) == nil)
        precondition(CodexQuotaSource.strictPositiveInt(NSNumber(value: 300.5)) == nil)
        precondition(CodexQuotaSource.strictPositiveInt(NSNumber(value: 10080.5)) == nil)
        precondition(CodexQuotaSource.strictPositiveInt(true) == nil)
        precondition(CodexQuotaSource.strictPositiveInt(false) == nil)
        precondition(CodexQuotaSource.strictPositiveInt(NSNumber(value: true)) == nil)
        precondition(CodexQuotaSource.strictPositiveInt(0) == nil)
        precondition(CodexQuotaSource.strictPositiveInt(-300) == nil)
        precondition(CodexQuotaSource.strictPositiveInt(Double.nan) == nil)
        precondition(CodexQuotaSource.strictPositiveInt(Double.infinity) == nil)
        precondition(CodexQuotaSource.strictPositiveInt(-Double.infinity) == nil)
        precondition(CodexQuotaSource.strictPositiveInt("300") == nil)
        precondition(CodexQuotaSource.strictPositiveInt(NSNumber(value: UInt64.max)) == nil)

        // Foundation JSONSerialization 桥接专项：JSON 整数 1（__NSCFNumber）不得被误判为 Bool；JSON true / false 必须返回 nil
        let bridgeJsonData = Data(#"{"one":1,"zero":0,"t":true,"f":false}"#.utf8)
        let bridgeObj = try! JSONSerialization.jsonObject(with: bridgeJsonData) as! [String: Any]
        precondition(CodexQuotaSource.strictPositiveInt(bridgeObj["one"]) == 1,
                     "JSON integer 1 must NOT be misclassified as Bool")
        precondition(CodexQuotaSource.strictPositiveInt(bridgeObj["zero"]) == nil)
        precondition(CodexQuotaSource.strictPositiveInt(bridgeObj["t"]) == nil,
                     "JSON true must return nil")
        precondition(CodexQuotaSource.strictPositiveInt(bridgeObj["f"]) == nil,
                     "JSON false must return nil")

        let oneMinJsonData = Data(#"""
        {
          "primary": { "windowDurationMins": 1, "usedPercent": 12, "resetsAt": \#(now.addingTimeInterval(60).timeIntervalSince1970) },
          "secondary": { "windowDurationMins": true, "usedPercent": 24, "resetsAt": \#(now.addingTimeInterval(3600).timeIntervalSince1970) }
        }
        """#.utf8)
        let oneMinRateLimits = try! JSONSerialization.jsonObject(with: oneMinJsonData) as! [String: Any]
        let oneMinExtracted = CodexQuotaSource.extractWindows(from: oneMinRateLimits)
        precondition(oneMinExtracted.fiveHour == nil && oneMinExtracted.weekly == nil,
                     "1-minute and boolean windows must NOT populate 5h/weekly fixed slots")
        precondition(oneMinExtracted.others.count == 2)
        precondition(oneMinExtracted.others[0].windowDurationMins == 1
                     && oneMinExtracted.others[0].periodLabel == "1 分钟"
                     && oneMinExtracted.others[0].displayTitle == "GPT 1 分钟",
                     "JSON integer 1 must enter others with 1 分钟 label")
        precondition(oneMinExtracted.others[1].windowDurationMins == nil
                     && oneMinExtracted.others[1].displayTitle == "GPT 当前周期")
        let oneMinBrief = CodexQuotaSource.brief(oneMinRateLimits)
        precondition(oneMinBrief.contains("1 分钟已用 12%") && !oneMinBrief.contains("5 小时") && !oneMinBrief.contains("本周"),
                     "brief must show '1 分钟已用 12%', got: \(oneMinBrief)")

        // 1a. 实时 JSON 解析：300.5 / 10080.5 / true 绝不截断成 300 / 10080 进入固定 5 小时/本周槽位及状态栏周百分比
        let fracJsonData = Data(#"""
        {
          "primary": { "windowDurationMins": 300.5, "usedPercent": 20, "resetsAt": \#(now.addingTimeInterval(3600).timeIntervalSince1970) },
          "secondary": { "windowDurationMins": 10080.5, "usedPercent": 45, "resetsAt": \#(now.addingTimeInterval(86400).timeIntervalSince1970) }
        }
        """#.utf8)
        let fracRateLimits = try! JSONSerialization.jsonObject(with: fracJsonData) as! [String: Any]
        let fracExtracted = CodexQuotaSource.extractWindows(from: fracRateLimits)
        precondition(fracExtracted.fiveHour == nil, "300.5 must NEVER truncate to 300 / fiveHour")
        precondition(fracExtracted.weekly == nil, "10080.5 must NEVER truncate to 10080 / weekly")
        precondition(fracExtracted.others.count == 2)
        precondition(fracExtracted.others.allSatisfy { $0.windowDurationMins == nil && $0.displayTitle == "GPT 当前周期" })
        let fracBrief = CodexQuotaSource.brief(fracRateLimits)
        precondition(!fracBrief.contains("5 小时") && !fracBrief.contains("本周") && fracBrief.contains("当前周期"),
                     "brief must not truncate 300.5/10080.5 into 5h/weekly, got: \(fracBrief)")

        let boolJsonData = Data(#"""
        {
          "primary": { "windowDurationMins": true, "usedPercent": 15, "resetsAt": \#(now.addingTimeInterval(3600).timeIntervalSince1970) },
          "secondary": { "windowDurationMins": false, "usedPercent": 35, "resetsAt": \#(now.addingTimeInterval(86400).timeIntervalSince1970) }
        }
        """#.utf8)
        let boolRateLimits = try! JSONSerialization.jsonObject(with: boolJsonData) as! [String: Any]
        let boolExtracted = CodexQuotaSource.extractWindows(from: boolRateLimits)
        precondition(boolExtracted.fiveHour == nil && boolExtracted.weekly == nil)
        precondition(boolExtracted.others.count == 2 && boolExtracted.others.allSatisfy { $0.windowDurationMins == nil })

        // 实时 applyCodex 路径：300.5 / 10080.5 不进入 menuQuotaReadings[.codexFiveHour/.codexWeekly]，顶部状态栏 GPT 周百分比为 nil（--）
        defaults.setVolatileDomain(["agyQuota": false, "gptQuota": true, "gptQuotaSourceMode": "codex"],
                                   forName: UserDefaults.argumentDomain)
        let fracApp = App()
        fracApp.applyCodex(rateLimits: fracRateLimits, error: nil, ms: 25, gen: fracApp.codexRequestGen, now: now)
        precondition(fracApp.menuQuotaReadings[.codexFiveHour] == nil, "300.5 must not populate codexFiveHour")
        precondition(fracApp.menuQuotaReadings[.codexWeekly] == nil, "10080.5 must not populate codexWeekly")
        precondition(fracApp.codexExtraReadings.count == 2 && fracApp.codexExtraReadings.allSatisfy { $0.durationMins == nil && $0.title == "GPT 当前周期" })
        let fracBarItems = MenuQuotaWindow.statusBarItems(readings: fracApp.menuQuotaReadings, enabled: [.codexFiveHour, .codexWeekly], now: now)
        precondition(fracBarItems.first(where: { $0.provider == .gpt })?.percent == nil,
                     "10080.5 must NOT leak into status bar weekly percent")

        // 1b. v2 缓存恢复路径：300.5 / 10080.5 / true 均不得恢复进 5 小时/本周固定槽位或状态栏周百分比
        let fracCacheSuite = "io.github.quotum.test.b3frac.\(UUID().uuidString)"
        guard let fracStore = UserDefaults(suiteName: fracCacheSuite) else {
            fatalError("failed to create fracStore")
        }
        defer { fracStore.removePersistentDomain(forName: fracCacheSuite) }

        let badFracV2Json = Data(#"""
        {
          "version": 2,
          "windows": {
            "fiveHour": { "remaining": 0.8, "sampledAt": \#(now.addingTimeInterval(-30).timeIntervalSince1970), "windowDurationMins": 300.5 },
            "weekly": { "remaining": 0.6, "sampledAt": \#(now.addingTimeInterval(-30).timeIntervalSince1970), "windowDurationMins": 10080.5 }
          },
          "others": [
            { "remaining": 0.7, "sampledAt": \#(now.addingTimeInterval(-30).timeIntervalSince1970), "windowDurationMins": 300.5 }
          ]
        }
        """#.utf8)
        fracStore.set(badFracV2Json, forKey: CodexQuotaSource.cacheDefaultsKey)
        let badFracLoaded = CodexQuotaSource.loadCachedState(store: fracStore, now: now)
        precondition(badFracLoaded.windows.isEmpty, "v2 cache with 300.5/10080.5 must NEVER restore into fixed slots")
        precondition(badFracLoaded.extras.count == 1 && badFracLoaded.extras[0].durationMins == nil && badFracLoaded.extras[0].title == "GPT 当前周期")

        let badBoolV2Json = Data(#"""
        {
          "version": 2,
          "windows": {
            "fiveHour": { "remaining": 0.8, "sampledAt": \#(now.addingTimeInterval(-30).timeIntervalSince1970), "windowDurationMins": true },
            "weekly": { "remaining": 0.6, "sampledAt": \#(now.addingTimeInterval(-30).timeIntervalSince1970), "windowDurationMins": true }
          }
        }
        """#.utf8)
        fracStore.set(badBoolV2Json, forKey: CodexQuotaSource.cacheDefaultsKey)
        let badBoolLoaded = CodexQuotaSource.loadCachedState(store: fracStore, now: now)
        precondition(badBoolLoaded.windows.isEmpty && badBoolLoaded.extras.isEmpty,
                     "v2 cache with boolean windowDurationMins must NEVER restore into fixed slots")

        let badVerV2Json = Data(#"""
        {
          "version": 2.5,
          "windows": {
            "weekly": { "remaining": 0.6, "sampledAt": \#(now.addingTimeInterval(-30).timeIntervalSince1970), "windowDurationMins": 10080 }
          }
        }
        """#.utf8)
        fracStore.set(badVerV2Json, forKey: CodexQuotaSource.cacheDefaultsKey)
        let badVerLoaded = CodexQuotaSource.loadCachedState(store: fracStore, now: now)
        precondition(badVerLoaded.windows.isEmpty && badVerLoaded.extras.isEmpty,
                     "v2 cache with fractional version 2.5 must be rejected")

        // restoreCachedGptQuota 集成验证：损坏小数时长 v2 缓存不进入状态栏周百分比
        fracStore.set(badFracV2Json, forKey: CodexQuotaSource.cacheDefaultsKey)
        fracStore.set(true, forKey: "gptQuota")
        fracStore.set("codex", forKey: "gptQuotaSourceMode")
        let restoreFracApp = App()
        restoreFracApp.restoreCachedGptQuota(now: now, store: fracStore)
        precondition(restoreFracApp.menuQuotaReadings[.codexFiveHour] == nil)
        precondition(restoreFracApp.menuQuotaReadings[.codexWeekly] == nil)
        let restoreBarItems = MenuQuotaWindow.statusBarItems(readings: restoreFracApp.menuQuotaReadings, enabled: [.codexFiveHour, .codexWeekly], now: now)
        precondition(restoreBarItems.first(where: { $0.provider == .gpt })?.percent == nil)

        // === 2. R3：Sub2 同连接换账号隔离双窗缓存（单窗切号清旧另一侧 + 同号单窗保留另一侧正反对照） ===
        let sub2Host = "sub2-r3-isolation.example"
        let sub2Scope = App.sub2CacheScope(host: sub2Host, port: nil, user: nil)
        let fiveKey = "sub2FiveHourVerified." + sub2Scope
        let weekKey = "sub2WeeklyVerified." + sub2Scope
        let accountKey = "sub2AccountId." + sub2Scope
        let legacyFiveKey = "sub2FiveHourVerified." + sub2Host
        let legacyWeekKey = "sub2WeeklyVerified." + sub2Host
        defer {
            defaults.removeObject(forKey: fiveKey)
            defaults.removeObject(forKey: weekKey)
            defaults.removeObject(forKey: accountKey)
            defaults.removeObject(forKey: legacyFiveKey)
            defaults.removeObject(forKey: legacyWeekKey)
            defaults.removeObject(forKey: "sub2QuotaHost")
            defaults.removeObject(forKey: "sub2QuotaPort")
            defaults.removeObject(forKey: "sub2QuotaUser")
        }
        defaults.removeObject(forKey: fiveKey)
        defaults.removeObject(forKey: weekKey)
        defaults.removeObject(forKey: accountKey)
        defaults.removeObject(forKey: legacyFiveKey)
        defaults.removeObject(forKey: legacyWeekKey)
        defaults.setVolatileDomain(["agyQuota": false, "gptQuota": true, "gptQuotaSourceMode": "sub2"],
                                   forName: UserDefaults.argumentDomain)
        defaults.set(sub2Host, forKey: "sub2QuotaHost")
        defaults.removeObject(forKey: "sub2QuotaPort")
        defaults.removeObject(forKey: "sub2QuotaUser")

        let t0 = now.addingTimeInterval(-120).timeIntervalSince1970
        let t1 = now.addingTimeInterval(-60).timeIntervalSince1970
        let t2 = now.addingTimeInterval(-30).timeIntervalSince1970
        let r5 = now.addingTimeInterval(3600).timeIntervalSince1970
        let r7 = now.addingTimeInterval(86400).timeIntervalSince1970

        let sub2App = App()
        // 2a. 账号 101 首次同步双窗（5h 用 20% 剩 80%，7d 用 40% 剩 60%）
        let acct101Both = Sub2QuotaSnapshot(
            fiveHour: Sub2WeeklyQuota(row: "20|\(t0)|\(r5)")!,
            weekly: Sub2WeeklyQuota(row: "40|\(t0)|\(r7)")!,
            accountId: "101"
        )
        sub2App.applySub2QuotaResult(
            Sub2FetchResult(snapshot: acct101Both, errorKind: nil),
            host: sub2Host, port: nil, user: nil, gen: sub2App.codexRequestGen, now: now
        )
        precondition(sub2App.sub2ActiveAccountId[sub2Scope] == "101")
        precondition(defaults.string(forKey: accountKey) == "101")
        precondition(MenuQuotaWindow.codexFiveHour.percent(for: sub2App.menuQuotaReadings[.codexFiveHour], now: now) == 80)
        precondition(MenuQuotaWindow.codexWeekly.percent(for: sub2App.menuQuotaReadings[.codexWeekly], now: now) == 60)

        // 2b. 反对照（同账号 101 单窗返回，仅返回 7d 用 45% 剩 55%，缺失 5h）：保留同账号 101 的 5h 旧缓存（标 stale），不清空！
        let acct101WeekOnly = Sub2QuotaSnapshot(
            fiveHour: nil,
            weekly: Sub2WeeklyQuota(row: "45|\(t1)|\(r7)")!,
            accountId: "101"
        )
        sub2App.applySub2QuotaResult(
            Sub2FetchResult(snapshot: acct101WeekOnly, errorKind: nil),
            host: sub2Host, port: nil, user: nil, gen: sub2App.codexRequestGen, now: now
        )
        precondition(sub2App.sub2ActiveAccountId[sub2Scope] == "101")
        precondition(MenuQuotaWindow.codexFiveHour.percent(for: sub2App.menuQuotaReadings[.codexFiveHour], now: now) == 80,
                     "same account single-window update must keep its own cached 5h window")
        precondition(sub2App.menuQuotaReadings[.codexFiveHour]?.stale == true)
        precondition(MenuQuotaWindow.codexWeekly.percent(for: sub2App.menuQuotaReadings[.codexWeekly], now: now) == 55)
        precondition(sub2App.menuQuotaReadings[.codexWeekly]?.stale == false)

        // 预先种一个旧版无账号 legacy 5h 键，验证切号与重启后绝不会把旧键复活混拼到新账号
        defaults.set("20|\(t0)|\(r5)", forKey: legacyFiveKey)

        // 2c. 正对照（同连接切换到账号 202，仅返回 7d 用 10% 剩 90%，缺失 5h）：必须清空账号 101 遗留的 5h 缓存与内存读数！
        let acct202WeekOnly = Sub2QuotaSnapshot(
            fiveHour: nil,
            weekly: Sub2WeeklyQuota(row: "10|\(t2)|\(r7)")!,
            accountId: "202"
        )
        sub2App.applySub2QuotaResult(
            Sub2FetchResult(snapshot: acct202WeekOnly, errorKind: nil),
            host: sub2Host, port: nil, user: nil, gen: sub2App.codexRequestGen, now: now
        )
        precondition(sub2App.sub2ActiveAccountId[sub2Scope] == "202")
        precondition(defaults.string(forKey: accountKey) == "202")
        precondition(defaults.string(forKey: fiveKey) == nil, "switching account must clear previous account's 5h cache")
        precondition(sub2App.menuQuotaReadings[.codexFiveHour] == nil,
                     "switching to account 202 (7d-only) must clear account 101's 5h in-memory reading")
        precondition(MenuQuotaWindow.codexWeekly.percent(for: sub2App.menuQuotaReadings[.codexWeekly], now: now) == 90)
        precondition(sub2App.menuQuotaReadings[.codexWeekly]?.stale == false)
        precondition(sub2App.gptSyncState == .ok)

        // 2d. 模拟重启恢复（restoreCachedGptQuota）：仅有账号 202 的 7d，绝不从 legacyFiveKey 复活账号 101 的 5h
        let restartedSub2App = App()
        restartedSub2App.restoreCachedGptQuota(now: now, store: defaults)
        precondition(restartedSub2App.sub2ActiveAccountId[sub2Scope] == "202")
        precondition(restartedSub2App.menuQuotaReadings[.codexFiveHour] == nil,
                     "restarted app must NOT resurrect unattributed legacy 5h cache when accountId is recorded")
        precondition(MenuQuotaWindow.codexWeekly.percent(for: restartedSub2App.menuQuotaReadings[.codexWeekly], now: now) == 90)

        // 2e. 反向切号对照：从账号 202（有 7d）切到账号 303（仅返回 5h 用 30% 剩 70%，缺失 7d）-> 清空账号 202 的 7d！
        let acct303FiveOnly = Sub2QuotaSnapshot(
            fiveHour: Sub2WeeklyQuota(row: "30|\(t2)|\(r5)")!,
            weekly: nil,
            accountId: "303"
        )
        restartedSub2App.applySub2QuotaResult(
            Sub2FetchResult(snapshot: acct303FiveOnly, errorKind: nil),
            host: sub2Host, port: nil, user: nil, gen: restartedSub2App.codexRequestGen, now: now
        )
        precondition(restartedSub2App.sub2ActiveAccountId[sub2Scope] == "303")
        precondition(defaults.string(forKey: weekKey) == nil, "switching to 5h-only account 303 must clear account 202's 7d cache")
        precondition(restartedSub2App.menuQuotaReadings[.codexWeekly] == nil,
                     "switching to 5h-only account 303 must clear account 202's 7d in-memory reading")
        precondition(MenuQuotaWindow.codexFiveHour.percent(for: restartedSub2App.menuQuotaReadings[.codexFiveHour], now: now) == 70)

        checkFourthAuditPrecisionAndAnonymousSub2()
    }

    /// 四审 2 项窄边界风险专项回归测试：
    /// 1. strictPositiveInt 高精度十进制小数（10080.0000000000000001 / 300.0000000000000001）实时 + v2 缓存双路径防 Double 舍入进入固定槽位
    /// 2. 已有 accountId（内存或持久化）时严格拒收匿名 4 列结果（单窗/双窗），绝不混拼污染原账号双窗缓存
    @MainActor
    static func checkFourthAuditPrecisionAndAnonymousSub2() {
        let now = Date()

        // === 1. 高精度十进制小数防 IEEE-754 Double 精度丢失进入固定槽位 ===
        let hiPrecJson = Data(#"""
        {
          "one": 1,
          "fiveExact": 300,
          "weekExact": 10080,
          "t": true,
          "f": false,
          "fiveHiPrec": 300.0000000000000001,
          "weekHiPrec": 10080.0000000000000001,
          "verHiPrec": 2.0000000000000000001
        }
        """#.utf8)
        let hiPrecObj = try! JSONSerialization.jsonObject(with: hiPrecJson) as! [String: Any]
        precondition(hiPrecObj["fiveHiPrec"] is NSDecimalNumber)
        precondition(hiPrecObj["weekHiPrec"] is NSDecimalNumber)
        precondition(hiPrecObj["verHiPrec"] is NSDecimalNumber)
        precondition(CodexQuotaSource.strictPositiveInt(hiPrecObj["one"]) == 1)
        precondition(CodexQuotaSource.strictPositiveInt(hiPrecObj["fiveExact"]) == 300)
        precondition(CodexQuotaSource.strictPositiveInt(hiPrecObj["weekExact"]) == 10080)
        precondition(CodexQuotaSource.strictPositiveInt(hiPrecObj["t"]) == nil)
        precondition(CodexQuotaSource.strictPositiveInt(hiPrecObj["f"]) == nil)
        precondition(CodexQuotaSource.strictPositiveInt(hiPrecObj["fiveHiPrec"]) == nil,
                     "300.0000000000000001 must return nil instead of rounding via Double to 300")
        precondition(CodexQuotaSource.strictPositiveInt(hiPrecObj["weekHiPrec"]) == nil,
                     "10080.0000000000000001 must return nil instead of rounding via Double to 10080")
        precondition(CodexQuotaSource.strictPositiveInt(hiPrecObj["verHiPrec"]) == nil,
                     "2.0000000000000000001 must return nil")
        precondition(CodexQuotaSource.strictPositiveInt(Decimal(string: "10080.0000000000000001")!) == nil)
        precondition(CodexQuotaSource.strictPositiveInt(Decimal(string: "300.0000000000000001")!) == nil)
        precondition(CodexQuotaSource.strictPositiveInt(Decimal(string: "10080")!) == 10080)
        precondition(CodexQuotaSource.strictPositiveInt(NSDecimalNumber(string: "10080.0000000000000001")) == nil)
        precondition(CodexQuotaSource.strictPositiveInt(NSDecimalNumber(string: "300.0000000000000001")) == nil)
        precondition(CodexQuotaSource.strictPositiveInt(NSDecimalNumber(string: "300")) == 300)
        precondition(CodexQuotaSource.strictPositiveInt(NSDecimalNumber.notANumber) == nil)

        // 1a. 实时 JSON 解析 + applyCodex + 状态栏周百分比路径
        let hiPrecLiveData = Data(#"""
        {
          "primary": { "windowDurationMins": 300.0000000000000001, "usedPercent": 18, "resetsAt": \#(now.addingTimeInterval(3600).timeIntervalSince1970) },
          "secondary": { "windowDurationMins": 10080.0000000000000001, "usedPercent": 42, "resetsAt": \#(now.addingTimeInterval(86400).timeIntervalSince1970) }
        }
        """#.utf8)
        let hiPrecRateLimits = try! JSONSerialization.jsonObject(with: hiPrecLiveData) as! [String: Any]
        let hiPrecExtracted = CodexQuotaSource.extractWindows(from: hiPrecRateLimits)
        precondition(hiPrecExtracted.fiveHour == nil, "300.0000000000000001 must NEVER enter fiveHour fixed slot")
        precondition(hiPrecExtracted.weekly == nil, "10080.0000000000000001 must NEVER enter weekly fixed slot")
        precondition(hiPrecExtracted.others.count == 2)
        precondition(hiPrecExtracted.others.allSatisfy { $0.windowDurationMins == nil && $0.displayTitle == "GPT 当前周期" })
        let hiPrecBrief = CodexQuotaSource.brief(hiPrecRateLimits)
        precondition(!hiPrecBrief.contains("5 小时") && !hiPrecBrief.contains("本周") && hiPrecBrief.contains("当前周期"),
                     "brief must not classify high-precision decimals as 5h/weekly, got: \(hiPrecBrief)")

        defaults.setVolatileDomain(["agyQuota": false, "gptQuota": true, "gptQuotaSourceMode": "codex"],
                                   forName: UserDefaults.argumentDomain)
        let hiPrecApp = App()
        hiPrecApp.applyCodex(rateLimits: hiPrecRateLimits, error: nil, ms: 20, gen: hiPrecApp.codexRequestGen, now: now)
        precondition(hiPrecApp.menuQuotaReadings[.codexFiveHour] == nil)
        precondition(hiPrecApp.menuQuotaReadings[.codexWeekly] == nil)
        precondition(hiPrecApp.codexExtraReadings.count == 2 && hiPrecApp.codexExtraReadings.allSatisfy { $0.durationMins == nil })
        let hiPrecBarItems = MenuQuotaWindow.statusBarItems(readings: hiPrecApp.menuQuotaReadings, enabled: [.codexFiveHour, .codexWeekly], now: now)
        precondition(hiPrecBarItems.first(where: { $0.provider == .gpt })?.percent == nil,
                     "10080.0000000000000001 must NOT leak into status bar weekly percent")

        // 1b. v2 缓存恢复路径（loadCachedState + restoreCachedGptQuota + 状态栏）
        let hiPrecSuite = "io.github.quotum.test.hiprec.\(UUID().uuidString)"
        guard let hiPrecStore = UserDefaults(suiteName: hiPrecSuite) else {
            fatalError("failed to create hiPrecStore")
        }
        defer { hiPrecStore.removePersistentDomain(forName: hiPrecSuite) }

        let hiPrecV2Json = Data(#"""
        {
          "version": 2,
          "windows": {
            "fiveHour": { "remaining": 0.85, "sampledAt": \#(now.addingTimeInterval(-30).timeIntervalSince1970), "windowDurationMins": 300.0000000000000001 },
            "weekly": { "remaining": 0.55, "sampledAt": \#(now.addingTimeInterval(-30).timeIntervalSince1970), "windowDurationMins": 10080.0000000000000001 }
          },
          "others": [
            { "remaining": 0.72, "sampledAt": \#(now.addingTimeInterval(-30).timeIntervalSince1970), "windowDurationMins": 10080.0000000000000001 }
          ]
        }
        """#.utf8)
        hiPrecStore.set(hiPrecV2Json, forKey: CodexQuotaSource.cacheDefaultsKey)
        let hiPrecLoaded = CodexQuotaSource.loadCachedState(store: hiPrecStore, now: now)
        precondition(hiPrecLoaded.windows.isEmpty, "v2 cache with 300.0000000000000001/10080.0000000000000001 must NEVER restore into fixed slots")
        precondition(hiPrecLoaded.extras.count == 1 && hiPrecLoaded.extras[0].durationMins == nil && hiPrecLoaded.extras[0].title == "GPT 当前周期")

        hiPrecStore.set(true, forKey: "gptQuota")
        hiPrecStore.set("codex", forKey: "gptQuotaSourceMode")
        let hiPrecRestoreApp = App()
        hiPrecRestoreApp.restoreCachedGptQuota(now: now, store: hiPrecStore)
        precondition(hiPrecRestoreApp.menuQuotaReadings[.codexFiveHour] == nil)
        precondition(hiPrecRestoreApp.menuQuotaReadings[.codexWeekly] == nil)
        let hiPrecRestoreBar = MenuQuotaWindow.statusBarItems(readings: hiPrecRestoreApp.menuQuotaReadings, enabled: [.codexFiveHour, .codexWeekly], now: now)
        precondition(hiPrecRestoreBar.first(where: { $0.provider == .gpt })?.percent == nil)

        let hiPrecVerV2Json = Data(#"""
        {
          "version": 2.0000000000000000001,
          "windows": {
            "weekly": { "remaining": 0.6, "sampledAt": \#(now.addingTimeInterval(-30).timeIntervalSince1970), "windowDurationMins": 10080 }
          }
        }
        """#.utf8)
        hiPrecStore.set(hiPrecVerV2Json, forKey: CodexQuotaSource.cacheDefaultsKey)
        let hiPrecVerLoaded = CodexQuotaSource.loadCachedState(store: hiPrecStore, now: now)
        precondition(hiPrecVerLoaded.windows.isEmpty && hiPrecVerLoaded.extras.isEmpty,
                     "v2 cache with version 2.0000000000000000001 must be rejected")

        // === 2. 已有 accountId="42" 时严格拒收匿名 4 列结果（单窗 & 双窗，覆盖内存态 + 重启恢复态 + 重启冷态仅持久化） ===
        let anonHost = "sub2-anon-guard.example"
        let anonScope = App.sub2CacheScope(host: anonHost, port: nil, user: nil)
        let fiveKey = "sub2FiveHourVerified." + anonScope
        let weekKey = "sub2WeeklyVerified." + anonScope
        let accountKey = "sub2AccountId." + anonScope
        defer {
            defaults.removeObject(forKey: fiveKey)
            defaults.removeObject(forKey: weekKey)
            defaults.removeObject(forKey: accountKey)
            defaults.removeObject(forKey: "sub2QuotaHost")
            defaults.removeObject(forKey: "sub2QuotaPort")
            defaults.removeObject(forKey: "sub2QuotaUser")
        }
        defaults.removeObject(forKey: fiveKey)
        defaults.removeObject(forKey: weekKey)
        defaults.removeObject(forKey: accountKey)
        defaults.setVolatileDomain(["agyQuota": false, "gptQuota": true, "gptQuotaSourceMode": "sub2"],
                                   forName: UserDefaults.argumentDomain)
        defaults.set(anonHost, forKey: "sub2QuotaHost")
        defaults.removeObject(forKey: "sub2QuotaPort")
        defaults.removeObject(forKey: "sub2QuotaUser")

        let t0 = now.addingTimeInterval(-180).timeIntervalSince1970
        let t1 = now.addingTimeInterval(-120).timeIntervalSince1970
        let t2 = now.addingTimeInterval(-60).timeIntervalSince1970
        let t3 = now.addingTimeInterval(-30).timeIntervalSince1970
        let t4 = now.addingTimeInterval(-10).timeIntervalSince1970
        let r5 = now.addingTimeInterval(3600).timeIntervalSince1970
        let r7 = now.addingTimeInterval(86400).timeIntervalSince1970

        let app42 = App()
        // 2a. 账号 42 建立双窗缓存（5h 用 25% 剩 75%，7d 用 35% 剩 65%）
        let snap42 = Sub2QuotaSnapshot(
            fiveHour: Sub2WeeklyQuota(row: "25|\(t0)|\(r5)")!,
            weekly: Sub2WeeklyQuota(row: "35|\(t0)|\(r7)")!,
            accountId: "42"
        )
        app42.applySub2QuotaResult(
            Sub2FetchResult(snapshot: snap42, errorKind: nil),
            host: anonHost, port: nil, user: nil, gen: app42.codexRequestGen, now: now
        )
        precondition(app42.sub2ActiveAccountId[anonScope] == "42")
        precondition(defaults.string(forKey: accountKey) == "42")
        let savedFive42 = defaults.string(forKey: fiveKey)!
        let savedWeek42 = defaults.string(forKey: weekKey)!
        precondition(MenuQuotaWindow.codexFiveHour.percent(for: app42.menuQuotaReadings[.codexFiveHour], now: now) == 75)
        precondition(MenuQuotaWindow.codexWeekly.percent(for: app42.menuQuotaReadings[.codexWeekly], now: now) == 65)

        // 2b. 内存态收到匿名 4 列单窗（仅 5h 用 90%）-> 拒收，账号 42 双窗与缓存均不被污染
        let anonFiveOnly = Sub2WeeklyQuota.parseWindows(output: "300|90|\(t1)|\(r5)\n")!
        precondition(anonFiveOnly.accountId == nil && anonFiveOnly.fiveHour?.used == 90 && anonFiveOnly.weekly == nil)
        app42.applySub2QuotaResult(
            Sub2FetchResult(snapshot: anonFiveOnly, errorKind: nil),
            host: anonHost, port: nil, user: nil, gen: app42.codexRequestGen, now: now
        )
        precondition(app42.sub2ActiveAccountId[anonScope] == "42")
        precondition(defaults.string(forKey: accountKey) == "42")
        precondition(defaults.string(forKey: fiveKey) == savedFive42, "anonymous 5h must NOT overwrite account 42's 5h cache")
        precondition(defaults.string(forKey: weekKey) == savedWeek42)
        precondition(MenuQuotaWindow.codexFiveHour.percent(for: app42.menuQuotaReadings[.codexFiveHour], now: now) == 75)
        precondition(MenuQuotaWindow.codexWeekly.percent(for: app42.menuQuotaReadings[.codexWeekly], now: now) == 65)
        if case .failed = app42.gptSyncState { } else { preconditionFailure("anonymous 4-col when accountId active must fail sync state") }

        // 2c. 内存态收到匿名 4 列双窗（5h 用 88%，7d 用 92%）-> 同样整体拒收，账号 42 不被覆盖
        let anonBoth = Sub2WeeklyQuota.parseWindows(output: "300|88|\(t2)|\(r5)\n10080|92|\(t2)|\(r7)\n")!
        precondition(anonBoth.accountId == nil)
        app42.applySub2QuotaResult(
            Sub2FetchResult(snapshot: anonBoth, errorKind: nil),
            host: anonHost, port: nil, user: nil, gen: app42.codexRequestGen, now: now
        )
        precondition(defaults.string(forKey: fiveKey) == savedFive42)
        precondition(defaults.string(forKey: weekKey) == savedWeek42)
        precondition(MenuQuotaWindow.codexFiveHour.percent(for: app42.menuQuotaReadings[.codexFiveHour], now: now) == 75)
        precondition(MenuQuotaWindow.codexWeekly.percent(for: app42.menuQuotaReadings[.codexWeekly], now: now) == 65)

        // 2d. 重启后经 restoreCachedGptQuota 恢复持久化态 -> 收到匿名 4 列单窗（7d 用 95%）-> 同样拒收不混拼
        let restartedApp = App()
        restartedApp.restoreCachedGptQuota(now: now, store: defaults)
        precondition(restartedApp.sub2ActiveAccountId[anonScope] == "42")
        let anonWeekOnly = Sub2WeeklyQuota.parseWindows(output: "10080|95|\(t3)|\(r7)\n")!
        precondition(anonWeekOnly.accountId == nil && anonWeekOnly.fiveHour == nil && anonWeekOnly.weekly?.used == 95)
        restartedApp.applySub2QuotaResult(
            Sub2FetchResult(snapshot: anonWeekOnly, errorKind: nil),
            host: anonHost, port: nil, user: nil, gen: restartedApp.codexRequestGen, now: now
        )
        precondition(restartedApp.sub2ActiveAccountId[anonScope] == "42")
        precondition(defaults.string(forKey: fiveKey) == savedFive42)
        precondition(defaults.string(forKey: weekKey) == savedWeek42, "restarted app must reject anonymous 7d overwrite")
        precondition(MenuQuotaWindow.codexFiveHour.percent(for: restartedApp.menuQuotaReadings[.codexFiveHour], now: now) == 75)
        precondition(MenuQuotaWindow.codexWeekly.percent(for: restartedApp.menuQuotaReadings[.codexWeekly], now: now) == 65)

        // 2e. 重启冷态（未调用 restoreCachedGptQuota，内存 sub2ActiveAccountId 为空，仅持久化 sub2AccountId.<scope> == "42"）-> 同样必须拒收匿名 4 列！
        let coldApp = App()
        precondition(coldApp.sub2ActiveAccountId[anonScope] == nil)
        coldApp.applySub2QuotaResult(
            Sub2FetchResult(snapshot: anonWeekOnly, errorKind: nil),
            host: anonHost, port: nil, user: nil, gen: coldApp.codexRequestGen, now: now
        )
        precondition(coldApp.sub2ActiveAccountId[anonScope] == "42", "cold app must hydrate persisted accountId before evaluating anonymous incoming")
        precondition(defaults.string(forKey: fiveKey) == savedFive42)
        precondition(defaults.string(forKey: weekKey) == savedWeek42, "cold app with persisted accountId must reject anonymous 4-col mix")
        precondition(MenuQuotaWindow.codexFiveHour.percent(for: coldApp.menuQuotaReadings[.codexFiveHour], now: now) == 75)
        precondition(MenuQuotaWindow.codexWeekly.percent(for: coldApp.menuQuotaReadings[.codexWeekly], now: now) == 65)

        // 2f. 正向对照：带同一 accountId="42" 的合法单窗更新（7d 用 38% 剩 62%）正常采纳且保留同号 5h
        let valid42Update = Sub2QuotaSnapshot(
            fiveHour: nil,
            weekly: Sub2WeeklyQuota(row: "38|\(t4)|\(r7)")!,
            accountId: "42"
        )
        coldApp.applySub2QuotaResult(
            Sub2FetchResult(snapshot: valid42Update, errorKind: nil),
            host: anonHost, port: nil, user: nil, gen: coldApp.codexRequestGen, now: now
        )
        precondition(coldApp.gptSyncState == .ok)
        precondition(MenuQuotaWindow.codexFiveHour.percent(for: coldApp.menuQuotaReadings[.codexFiveHour], now: now) == 75)
        precondition(MenuQuotaWindow.codexWeekly.percent(for: coldApp.menuQuotaReadings[.codexWeekly], now: now) == 62)

        // === 3. Quotum 更名迁移：仅白名单迁移旧版平台开关与 GPT 数据源设置，过滤旧桌宠键，且不覆盖已有设置、仅迁移一次 ===
        defaults.setVolatileDomain([:], forName: UserDefaults.argumentDomain)
        let migSuite = "io.github.quotum.test.migration.\(UUID().uuidString)"
        guard let migStore = UserDefaults(suiteName: migSuite) else {
            fatalError("failed to create migration test store")
        }
        defer { migStore.removePersistentDomain(forName: migSuite) }
        migStore.set("codex", forKey: "gptQuotaSourceMode") // 已有值不得被旧配置覆盖

        let legacySample: [String: Any] = [
            "agyQuota": true,
            "geminiQuota": true,
            "claudeQuota": false,
            "gptQuota": true,
            "gptQuotaSourceMode": "sub2",
            "sub2QuotaHost": "legacy-host.example",
            "sub2QuotaPort": "2222",
            "sub2QuotaUser": "ops",
            "character": "gpt",
            "mainPet": "gpt",
            "skins": ["deepseek": "winter"]
        ]
        precondition(migrateLegacyPreferencesIfNeeded(into: migStore, from: legacySample) == true)
        precondition(migStore.bool(forKey: legacyMigrationMarkerKey) == true)
        precondition(migStore.bool(forKey: "geminiQuota") == true)
        precondition(migStore.bool(forKey: "claudeQuota") == false)
        precondition(migStore.bool(forKey: "gptQuota") == true)
        precondition(migStore.string(forKey: "gptQuotaSourceMode") == "codex", "existing target preference must not be overwritten")
        precondition(migStore.string(forKey: "sub2QuotaHost") == "legacy-host.example")
        precondition(migStore.string(forKey: "sub2QuotaPort") == "2222")
        precondition(migStore.string(forKey: "sub2QuotaUser") == "ops")
        precondition(migStore.object(forKey: "character") == nil, "legacy desktop-pet keys must not be migrated")
        precondition(migStore.object(forKey: "mainPet") == nil)
        precondition(migStore.object(forKey: "skins") == nil)
        // 第二次调用幂等跳过（即便传入不同值也不会再次写入）
        precondition(migrateLegacyPreferencesIfNeeded(into: migStore, from: ["sub2QuotaHost": "other.example"]) == false)
        precondition(migStore.string(forKey: "sub2QuotaHost") == "legacy-host.example")
    }
}

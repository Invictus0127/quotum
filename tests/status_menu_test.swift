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

        // R-13 修复：全单测默认禁用真实宿主机 codex / agy 二进制发现并隔离 CODEX_HOME，杜绝任何子测试/延迟补查触达本机真实服务
        let isolatedTestRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("quotum-test-iso-\(UUID().uuidString)", isDirectory: true)
        try! FileManager.default.createDirectory(at: isolatedTestRoot, withIntermediateDirectories: true)
        let isolatedCodexHome = isolatedTestRoot.appendingPathComponent("codex-home", isDirectory: true)
        try! FileManager.default.createDirectory(at: isolatedCodexHome, withIntermediateDirectories: true)
        let disabledCodexBin = isolatedTestRoot.appendingPathComponent("disabled-codex").path
        let disabledAgyBin = isolatedTestRoot.appendingPathComponent("disabled-agy").path
        setenv("QUOTUM_CODEX_BIN", disabledCodexBin, 1)
        setenv("QUOTUM_AGY_BIN", disabledAgyBin, 1)
        setenv("CODEX_HOME", isolatedCodexHome.path, 1)
        CodexQuotaSource.resetCacheForTesting()
        AgyQuotaSource.resetCacheForTesting()
        defer {
            unsetenv("QUOTUM_CODEX_BIN")
            unsetenv("QUOTUM_AGY_BIN")
            unsetenv("CODEX_HOME")
            try? FileManager.default.removeItem(at: isolatedTestRoot)
        }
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
            "查看 Gemini API 支出与赠金…",
            "显示 Gemini 额度",
            "显示 Claude 额度",
            "显示 GPT 额度",
            "开机自动启动",
            "偏好设置…",
            "退出"
        ])
        precondition(!initialMenu.contains("立即刷新"))
        precondition(!initialMenu.contains("显示桌宠") && !initialMenu.contains("隐藏桌宠"))
        precondition(App.geminiApiCreditsURL.absoluteString == "https://aistudio.google.com/spend")
        precondition(app.ensureQuotaPopover().animates == true, "popover should keep smooth native open/close animation")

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
        checkGptReviewBlockersAndRisks(logFile: testLogFile)

        preferences(gemini: false, claude: false, codex: true)
        app.updateMenuQuota(.geminiWeekly, remaining: 0.85)
        precondition(app.menuQuotaReadings[.geminiWeekly] == nil)
        precondition(app.enabledQuotaWindows() == [.codexFiveHour, .codexWeekly])
        preferences(gemini: false, claude: false, codex: false)
        precondition(app.enabledQuotaWindows().isEmpty)
        print("PASS all pure-native menu bar, local Codex, Antigravity, preferences, popover layout, and bounded CLI lifecycle tests")
    }

    @MainActor
    static func checkMenuCleanupAndDelegate(_ app: App) {
        let menu = app.buildStatusMenu()
        let item = NSStatusItem()
        app.statusItem = item
        item.menu = menu
        precondition(menu.item(withTitle: "立即刷新") == nil)
        precondition(menu.item(withTitle: "查看 Gemini API 支出与赠金…")?.action == #selector(App.openGeminiApiCredits))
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
        var openedPrefs = 0
        var quitted = 0
        let view = QuotaPopoverView(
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
        precondition(view.preferencesButton.title == "偏好设置…")
        precondition(view.quitButton.title == "退出")
        view.preferencesButton.performClick(nil)
        view.quitButton.performClick(nil)
        precondition(openedPrefs == 1 && quitted == 1)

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
        let savedAgyBin1 = ProcessInfo.processInfo.environment["QUOTUM_AGY_BIN"]
        defer {
            if let savedAgyBin1 { setenv("QUOTUM_AGY_BIN", savedAgyBin1, 1) } else { unsetenv("QUOTUM_AGY_BIN") }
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

        // 2. 极简原生偏好设置窗口单例复用与平台开关同步（已彻底移除 Sub2API 远端配置）
        let app = App()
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

        let savedAgyBin2 = ProcessInfo.processInfo.environment["QUOTUM_AGY_BIN"]
        setenv("QUOTUM_POWERTOOLS_QUOTA_DIR", tmp.path, 1)
        setenv("QUOTUM_AGY_BIN", sentinel.path, 1)
        AgyQuotaSource.resetCacheForTesting()
        defer {
            unsetenv("QUOTUM_POWERTOOLS_QUOTA_DIR")
            if let savedAgyBin2 { setenv("QUOTUM_AGY_BIN", savedAgyBin2, 1) } else { unsetenv("QUOTUM_AGY_BIN") }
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
        let savedAgyBin3 = ProcessInfo.processInfo.environment["QUOTUM_AGY_BIN"]
        setenv("QUOTUM_AGY_BIN", fakeBin.path, 1)
        defer {
            if let savedAgyBin3 { setenv("QUOTUM_AGY_BIN", savedAgyBin3, 1) } else { unsetenv("QUOTUM_AGY_BIN") }
        }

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
        let popView = QuotaPopoverView(onOpenPreferences: {}, onQuit: {})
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

        // GPT 5 小时 + 本周双窗同步（仅本机 Codex + 单窗过期自动回满待确认）
        let tGpt = Date()
        defaults.setVolatileDomain(["agyQuota": true, "gptQuota": true, "userHidden": true],
                                   forName: UserDefaults.argumentDomain)
        let gptApp = App()
        gptApp.applyCodex(rateLimits: [
            "primary": ["windowDurationMins": 300, "usedPercent": 100, "resetsAt": tGpt.timeIntervalSince1970 + 3600],
            "secondary": ["windowDurationMins": 10080, "usedPercent": 16, "resetsAt": tGpt.timeIntervalSince1970 + 500000]
        ], error: nil, ms: 40, now: tGpt)
        precondition(MenuQuotaWindow.codexFiveHour.percent(for: gptApp.menuQuotaReadings[.codexFiveHour], now: tGpt) == 0)
        precondition(MenuQuotaWindow.codexWeekly.percent(for: gptApp.menuQuotaReadings[.codexWeekly], now: tGpt) == 84)
        // 仅 5 小时过了重置时刻：5 小时回满为 100%（stale 待确认），本周保留 84%
        gptApp.purgeExpiredQuotaDisplay(now: tGpt.addingTimeInterval(3605))
        precondition(MenuQuotaWindow.codexFiveHour.percent(for: gptApp.menuQuotaReadings[.codexFiveHour], now: tGpt.addingTimeInterval(3605)) == 100)
        precondition(MenuQuotaWindow.codexWeekly.percent(for: gptApp.menuQuotaReadings[.codexWeekly], now: tGpt.addingTimeInterval(3605)) == 84)
        gptApp.applyCodex(rateLimits: [
            "primary": ["windowDurationMins": 300, "usedPercent": 35, "resetsAt": tGpt.timeIntervalSince1970 + 7200],
            "secondary": ["windowDurationMins": 10080, "usedPercent": 20, "resetsAt": tGpt.timeIntervalSince1970 + 500000]
        ], error: nil, ms: 120, now: tGpt)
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
        let savedAgyBin4 = ProcessInfo.processInfo.environment["QUOTUM_AGY_BIN"]
        setenv("QUOTUM_POWERTOOLS_QUOTA_DIR", "", 1)
        setenv("QUOTUM_AGY_BIN", scriptPath.path, 1)
        defer {
            unsetenv("QUOTUM_POWERTOOLS_QUOTA_DIR")
            if let savedAgyBin4 { setenv("QUOTUM_AGY_BIN", savedAgyBin4, 1) } else { unsetenv("QUOTUM_AGY_BIN") }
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
        CodexQuotaSource.queryLiveDetailed(binary: fakeSecretCodex.path, timeout: 5) { rl, _, err, cat, code, ms in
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
        let cyclePop = QuotaPopoverView(onOpenPreferences: {}, onQuit: {})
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
        let pop = QuotaPopoverView(onOpenPreferences: {}, onQuit: {})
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

        // === Risk 1：先验代次再释放 inFlight / 消费 pending；Gemini & Claude 单关不互吞；GPT 快关快开真实补查 ===
        // 1a. 旧代次 Codex 回调晚到，绝不得提前清空新一代请求的 codexInFlight
        defaults.setVolatileDomain(["agyQuota": false, "gptQuota": true],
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
            let savedCodexBin1 = ProcessInfo.processInfo.environment["QUOTUM_CODEX_BIN"]
            setenv("QUOTUM_CODEX_BIN", fakeCodexPath, 1)
            setenv("FAKE_CODEX_MODE", "ok", 1)
            defer {
                if let savedCodexBin1 { setenv("QUOTUM_CODEX_BIN", savedCodexBin1, 1) } else { unsetenv("QUOTUM_CODEX_BIN") }
                unsetenv("FAKE_CODEX_MODE")
                CodexQuotaSource.cachedBinary = nil
            }
            CodexQuotaSource.cachedBinary = nil
            defaults.setVolatileDomain(["agyQuota": false], forName: UserDefaults.argumentDomain)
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

        let prefApp = App()
        let prefCtrl = PreferencesWindowController(app: prefApp)
        prefApp.preferencesController = prefCtrl
        precondition(prefCtrl.geminiCheckbox.state == .on)
        precondition(prefCtrl.claudeCheckbox.state == .on)
        precondition(prefCtrl.gptCheckbox.state == .off)
        prefApp.setGPTQuota(true)
        precondition(prefCtrl.gptCheckbox.state == .on)
        prefApp.setGPTQuota(false)
        prefApp.setGeminiQuota(false)
        precondition(prefCtrl.geminiCheckbox.state == .off && prefCtrl.gptCheckbox.state == .off)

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

        let rollPop = QuotaPopoverView(onOpenPreferences: {}, onQuit: {})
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
        let restoreFracApp = App()
        restoreFracApp.restoreCachedGptQuota(now: now, store: fracStore)
        precondition(restoreFracApp.menuQuotaReadings[.codexFiveHour] == nil)
        precondition(restoreFracApp.menuQuotaReadings[.codexWeekly] == nil)
        let restoreBarItems = MenuQuotaWindow.statusBarItems(readings: restoreFracApp.menuQuotaReadings, enabled: [.codexFiveHour, .codexWeekly], now: now)
        precondition(restoreBarItems.first(where: { $0.provider == .gpt })?.percent == nil)

        checkFourthAuditAndCodexBarParity()
    }

    @MainActor
    static func checkFourthAuditAndCodexBarParity() {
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

        defaults.setVolatileDomain(["agyQuota": false, "gptQuota": true],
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

        // === 2. 现场 Bug 1 回归：家庭组扩容/同周期额度回升时，quota-samples 的 checkpoints 停在 0.0052 (1%)，必须读 curve.last (96%) 与 quota-snapshots.json ===
        let reboundDir = FileManager.default.temporaryDirectory.appendingPathComponent("quotum-rebound-\(UUID().uuidString)", isDirectory: true)
        try! FileManager.default.createDirectory(at: reboundDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: reboundDir) }

        let nowMs = now.timeIntervalSince1970 * 1000.0
        let reset5hMs = nowMs + 4 * 3600 * 1000.0
        let resetWeekMs = nowMs + 3 * 86400 * 1000.0
        let timelineData = try! JSONSerialization.data(withJSONObject: [
            ["email": "active@example.com", "sinceMs": 1_000_000]
        ])
        try! timelineData.write(to: reboundDir.appendingPathComponent("account-timeline.json"))

        // snapshots 先落盘 0.981（t - 40s），同时 3p-weekly = 0 且无 3p-5h（因 disabled:true 被过滤）
        let snapObj: [String: Any] = [
            "active@example.com": [
                "email": "active@example.com",
                "observedAt": nowMs - 40_000,
                "buckets": [
                    ["bucketId": "gemini-weekly", "window": "weekly", "remainingFraction": 0.981, "resetTimeMs": resetWeekMs],
                    ["bucketId": "gemini-5h", "window": "5h", "remainingFraction": 0.923, "resetTimeMs": reset5hMs],
                    ["bucketId": "3p-weekly", "window": "weekly", "remainingFraction": 0.0, "resetTimeMs": resetWeekMs]
                ]
            ]
        ]
        try! JSONSerialization.data(withJSONObject: snapObj).write(to: reboundDir.appendingPathComponent("quota-snapshots.json"))

        // samples 后落盘（t - 5s）：checkpoints 停留在历史低点 0.0052，但 curve 已回升并更新至 0.9578
        let samplesObj: [[String: Any]] = [
            [
                "id": "active@example.com::gemini-weekly",
                "active": true,
                "resetTimeMs": resetWeekMs,
                "lastAt": nowMs - 5_000,
                "checkpoints": [["atMs": nowMs - 80_000, "fraction": 0.0052]],
                "curve": [["atMs": nowMs - 80_000, "fraction": 0.0052], ["atMs": nowMs - 5_000, "fraction": 0.9578]]
            ]
        ]
        try! JSONSerialization.data(withJSONObject: samplesObj).write(to: reboundDir.appendingPathComponent("quota-samples.json"))

        let reboundSnap = PowertoolsQuotaCache.readSnapshot(now: now, source: .directory(reboundDir))!
        precondition(MenuQuotaWindow.geminiWeekly.percent(for: reboundSnap.readings[.geminiWeekly], now: now) == 96,
                     "Gemini weekly must read curve.last (96%), NEVER frozen checkpoints.last (1%)!")
        precondition(MenuQuotaWindow.geminiFiveHour.percent(for: reboundSnap.readings[.geminiFiveHour], now: now) == 92)
        precondition(MenuQuotaWindow.claudeWeekly.percent(for: reboundSnap.readings[.claudeWeekly], now: now) == 0)
        // 3p-weekly == 0 且 3p-5h 被快照省略 -> 自动标记 Claude 5 小时为 blockedByWeeklyLimit (0%)，绝不残留 100%
        precondition(reboundSnap.readings[.claudeFiveHour]?.blockedByWeeklyLimit == true)
        precondition(MenuQuotaWindow.claudeFiveHour.percent(for: reboundSnap.readings[.claudeFiveHour], now: now) == 0)

        // === 3. 现场 Bug 2 回归（对齐 CodexBar）：agy usage --json 返回 3p-weekly=0 且 3p-5h disabled:true, remaining_fraction:1 时绝不显示「100% 当前满额」 ===
        let iso = ISO8601DateFormatter()
        let future5hISO = iso.string(from: now.addingTimeInterval(14_400))
        let futureWeekISO = iso.string(from: now.addingTimeInterval(172_800))
        let cliDisabledPayload: [String: Any] = [
            "status": "SUCCESS",
            "command": [
                "name": "usage",
                "data": [
                    "groups": [
                        [
                            "name": "Gemini Models",
                            "buckets": [
                                ["id": "gemini-weekly", "window": "weekly", "remaining_fraction": 0.955, "reset_time": futureWeekISO],
                                ["id": "gemini-5h", "window": "5h", "remaining_fraction": 0.842, "reset_time": future5hISO]
                            ]
                        ],
                        [
                            "name": "Claude and GPT models",
                            "buckets": [
                                ["id": "3p-weekly", "window": "weekly", "remaining_fraction": 0.0, "reset_time": futureWeekISO],
                                ["id": "3p-5h", "window": "5h", "disabled": true, "remaining_fraction": 1.0]
                            ]
                        ]
                    ]
                ]
            ]
        ]
        let parsedDisabled = App.antigravityParse(cliDisabledPayload)!
        defaults.setVolatileDomain(["geminiQuota": true, "claudeQuota": true, "agyQuota": true, "gptQuota": false],
                                   forName: UserDefaults.argumentDomain)
        setenv("QUOTUM_POWERTOOLS_QUOTA_DIR", "", 1)
        defer { unsetenv("QUOTUM_POWERTOOLS_QUOTA_DIR") }
        let blockedApp = App()
        // 先故意种入一条旧的虚假 100% 读数，确保新 CLI 结果能将其彻底覆盖为 0% 受周限封顶
        blockedApp.menuQuotaReadings[.claudeFiveHour] = MenuQuotaReading(remaining: 1.0, resetsAt: nil, sampledAt: now.addingTimeInterval(-300), stale: false)
        blockedApp.applyAntigravityQuota(parsedDisabled, state: .ok, note: "", gen: blockedApp.agyRequestGen, cliStartedAt: now, now: now)
        precondition(MenuQuotaWindow.geminiWeekly.percent(for: blockedApp.menuQuotaReadings[.geminiWeekly], now: now) == 96)
        precondition(MenuQuotaWindow.geminiFiveHour.percent(for: blockedApp.menuQuotaReadings[.geminiFiveHour], now: now) == 84)
        precondition(MenuQuotaWindow.claudeWeekly.percent(for: blockedApp.menuQuotaReadings[.claudeWeekly], now: now) == 0)
        precondition(MenuQuotaWindow.claudeFiveHour.percent(for: blockedApp.menuQuotaReadings[.claudeFiveHour], now: now) == 0,
                     "disabled 3p-5h when 3p-weekly==0 must be 0%, NEVER 100%!")
        precondition(blockedApp.menuQuotaReadings[.claudeFiveHour]?.blockedByWeeklyLimit == true)
        precondition(!blockedApp.antigravityNeedsRecovery(now: now))

        // === 4. 现场 Bug 3 回归：macOS 26 NSPopover 布局几何零裁切验证（translatesAutoresizingMaskIntoConstraints == true + 右侧留白 >= 17pt） ===
        var openedCreditsCount = 0
        let geomPop = QuotaPopoverView(
            onOpenGeminiCredits: { openedCreditsCount += 1 },
            onOpenPreferences: {},
            onQuit: {}
        )
        precondition(geomPop.translatesAutoresizingMaskIntoConstraints == true,
                     "QuotaPopoverView MUST keep translatesAutoresizingMaskIntoConstraints == true for NSPopover frame hosting")
        let geomReadings: [MenuQuotaWindow: MenuQuotaReading] = [
            .geminiFiveHour: MenuQuotaReading(remaining: 0.92, resetsAt: now.addingTimeInterval(3600), sampledAt: now, stale: false),
            .geminiWeekly: MenuQuotaReading(remaining: 0.96, resetsAt: now.addingTimeInterval(86400), sampledAt: now, stale: false),
            .claudeFiveHour: blockedApp.menuQuotaReadings[.claudeFiveHour]!,
            .claudeWeekly: blockedApp.menuQuotaReadings[.claudeWeekly]!,
            .codexFiveHour: MenuQuotaReading(remaining: 1.0, resetsAt: now.addingTimeInterval(3600), sampledAt: now, stale: false, windowDurationMins: 300),
            .codexWeekly: MenuQuotaReading(remaining: 0.15, resetsAt: now.addingTimeInterval(86400), sampledAt: now, stale: false, windowDurationMins: 10080)
        ]
        geomPop.update(
            windows: MenuQuotaWindow.allCases,
            readings: geomReadings,
            agySyncState: .ok,
            gptSyncState: .ok,
            now: now
        )
        let h = geomPop.measuredHeight(forWidth: QuotaPopoverView.popoverWidth)
        geomPop.frame = NSRect(x: 0, y: 0, width: QuotaPopoverView.popoverWidth, height: h)
        geomPop.layoutSubtreeIfNeeded()

        func allTextFields(in v: NSView) -> [NSTextField] {
            var out: [NSTextField] = []
            if let tf = v as? NSTextField { out.append(tf) }
            for sub in v.subviews { out.append(contentsOf: allTextFields(in: sub)) }
            return out
        }
        let fields = allTextFields(in: geomPop)
        let renderedTexts = fields.map(\.stringValue)
        precondition(!renderedTexts.contains("当前满额"), "blocked 5h must NOT display '当前满额', got: \(renderedTexts)")
        precondition(renderedTexts.contains(where: { $0.contains("本周额度已用尽") }), "expected weekly-exhausted subtitle, got: \(renderedTexts)")
        precondition(geomPop.freshnessLabel.stringValue == "刚刚更新")

        for tf in fields where !tf.isHidden && !tf.stringValue.isEmpty {
            let rectInPop = tf.convert(tf.bounds, to: geomPop)
            precondition(rectInPop.minX >= 10.0,
                         "label '\(tf.stringValue)' overflows left padding: \(rectInPop)")
            precondition(rectInPop.maxX <= geomPop.bounds.width - 10.0,
                         "label '\(tf.stringValue)' clipped on right edge! rect=\(rectInPop), width=\(geomPop.bounds.width)")
        }
        let quitRect = geomPop.quitButton.convert(geomPop.quitButton.bounds, to: geomPop)
        precondition(quitRect.maxX <= geomPop.bounds.width - 10.0,
                     "quit button clipped on right edge! rect=\(quitRect)")
        precondition(geomPop.geminiCreditsRow != nil, "expected Gemini API credits shortcut row when Gemini is enabled")
        if let creditsRow = geomPop.geminiCreditsRow {
            let midInSuper = NSPoint(x: creditsRow.frame.midX, y: creditsRow.frame.midY)
            precondition(creditsRow.hitTest(midInSuper) === creditsRow,
                         "PopoverLinkRow hitTest must return itself so clicks on text/icon fire action")
        }
        geomPop.geminiCreditsRow?.performClick(nil)
        precondition(openedCreditsCount == 1, "clicking Gemini API credits row must invoke callback")

        // === 5. AgyQuotaSource 优先调用 `agy usage --json` + 旧版 CLI 自动回退验证 ===
        let agyCmdTmp = FileManager.default.temporaryDirectory.appendingPathComponent("quotum-agy-cmd-\(UUID().uuidString)", isDirectory: true)
        try! FileManager.default.createDirectory(at: agyCmdTmp, withIntermediateDirectories: true)
        defer {
            AgyQuotaSource.resetCacheForTesting()
            try? FileManager.default.removeItem(at: agyCmdTmp)
        }
        let argsLog = agyCmdTmp.appendingPathComponent("args.log")
        let modernBin = agyCmdTmp.appendingPathComponent("fake-modern-agy.sh")
        try! """
        #!/bin/sh
        echo "$*" >> "\(argsLog.path)"
        if [ "$1" = "usage" ] && [ "$2" = "--json" ]; then
          echo '{"status":"SUCCESS","command":{"name":"usage","data":{"groups":[{"name":"Gemini Models","buckets":[{"id":"gemini-weekly","window":"weekly","remaining_fraction":0.91,"reset_time":"2099-12-28T02:04:54Z"}]}]}}}'
          exit 0
        fi
        exit 2
        """.write(to: modernBin, atomically: true, encoding: .utf8)
        chmod(modernBin.path, 0o755)
        AgyQuotaSource.preflightProbe = { $0(true) }
        var modernObj: Any?
        let modernSem = DispatchSemaphore(value: 0)
        AgyQuotaSource.queryLive(binary: modernBin.path, timeout: 8) { obj, _, _ in
            modernObj = obj
            modernSem.signal()
        }
        precondition(modernSem.wait(timeout: .now() + 5) == .success && modernObj != nil)
        while AgyQuotaSource.isBusy { usleep(10_000) }
        let loggedArgs = (try? String(contentsOf: argsLog, encoding: .utf8)) ?? ""
        precondition(loggedArgs.trimmingCharacters(in: .whitespacesAndNewlines) == "usage --json",
                     "expected direct 'usage --json', got: \(loggedArgs)")
        AgyQuotaSource.preflightProbe = nil

        // === 6. Quotum 旧版偏好白名单迁移（忽略旧桌宠键与废弃 Sub2 键）+ 废弃 Sub2 键主动清理 ===
        defaults.setVolatileDomain([:], forName: UserDefaults.argumentDomain)
        let migSuite = "io.github.quotum.test.migration.\(UUID().uuidString)"
        guard let migStore = UserDefaults(suiteName: migSuite) else {
            fatalError("failed to create migration test store")
        }
        defer { migStore.removePersistentDomain(forName: migSuite) }
        migStore.set(false, forKey: "gptQuota") // 已有值不得被旧配置覆盖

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
        precondition(migStore.bool(forKey: "gptQuota") == false, "existing target preference must not be overwritten")
        precondition(migStore.object(forKey: "sub2QuotaHost") == nil, "retired sub2 keys must NOT be migrated")
        precondition(migStore.object(forKey: "gptQuotaSourceMode") == nil)
        precondition(migStore.object(forKey: "character") == nil, "legacy desktop-pet keys must not be migrated")

        // 验证已有历史残留 sub2 键被 purgeRetiredSub2Preferences 彻底清除
        migStore.set("sub2", forKey: "gptQuotaSourceMode")
        migStore.set("1.2.3.4", forKey: "sub2QuotaHost")
        migStore.set("22", forKey: "sub2QuotaPort")
        migStore.set("root", forKey: "sub2QuotaUser")
        migStore.set("1", forKey: "sub2AccountId.@1.2.3.4:ssh-config")
        migStore.set("10|1000|2000", forKey: "sub2WeeklyVerified.@1.2.3.4:ssh-config")
        purgeRetiredSub2Preferences(in: migStore, domainName: migSuite)
        precondition(migStore.object(forKey: "gptQuotaSourceMode") == nil)
        precondition(migStore.object(forKey: "sub2QuotaHost") == nil)
        precondition(migStore.object(forKey: "sub2AccountId.@1.2.3.4:ssh-config") == nil)
        precondition(migStore.object(forKey: "sub2WeeklyVerified.@1.2.3.4:ssh-config") == nil)
        precondition(migStore.bool(forKey: retiredSub2CleanupMarkerKey) == true)
    }

    /// GPT 代码审核（B1–B5、R1–R6、S3）与 Opus 对抗复核（v2.1.3 B1/R1/R2/R3）专项回归测试
    @MainActor
    static func checkGptReviewBlockersAndRisks(logFile: URL) {
        let now = Date()
        let nowMs = now.timeIntervalSince1970 * 1000.0
        let reset5hMs = nowMs + 3600 * 1000.0
        let resetWeekMs = nowMs + 2 * 86400 * 1000.0

        // === B1：旧版 agy 不支持 `usage --json`（stderr 返回 unknown command）时，串行队列原子回退 `--print /usage` 且恰好回调一次、释放 isBusy ===
        let b1Dir = FileManager.default.temporaryDirectory.appendingPathComponent("quotum-b1-\(UUID().uuidString)", isDirectory: true)
        try! FileManager.default.createDirectory(at: b1Dir, withIntermediateDirectories: true)
        defer {
            AgyQuotaSource.resetCacheForTesting()
            try? FileManager.default.removeItem(at: b1Dir)
        }
        let b1Calls = b1Dir.appendingPathComponent("calls.log")
        let b1Bin = b1Dir.appendingPathComponent("legacy-agy.sh")
        try! """
        #!/bin/sh
        echo "$*" >> "\(b1Calls.path)"
        if [ "$1" = "usage" ]; then
          echo "error: unknown command 'usage'" >&2
          exit 2
        fi
        if [ "$1" = "--print" ] && [ "$2" = "/usage" ]; then
          echo '{"status":"SUCCESS","command":{"name":"usage","data":{"groups":[{"name":"Gemini Models","buckets":[{"id":"gemini-weekly","window":"weekly","remaining_fraction":0.88,"reset_time":"2099-12-28T02:04:54Z"}]}]}}}'
          exit 0
        fi
        exit 1
        """.write(to: b1Bin, atomically: true, encoding: .utf8)
        chmod(b1Bin.path, 0o755)
        AgyQuotaSource.preflightProbe = { $0(true) }
        defer { AgyQuotaSource.preflightProbe = nil }
        let b1Sem = DispatchSemaphore(value: 0)
        var b1DoneCount = 0
        var b1IdleCount = 0
        var b1Obj: Any?
        AgyQuotaSource.queryLive(binary: b1Bin.path, timeout: 8, onIdle: {
            b1IdleCount += 1
        }) { obj, err, _ in
            b1DoneCount += 1
            b1Obj = obj
            precondition(err == nil, "B1 fallback expected nil error, got \(String(describing: err))")
            b1Sem.signal()
        }
        precondition(b1Sem.wait(timeout: .now() + 5) == .success)
        waitUntilIdle()
        precondition(b1Obj != nil && b1DoneCount == 1 && b1IdleCount == 1,
                     "B1 legacy fallback must invoke done and onIdle exactly once, got done=\(b1DoneCount), idle=\(b1IdleCount)")
        precondition(!AgyQuotaSource.isBusy)
        let b1LogLines = ((try? String(contentsOf: b1Calls, encoding: .utf8)) ?? "").split(separator: "\n")
        precondition(b1LogLines.count == 2 && b1LogLines[0] == "usage --json" && b1LogLines[1].hasPrefix("--print /usage"),
                     "B1 expected primary 'usage --json' followed by '--print /usage', got: \(b1LogLines)")

        // === B2：新快照中 3p-weekly 已耗尽（0%）且 3p-5h 被省略（或显式 disabled:true），即使 quota-samples.json 仍留有 2 分钟前未过期的 3p-5h=45% 样本，也必须判定为 0% 受周限封顶 ===
        let b2Dir = FileManager.default.temporaryDirectory.appendingPathComponent("quotum-b2-\(UUID().uuidString)", isDirectory: true)
        try! FileManager.default.createDirectory(at: b2Dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: b2Dir) }
        try! JSONSerialization.data(withJSONObject: [["email": "u@example.com", "sinceMs": 1_000_000]])
            .write(to: b2Dir.appendingPathComponent("account-timeline.json"))
        let b2Snap: [String: Any] = [
            "u@example.com": [
                "email": "u@example.com",
                "observedAt": nowMs - 5_000,
                "buckets": [
                    ["bucketId": "3p-weekly", "window": "weekly", "remainingFraction": 0.0, "resetTimeMs": resetWeekMs],
                    ["bucketId": "gemini-weekly", "window": "weekly", "remainingFraction": 0.70, "resetTimeMs": resetWeekMs],
                    ["bucketId": "gemini-5h", "window": "5h", "disabled": true, "remainingFraction": 1.0]
                ]
            ]
        ]
        try! JSONSerialization.data(withJSONObject: b2Snap).write(to: b2Dir.appendingPathComponent("quota-snapshots.json"))
        let b2Samples: [[String: Any]] = [
            [
                "id": "u@example.com::3p-5h",
                "active": true,
                "resetTimeMs": reset5hMs,
                "lastAt": nowMs - 120_000,
                "curve": [["atMs": nowMs - 120_000, "fraction": 0.45]]
            ],
            [
                "id": "u@example.com::gemini-5h",
                "active": true,
                "resetTimeMs": reset5hMs,
                "lastAt": nowMs - 120_000,
                "curve": [["atMs": nowMs - 120_000, "fraction": 0.62]]
            ]
        ]
        try! JSONSerialization.data(withJSONObject: b2Samples).write(to: b2Dir.appendingPathComponent("quota-samples.json"))
        let b2Parsed = PowertoolsQuotaCache.readSnapshot(now: now, source: .directory(b2Dir))!
        precondition(b2Parsed.readings[.claudeFiveHour]?.blockedByWeeklyLimit == true)
        precondition(MenuQuotaWindow.claudeFiveHour.percent(for: b2Parsed.readings[.claudeFiveHour], now: now) == 0,
                     "B2: stale 3p-5h sample (45%) must NOT override weekly-exhausted 0% cap!")
        precondition(b2Parsed.readings[.geminiFiveHour] == nil,
                     "B2: older gemini-5h sample must NOT override newer snapshot disabled:true!")

        // === B3：周额度耗尽封顶的 5h 桶即使自带更早的 reset_time（+1h），也必须绑定周重置时间（+2d），绝不在 +1h 提前 rolledOver 回满 100% ===
        let iso = ISO8601DateFormatter()
        let early5hISO = iso.string(from: now.addingTimeInterval(3600))
        let lateWeekISO = iso.string(from: now.addingTimeInterval(2 * 86400))
        let b3Payload: [String: Any] = [
            "status": "SUCCESS",
            "command": [
                "name": "usage",
                "data": [
                    "groups": [[
                        "name": "Claude and GPT models",
                        "buckets": [
                            ["id": "3p-weekly", "window": "weekly", "remaining_fraction": 0.0, "reset_time": lateWeekISO],
                            ["id": "3p-5h", "window": "5h", "disabled": true, "remaining_fraction": 1.0, "reset_time": early5hISO]
                        ]
                    ]]
                ]
            ]
        ]
        let b3Parsed = App.antigravityParse(b3Payload)!
        defaults.setVolatileDomain(["geminiQuota": false, "claudeQuota": true, "agyQuota": true, "gptQuota": false],
                                   forName: UserDefaults.argumentDomain)
        setenv("QUOTUM_POWERTOOLS_QUOTA_DIR", "", 1)
        let b3App = App()
        b3App.applyAntigravityQuota(b3Parsed, state: .ok, note: "", gen: b3App.agyRequestGen, cliStartedAt: now, now: now)
        // 推进到 +2 小时（早于周重置 +2 天，但已过 5h 旧 reset +1 小时）：Claude 5 小时仍必须保持 0% 受周限封顶，绝不回满 100%
        let afterEarly5h = now.addingTimeInterval(7200)
        b3App.purgeExpiredQuotaDisplay(now: afterEarly5h)
        precondition(MenuQuotaWindow.claudeFiveHour.percent(for: b3App.menuQuotaReadings[.claudeFiveHour], now: afterEarly5h) == 0,
                     "B3: blocked 5h window must bind weekly reset and MUST NOT roll over to 100% at +2h!")
        precondition(b3App.menuQuotaReadings[.claudeFiveHour]?.blockedByWeeklyLimit == true)

        // === B4：收到不含结构化 `bars` 的旧格式载荷时，降级为 .failed 并保留既有缓存读数（标 stale），绝不假报 .ok 并清空全部窗口 ===
        let b4App = App()
        b4App.menuQuotaReadings[.claudeWeekly] = MenuQuotaReading(remaining: 0.64, resetsAt: now.addingTimeInterval(86400), sampledAt: now, stale: false)
        let legacyBarless: [String: Any] = ["text": "Claude/GPT 剩余 64%", "low": false]
        b4App.applyAntigravityQuota(legacyBarless, state: .ok, note: "", gen: b4App.agyRequestGen, cliStartedAt: now, now: now)
        if case .failed = b4App.agySyncState {} else {
            preconditionFailure("B4: barless payload must degrade to .failed, got \(b4App.agySyncState)")
        }
        precondition(MenuQuotaWindow.claudeWeekly.percent(for: b4App.menuQuotaReadings[.claudeWeekly], now: now) == 64)
        precondition(b4App.menuQuotaReadings[.claudeWeekly]?.stale == true)
        precondition(b4App.agyNotReportedWindows.isEmpty, "B4: barless failure must NOT mark windows as notReported")

        // === B5：Codex 二进制不存在或不可执行（p.run 抛错）时安全回调，绝不访问未启动 Process.terminationStatus 触发 ObjC 异常崩溃 ===
        let b5Sem = DispatchSemaphore(value: 0)
        var b5Err: String?
        var b5Code: Int32? = 99
        CodexQuotaSource.queryLiveDetailed(binary: b1Dir.appendingPathComponent("missing-codex-bin").path, timeout: 3) { rl, acct, err, _, code, _ in
            precondition(rl == nil && acct == nil)
            b5Err = err
            b5Code = code
            b5Sem.signal()
        }
        precondition(b5Sem.wait(timeout: .now() + 3) == .success)
        precondition(b5Err == "起不来 Codex" && b5Code == nil,
                     "B5: failed launch must report nil exitCode cleanly without crashing, got err=\(String(describing: b5Err)) code=\(String(describing: b5Code))")

        // === R1 & R2：Antigravity 已验证缓存保留 rolledOverFromReset；时间线损坏 10s 宽限期内只保旧显示、拒绝合入或落盘新 CLI 结果 ===
        let r12Dir = FileManager.default.temporaryDirectory.appendingPathComponent("quotum-r12-\(UUID().uuidString)", isDirectory: true)
        try! FileManager.default.createDirectory(at: r12Dir, withIntermediateDirectories: true)
        defer {
            unsetenv("QUOTUM_POWERTOOLS_QUOTA_DIR")
            try? FileManager.default.removeItem(at: r12Dir)
        }
        try! JSONSerialization.data(withJSONObject: [["email": "grace@example.com", "sinceMs": 2_000_000]])
            .write(to: r12Dir.appendingPathComponent("account-timeline.json"))
        setenv("QUOTUM_POWERTOOLS_QUOTA_DIR", r12Dir.path, 1)
        defaults.setVolatileDomain(["geminiQuota": true, "claudeQuota": false, "agyQuota": true, "gptQuota": false],
                                   forName: UserDefaults.argumentDomain)
        let r12App = App()
        let soonISO = iso.string(from: now.addingTimeInterval(60))
        let r1Payload = App.antigravityParse([
            "status": "SUCCESS",
            "command": ["name": "usage", "data": ["groups": [[
                "name": "Gemini Models",
                "buckets": [
                    ["id": "gemini-5h", "window": "5h", "remaining_fraction": 0.30, "reset_time": soonISO],
                    ["id": "gemini-weekly", "window": "weekly", "remaining_fraction": 0.80, "reset_time": lateWeekISO]
                ]
            ]]]]
        ])!
        r12App.applyAntigravityQuota(r1Payload, state: .ok, note: "", gen: r12App.agyRequestGen, cliStartedAt: now, now: now)
        // 65 秒后 5h 推算回满（resetsAt 已清空为 nil，仅靠 rolledOverFromReset = true 标识其为推算值）
        let tAfterRoll = now.addingTimeInterval(65)
        r12App.purgeExpiredQuotaDisplay(now: tAfterRoll)
        precondition(r12App.menuQuotaReadings[.geminiFiveHour]?.rolledOverFromReset == true)
        precondition(r12App.menuQuotaReadings[.geminiFiveHour]?.resetsAt == nil)
        // 此时仅周窗口通过本地缓存刷新并触发 persistAgyVerifiedCache，随后冷启动恢复必须仍保留 rolledOverFromReset == true（不会伪装成已确认满额）
        let r1SamplesOnlyWeekly: [[String: Any]] = [[
            "id": "grace@example.com::gemini-weekly",
            "active": true,
            "resetTimeMs": resetWeekMs,
            "lastAt": tAfterRoll.timeIntervalSince1970 * 1000.0,
            "curve": [["atMs": tAfterRoll.timeIntervalSince1970 * 1000.0, "fraction": 0.78]]
        ]]
        try! JSONSerialization.data(withJSONObject: r1SamplesOnlyWeekly)
            .write(to: r12Dir.appendingPathComponent("quota-samples.json"))
        _ = r12App.syncAntigravityFromPowertoolsCache(now: tAfterRoll)
        precondition(MenuQuotaWindow.geminiWeekly.percent(for: r12App.menuQuotaReadings[.geminiWeekly], now: tAfterRoll) == 78)
        try? FileManager.default.removeItem(at: r12Dir.appendingPathComponent("quota-samples.json"))
        let r1ColdApp = App()
        _ = r1ColdApp.reconcileAntigravityIdentity(now: tAfterRoll.addingTimeInterval(1))
        precondition(r1ColdApp.menuQuotaReadings[.geminiFiveHour]?.rolledOverFromReset == true,
                     "R1: cold-restored rolled-over reading (resetsAt == nil) MUST preserve rolledOverFromReset == true!")

        // R2：弄坏 account-timeline.json 进入 10s 宽限期，此时带着更新时间戳（tGrace > tAfterRoll）返回的 CLI 结果（12%）必须被拒绝合入，继续保留旧显示 78%
        try! Data("{broken-json".utf8).write(to: r12Dir.appendingPathComponent("account-timeline.json"))
        let tGrace = tAfterRoll.addingTimeInterval(3)
        let unattributedPayload = App.antigravityParse([
            "status": "SUCCESS",
            "command": ["name": "usage", "data": ["groups": [[
                "name": "Gemini Models",
                "buckets": [
                    ["id": "gemini-weekly", "window": "weekly", "remaining_fraction": 0.12, "reset_time": lateWeekISO]
                ]
            ]]]]
        ])!
        r12App.applyAntigravityQuota(unattributedPayload, state: .ok, note: "", gen: r12App.agyRequestGen, cliStartedAt: tGrace, now: tGrace)
        precondition(MenuQuotaWindow.geminiWeekly.percent(for: r12App.menuQuotaReadings[.geminiWeekly], now: tGrace) == 78,
                     "R2: CLI response during 10s corrupt-timeline grace period must NOT overwrite display or cache!")

        // === R3：Codex 切换账号（accountId 变化）时自动清空上一账号残留的 extraReadings / 窗口读数与持久化缓存，且超过 7 天陈旧缓存不恢复 ===
        defaults.setVolatileDomain(["agyQuota": false, "gptQuota": true], forName: UserDefaults.argumentDomain)
        let r3App = App()
        r3App.applyCodex(
            rateLimits: [
                "primary": ["windowDurationMins": 300, "usedPercent": 20, "resetsAt": now.timeIntervalSince1970 + 3600],
                "secondary": ["windowDurationMins": 20160, "usedPercent": 40, "resetsAt": now.timeIntervalSince1970 + 864000]
            ],
            accountId: "acct-alpha",
            error: nil,
            ms: 25,
            now: now
        )
        precondition(r3App.codexExtraReadings.count == 1 && MenuQuotaWindow.codexFiveHour.percent(for: r3App.menuQuotaReadings[.codexFiveHour], now: now) == 80)
        // 切到 acct-beta（仅返回 weekly 90%，无 5h 与 14d）：旧账号的 5h (80%) 和 14d extra 必须被彻底清空！
        r3App.applyCodex(
            rateLimits: [
                "secondary": ["windowDurationMins": 10080, "usedPercent": 10, "resetsAt": now.timeIntervalSince1970 + 500000]
            ],
            accountId: "acct-beta",
            error: nil,
            ms: 25,
            now: now
        )
        precondition(r3App.menuQuotaReadings[.codexFiveHour] == nil, "R3: previous Codex account 5h reading must be cleared on account switch")
        precondition(r3App.codexExtraReadings.isEmpty, "R3: previous Codex account extra readings must be cleared on account switch")
        precondition(MenuQuotaWindow.codexWeekly.percent(for: r3App.menuQuotaReadings[.codexWeekly], now: now) == 90)
        // 超过 7 天有效期后冷启动不再恢复陈旧 Codex 缓存
        let expiredCodexCache = CodexQuotaSource.loadCachedState(now: now.addingTimeInterval(8 * 86400))
        precondition(expiredCodexCache.windows.isEmpty && expiredCodexCache.extras.isEmpty,
                     "R3: Codex cache older than 7 days must expire cleanly")

        // === R6：本地 PowertoolsQuotaCache 完整且新鲜（5s 前）时，自动 `.now` 零进程短路，但点击「立即刷新」(`.manual`) 强制拉起实时 CLI ===
        let r6Dir = FileManager.default.temporaryDirectory.appendingPathComponent("quotum-r6-\(UUID().uuidString)", isDirectory: true)
        try! FileManager.default.createDirectory(at: r6Dir, withIntermediateDirectories: true)
        let savedAgyBin5 = ProcessInfo.processInfo.environment["QUOTUM_AGY_BIN"]
        defer {
            unsetenv("QUOTUM_POWERTOOLS_QUOTA_DIR")
            if let savedAgyBin5 { setenv("QUOTUM_AGY_BIN", savedAgyBin5, 1) } else { unsetenv("QUOTUM_AGY_BIN") }
            AgyQuotaSource.resetCacheForTesting()
            try? FileManager.default.removeItem(at: r6Dir)
        }
        try! JSONSerialization.data(withJSONObject: [["email": "manual@example.com", "sinceMs": 1_000_000]])
            .write(to: r6Dir.appendingPathComponent("account-timeline.json"))
        let r6Snap: [String: Any] = [
            "manual@example.com": [
                "email": "manual@example.com",
                "observedAt": nowMs - 5_000,
                "buckets": [
                    ["bucketId": "gemini-weekly", "window": "weekly", "remainingFraction": 0.90, "resetTimeMs": resetWeekMs],
                    ["bucketId": "gemini-5h", "window": "5h", "remainingFraction": 0.95, "resetTimeMs": reset5hMs]
                ]
            ]
        ]
        try! JSONSerialization.data(withJSONObject: r6Snap).write(to: r6Dir.appendingPathComponent("quota-snapshots.json"))
        let r6Hit = r6Dir.appendingPathComponent("manual-hit.txt")
        let r6Bin = r6Dir.appendingPathComponent("fake-manual-agy.sh")
        try! """
        #!/bin/sh
        echo hit >> "\(r6Hit.path)"
        echo '{"status":"SUCCESS","command":{"name":"usage","data":{"groups":[{"name":"Gemini Models","buckets":[{"id":"gemini-weekly","window":"weekly","remaining_fraction":0.85,"reset_time":"\(lateWeekISO)"},{"id":"gemini-5h","window":"5h","remaining_fraction":0.91,"reset_time":"\(early5hISO)"}]}]}}}'
        """.write(to: r6Bin, atomically: true, encoding: .utf8)
        chmod(r6Bin.path, 0o755)
        setenv("QUOTUM_POWERTOOLS_QUOTA_DIR", r6Dir.path, 1)
        setenv("QUOTUM_AGY_BIN", r6Bin.path, 1)
        AgyQuotaSource.resetCacheForTesting()
        defaults.setVolatileDomain(["geminiQuota": true, "claudeQuota": false, "agyQuota": true, "gptQuota": false],
                                   forName: UserDefaults.argumentDomain)
        let r6App = App()
        r6App.refreshAntigravityQuota(.now, now: now)
        precondition(!r6App.agyInFlight && !FileManager.default.fileExists(atPath: r6Hit.path),
                     "R6: automatic .now with warm complete cache must short-circuit with zero subprocesses")
        // 即使缓存已过去 120s（仍在 300s 有效期内），点开弹窗 (.menuOpen) 也不得强拉 agy 触发授权弹窗
        r6App.refreshAntigravityQuota(.menuOpen, now: now.addingTimeInterval(115))
        precondition(!r6App.agyInFlight && !FileManager.default.fileExists(atPath: r6Hit.path),
                     ".menuOpen with valid complete cache (< 300s) must stay zero-subprocess without spawning agy")
        r6App.refreshAntigravityQuota(.manual, now: now)
        let r6Deadline = Date().addingTimeInterval(5)
        while (r6App.agyInFlight || AgyQuotaSource.isBusy) && Date() < r6Deadline {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.05))
        }
        let r6Count = ((try? String(contentsOf: r6Hit, encoding: .utf8)) ?? "").split(separator: "\n").count
        precondition(r6Count == 1, "R6: manual '立即刷新' MUST spawn live CLI even when local cache is warm, got count=\(r6Count)")

        // === S3：migrateLegacyPreferencesIfNeeded 严格过滤非布尔脏值（字符串/字典/非法整数均拒绝迁入） ===
        defaults.setVolatileDomain([:], forName: UserDefaults.argumentDomain)
        let s3Suite = "io.github.quotum.test.s3.\(UUID().uuidString)"
        let s3Store = UserDefaults(suiteName: s3Suite)!
        defer { s3Store.removePersistentDomain(forName: s3Suite) }
        let dirtyLegacy: [String: Any] = [
            "geminiQuota": "not-a-bool",
            "claudeQuota": 42,
            "gptQuota": ["bad": true],
            "agyQuota": true
        ]
        precondition(migrateLegacyPreferencesIfNeeded(into: s3Store, from: dirtyLegacy) == true)
        precondition(s3Store.object(forKey: "geminiQuota") == nil, "S3: string value must NOT be migrated into bool preference")
        precondition(s3Store.object(forKey: "claudeQuota") == nil, "S3: non-0/1 integer must NOT be migrated into bool preference")
        precondition(s3Store.object(forKey: "gptQuota") == nil, "S3: dictionary value must NOT be migrated into bool preference")
        precondition(s3Store.bool(forKey: "agyQuota") == true)

        // === 二轮复审加固回归：1) 快照 disabled 状态主动清除内存中旧 100% 读数；2) CLI 周额度=0 但 5h 仍标 active 或缺失时统一强制封顶；3) RPC 省略 accountId 时基于 auth 文件摘要隔离账号 ===
        setenv("QUOTUM_POWERTOOLS_QUOTA_DIR", b2Dir.path, 1)
        defaults.setVolatileDomain(["geminiQuota": true, "claudeQuota": true, "agyQuota": true, "gptQuota": false],
                                   forName: UserDefaults.argumentDomain)
        let r2B1App = App()
        // 种入一条更早的 Gemini 5h = 100% 旧内存读数（t - 60s），而 b2Dir 快照在 t - 5s 显式标记 gemini-5h disabled:true（且 gemini-weekly = 70% > 0）
        r2B1App.menuQuotaReadings[.geminiFiveHour] = MenuQuotaReading(remaining: 1.0, resetsAt: nil, sampledAt: now.addingTimeInterval(-60), stale: false)
        _ = r2B1App.syncAntigravityFromPowertoolsCache(now: now)
        precondition(r2B1App.menuQuotaReadings[.geminiFiveHour] == nil,
                     "Round2-B1: newer snapshot disabled:true MUST clear older 100% in-memory reading!")
        precondition(r2B1App.agyNotReportedWindows.contains(.geminiFiveHour))
        // 即使随后迟到的慢 CLI 回包带着更早的 cliStartedAt（t - 30s < disabledAt t - 5s）返回 gemini-5h = 100%，也必须被 agyDisabledAt 拦截，不得复活已禁用的窗口！
        let staleActive5hCLI = App.antigravityParse([
            "status": "SUCCESS",
            "command": ["name": "usage", "data": ["groups": [[
                "name": "Gemini Models",
                "buckets": [
                    ["id": "gemini-5h", "window": "5h", "remaining_fraction": 1.0, "reset_time": early5hISO],
                    ["id": "gemini-weekly", "window": "weekly", "remaining_fraction": 0.70, "reset_time": lateWeekISO]
                ]
            ]]]]
        ])!
        r2B1App.applyAntigravityQuota(staleActive5hCLI, state: .ok, note: "", gen: r2B1App.agyRequestGen, cliStartedAt: now.addingTimeInterval(-30), now: now)
        precondition(r2B1App.menuQuotaReadings[.geminiFiveHour] == nil,
                     "Round3-B1: agyDisabledAt MUST block older CLI reading from resurrecting a disabled window!")

        // CLI 返回 3p-weekly = 0 且 3p-5h 直接缺失（或仍为 active 100%）时，应用层统一强制将 Claude 5 小时封顶为 0%
        setenv("QUOTUM_POWERTOOLS_QUOTA_DIR", "", 1)
        let r2CapApp = App()
        let omitted5hWhenWeeklyZero = App.antigravityParse([
            "status": "SUCCESS",
            "command": ["name": "usage", "data": ["groups": [[
                "name": "Claude and GPT models",
                "buckets": [
                    ["id": "3p-weekly", "window": "weekly", "remaining_fraction": 0.0, "reset_time": lateWeekISO]
                ]
            ]]]]
        ])!
        r2CapApp.menuQuotaReadings[.claudeFiveHour] = MenuQuotaReading(remaining: 1.0, resetsAt: nil, sampledAt: now.addingTimeInterval(-30), stale: false)
        r2CapApp.applyAntigravityQuota(omitted5hWhenWeeklyZero, state: .ok, note: "", gen: r2CapApp.agyRequestGen, cliStartedAt: now, now: now)
        precondition(MenuQuotaWindow.claudeFiveHour.percent(for: r2CapApp.menuQuotaReadings[.claudeFiveHour], now: now) == 0,
                     "Round2-B1: omitted 5h when weekly==0 MUST still be capped at 0%!")
        precondition(r2CapApp.menuQuotaReadings[.claudeFiveHour]?.blockedByWeeklyLimit == true)

        // === v2.1.3 B1：auth.json 仅取稳定 `tokens.account_id` 算加盐指纹；刷新令牌/改 last_refresh 不清缓存；account_id 变化才清；删文件/钥匙串(nil)保留缓存不空白 ===
        let authFile = b1Dir.appendingPathComponent("mock-codex-auth.json")
        func writeAuth(accountId: String, accessToken: String, lastRefresh: String) {
            let obj: [String: Any] = [
                "auth_mode": "chatgpt",
                "last_refresh": lastRefresh,
                "tokens": [
                    "access_token": accessToken,
                    "account_id": accountId,
                    "refresh_token": "ref-\(accessToken)"
                ]
            ]
            try! JSONSerialization.data(withJSONObject: obj).write(to: authFile)
        }
        let secretAcctA = "acct_secret_stable_alpha_9981"
        let secretAcctB = "acct_secret_stable_beta_7742"
        writeAuth(accountId: secretAcctA, accessToken: "tok-v1", lastRefresh: "2026-12-25T10:00:00Z")
        setenv("QUOTUM_CODEX_AUTH_FILE", authFile.path, 1)
        defer { unsetenv("QUOTUM_CODEX_AUTH_FILE") }
        defaults.setVolatileDomain(["agyQuota": false, "gptQuota": true], forName: UserDefaults.argumentDomain)

        let authSwitchApp = App()
        authSwitchApp.applyCodex(
            rateLimits: [
                "primary": ["windowDurationMins": 300, "usedPercent": 10, "resetsAt": now.timeIntervalSince1970 + 3600],
                "secondary": ["windowDurationMins": 10080, "usedPercent": 22, "resetsAt": now.timeIntervalSince1970 + 500000]
            ],
            accountId: "rpc-acct-A",
            error: nil,
            ms: 15,
            now: now
        )
        precondition(MenuQuotaWindow.codexFiveHour.percent(for: authSwitchApp.menuQuotaReadings[.codexFiveHour], now: now) == 90)
        precondition(MenuQuotaWindow.codexWeekly.percent(for: authSwitchApp.menuQuotaReadings[.codexWeekly], now: now) == 78)

        // 1) 同账号仅刷新 access_token 与 last_refresh（tokens.account_id 不变）：内存读数与冷启动缓存均必须保留！
        writeAuth(accountId: secretAcctA, accessToken: "tok-v2-refreshed", lastRefresh: "2026-12-25T16:30:00Z")
        authSwitchApp.applyCodex(
            rateLimits: nil,
            accountId: nil,
            error: "failed to refresh auth token: connection refused",
            ms: 15,
            now: now
        )
        precondition(authSwitchApp.gptSyncState == .failed("本机 Codex 网络未连接"),
                     "R1: 'failed to refresh auth token: connection refused' MUST classify as offline, got \(authSwitchApp.gptSyncState)")
        precondition(MenuQuotaWindow.codexWeekly.percent(for: authSwitchApp.menuQuotaReadings[.codexWeekly], now: now) == 78,
                     "B1+R1: token refresh + network failure MUST preserve existing quota reading!")
        let sameAccountColdApp = App()
        sameAccountColdApp.restoreCachedGptQuota(now: now)
        precondition(MenuQuotaWindow.codexWeekly.percent(for: sameAccountColdApp.menuQuotaReadings[.codexWeekly], now: now) == 78,
                     "B1: cold start after access_token/last_refresh rotation MUST preserve cache!")

        // 2) 删除 auth.json（或钥匙串存储无 auth.json）：nil 代表未知，冷启动照常恢复缓存，且查询失败后继续显示“暂显上次记录”而非空白
        try? FileManager.default.removeItem(at: authFile)
        let keychainColdApp = App()
        keychainColdApp.restoreCachedGptQuota(now: now)
        precondition(MenuQuotaWindow.codexWeekly.percent(for: keychainColdApp.menuQuotaReadings[.codexWeekly], now: now) == 78,
                     "B1: missing auth.json (e.g. Keychain store) MUST restore cache instead of discarding!")
        keychainColdApp.applyCodex(rateLimits: nil, accountId: nil, error: "超时（15 秒没回）", ms: 15000, now: now)
        precondition(MenuQuotaWindow.codexWeekly.percent(for: keychainColdApp.menuQuotaReadings[.codexWeekly], now: now) == 78,
                     "B1: failed query without auth.json MUST retain last known quota (stale), NEVER blank!")
        precondition(keychainColdApp.menuQuotaReadings[.codexWeekly]?.stale == true)

        // 3) 兼容旧版 v2.1.1/v2.1.2 缓存（无 authDigestVersion: 2）：升级后冷启动不丢弃旧缓存
        writeAuth(accountId: secretAcctA, accessToken: "tok-v3", lastRefresh: "2026-12-25T16:31:00Z")
        let legacyWholeFileCache: [String: Any] = [
            "version": 2,
            "authDigest": "deadbeef12345678",
            "windows": [
                "weekly": ["remaining": 0.66, "sampledAt": now.timeIntervalSince1970, "windowDurationMins": 10080]
            ]
        ]
        defaults.set(try! JSONSerialization.data(withJSONObject: legacyWholeFileCache), forKey: CodexQuotaSource.cacheDefaultsKey)
        let upgradeColdApp = App()
        upgradeColdApp.restoreCachedGptQuota(now: now)
        precondition(MenuQuotaWindow.codexWeekly.percent(for: upgradeColdApp.menuQuotaReadings[.codexWeekly], now: now) == 66,
                     "B1: legacy cache without authDigestVersion==2 must be treated as unknown digest and restored on upgrade!")

        // 4) 真正切换账号（tokens.account_id 从 A 变 B）：必须立即清空旧账号读数与缓存
        writeAuth(accountId: secretAcctA, accessToken: "tok-a", lastRefresh: "2026-12-25T16:32:00Z")
        let switchedApp = App()
        switchedApp.applyCodex(
            rateLimits: [
                "primary": ["windowDurationMins": 300, "usedPercent": 10, "resetsAt": now.timeIntervalSince1970 + 3600],
                "secondary": ["windowDurationMins": 10080, "usedPercent": 22, "resetsAt": now.timeIntervalSince1970 + 500000]
            ],
            accountId: nil,
            error: nil,
            ms: 15,
            now: now
        )
        writeAuth(accountId: secretAcctB, accessToken: "tok-b", lastRefresh: "2026-12-25T16:33:00Z")
        let coldSwitchedApp = App()
        coldSwitchedApp.restoreCachedGptQuota(now: now)
        precondition(coldSwitchedApp.menuQuotaReadings[.codexWeekly] == nil,
                     "B1: cold start after tokens.account_id switch A->B MUST discard previous account cache!")
        switchedApp.applyCodex(
            rateLimits: ["secondary": ["windowDurationMins": 10080, "usedPercent": 30, "resetsAt": now.timeIntervalSince1970 + 500000]],
            accountId: nil,
            error: nil,
            ms: 15,
            now: now
        )
        precondition(switchedApp.menuQuotaReadings[.codexFiveHour] == nil,
                     "B1: live switch tokens.account_id A->B MUST clear previous account's 5h reading!")
        precondition(MenuQuotaWindow.codexWeekly.percent(for: switchedApp.menuQuotaReadings[.codexWeekly], now: now) == 70)

        // 5) 断言持久化缓存 JSON 与运行日志中绝不出现原始 account_id
        App.logQueue.sync {}
        let cachedRawStr = defaults.data(forKey: CodexQuotaSource.cacheDefaultsKey).map { String(decoding: $0, as: UTF8.self) } ?? ""
        let logRawStr = (try? String(contentsOf: logFile, encoding: .utf8)) ?? ""
        for forbidden in [secretAcctA, secretAcctB, "tok-v1", "tok-v2-refreshed", "tok-a", "tok-b"] {
            precondition(!cachedRawStr.contains(forbidden), "B1: cache MUST NEVER contain raw account_id or token '\(forbidden)'!")
            precondition(!logRawStr.contains(forbidden), "B1: log MUST NEVER contain raw account_id or token '\(forbidden)'!")
        }

        // === v2.1.3 R1：错误分类顺序（超时 -> 断网 -> 明确退登 -> 其他）+ 仅 JSON-RPC 明确返回退登才清缓存（仅 stderr 命中不清） ===
        precondition(CodexQuotaSource.classifyErrorCategory(error: "failed to refresh auth token: connection refused") == .codexOffline)
        precondition(CodexQuotaSource.classifyErrorCategory(error: "超时（15 秒没回）", stderr: "oauth token refresh pending") == .processTimeout)
        precondition(CodexQuotaSource.classifyErrorCategory(error: "auth warning", stderr: "sign in hint") == .unknownError,
                     "R1: loose 'auth'/'sign in' must NOT misclassify as codexAuthRequired!")
        precondition(!CodexQuotaSource.isExplicitAuthRequiredMessage("request took 401ms")
                     && !CodexQuotaSource.isExplicitAuthRequiredMessage("failed on port 401"),
                     "S-c: bare 401/401ms without HTTP/auth context must NOT trigger codexAuthRequired!")
        precondition(CodexQuotaSource.isExplicitAuthRequiredMessage("HTTP 401")
                     && CodexQuotaSource.isExplicitAuthRequiredMessage("401 unauthorized: not logged in"))
        precondition(CodexQuotaSource.classifyErrorCategory(error: "codex account authentication required to read rate limits") == .codexAuthRequired)

        // 仅 stderr 含 authentication required、进程提前退出（非 JSON-RPC 错误）时：UI 提示需登录，但绝不清缓存！
        let stderrOnlyAuthBin = b1Dir.appendingPathComponent("codex-stderr-auth.sh")
        try! """
        #!/bin/sh
        echo "authentication required" >&2
        exit 1
        """.write(to: stderrOnlyAuthBin, atomically: true, encoding: .utf8)
        chmod(stderrOnlyAuthBin.path, 0o755)
        let r1StderrSem = DispatchSemaphore(value: 0)
        var r1StderrRes: CodexQuotaSource.LiveQueryResult?
        CodexQuotaSource.queryLiveResult(binary: stderrOnlyAuthBin.path, timeout: 5) { res in
            r1StderrRes = res
            r1StderrSem.signal()
        }
        precondition(r1StderrSem.wait(timeout: .now() + 5) == .success)
        precondition(r1StderrRes?.errorCategory == .codexAuthRequired && r1StderrRes?.rpcAuthRequired == false,
                     "R1: stderr-only auth text must set errorCategory=.codexAuthRequired with rpcAuthRequired==false")
        switchedApp.applyCodex(
            rateLimits: r1StderrRes?.rateLimits,
            accountId: r1StderrRes?.accountId,
            error: r1StderrRes?.error,
            errorCategory: r1StderrRes?.errorCategory,
            rpcAuthRequired: r1StderrRes?.rpcAuthRequired,
            exitCode: r1StderrRes?.exitCode,
            ms: r1StderrRes?.durationMs ?? 10,
            now: now
        )
        precondition(MenuQuotaWindow.codexWeekly.percent(for: switchedApp.menuQuotaReadings[.codexWeekly], now: now) == 70,
                     "R1: stderr-only auth error MUST NOT wipe cached GPT reading!")

        // JSON-RPC 明确返回 authentication required 时：归类为需要登录且清空内存与缓存
        let rpcAuthBin = b1Dir.appendingPathComponent("codex-rpc-auth.sh")
        try! """
        #!/usr/bin/env python3
        import json, sys
        for raw in sys.stdin:
            msg = json.loads(raw)
            mid = msg.get("id")
            if mid == 1:
                sys.stdout.write(json.dumps({"id": 1, "result": {"serverInfo": {"name": "codex"}}}) + "\\n")
                sys.stdout.flush()
            elif mid == 2:
                sys.stdout.write(json.dumps({"id": 2, "error": {"code": -32000, "message": "codex account authentication required to read rate limits"}}) + "\\n")
                sys.stdout.flush()
                sys.exit(0)
        """.write(to: rpcAuthBin, atomically: true, encoding: .utf8)
        chmod(rpcAuthBin.path, 0o755)
        let r1RpcSem = DispatchSemaphore(value: 0)
        var r1RpcRes: CodexQuotaSource.LiveQueryResult?
        CodexQuotaSource.queryLiveResult(binary: rpcAuthBin.path, timeout: 5) { res in
            r1RpcRes = res
            r1RpcSem.signal()
        }
        precondition(r1RpcSem.wait(timeout: .now() + 5) == .success)
        precondition(r1RpcRes?.errorCategory == .codexAuthRequired && r1RpcRes?.rpcAuthRequired == true,
                     "R1: explicit JSON-RPC auth error must set rpcAuthRequired==true")
        switchedApp.applyCodex(
            rateLimits: r1RpcRes?.rateLimits,
            accountId: r1RpcRes?.accountId,
            error: r1RpcRes?.error,
            errorCategory: r1RpcRes?.errorCategory,
            rpcAuthRequired: r1RpcRes?.rpcAuthRequired,
            exitCode: r1RpcRes?.exitCode,
            ms: r1RpcRes?.durationMs ?? 10,
            now: now
        )
        precondition(switchedApp.menuQuotaReadings[.codexWeekly] == nil,
                     "R1: explicit JSON-RPC auth error MUST clear previous account in-memory quota!")
        precondition(defaults.data(forKey: CodexQuotaSource.cacheDefaultsKey) == nil,
                     "R1: explicit JSON-RPC auth error MUST clear persisted cache!")

        // === v2.1.3 R2 & v2.1.4 R-b / S-b：Codex 出错退避 + 无条件验证 findBinary 60s 负缓存与手动刷新跳过负缓存 ===
        CodexQuotaSource.resetCacheForTesting()
        defer { CodexQuotaSource.resetCacheForTesting() }
        var shellLookups = 0
        let missingFirst = CodexQuotaSource.findBinary(
            now: now,
            env: ["PATH": "/nonexistent"],
            isExecutable: { _ in false },
            shellLookup: { shellLookups += 1; return nil }
        )
        let missingSecond = CodexQuotaSource.findBinary(
            now: now.addingTimeInterval(30),
            env: ["PATH": "/nonexistent"],
            isExecutable: { _ in false },
            shellLookup: { shellLookups += 1; return nil }
        )
        precondition(missingFirst == nil && missingSecond == nil && shellLookups == 1,
                     "R2/S-b: findBinary 60s negative cache MUST always run and avoid repeated login-shell probes, got \(shellLookups)")
        // R-b：手动刷新（ignoreNegativeCache: true）立即跳过 60s 负缓存重新查找，刚装完 Codex 点「立即刷新」立即生效
        let manualRetry = CodexQuotaSource.findBinary(
            now: now.addingTimeInterval(31),
            env: ["PATH": "/nonexistent"],
            ignoreNegativeCache: true,
            isExecutable: { $0 == "/custom/codex" },
            shellLookup: { shellLookups += 1; return "/custom/codex" }
        )
        precondition(manualRetry == "/custom/codex" && shellLookups == 2,
                     "R-b: ignoreNegativeCache: true must bypass 60s missing cache immediately, got \(String(describing: manualRetry)) lookups=\(shellLookups)")
        CodexQuotaSource.resetCacheForTesting()

        // 验证阶梯退避数值：超时 30s / 120s / 600s / 900s；找不到与需要登录 600s 起步 -> 900s
        precondition(App.codexRetryBackoff(failures: 1, category: .processTimeout) == 30)
        precondition(App.codexRetryBackoff(failures: 2, category: .processTimeout) == 120)
        precondition(App.codexRetryBackoff(failures: 3, category: .processTimeout) == 600)
        precondition(App.codexRetryBackoff(failures: 4, category: .processTimeout) == 900)
        precondition(App.codexRetryBackoff(failures: 1, category: .codexBinaryMissing) == 600)
        precondition(App.codexRetryBackoff(failures: 2, category: .codexBinaryMissing) == 900)
        precondition(App.codexRetryBackoff(failures: 1, category: .codexAuthRequired) == 600)

        // 模拟找不到 Codex：10 次间隔 30s 的 .tick（共 5 分钟）中实际拉起次数 <= 1（初始失败算第 1 次后 10 分钟内绝不重试）
        let savedCodexBin2 = ProcessInfo.processInfo.environment["QUOTUM_CODEX_BIN"]
        setenv("QUOTUM_CODEX_BIN", b1Dir.appendingPathComponent("does-not-exist-codex").path, 1)
        defer {
            if let savedCodexBin2 { setenv("QUOTUM_CODEX_BIN", savedCodexBin2, 1) } else { unsetenv("QUOTUM_CODEX_BIN") }
        }
        let r2App = App()
        r2App.applyCodex(rateLimits: nil, error: "没找到 codex 程序", errorCategory: .codexBinaryMissing, ms: 0, now: now)
        precondition(r2App.codexConsecutiveFailures == 1)
        precondition(abs(r2App.codexNextRetryAt.timeIntervalSince(now) - 600) < 1.0)
        var launchedTicks = 0
        for step in 1...10 {
            let t = now.addingTimeInterval(Double(step) * 30.0)
            let prevGen = r2App.codexRequestGen
            r2App.refreshCodexQuota(.tick, now: t)
            if r2App.codexRequestGen != prevGen { launchedTicks += 1 }
        }
        precondition(launchedTicks == 0, "R2: 10 ticks within 5 min of binaryMissing must NOT launch any retry, got \(launchedTicks)")
        // 超过 10 分钟后允许触发一次重试
        let genBefore10m = r2App.codexRequestGen
        r2App.refreshCodexQuota(.tick, now: now.addingTimeInterval(605))
        precondition(r2App.codexRequestGen == genBefore10m + 1, "R2: tick after 10m backoff must retry once")
        let r2WaitDeadline = Date().addingTimeInterval(3)
        while r2App.codexInFlight && Date() < r2WaitDeadline {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.02))
        }

        // 模拟超时阶梯：30s -> 120s -> 600s，一次成功后归零恢复正常节奏
        let r2TimeoutApp = App()
        r2TimeoutApp.applyCodex(rateLimits: nil, error: "超时（15 秒没回）", errorCategory: .processTimeout, ms: 15000, now: now)
        precondition(abs(r2TimeoutApp.codexNextRetryAt.timeIntervalSince(now) - 30) < 1.0)
        r2TimeoutApp.applyCodex(rateLimits: nil, error: "超时（15 秒没回）", errorCategory: .processTimeout, ms: 15000, now: now.addingTimeInterval(35))
        precondition(abs(r2TimeoutApp.codexNextRetryAt.timeIntervalSince(now.addingTimeInterval(35)) - 120) < 1.0)
        r2TimeoutApp.applyCodex(rateLimits: nil, error: "超时（15 秒没回）", errorCategory: .processTimeout, ms: 15000, now: now.addingTimeInterval(160))
        precondition(abs(r2TimeoutApp.codexNextRetryAt.timeIntervalSince(now.addingTimeInterval(160)) - 600) < 1.0)
        r2TimeoutApp.applyCodex(
            rateLimits: ["secondary": ["windowDurationMins": 10080, "usedPercent": 20, "resetsAt": now.timeIntervalSince1970 + 500000]],
            error: nil,
            ms: 20,
            now: now.addingTimeInterval(800)
        )
        precondition(r2TimeoutApp.codexConsecutiveFailures == 0 && r2TimeoutApp.codexNextRetryAt == .distantPast)
        if let savedCodexBin2 { setenv("QUOTUM_CODEX_BIN", savedCodexBin2, 1) } else { unsetenv("QUOTUM_CODEX_BIN") }

        // === v2.1.3 R3：asdf/mise node 路径覆盖 + 登录 shell 探测失败 5 分钟后可重试 + AgyQuotaSource 非阻塞零登录 shell ===
        let fakeHome = b1Dir.appendingPathComponent("fake-home", isDirectory: true)
        let asdfShims = fakeHome.appendingPathComponent(".asdf/shims", isDirectory: true)
        let miseNodeBin = fakeHome.appendingPathComponent(".local/share/mise/installs/node/22.5.0/bin", isDirectory: true)
        try! FileManager.default.createDirectory(at: asdfShims, withIntermediateDirectories: true)
        try! FileManager.default.createDirectory(at: miseNodeBin, withIntermediateDirectories: true)
        let fakeAsdfNode = asdfShims.appendingPathComponent("node")
        let fakeMiseNode = miseNodeBin.appendingPathComponent("node")
        try! "#!/bin/sh\nexit 0\n".write(to: fakeAsdfNode, atomically: true, encoding: .utf8)
        try! "#!/bin/sh\nexit 0\n".write(to: fakeMiseNode, atomically: true, encoding: .utf8)
        chmod(fakeAsdfNode.path, 0o755)
        chmod(fakeMiseNode.path, 0o755)

        let pathWithManagers = CodexQuotaSource.effectivePATH(
            forBinary: nil,
            base: ["PATH": "/usr/bin:/bin"],
            homeDir: fakeHome.path,
            allowLoginShellNodeLookup: false
        )
        let pathComponents = pathWithManagers.split(separator: ":").map(String.init)
        precondition(pathComponents.contains(asdfShims.path), "R3: effectivePATH must include ~/.asdf/shims")
        precondition(pathComponents.contains(miseNodeBin.path), "R3: effectivePATH must include latest mise node bin")
        precondition(pathComponents.contains("/opt/local/bin"), "R3: effectivePATH must include MacPorts /opt/local/bin")

        // 登录 shell 探测首次超时返回 nil -> 5 分钟内不重查 -> 5 分钟后重查成功并缓存
        CodexQuotaSource.resetCacheForTesting()
        let probeLock = NSLock()
        var nodeLookupAttempts = 0
        let firstProbeDone = DispatchSemaphore(value: 0)
        let secondProbeDone = DispatchSemaphore(value: 0)
        CodexQuotaSource.loginShellNodeLookup = {
            probeLock.lock()
            nodeLookupAttempts += 1
            let n = nodeLookupAttempts
            probeLock.unlock()
            if n == 1 {
                firstProbeDone.signal()
                return nil
            }
            secondProbeDone.signal()
            return "/custom/nix/bin/node"
        }
        _ = CodexQuotaSource.effectivePATH(forBinary: nil, base: ["PATH": "/usr/bin:/bin"], homeDir: fakeHome.path, allowLoginShellNodeLookup: true, now: now)
        precondition(firstProbeDone.wait(timeout: .now() + 3) == .success)
        usleep(50_000)
        // 2 分钟后再调：未满 5 分钟退避，不触发二次查询
        _ = CodexQuotaSource.effectivePATH(forBinary: nil, base: ["PATH": "/usr/bin:/bin"], homeDir: fakeHome.path, allowLoginShellNodeLookup: true, now: now.addingTimeInterval(120))
        usleep(30_000)
        probeLock.lock()
        let attemptsBefore5m = nodeLookupAttempts
        probeLock.unlock()
        precondition(attemptsBefore5m == 1, "R3: failed node shell lookup must wait 5m before retrying, got \(attemptsBefore5m)")
        // 5 分钟后再调：触发二次查询并缓存 /custom/nix/bin
        _ = CodexQuotaSource.effectivePATH(forBinary: nil, base: ["PATH": "/usr/bin:/bin"], homeDir: fakeHome.path, allowLoginShellNodeLookup: true, now: now.addingTimeInterval(305))
        precondition(secondProbeDone.wait(timeout: .now() + 3) == .success)
        usleep(50_000)
        let pathAfterRecovery = CodexQuotaSource.effectivePATH(forBinary: nil, base: ["PATH": "/usr/bin:/bin"], homeDir: fakeHome.path, allowLoginShellNodeLookup: true, now: now.addingTimeInterval(310))
        precondition(pathAfterRecovery.split(separator: ":").first == "/custom/nix/bin",
                     "R3: recovered login-shell node dir must be cached and prepended, got \(pathAfterRecovery)")

        // R-a：在后台线程首次调用 effectivePATH 时最多同步等 1 秒，让自定义 node 路径首次查询即可直接命中
        CodexQuotaSource.resetCacheForTesting()
        CodexQuotaSource.loginShellNodeLookup = {
            usleep(60_000)
            return "/custom/first-boot/bin/node"
        }
        let bgFirstSem = DispatchSemaphore(value: 0)
        var bgFirstPath = ""
        DispatchQueue.global(qos: .utility).async {
            bgFirstPath = CodexQuotaSource.effectivePATH(
                forBinary: nil,
                base: ["PATH": "/usr/bin:/bin"],
                homeDir: fakeHome.path,
                allowLoginShellNodeLookup: true,
                now: now
            )
            bgFirstSem.signal()
        }
        precondition(bgFirstSem.wait(timeout: .now() + 3) == .success)
        precondition(bgFirstPath.split(separator: ":").first == "/custom/first-boot/bin",
                     "R-a: first background query should wait up to 1s and include discovered node dir immediately, got \(bgFirstPath)")

        // AgyQuotaSource.nonInteractiveEnvironment 绝不触发登录 shell 查询且耗时 < 50ms
        CodexQuotaSource.resetCacheForTesting()
        var agyTriggeredNodeShell = false
        CodexQuotaSource.loginShellNodeLookup = {
            agyTriggeredNodeShell = true
            return "/should/not/be/called/node"
        }
        let agyEnvStart = Date()
        let agyEnv = AgyQuotaSource.nonInteractiveEnvironment(forBinary: "/Applications/Gemini.app/Contents/Helpers/agy", base: ["PATH": "/usr/bin:/bin"])
        let agyEnvElapsedMs = Date().timeIntervalSince(agyEnvStart) * 1000.0
        usleep(30_000)
        precondition(!agyTriggeredNodeShell && agyEnvElapsedMs < 50.0,
                     "R3: AgyQuotaSource.nonInteractiveEnvironment must NEVER invoke node login-shell lookup and must finish < 50ms (got \(agyEnvElapsedMs)ms)")
        precondition(agyEnv["AGY_CLI_DISABLE_AUTO_UPDATE"] == "true" && agyEnv["NO_UPDATE_NOTIFIER"] == "1",
                     "v2.1.7/B1: agy subprocess MUST set AGY_CLI_DISABLE_AUTO_UPDATE=true for pre-1.6.2 & >=1.6.2 compatibility")
        let codexEnv = CodexQuotaSource.subprocessEnvironment(forBinary: "/opt/homebrew/bin/codex", base: ["PATH": "/usr/bin:/bin"])
        precondition(codexEnv["NO_UPDATE_NOTIFIER"] == "1",
                     "v2.1.6: codex subprocess should disable update notifier")
        CodexQuotaSource.resetCacheForTesting()

        // SingleInstanceLock O_NOFOLLOW：锁路径被替换为符号链接时拒绝跟随并返回 .failed
        let symTarget = b1Dir.appendingPathComponent("sym-target.txt")
        try! Data("x".utf8).write(to: symTarget)
        let symLock = b1Dir.appendingPathComponent("symlink.lock")
        try! FileManager.default.createSymbolicLink(at: symLock, withDestinationURL: symTarget)
        SingleInstanceLock.release()
        if case .failed = SingleInstanceLock.acquire(at: symLock) {} else {
            preconditionFailure("SingleInstanceLock MUST reject symlink lock file via O_NOFOLLOW")
        }

        // === GUI LaunchServices 极简 PATH 现场回归：PATH 仅有 /usr/bin:/bin:/usr/sbin:/sbin 时，#!/usr/bin/env <同目录解释器> 的 codex 包装脚本绝不可报 exit 127 / 未找到本机 Codex ===
        let guiBinDir = b1Dir.appendingPathComponent("homebrew-bin", isDirectory: true)
        try! FileManager.default.createDirectory(at: guiBinDir, withIntermediateDirectories: true)
        let customInterp = guiBinDir.appendingPathComponent("custom-node-runtime")
        try! """
        #!/bin/sh
        exec /usr/bin/python3 "$@"
        """.write(to: customInterp, atomically: true, encoding: .utf8)
        chmod(customInterp.path, 0o755)

        let wrappedCodex = guiBinDir.appendingPathComponent("codex")
        try! """
        #!/usr/bin/env custom-node-runtime
        import json, sys
        for raw in sys.stdin:
            msg = json.loads(raw)
            mid = msg.get("id")
            if mid == 1:
                sys.stdout.write(json.dumps({"id": 1, "result": {"serverInfo": {"name": "codex"}}}) + "\\n")
                sys.stdout.flush()
            elif mid == 2:
                sys.stdout.write(json.dumps({"id": 2, "result": {"rateLimits": {"primary": {"windowDurationMins": 300, "usedPercent": 100, "resetsAt": 2099000000}, "secondary": {"windowDurationMins": 10080, "usedPercent": 16, "resetsAt": 2099500000}}}}) + "\\n")
                sys.stdout.flush()
                sys.exit(0)
        """.write(to: wrappedCodex, atomically: true, encoding: .utf8)
        chmod(wrappedCodex.path, 0o755)

        let savedPATH = ProcessInfo.processInfo.environment["PATH"]
        setenv("PATH", "/usr/bin:/bin:/usr/sbin:/sbin", 1)
        defer {
            if let savedPATH {
                setenv("PATH", savedPATH, 1)
            }
        }
        let guiSem = DispatchSemaphore(value: 0)
        var guiRL: [String: Any]?
        var guiErr: String?
        var guiCode: Int32?
        CodexQuotaSource.queryLiveDetailed(binary: wrappedCodex.path, timeout: 5) { rl, _, err, _, code, _ in
            guiRL = rl
            guiErr = err
            guiCode = code
            guiSem.signal()
        }
        precondition(guiSem.wait(timeout: .now() + 5) == .success)
        precondition(guiRL != nil && guiErr == nil,
                     "GUI stripped PATH must still resolve sibling interpreter for #!/usr/bin/env node codex wrapper! err=\(String(describing: guiErr)) exit=\(String(describing: guiCode))")

        // === v2.1.7 专项回归：B1 / B2 / B3 / R1 / R2 / R5 / R7 / R8 ===
        // B1：实测新版 `usage --json` 与旧版 `--print /usage` 回退命令均真实收到 AGY_CLI_DISABLE_AUTO_UPDATE=true
        let b1EnvLog = b1Dir.appendingPathComponent("agy-env.log")
        let b1LegacyBin = b1Dir.appendingPathComponent("fake-legacy-agy.sh")
        try! """
        #!/bin/sh
        echo "$1|AUTO=$AGY_CLI_DISABLE_AUTO_UPDATE|NOUPD=$NO_UPDATE_NOTIFIER" >> "\(b1EnvLog.path)"
        if [ "$1" = "usage" ]; then
          echo "unknown command: usage" >&2
          exit 2
        fi
        echo '{"status":"SUCCESS","command":{"name":"usage","data":{"groups":[{"name":"Gemini Models","buckets":[{"window":"weekly","remaining_fraction":0.88,"reset_time":"2099-12-28T00:00:00Z"}]}]}}}'
        """.write(to: b1LegacyBin, atomically: true, encoding: .utf8)
        chmod(b1LegacyBin.path, 0o755)
        AgyQuotaSource.resetCacheForTesting()
        AgyQuotaSource.preflightProbe = { $0(true) }
        let b1EnvSem = DispatchSemaphore(value: 0)
        var b1EnvObj: Any?
        AgyQuotaSource.queryLive(binary: b1LegacyBin.path, timeout: 8) { obj, _, _ in
            b1EnvObj = obj
            b1EnvSem.signal()
        }
        precondition(b1EnvSem.wait(timeout: .now() + 6) == .success && b1EnvObj != nil)
        while AgyQuotaSource.isBusy { usleep(10_000) }
        AgyQuotaSource.preflightProbe = nil
        let b1EnvLines = ((try? String(contentsOf: b1EnvLog, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
        precondition(b1EnvLines.count == 2, "B1: expected modern + legacy fallback calls, got \(b1EnvLines)")
        precondition(b1EnvLines[0] == "usage|AUTO=true|NOUPD=1" && b1EnvLines[1] == "--print|AUTO=true|NOUPD=1",
                     "B1: both modern and legacy CLI paths MUST receive AGY_CLI_DISABLE_AUTO_UPDATE=true, got \(b1EnvLines)")

        // B2：新版 CLI `command.data.groups` 省略 remaining_fraction 表示「未知」，绝不可判为 0% 或误封顶 5h 窗口
        let v217B2Payload: [String: Any] = [
            "status": "SUCCESS",
            "command": ["name": "usage", "data": ["groups": [
                ["name": "Gemini Models", "buckets": [
                    ["window": "weekly"],
                    ["window": "5h", "remaining_fraction": 0.85, "reset_time": "2099-12-28T06:00:00Z"]
                ]]
            ]]]
        ]
        let v217B2Parsed = App.antigravityParse(v217B2Payload)
        precondition(v217B2Parsed != nil, "B2: payload with known 5h + unknown weekly must still parse")
        defaults.setVolatileDomain(["geminiQuota": true, "claudeQuota": false, "agyQuota": true, "gptQuota": false], forName: UserDefaults.argumentDomain)
        setenv("QUOTUM_POWERTOOLS_QUOTA_DIR", "", 1)
        let v217B2App = App()
        v217B2App.menuQuotaReadings[.geminiWeekly] = MenuQuotaReading(remaining: 0.72, resetsAt: now.addingTimeInterval(86400), sampledAt: now.addingTimeInterval(-60), stale: false)
        v217B2App.applyAntigravityQuota(v217B2Parsed, state: .ok, note: "", gen: v217B2App.agyRequestGen, cliStartedAt: now, now: now)
        precondition(MenuQuotaWindow.geminiFiveHour.percent(for: v217B2App.menuQuotaReadings[.geminiFiveHour], now: now) == 85,
                     "B2: 5h MUST remain 85%, NOT capped to 0% by unknown weekly!")
        precondition(v217B2App.menuQuotaReadings[.geminiFiveHour]?.blockedByWeeklyLimit == false)
        precondition(MenuQuotaWindow.geminiWeekly.percent(for: v217B2App.menuQuotaReadings[.geminiWeekly], now: now) == 72,
                     "B2: unknown weekly MUST retain previous 72% reading as stale instead of 0%!")
        precondition(v217B2App.menuQuotaReadings[.geminiWeekly]?.stale == true)
        precondition(!v217B2App.agyNotReportedWindows.contains(.geminiWeekly))

        // B3：Codex 请求途中换号（发起前为 A，回包时 auth.json 已切换为 B），必须丢弃 A 的回包且绝不以 B 身份持久化
        let midAuthFile = b1Dir.appendingPathComponent("midflight-codex-auth.json")
        func writeMidAuth(_ acct: String) {
            let d = try! JSONSerialization.data(withJSONObject: ["tokens": ["account_id": acct, "access_token": "tok"]])
            try! d.write(to: midAuthFile)
        }
        writeMidAuth("mid_acct_A")
        setenv("QUOTUM_CODEX_AUTH_FILE", midAuthFile.path, 1)
        defaults.setVolatileDomain(["agyQuota": false, "gptQuota": true], forName: UserDefaults.argumentDomain)
        let v217B3App = App()
        let startedDigestA = CodexQuotaSource.authFileDigest()
        precondition(startedDigestA != nil)
        // 发起请求时已记录 A；请求在途时外部切号到 B
        writeMidAuth("mid_acct_B")
        v217B3App.codexRequestGen = 77
        v217B3App.codexActiveInFlightGen = 77
        let midRateLimits: [String: Any] = [
            "primary": ["windowDurationMins": 300, "usedPercent": 15, "resetsAt": now.timeIntervalSince1970 + 3600],
            "secondary": ["windowDurationMins": 10080, "usedPercent": 20, "resetsAt": now.timeIntervalSince1970 + 500000]
        ]
        v217B3App.applyCodex(
            rateLimits: midRateLimits,
            accountId: nil,
            error: nil,
            ms: 20,
            gen: 77,
            checkMidFlightAuthSwitch: true,
            startedAuthDigest: startedDigestA,
            now: now
        )
        precondition(v217B3App.menuQuotaReadings[.codexWeekly] == nil && v217B3App.menuQuotaReadings[.codexFiveHour] == nil,
                     "B3: mid-flight auth switch A->B MUST discard Account A's response!")
        precondition(CodexQuotaSource.loadCachedState(now: now).windows.isEmpty,
                     "B3: Account A's quota MUST NOT be persisted under Account B's auth digest!")
        // R-13：显式排空补查（此时 QUOTUM_CODEX_BIN 保持指向隔离禁用路径，绝不触发宿主机真实 codex）
        let b3Wait = Date().addingTimeInterval(2)
        while v217B3App.codexInFlight && Date() < b3Wait {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.02))
        }
        unsetenv("QUOTUM_CODEX_AUTH_FILE")

        // R1：周额度从 0% 恢复到 80%，磁盘 5h 样本更旧被时间戳拒绝 -> 必须解除 5h 合成周封顶且 fullyCovered == false
        let r1Dir = b1Dir.appendingPathComponent("r1-recover", isDirectory: true)
        try! FileManager.default.createDirectory(at: r1Dir, withIntermediateDirectories: true)
        let r1NowMs = now.timeIntervalSince1970 * 1000.0
        try! JSONSerialization.data(withJSONObject: [["email": "r1@example.com", "sinceMs": 1_000_000]])
            .write(to: r1Dir.appendingPathComponent("account-timeline.json"))
        // 快照中 weekly 已在 now-5s 恢复到 80%，而 samples 中的 5h 样本停留在更早的 now-120s
        let r1Snap: [String: Any] = [
            "r1@example.com": [
                "email": "r1@example.com",
                "observedAt": r1NowMs - 5_000,
                "buckets": [
                    ["bucketId": "gemini-weekly", "window": "weekly", "remainingFraction": 0.80, "resetTimeMs": r1NowMs + 86_400_000]
                ]
            ]
        ]
        try! JSONSerialization.data(withJSONObject: r1Snap).write(to: r1Dir.appendingPathComponent("quota-snapshots.json"))
        let r1Old5hSamples: [[String: Any]] = [[
            "id": "r1@example.com::gemini-5h",
            "active": true,
            "resetTimeMs": r1NowMs + 7_200_000,
            "lastAt": r1NowMs - 120_000,
            "checkpoints": [["atMs": r1NowMs - 120_000, "fraction": 0.50]]
        ]]
        try! JSONSerialization.data(withJSONObject: r1Old5hSamples).write(to: r1Dir.appendingPathComponent("quota-samples.json"))
        setenv("QUOTUM_POWERTOOLS_QUOTA_DIR", r1Dir.path, 1)
        defaults.setVolatileDomain(["geminiQuota": true, "claudeQuota": false, "agyQuota": true, "gptQuota": false], forName: UserDefaults.argumentDomain)
        let r1App = App()
        r1App.agyVerifiedIdentity = .verified(email: "r1@example.com", sinceMs: 1_000_000)
        // 先放入 now-60s 的周归零合成封顶读数（比磁盘 5h 样本 now-120s 更新，导致旧 5h 样本被拒）
        r1App.menuQuotaReadings[.geminiWeekly] = MenuQuotaReading(remaining: 0.0, resetsAt: now.addingTimeInterval(86400), sampledAt: now.addingTimeInterval(-60), stale: false)
        r1App.menuQuotaReadings[.geminiFiveHour] = MenuQuotaReading(remaining: 0.0, resetsAt: now.addingTimeInterval(86400), sampledAt: now.addingTimeInterval(-60), stale: false, blockedByWeeklyLimit: true)
        let r1Covered = r1App.syncAntigravityFromPowertoolsCache(now: now)
        precondition(MenuQuotaWindow.geminiWeekly.percent(for: r1App.menuQuotaReadings[.geminiWeekly], now: now) == 80)
        precondition(r1App.menuQuotaReadings[.geminiFiveHour] == nil,
                     "R1: weekly recovery to 80% MUST clear stale synthetic blockedByWeeklyLimit 5h reading!")
        precondition(!r1Covered, "R1: fullyCovered MUST be false when rejected 5h sample leaves 5h unconfirmed!")
        unsetenv("QUOTUM_POWERTOOLS_QUOTA_DIR")

        // R2：含重置时间的读数超过 staleSampleRefreshAge (360s) 应进入恢复；弹窗顶栏取最旧采样时间而非最新
        let r2FreshApp = App()
        r2FreshApp.menuQuotaReadings[.geminiFiveHour] = MenuQuotaReading(remaining: 0.90, resetsAt: now.addingTimeInterval(3600), sampledAt: now.addingTimeInterval(-400), stale: false)
        r2FreshApp.menuQuotaReadings[.geminiWeekly] = MenuQuotaReading(remaining: 0.95, resetsAt: now.addingTimeInterval(86400), sampledAt: now.addingTimeInterval(-10), stale: false)
        precondition(r2FreshApp.antigravityNeedsRecovery(now: now), "R2: reading older than 360s MUST trigger background recovery")
        let r2Pop = QuotaPopoverView(onOpenGeminiCredits: {}, onOpenPreferences: {}, onQuit: {})
        r2Pop.update(
            windows: [.geminiFiveHour, .codexWeekly],
            readings: [
                .geminiFiveHour: MenuQuotaReading(remaining: 0.90, resetsAt: now.addingTimeInterval(3600), sampledAt: now.addingTimeInterval(-480), stale: false),
                .codexWeekly: MenuQuotaReading(remaining: 0.80, resetsAt: now.addingTimeInterval(86400), sampledAt: now.addingTimeInterval(-5), stale: false)
            ],
            agySyncState: .ok,
            gptSyncState: .ok,
            now: now
        )
        precondition(r2Pop.freshnessLabel.stringValue == "8 分钟前",
                     "R2: header freshness MUST reflect oldest enabled reading (8 分钟前), got '\(r2Pop.freshnessLabel.stringValue)'")

        // R7：PopoverLinkRow 在多次 update 刷新间保持同一实例（不破坏悬停与键盘焦点）+ readBoundedRegularFile 限制超大文件
        let linkBefore = r2Pop.geminiCreditsRow
        precondition(linkBefore != nil && linkBefore?.isHidden == false)
        r2Pop.update(
            windows: [.geminiFiveHour],
            readings: [.geminiFiveHour: MenuQuotaReading(remaining: 0.88, resetsAt: now.addingTimeInterval(3600), sampledAt: now, stale: false)],
            agySyncState: .ok,
            now: now
        )
        precondition(r2Pop.geminiCreditsRow === linkBefore, "R7: PopoverLinkRow instance MUST be reused across refreshes")
        r2Pop.update(windows: [.codexWeekly], readings: [:], agySyncState: .idle, gptSyncState: .ok, now: now)
        precondition(r2Pop.geminiCreditsRow?.isHidden == true, "R7: PopoverLinkRow must hide when Gemini disabled")
        let overFile = b1Dir.appendingPathComponent("oversized.json")
        try! Data(repeating: 0x20, count: 128).write(to: overFile)
        precondition(PowertoolsQuotaCache.readBoundedRegularFile(overFile, maxBytes: 64) == nil,
                     "R7: readBoundedRegularFile must reject files exceeding maxBytes")

        // R8：GPT 仅含「1 小时 + 本周」且本周归零 -> 不凭空合成假 5 小时窗口，封顶真实 1 小时窗口，并跨重启持久化 blockedByWeeklyLimit
        defaults.setVolatileDomain(["agyQuota": false, "gptQuota": true], forName: UserDefaults.argumentDomain)
        let r8App = App()
        r8App.applyCodex(
            rateLimits: [
                "primary": ["windowDurationMins": 60, "usedPercent": 20, "resetsAt": now.timeIntervalSince1970 + 1800],
                "secondary": ["windowDurationMins": 10080, "usedPercent": 100, "resetsAt": now.timeIntervalSince1970 + 86400]
            ],
            accountId: "r8-acct",
            error: nil,
            ms: 15,
            now: now
        )
        precondition(r8App.menuQuotaReadings[.codexFiveHour] == nil,
                     "R8: MUST NOT synthesize fake GPT 5h window for 1h+weekly plan!")
        precondition(r8App.codexExtraReadings.count == 1 && r8App.codexExtraReadings[0].durationMins == 60)
        precondition(r8App.codexExtraReadings[0].reading.remaining == 0.0 && r8App.codexExtraReadings[0].reading.blockedByWeeklyLimit == true,
                     "R8: real 1h extra window must be weekly-capped when weekly==0%")
        let r8Restored = CodexQuotaSource.loadCachedState(now: now)
        precondition(r8Restored.extras.count == 1 && r8Restored.extras[0].reading.blockedByWeeklyLimit == true,
                     "R8: blockedByWeeklyLimit MUST survive Codex cache serialization/restoration!")

        // === v2.1.8：ChatGPT Pro / Pro Lite 无 5 小时窗口自动识别：隐藏「GPT 5 小时」、不计入缺失同步、跨重启保留、切回 Plus 自动恢复 ===
        defaults.setVolatileDomain(["agyQuota": false, "gptQuota": true], forName: UserDefaults.argumentDomain)
        let proApp = App()
        let proRateLimits: [String: Any] = [
            "limitId": "codex",
            "planType": "prolite",
            "primary": ["windowDurationMins": 10080, "usedPercent": 0, "resetsAt": now.timeIntervalSince1970 + 600_000],
            "secondary": NSNull()
        ]
        proApp.applyCodex(rateLimits: proRateLimits, accountId: "pro-acct", error: nil, ms: 25, now: now)
        precondition(proApp.codexNotReportedWindows == [.codexFiveHour],
                     "Pro/Pro Lite weekly-only plan must mark codexFiveHour as notReported, got \(proApp.codexNotReportedWindows)")
        precondition(proApp.menuQuotaReadings[.codexFiveHour] == nil)
        precondition(MenuQuotaWindow.codexWeekly.percent(for: proApp.menuQuotaReadings[.codexWeekly], now: now) == 100)

        // 弹窗渲染：完全隐藏「GPT 5 小时」，顶栏亮绿点「刚刚更新」（即使同步中也不冒出假 5 小时行）
        let proPop = QuotaPopoverView(onOpenGeminiCredits: {}, onOpenPreferences: {}, onQuit: {})
        proPop.update(
            windows: [.geminiFiveHour, .geminiWeekly, .codexFiveHour, .codexWeekly],
            readings: [
                .geminiFiveHour: MenuQuotaReading(remaining: 1.0, resetsAt: nil, sampledAt: now, stale: false),
                .geminiWeekly: MenuQuotaReading(remaining: 0.88, resetsAt: now.addingTimeInterval(86400), sampledAt: now, stale: false),
                .codexWeekly: proApp.menuQuotaReadings[.codexWeekly]!
            ],
            agySyncState: .ok,
            gptSyncState: .ok,
            codexNotReported: proApp.codexNotReportedWindows,
            now: now
        )
        func collectProTexts(_ v: NSView) -> [String] {
            var out: [String] = []
            if let tf = v as? NSTextField, !tf.isHidden { out.append(tf.stringValue) }
            for sub in v.subviews where !sub.isHidden { out.append(contentsOf: collectProTexts(sub)) }
            return out
        }
        let proTextsOk = collectProTexts(proPop)
        precondition(!proTextsOk.contains("GPT 5 小时"), "Pro/Pro Lite MUST hide GPT 5 小时 row, got \(proTextsOk)")
        precondition(proTextsOk.contains("GPT 本周") && proPop.freshnessLabel.stringValue == "刚刚更新",
                     "Pro/Pro Lite must show GPT 本周 and green 刚刚更新, got freshness=\(proPop.freshnessLabel.stringValue)")

        // 后台刷新期间（gptSyncState == .syncing）仍隐藏 GPT 5 小时且不报「部分窗口同步中」
        proPop.update(
            windows: [.codexFiveHour, .codexWeekly],
            readings: [.codexWeekly: proApp.menuQuotaReadings[.codexWeekly]!],
            agySyncState: .idle,
            gptSyncState: .syncing,
            codexNotReported: proApp.codexNotReportedWindows,
            now: now
        )
        let proTextsSync = collectProTexts(proPop)
        precondition(!proTextsSync.contains("GPT 5 小时") && proPop.freshnessLabel.stringValue != "部分窗口同步中",
                     "Pro/Pro Lite must NOT show GPT 5 小时 or 部分窗口同步中 while refreshing, got \(proTextsSync)")

        // .menuOpen 在 15s 内不再因缺少 5h 误触发 10s 缺失补查
        proApp.codexLiveAt = now.addingTimeInterval(-15)
        proApp.refreshCodexQuota(.menuOpen, now: now)
        precondition(!proApp.codexInFlight,
                     "Pro/Pro Lite .menuOpen at 15s must NOT treat absent 5h as missingOrStale and trigger 10s sync!")

        // 跨重启恢复：冷启动立即恢复 codexNotReportedWindows == [.codexFiveHour]
        let proColdApp = App()
        proColdApp.restoreCachedGptQuota(now: now)
        precondition(proColdApp.codexNotReportedWindows == [.codexFiveHour],
                     "Cold start must restore codexNotReportedWindows for Pro/Pro Lite")

        // 切回 Plus（同时返回 5h + weekly）时自动清除隐藏标记并恢复展示 5 小时窗口
        let plusRateLimits: [String: Any] = [
            "limitId": "codex",
            "planType": "plus",
            "primary": ["windowDurationMins": 300, "usedPercent": 12, "resetsAt": now.timeIntervalSince1970 + 3600],
            "secondary": ["windowDurationMins": 10080, "usedPercent": 20, "resetsAt": now.timeIntervalSince1970 + 500_000]
        ]
        proApp.applyCodex(rateLimits: plusRateLimits, accountId: "plus-acct", error: nil, ms: 20, now: now)
        precondition(proApp.codexNotReportedWindows.isEmpty)
        precondition(MenuQuotaWindow.codexFiveHour.percent(for: proApp.menuQuotaReadings[.codexFiveHour], now: now) == 88)

        // =========================================================================
        // === v2.1.9 专项多步状态转换回归测试：B-01..B-03、R-01..R-10、R-13、S-02 ===
        // =========================================================================
        func drainCodex(_ app: App) {
            let dl = Date().addingTimeInterval(2)
            while app.codexInFlight && Date() < dl {
                RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.02))
            }
        }

        // B-01 路径 A：发起时身份未知(nil) -> 回包时 auth.json 已切为 B，即使旧回包带 A 的 RPC accountId 也必须丢弃，绝不绑到 B！
        let b01Auth = b1Dir.appendingPathComponent("v219-b01-auth.json")
        func writeV219Auth(_ acct: String) {
            let d = try! JSONSerialization.data(withJSONObject: ["tokens": ["account_id": acct, "access_token": "tok-\(acct)"]])
            try! d.write(to: b01Auth)
        }
        try? FileManager.default.removeItem(at: b01Auth)
        setenv("QUOTUM_CODEX_AUTH_FILE", b01Auth.path, 1)
        defaults.setVolatileDomain(["agyQuota": false, "gptQuota": true], forName: UserDefaults.argumentDomain)
        defaults.removeObject(forKey: CodexQuotaSource.cacheDefaultsKey)
        let b01PathAApp = App()
        precondition(CodexQuotaSource.authFileDigest() == nil)
        writeV219Auth("b01_acct_B")
        b01PathAApp.codexRequestGen = 101
        b01PathAApp.codexActiveInFlightGen = 101
        b01PathAApp.applyCodex(
            rateLimits: proRateLimits,
            accountId: "rpc-old-acct-A",
            error: nil,
            ms: 25,
            gen: 101,
            checkMidFlightAuthSwitch: true,
            startedAuthDigest: nil,
            now: now
        )
        precondition(b01PathAApp.menuQuotaReadings[.codexWeekly] == nil && b01PathAApp.codexNotReportedWindows.isEmpty,
                     "B-01 Path A: response with RPC accountId A after auth switched nil->B MUST be discarded!")
        precondition(CodexQuotaSource.loadCachedState(now: now).windows.isEmpty,
                     "B-01 Path A: Account A quota MUST NOT be persisted under Account B authDigest!")
        drainCodex(b01PathAApp)

        // B-01 路径 B：文件账号 A 切至无 RPC 身份钥匙串账号 B（auth.json 删除），B 的样本绝不继承 A 的 authDigest 落盘！
        writeV219Auth("b01_file_A")
        let digestFileA = CodexQuotaSource.authFileDigest()!
        let b01PathBApp = App()
        b01PathBApp.applyCodex(rateLimits: plusRateLimits, accountId: nil, error: nil, ms: 20, now: now)
        precondition(b01PathBApp.codexActiveAuthDigest == digestFileA)
        precondition(MenuQuotaWindow.codexFiveHour.percent(for: b01PathBApp.menuQuotaReadings[.codexFiveHour], now: now) == 88)
        // 删除 auth.json 模拟切至钥匙串账号 B（Pro 单周、无 RPC accountId）
        try! FileManager.default.removeItem(at: b01Auth)
        precondition(CodexQuotaSource.authFileDigest() == nil)
        b01PathBApp.applyCodex(rateLimits: proRateLimits, accountId: nil, error: nil, ms: 20, now: now.addingTimeInterval(5))
        precondition(b01PathBApp.codexActiveAuthDigest == nil,
                     "B-01 Path B: switching from file A to unidentified Keychain B MUST clear file A authDigest!")
        precondition(b01PathBApp.menuQuotaReadings[.codexFiveHour] == nil,
                     "B-01 Path B: file A's old 5h window MUST be cleared when Keychain B reports weekly-only!")
        // 检查持久化缓存中绝不能带 A 的 authDigest，且冷启动即使文件 A 重新出现也绝不把无身份钥匙串缓存强行绑定到 A
        let savedKeychainB = CodexQuotaSource.loadCachedState(now: now.addingTimeInterval(10))
        precondition(savedKeychainB.authDigest == nil && savedKeychainB.accountDigest == nil,
                     "B-01 Path B: Keychain B's quota MUST NOT inherit file A's authDigest in cache! got auth=\(String(describing: savedKeychainB.authDigest))")
        writeV219Auth("b01_file_A")
        let coldAfterB = App()
        coldAfterB.restoreCachedGptQuota(now: now.addingTimeInterval(10))
        precondition(coldAfterB.codexActiveAuthDigest == nil,
                     "B-01 Path B: restoring unidentified Keychain cache MUST NOT stamp file A's authDigest onto it!")

        // R-01 (a)：同账号 A 认证文件短暂不可读（startedAuthDigest==nil）后恢复，离线失败绝不误删同账号缓存！
        let r01App = App()
        r01App.applyCodex(rateLimits: plusRateLimits, accountId: nil, error: nil, ms: 20, now: now)
        precondition(MenuQuotaWindow.codexWeekly.percent(for: r01App.menuQuotaReadings[.codexWeekly], now: now) == 80)
        r01App.codexRequestGen = 201
        r01App.codexActiveInFlightGen = 201
        r01App.applyCodex(
            rateLimits: nil,
            accountId: nil,
            error: "network offline",
            errorCategory: .codexOffline,
            ms: 500,
            gen: 201,
            checkMidFlightAuthSwitch: true,
            startedAuthDigest: nil,
            now: now.addingTimeInterval(30)
        )
        precondition(MenuQuotaWindow.codexWeekly.percent(for: r01App.menuQuotaReadings[.codexWeekly], now: now.addingTimeInterval(30)) == 80,
                     "R-01: transient auth unreadable + offline failure for SAME account MUST preserve cache!")
        precondition(r01App.menuQuotaReadings[.codexWeekly]?.stale == true)
        drainCodex(r01App)

        // R-01 (b)：A->B 请求途中旧请求返回 401 退登错误，必须识别 A->B 换号并跳过 600s 退登退避！
        let startA = CodexQuotaSource.authFileDigest()!
        writeV219Auth("r01_switched_B")
        r01App.codexRequestGen = 202
        r01App.codexActiveInFlightGen = 202
        r01App.codexMidFlightRetryCount = 0
        r01App.applyCodex(
            rateLimits: nil,
            accountId: nil,
            error: "401 Unauthorized: login required",
            errorCategory: .codexAuthRequired,
            rpcAuthRequired: true,
            ms: 30,
            gen: 202,
            checkMidFlightAuthSwitch: true,
            startedAuthDigest: startA,
            now: now.addingTimeInterval(40)
        )
        precondition(r01App.codexNextRetryAt == .distantPast,
                     "R-01: A->B mid-flight 401 MUST detect account switch instead of 600s auth backoff!")
        precondition(r01App.menuQuotaReadings[.codexWeekly] == nil)
        drainCodex(r01App)

        // R-02：Plus 回包中 5h 字段损坏（usedPercent: null），周窗口正常 -> 保留旧 5h 标 stale，绝不隐藏或持久化 notReported！
        let r02App = App()
        r02App.applyCodex(rateLimits: plusRateLimits, accountId: "r02-plus", error: nil, ms: 20, now: now)
        precondition(MenuQuotaWindow.codexFiveHour.percent(for: r02App.menuQuotaReadings[.codexFiveHour], now: now) == 88)
        let malformedPlusRL: [String: Any] = [
            "primary": ["windowDurationMins": 300, "usedPercent": NSNull(), "resetsAt": now.timeIntervalSince1970 + 3600],
            "secondary": ["windowDurationMins": 10080, "usedPercent": 35, "resetsAt": now.timeIntervalSince1970 + 500_000]
        ]
        r02App.applyCodex(rateLimits: malformedPlusRL, accountId: "r02-plus", error: nil, ms: 20, now: now.addingTimeInterval(30))
        precondition(r02App.codexNotReportedWindows.isEmpty,
                     "R-02: malformed 5h window MUST NOT mark codexFiveHour as notReported!")
        precondition(MenuQuotaWindow.codexFiveHour.percent(for: r02App.menuQuotaReadings[.codexFiveHour], now: now.addingTimeInterval(30)) == 88
                     && r02App.menuQuotaReadings[.codexFiveHour]?.stale == true,
                     "R-02: malformed 5h window MUST preserve previous 5h reading as stale!")
        precondition(CodexQuotaSource.loadCachedState(now: now.addingTimeInterval(30)).notReported.isEmpty,
                     "R-02: malformed 5h MUST NOT persist notReported to cache!")

        // R-03：仅非常规周期（1h + 24h）缓存超过 7 天过期 -> 同步丢弃 notReported；且弹窗全隐藏无 extras 时保底显示 GPT 行且绝不亮绿点！
        let r03App = App()
        r03App.applyCodex(
            rateLimits: [
                "primary": ["windowDurationMins": 60, "usedPercent": 10, "resetsAt": now.timeIntervalSince1970 + 1800],
                "secondary": ["windowDurationMins": 1440, "usedPercent": 20, "resetsAt": now.timeIntervalSince1970 + 40_000]
            ],
            accountId: "r03-custom",
            error: nil,
            ms: 20,
            now: now
        )
        precondition(r03App.codexNotReportedWindows == [.codexFiveHour, .codexWeekly])
        let r03Expired = CodexQuotaSource.loadCachedState(now: now.addingTimeInterval(8 * 86_400))
        precondition(r03Expired.windows.isEmpty && r03Expired.extras.isEmpty && r03Expired.notReported.isEmpty,
                     "R-03: expired extra-only cache (>7d) MUST discard notReported too!")
        let r03Pop = QuotaPopoverView(onOpenGeminiCredits: {}, onOpenPreferences: {}, onQuit: {})
        r03Pop.update(
            windows: [.codexFiveHour, .codexWeekly],
            readings: [:],
            codexExtraReadings: [],
            agySyncState: .idle,
            gptSyncState: .idle,
            codexNotReported: [.codexFiveHour, .codexWeekly],
            now: now
        )
        let r03Texts = collectProTexts(r03Pop)
        precondition(r03Texts.contains("GPT 本周"), "R-03: popover MUST keep a fallback GPT row when all hidden and no extras, got \(r03Texts)")
        precondition(r03Pop.freshnessLabel.stringValue != "刚刚更新",
                     "R-03: empty freshReadings MUST NEVER show green '刚刚更新', got '\(r03Pop.freshnessLabel.stringValue)'")

        // R-04：旧版 v2 缓存（无 windowStructureVersion: 3）中周归零合成的假 5h 0%（与周同重置且无 blockedByWeeklyLimit）必须被清洗丢弃
        let legacyReset = now.addingTimeInterval(86_400).timeIntervalSince1970
        let legacyV2Payload: [String: Any] = [
            "version": 2,
            "savedAt": now.timeIntervalSince1970,
            "authDigest": CodexQuotaSource.authFileDigest() ?? "",
            "windows": [
                "fiveHour": ["remaining": 0.0, "sampledAt": now.timeIntervalSince1970, "resetsAt": legacyReset, "windowDurationMins": 300],
                "weekly": ["remaining": 0.0, "sampledAt": now.timeIntervalSince1970, "resetsAt": legacyReset, "windowDurationMins": 10080]
            ]
        ]
        defaults.set(try! JSONSerialization.data(withJSONObject: legacyV2Payload), forKey: CodexQuotaSource.cacheDefaultsKey)
        let r04Loaded = CodexQuotaSource.loadCachedState(now: now.addingTimeInterval(10))
        precondition(r04Loaded.windows[.codexWeekly] != nil && r04Loaded.windows[.codexFiveHour] == nil,
                     "R-04: legacy v2 unverified synthetic 5h sharing weekly reset MUST be dropped during migration!")

        // R-05：混合周期（1h + 周）中 1h 已过重置时刻，15s 时打开弹窗必须命中 10s 缺失/过期补查节流！
        let r05App = App()
        r05App.applyCodex(
            rateLimits: [
                "primary": ["windowDurationMins": 60, "usedPercent": 40, "resetsAt": now.timeIntervalSince1970 + 10],
                "secondary": ["windowDurationMins": 10080, "usedPercent": 15, "resetsAt": now.timeIntervalSince1970 + 500_000]
            ],
            accountId: "r05-hybrid",
            error: nil,
            ms: 20,
            now: now
        )
        r05App.codexLiveAt = now
        let r05GenBefore = r05App.codexRequestGen
        r05App.refreshCodexQuota(.menuOpen, now: now.addingTimeInterval(15))
        precondition(r05App.codexRequestGen == r05GenBefore + 1,
                     "R-05: rolled-over 1h extra window MUST trigger 10s menuOpen throttle at 15s!")
        drainCodex(r05App)

        // R-06：Pro 刚同步 15s 后外部切号至 Plus -> 打开弹窗立即检测 authFileDigest 变化、清空 Pro 状态并绕过 25s 节流！
        writeV219Auth("r06_pro_acct")
        let r06App = App()
        r06App.applyCodex(rateLimits: proRateLimits, accountId: nil, error: nil, ms: 20, now: now)
        precondition(r06App.codexNotReportedWindows == [.codexFiveHour])
        r06App.codexLiveAt = now
        writeV219Auth("r06_plus_acct")
        let r06GenBefore = r06App.codexRequestGen
        r06App.refreshCodexQuota(.menuOpen, now: now.addingTimeInterval(15))
        precondition(r06App.menuQuotaReadings[.codexWeekly] == nil && r06App.codexNotReportedWindows.isEmpty,
                     "R-06: menuOpen auth switch MUST immediately clear old Pro account readings & notReported!")
        precondition(r06App.codexRequestGen == r06GenBefore + 1,
                     "R-06: menuOpen auth switch MUST bypass 25s throttle and launch immediately!")
        drainCodex(r06App)
        unsetenv("QUOTUM_CODEX_AUTH_FILE")

        // R-09：Codex 唤醒合并静默窗（2s 内拦截 .tick/.menuOpen，且先发起的 .now 自动取消未执行的唤醒回调）
        let r09App = App()
        r09App.scheduleCodexPostWakeRefresh(delay: 2.0, now: now)
        let r09Gen0 = r09App.codexRequestGen
        r09App.refreshCodexQuota(.tick, now: now.addingTimeInterval(0.5))
        r09App.refreshCodexQuota(.menuOpen, now: now.addingTimeInterval(1.0))
        precondition(r09App.codexRequestGen == r09Gen0, "R-09: Codex wake quiet window MUST block .tick and .menuOpen!")
        precondition(r09App.codexWakeWorkItem != nil)
        r09App.refreshCodexQuota(.now, now: now.addingTimeInterval(1.1))
        precondition(r09App.codexWakeWorkItem == nil, "R-09: launching .now query MUST cancel pending wake work item!")
        drainCodex(r09App)

        // B-02（全部 3 个反例 + 冷启动延续）& R-07：
        defaults.setVolatileDomain(["geminiQuota": true, "claudeQuota": false, "agyQuota": true, "gptQuota": false], forName: UserDefaults.argumentDomain)
        setenv("QUOTUM_POWERTOOLS_QUOTA_DIR", "", 1)

        // B-02 反例一：周归零 0% 封顶 5h -> CLI 恢复周额度 80% 但 5h 为 unknown -> 必须解除 5h 合成封顶！
        let b02Ex1App = App()
        b02Ex1App.menuQuotaReadings[.geminiWeekly] = MenuQuotaReading(remaining: 0.0, resetsAt: now.addingTimeInterval(86_400), sampledAt: now.addingTimeInterval(-60), stale: false)
        b02Ex1App.menuQuotaReadings[.geminiFiveHour] = MenuQuotaReading(remaining: 0.0, resetsAt: now.addingTimeInterval(86_400), sampledAt: now.addingTimeInterval(-60), stale: false, blockedByWeeklyLimit: true)
        let b02Ex1Payload = App.antigravityParse([
            "status": "SUCCESS",
            "command": ["name": "usage", "data": ["groups": [
                ["name": "Gemini Models", "buckets": [
                    ["window": "weekly", "remaining_fraction": 0.80, "reset_time": "2099-12-28T00:00:00Z"],
                    ["window": "5h"]
                ]]
            ]]]
        ])!
        b02Ex1App.applyAntigravityQuota(b02Ex1Payload, state: .ok, note: "", gen: b02Ex1App.agyRequestGen, cliStartedAt: now, now: now)
        precondition(MenuQuotaWindow.geminiWeekly.percent(for: b02Ex1App.menuQuotaReadings[.geminiWeekly], now: now) == 80)
        precondition(b02Ex1App.menuQuotaReadings[.geminiFiveHour] == nil,
                     "B-02 Ex1: weekly recovery with unknown 5h MUST clear stale blockedByWeeklyLimit 5h reading!")

        // B-02 反例二：内存周额度 80%（5s 前）无 5h + 磁盘快照周 0%（60s 前）生成合成封顶 5h -> 拒绝合成 5h 且 fullyCovered == false！
        let b02Ex2App = App()
        let b02Ex2Id = PowertoolsQuotaCache.AccountIdentity.verified(email: "b02ex2@example.com", sinceMs: 2_000_000)
        b02Ex2App.agyVerifiedIdentity = b02Ex2Id
        b02Ex2App.menuQuotaReadings[.geminiWeekly] = MenuQuotaReading(remaining: 0.80, resetsAt: now.addingTimeInterval(86_400), sampledAt: now.addingTimeInterval(-5), stale: false)
        let oldBlockedSnap = PowertoolsQuotaCache.Snapshot(
            identity: b02Ex2Id,
            scope: "b02ex2@example.com",
            readings: [
                .geminiWeekly: MenuQuotaReading(remaining: 0.0, resetsAt: now.addingTimeInterval(86_400), sampledAt: now.addingTimeInterval(-60), stale: false),
                .geminiFiveHour: MenuQuotaReading(remaining: 0.0, resetsAt: now.addingTimeInterval(86_400), sampledAt: now.addingTimeInterval(-60), stale: false, blockedByWeeklyLimit: true)
            ],
            disabledWindows: [:],
            summary: [:]
        )
        let b02Ex2Covered = b02Ex2App.applyPowertoolsCacheSnapshot(oldBlockedSnap, fingerprint: nil, onlyIfFileChanged: false, reconciled: (b02Ex2Id, false), readSeq: 1, now: now)
        precondition(b02Ex2App.menuQuotaReadings[.geminiFiveHour] == nil && !b02Ex2Covered,
                     "B-02 Ex2: older disk synthetic blocked 5h MUST NOT enter when memory weekly is 80%!")

        // B-02 反例三（多步闭环）：周 0% -> 首次同步周恢复 80% 删封顶 5h -> 第二次同步同旧磁盘快照 -> CLI 失败 -> 冷启动重启 -> 120s 旧 5h 均不得复活！
        setenv("QUOTUM_POWERTOOLS_QUOTA_DIR", r1Dir.path, 1)
        let b02Ex3App = App()
        b02Ex3App.agyVerifiedIdentity = .verified(email: "r1@example.com", sinceMs: 1_000_000)
        b02Ex3App.menuQuotaReadings[.geminiWeekly] = MenuQuotaReading(remaining: 0.0, resetsAt: now.addingTimeInterval(86_400), sampledAt: now.addingTimeInterval(-60), stale: false)
        b02Ex3App.menuQuotaReadings[.geminiFiveHour] = MenuQuotaReading(remaining: 0.0, resetsAt: now.addingTimeInterval(86_400), sampledAt: now.addingTimeInterval(-60), stale: false, blockedByWeeklyLimit: true)
        let b02Step1 = b02Ex3App.syncAntigravityFromPowertoolsCache(now: now)
        precondition(!b02Step1 && b02Ex3App.menuQuotaReadings[.geminiFiveHour] == nil)
        // 第二次同步同一份旧磁盘快照（含 120s 前 50% 5h）
        let b02Step2 = b02Ex3App.syncAntigravityFromPowertoolsCache(now: now.addingTimeInterval(1))
        precondition(!b02Step2 && b02Ex3App.menuQuotaReadings[.geminiFiveHour] == nil,
                     "B-02 Ex3: second sync of same stale snapshot MUST NOT resurrect 120s-old 5h sample!")
        // 第三步：CLI 失败回退读本地磁盘快照，旧 5h 依然不得复活！
        b02Ex3App.applyAntigravityQuota(nil, state: .failed("timeout"), note: "timeout", gen: b02Ex3App.agyRequestGen, cliStartedAt: now.addingTimeInterval(2), now: now.addingTimeInterval(2))
        precondition(b02Ex3App.menuQuotaReadings[.geminiFiveHour] == nil,
                     "B-02 Ex3: CLI failure fallback MUST NOT resurrect 120s-old 5h sample!")
        // 第四步：冷启动新实例恢复持久化 minSampledAt 下限后同步同旧快照，旧 5h 仍不得复活！
        let b02ColdApp = App()
        let b02ColdStep = b02ColdApp.syncAntigravityFromPowertoolsCache(now: now.addingTimeInterval(3))
        precondition(!b02ColdStep && b02ColdApp.menuQuotaReadings[.geminiFiveHour] == nil,
                     "B-02 Ex3: cold start MUST enforce persisted agyWindowMinSampledAt and keep stale 5h rejected!")
        unsetenv("QUOTUM_POWERTOOLS_QUOTA_DIR")

        // R-07：陈旧无重置时间的历史周 0% 不得覆盖新返回的真实正数 5h 读数 (85%)
        setenv("QUOTUM_POWERTOOLS_QUOTA_DIR", "", 1)
        let r07App = App()
        r07App.menuQuotaReadings[.geminiWeekly] = MenuQuotaReading(remaining: 0.0, resetsAt: nil, sampledAt: now.addingTimeInterval(-1000), stale: true)
        let r07Payload = App.antigravityParse([
            "status": "SUCCESS",
            "command": ["name": "usage", "data": ["groups": [
                ["name": "Gemini Models", "buckets": [
                    ["window": "weekly"],
                    ["window": "5h", "remaining_fraction": 0.85, "reset_time": "2099-12-28T06:00:00Z"]
                ]]
            ]]]
        ])!
        r07App.applyAntigravityQuota(r07Payload, state: .ok, note: "", gen: r07App.agyRequestGen, cliStartedAt: now, now: now)
        precondition(MenuQuotaWindow.geminiFiveHour.percent(for: r07App.menuQuotaReadings[.geminiFiveHour], now: now) == 85
                     && r07App.menuQuotaReadings[.geminiFiveHour]?.blockedByWeeklyLimit == false,
                     "R-07: stale no-reset historical weekly 0% MUST NOT overwrite fresh positive 5h (85%)!")

        // B-03 & R-10：缺时间线模式(.missing)乱序异步快照 readSeq=2(B) 先提交、readSeq=1(A) 后到达 -> 必须丢弃 A 不得回退！
        let b03App = App()
        let snapB = PowertoolsQuotaCache.Snapshot(
            identity: .missing,
            scope: "acctB@example.com",
            readings: [.geminiWeekly: MenuQuotaReading(remaining: 0.91, resetsAt: now.addingTimeInterval(86_400), sampledAt: now, stale: false)],
            disabledWindows: [:],
            summary: [:]
        )
        let snapA = PowertoolsQuotaCache.Snapshot(
            identity: .missing,
            scope: "acctA@example.com",
            readings: [.geminiWeekly: MenuQuotaReading(remaining: 0.12, resetsAt: now.addingTimeInterval(86_400), sampledAt: now.addingTimeInterval(-5), stale: false)],
            disabledWindows: [:],
            summary: [:]
        )
        _ = b03App.applyPowertoolsCacheSnapshot(snapB, fingerprint: nil, onlyIfFileChanged: false, preloadedIdentity: .missing, readSeq: 2, now: now)
        precondition(b03App.powertoolsLastScope == "acctB@example.com")
        precondition(MenuQuotaWindow.geminiWeekly.percent(for: b03App.menuQuotaReadings[.geminiWeekly], now: now) == 91)
        precondition(b03App.agyLastPolledIdentity == .missing, "R-10: .missing timeline MUST record agyLastPolledIdentity == .missing")
        let staleApplied = b03App.applyPowertoolsCacheSnapshot(snapA, fingerprint: nil, onlyIfFileChanged: false, preloadedIdentity: .missing, readSeq: 1, now: now.addingTimeInterval(1))
        precondition(!staleApplied && b03App.powertoolsLastScope == "acctB@example.com"
                     && MenuQuotaWindow.geminiWeekly.percent(for: b03App.menuQuotaReadings[.geminiWeekly], now: now.addingTimeInterval(1)) == 91,
                     "B-03: out-of-order readSeq=1 (A) arriving after readSeq=2 (B) MUST be discarded!")

        // S-02：菜单栏 Tooltip/VoiceOver 摘要区分推算满额（待确认）与陈旧缓存（上次 xx%）
        let s02Readings: [MenuQuotaWindow: MenuQuotaReading] = [
            .geminiWeekly: MenuQuotaReading(remaining: 0.80, resetsAt: now.addingTimeInterval(86_400), sampledAt: now, stale: false),
            .claudeWeekly: MenuQuotaReading(remaining: 0.43, resetsAt: now.addingTimeInterval(86_400), sampledAt: now.addingTimeInterval(-300), stale: true),
            .codexWeekly: MenuQuotaReading(remaining: 0.20, resetsAt: now.addingTimeInterval(-10), sampledAt: now.addingTimeInterval(-600), stale: false)
        ]
        let s02A11y = MenuQuotaWindow.statusBarAccessibilitySummary(
            readings: s02Readings,
            enabled: [.geminiWeekly, .claudeWeekly, .codexWeekly],
            now: now
        )
        precondition(s02A11y == "Gemini 80%  Claude 上次 43%  GPT 100%（待确认）",
                     "S-02: accessibility summary mismatch, got '\(s02A11y)'")
        unsetenv("QUOTUM_POWERTOOLS_QUOTA_DIR")
    }
}

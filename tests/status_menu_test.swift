import Cocoa
import Darwin

@main
struct StatusMenuTest {
    @MainActor
    static func main() {
        _ = NSApplication.shared
        // 隔离单元测试日志，避免污染宿主机真实的 ~/Library/Logs/CrossPet.log
        let testLogFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("crosspet-test-\(UUID().uuidString).log")
        setenv("CROSSPET_LOG_FILE", testLogFile.path, 1)
        defer { try? FileManager.default.removeItem(at: testLogFile) }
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
        precondition(initial.prefix(7) == [
            "剩余额度",
            "Gemini 5 小时　待同步",
            "Gemini 本周　待同步",
            "Claude 5 小时　待同步",
            "Claude 本周　待同步",
            "GPT 5 小时　待同步",
            "GPT 本周　待同步"
        ])
        precondition(initial.contains("显示桌宠") && !initial.contains("隐藏桌宠"))
        precondition(!initial.contains("读取 Gemini 额度"))
        precondition(titles(full: true).contains("退出 CrossPet"))

        app.updateMenuQuota(.geminiWeekly, remaining: 0)
        app.updateMenuQuota(.geminiFiveHour, remaining: 1)
        app.updateMenuQuota(.claudeWeekly, remaining: 1)
        app.updateMenuQuota(.claudeFiveHour, remaining: 1)
        app.updateMenuQuota(.codexFiveHour, remaining: 0.25)
        app.updateMenuQuota(.codexWeekly, remaining: 0.43)
        app.updateMenuQuota(.codexWeekly, remaining: nil, stale: true)
        let sampled = titles()
        precondition(sampled.contains("Gemini 本周　0%"))
        precondition(sampled.contains("Gemini 5 小时　100%"))
        precondition(sampled.contains("Claude 本周　100%"))
        precondition(sampled.contains("GPT 5 小时　25%"))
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
        precondition(titles().contains("GPT 本周　上次 100%"))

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
            precondition(window.title(for: retained, now: reset) == "\(window.rawValue)　上次 100%")
            let expiredBar = MenuQuotaWindow.statusBarSummary(readings: [window: retained!], enabled: [window], now: reset)
            if window == .geminiFiveHour {
                precondition(expiredBar.isEmpty)
            } else {
                let expectedBrand = window == .codexWeekly ? "GPT 100%" : "Gemini 100%"
                precondition(expiredBar == expectedBrand)
            }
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
        checkPersistenceRetryIdentityAndLockScenarios()
        checkAgyPreflightWakeQuietAndCooldown()
        checkPidFileHealingAndReopenGuard()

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
        // 弹层不可再亮绿点「刚刚更新」：5 小时已过重置时刻，按满额待确认显示 -> 「部分沿用上次」
        view.update(windows: [.geminiFiveHour, .geminiWeekly],
                    readings: partialReadings,
                    petHidden: true,
                    agySyncState: .ok,
                    now: afterFiveExpired)
        precondition(view.freshnessLabel.stringValue == "部分沿用上次")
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
        // 过了重置时刻的 5 小时窗口回满为 100%（待确认），周额度与 Argon 池保持
        let rolledFive = app.menuQuotaReadings[.geminiFiveHour]
        precondition(rolledFive?.remaining == 1.0 && rolledFive?.stale == true && rolledFive?.resetsAt == nil)
        precondition(app.menuQuotaReadings[.geminiWeekly]?.remaining == 0.20)
        let sent = app.quotaCode["gemini|setQuota"]?.code ?? ""
        precondition(sent.contains("Gemini 本周") && sent.contains("Argon 本周") && sent.contains("Gemini 5小时"))

        // 全部 Gemini 窗口都过了重置时刻：两者都按满额显示，Argon 池保留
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
        precondition(sentArgonOnly.contains("Argon 本周") && sentArgonOnly.contains("Gemini 本周"))
        precondition(app.menuQuotaReadings[.geminiWeekly]?.remaining == 1.0)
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
            .appendingPathComponent("crosspet-recovery-\(UUID().uuidString)", isDirectory: true)
        try! FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        setenv("CROSSPET_POWERTOOLS_QUOTA_DIR", tmp.path, 1)
        defer { unsetenv("CROSSPET_POWERTOOLS_QUOTA_DIR") }

        let fakeBin = tmp.appendingPathComponent("fake-agy.sh")
        let fakeCount = tmp.appendingPathComponent("fake-agy.count")
        let script = """
        #!/bin/sh
        echo hit >> "\(fakeCount.path)"
        echo '{"status":"SUCCESS","command":{"name":"usage","data":{"groups":[{"name":"Gemini Models","buckets":[{"window":"5h","remaining_fraction":0.9,"reset_time":"2099-12-08T06:00:21Z"},{"window":"weekly","remaining_fraction":0.94,"reset_time":"2099-12-08T06:00:21Z"}]},{"name":"Claude and GPT models","buckets":[{"window":"5h","remaining_fraction":1,"reset_time":"1970-01-01T00:00:00Z"},{"window":"weekly","remaining_fraction":1,"reset_time":"1970-01-01T00:00:00Z"}]}]}}}'
        """
        try! script.write(to: fakeBin, atomically: true, encoding: .utf8)
        try! FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeBin.path)
        setenv("CROSSPET_AGY_BIN", fakeBin.path, 1)
        defer { unsetenv("CROSSPET_AGY_BIN") }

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

        // GPT stale 与 Gemini fresh 同时存在但 Claude 缺数 -> 顶栏状态绝不能被「部分沿用上次」掩盖
        let popView = QuotaPopoverView(onTogglePet: {}, onOpenSettings: {})
        popView.update(
            windows: [.geminiFiveHour, .geminiWeekly, .claudeFiveHour, .claudeWeekly, .codexWeekly],
            readings: [
                .geminiFiveHour: MenuQuotaReading(remaining: 0.89, resetsAt: now.addingTimeInterval(7200), sampledAt: now, stale: false),
                .geminiWeekly: MenuQuotaReading(remaining: 0.94, resetsAt: now.addingTimeInterval(172800), sampledAt: now, stale: false),
                .codexWeekly: MenuQuotaReading(remaining: 1.0, resetsAt: now.addingTimeInterval(172800), sampledAt: now.addingTimeInterval(-300), stale: true)
            ],
            petHidden: true,
            agySyncState: .failed("同步超时"),
            now: now
        )
        precondition(popView.freshnessLabel.stringValue == "部分同步超时，稍后重试")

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
        // 先撤除高优先级 argumentDomain 中的 agyQuota 覆盖，再读取并保存持久域原值，避免清理时污染宿主机真实偏好
        defaults.setVolatileDomain(["gptQuota": true, "userHidden": true], forName: UserDefaults.argumentDomain)
        let savedAgyPref = defaults.object(forKey: "agyQuota")
        defaults.set(true, forKey: "agyQuota")
        defer {
            if let savedAgyPref { defaults.set(savedAgyPref, forKey: "agyQuota") }
            else { defaults.removeObject(forKey: "agyQuota") }
        }
        try? FileManager.default.removeItem(at: fakeCount)
        let toggleApp = App()
        let oldGen = toggleApp.agyRequestGen
        toggleApp.toggleAntigravityQuota() // OFF
        precondition(!defaults.bool(forKey: "agyQuota"), "first toggle must actually turn agyQuota OFF")
        precondition(!toggleApp.agyInFlight)
        toggleApp.toggleAntigravityQuota() // ON（gen 推进 + 实际拉起 1 次 CLI）
        precondition(defaults.bool(forKey: "agyQuota"), "second toggle must actually turn agyQuota ON")
        precondition(toggleApp.agyRequestGen >= oldGen + 2)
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
            .appendingPathComponent("crosspet-preflight-\(UUID().uuidString)", isDirectory: true)
        try! FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer {
            AgyQuotaSource.resetCacheForTesting()
            try? FileManager.default.removeItem(at: tmp)
        }

        // 1. shouldRunPreflight 规则校验
        precondition(AgyQuotaSource.shouldRunPreflight(for: "/Applications/Gemini.app/Contents/Helpers/agy", env: [:]))
        precondition(!AgyQuotaSource.shouldRunPreflight(for: "/tmp/fake-agy.sh", env: [:]))
        precondition(!AgyQuotaSource.shouldRunPreflight(for: "/Applications/Gemini.app/Contents/Helpers/agy", env: ["CROSSPET_AGY_BIN": "/tmp/fake-agy.sh"]))
        precondition(!AgyQuotaSource.shouldRunPreflight(for: "/Applications/Gemini.app/Contents/Helpers/agy", env: ["CROSSPET_AGY_SKIP_PREFLIGHT": "1"]))
        precondition(AgyQuotaSource.shouldRunPreflight(for: "/tmp/fake-agy.sh", env: ["CROSSPET_AGY_FORCE_PREFLIGHT": "1"]))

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
        var offObj: Any?
        var offErr: String?
        var offIdleCalled = false
        AgyQuotaSource.queryLive(binary: scriptPath.path, timeout: 5, onIdle: { offIdleCalled = true }) { obj, err, _ in
            offObj = obj; offErr = err; semOff.signal()
        }
        precondition(semOff.wait(timeout: .now() + 3) == .success)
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
        setenv("CROSSPET_POWERTOOLS_QUOTA_DIR", "", 1)
        setenv("CROSSPET_AGY_BIN", scriptPath.path, 1)
        defer {
            unsetenv("CROSSPET_POWERTOOLS_QUOTA_DIR")
            unsetenv("CROSSPET_AGY_BIN")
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

    /// 回归测试：防止 /tmp/crosspet/pet.pid 被系统清理后，AI 钩子反复执行 open -g 触发额度浮窗自动弹出
    @MainActor
    static func checkPidFileHealingAndReopenGuard() {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("crosspet-pidheal-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let pidURL = tmp.appendingPathComponent("nested/pet.pid")
        let pid: Int32 = 42424
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)

        // 1. 首次写入创建缺失目录与 pet.pid
        precondition(App.ensurePidFile(at: pidURL, pid: pid, lastTouchedAt: .distantPast, force: true, now: t0))
        precondition((try? String(contentsOf: pidURL, encoding: .utf8)) == "\(pid)")

        // 2. 6 小时内且内容一致时跳过冗余写盘
        precondition(!App.ensurePidFile(at: pidURL, pid: pid, lastTouchedAt: t0, now: t0.addingTimeInterval(600)))

        // 3. 模拟 macOS /tmp 定期清理删掉 pet.pid：下次校验立即自愈重建
        try! FileManager.default.removeItem(at: pidURL)
        precondition(App.ensurePidFile(at: pidURL, pid: pid, lastTouchedAt: t0, now: t0.addingTimeInterval(630)))
        precondition((try? String(contentsOf: pidURL, encoding: .utf8)) == "\(pid)")

        // 4. 内容被写成旧 PID 时立即纠正
        try! "99999".write(to: pidURL, atomically: true, encoding: .utf8)
        precondition(App.ensurePidFile(at: pidURL, pid: pid, lastTouchedAt: t0, now: t0.addingTimeInterval(660)))
        precondition((try? String(contentsOf: pidURL, encoding: .utf8)) == "\(pid)")

        // 5. 超过 6 小时定期重写刷新 mtime，防止 /tmp 清理器选中它
        precondition(App.ensurePidFile(at: pidURL, pid: pid, lastTouchedAt: t0, now: t0.addingTimeInterval(App.pidRefreshInterval + 1)))

        // 6. reopen 过滤：后台静默拉起（open -g，isActive=false）绝不弹额度面板；前台双击（isActive=true）允许弹出
        precondition(!App.shouldShowPopoverOnReopen(isActive: false))
        precondition(App.shouldShowPopoverOnReopen(isActive: true))
    }
}

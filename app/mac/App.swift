import Carbon
import Cocoa
import ServiceManagement
import WebKit

final class App: NSObject, NSApplicationDelegate, WKNavigationDelegate {
    var panel: NSPanel?
    var web: WKWebView?
    var timer: Timer?
    var clickThroughTimer: Timer?
    var runningTimer: Timer?
    var quotaTimer: Timer?
    var occlusionObserver: NSObjectProtocol?
    var launched = false
    var petWindowGeneration: UInt64 = 0
    var followEventGeneration: UInt64 = 0
    var ready = false {
        didSet { if ready != oldValue { followEventGeneration &+= 1 } }
    }
    var currentId: String? {
        didSet { followEventGeneration &+= 1 }   // 同 id 的手动选择也要让旧事件答复失效。
    }

    let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("CrossPet", isDirectory: true)
    var charactersDir: URL { root.appendingPathComponent("characters") }

    var characterIds: [String] = []           // 可切换的角色（不含彩蛋）
    var skinChoices: [String: [(id: String, name: String)]] = [:]   // 角色 → 可换的衣服（皮肤）
    var baseOutfit: [String: String] = [:]   // 原版衣服叫什么（character.json 的 outfit，比如「女仆装」）
    var displayNames: [String: String] = [:]  // id → 显示名（含用户改的名）
    var appToCharacter: [String: String] = [:]
    var stamps: [String: Date] = [:]
    var pendingSwitch: DispatchWorkItem?
    var latestRelease: (tag: String, url: URL)?
    var manifestJSON = "{}"                    // 最近一次发给桌宠的角色清单，开发者控制台也要用
    var devWindow: NSWindow?
    var devWeb: WKWebView?
    var settingsWindow: NSWindow?
    var settingsWeb: WKWebView?
    var charactersWindow: NSWindow?   // 换角色窗口：和设置页同一套状态（pushSettings 两个都推）
    var charactersWeb: WKWebView?
    var pendingSettingsTab: String?   // 设置窗口加载完后切到哪个标签页（从「新功能」卡片打开时是 news）
    var feedbackWindow: NSWindow?
    var feedbackWeb: WKWebView?
    var defaultNames: [String: String] = [:]   // id → character.json 里的原名（设置页显示占位用）
    var accents: [String: String] = [:]   // id → character.json 的 accent（设置页角色卡底色）
    var pauseRealEvents = false {              // 控制台里测试时，先不让真实 AI 的状态打扰桌宠
        didSet { if pauseRealEvents != oldValue { followEventGeneration &+= 1 } }
    }


    // 更新 用的
    let repoSlug = "lokicorvus/crosspet"
    var lastUpdateCheck = "还没查过"
    var updating = false

    // GPT 额度 用的
    var codexLiveAt = Date.distantPast       // 上次问服务的时间（不管成没成）
    var codexBusyAt: Date?   // Codex 最近一次干活的事件（不是 Stop）；Stop 后清掉。干活时额度查得勤一点
    var codexInFlight = false
    var codexPendingFollowUp = false
    var codexRequestGen: UInt64 = 0
    var sub2Pending: [String: Sub2WeeklyQuota] = [:]
    var sub2PendingFiveHour: [String: Sub2WeeklyQuota] = [:]
    var codexLast: (rateLimits: [String: Any], at: Date)?   // 最后一次问到的额度：问不到时接着显示它，并标上时间
    var codexNote = ""                       // 从没问到过时的原因，设置里那个开关下面显示
    var lastGptQuota = "还没读过"
    var lastAgyNote = "还没查过"   // 最近一次查询 Antigravity 额度的结果（反馈「额度不对」用）
    var menuQuotaReadings: [MenuQuotaWindow: MenuQuotaReading] = [:]

    // Gemini / Antigravity 额度
    enum AgySyncState: Equatable {
        case idle, syncing, ok, binaryMissing, accountUnknown, failed(String)
    }
    var agyLiveAt = Date.distantPast               // 最近一次发起 CLI 尝试的时刻（用于正常健康节流）
    var agyLastSuccessAt = Date.distantPast        // 最近一次 CLI 成功返回的时刻
    var agyNextRetryAt = Date.distantPast          // 超时/失败/缺桶后的有界重试时间门槛
    static let agyWakeQuietInterval: TimeInterval = 20
    var agyWakeQuietUntil = Date.distantPast       // 唤醒后的网络稳定静默期：期间不触发后台 agy 冷启动，防断网刷令牌拉起浏览器
    var agyWakeWorkItem: DispatchWorkItem?         // 唤醒后延迟补刷任务（再次休眠或重复唤醒时取消重建）
    var agyConsecutiveFailures = 0                 // 连续失败次数（成功后归零）
    var agyRequestGen: UInt64 = 0                  // 开关切换/账号切换代次（丢弃旧代次在途回调）
    var agyBusyAt: Date?
    var agyInFlight = false
    var agyPendingFollowUpWhy: AgyWhy?
    var agyPendingFollowUp: Bool { agyPendingFollowUpWhy != nil }
    var agySyncState: AgySyncState = .idle
    var agyLastResult = ""
    var lastAgyRawQuota: [String: Any]?
    var agyNotReportedWindows: Set<MenuQuotaWindow> = []
    var powertoolsQuotaFingerprint: PowertoolsQuotaCache.FileFingerprint?
    var agyVerifiedIdentity: PowertoolsQuotaCache.AccountIdentity?
    static let reopenNotification = Notification.Name("io.github.crosspet.reopen")
    var lastPidEnsureAt = Date.distantPast         // 最近一次写入/刷新 /tmp/crosspet/pet.pid 的时刻
    var agyIdentityBadSince: Date?                 // 已验证身份后时间线首次读坏/消失的时刻（去抖：agy-powertools 非原子写入会读到半截文件）
    var hasPowertoolsLastScope = false
    var powertoolsLastScope: String?

    // 快捷键隐藏 用的
    var userHidden = defaults.bool(forKey: "userHidden") {
        didSet {
            guard userHidden != oldValue else { return }
            defaults.set(userHidden, forKey: "userHidden")
            if userHidden {
                teardownPetWindow()
            } else {
                ensurePetWindow()
                applyHiddenState()
            }
            if launched { syncPetTimers() }
            syncCompanionWindows()
            refreshQuotaPopover()
        }
    }
    var hotKeyRef: EventHotKeyRef?
    var hotKeyHandlerInstalled = false
    var hotkeyFailed = false

    // 菜单栏图标 用的
    var statusItem: NSStatusItem?
    var quotaPopover: NSPopover?
    var quotaPopoverController: NSViewController?
    var quotaPopoverView: QuotaPopoverView?

    // 显示层级 用的
    var lastPose: [String: (pose: String, at: Date)] = [:]   // 各角色最近一次状态（判断 AI 在不在干活）

    // 贴边 用的
    var dock: String?            // "left" / "right"
    var dockOut = false          // 跑出来了
    var dockHover = false
    var dockLeaveAt: Date?
    var dockedAt = Date.distantPast   // 刚拖到边上：之前就在进行的工作不算，先缩进去给个反应，AI 有新动作再跑出来
    var screensAsleep = false
    var wasAway = false
    var dockTucked = false   // 现在是缩着的样子（之后换探出来不用先挪窗口）
    var dockCut: [String: Double] = [:]   // 切口位置（网页像素），按 边 + 角色 记
    var dockEnterAt: Date?

    // 点击穿透 用的
    var hitRects: [CGRect] = []
    var hitRectsAt = Date.distantPast
    var yielding = false   // 让开着（见 App+ClickThrough.swift）
    var hiddenForFullscreen = false {
        didSet {   // 透明度 / 鼠标 / 动画都跟着这个标记走
            guard hiddenForFullscreen != oldValue else { return }
            appLog(hiddenForFullscreen ? "全屏中，先藏起来（前台 \(NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "-")）" : "退出全屏，出来了")
            applyHiddenState()
            syncCompanionWindows()   // 额外那几只跟着一起收 / 放
            refreshQuotaPopover()
        }
    }
    var fullscreenCheckedAt = Date.distantPast
    var fullscreenOverride = false   // 全屏时你点菜单栏图标叫她出来：切换空间 / 前台程序之前不再收起来

    // 设置 用的
    var scaleTimer: Timer?
    var shownScale: CGFloat = 0
    // 文字大小：网页按「人物大小、文字大小」算出的画布（网页 CSS 尺寸），窗口 = 画布 × 人物大小（app/web/text-size.js）
    var pageSize = NSSize(width: 260, height: 362)
    var pageFoot: CGFloat = 62    // 画布底栏高（名牌 + 额度），改文字大小时按它的变化挪窗口，人物不动
    var shownFootPt: CGFloat = 0  // 窗口现在的底栏在屏幕上多高（点）；0 = 还没按画布设过

    // 接入 AI 用的
    var integrated: [String]?
    var pluginStatus = "[]"      // 插件版本（接入工具的只读检查 integrate.py plugins，JSON 数组），桌宠和设置页据此提醒更新

    // 接入被别的工具冲掉时接回去 用的
    var claudeConfigStamp: Date?
    var healTimes: [Date] = []
    var healPending: DispatchWorkItem?
    lazy var pythonReady: Bool = {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/xcode-select")
        p.arguments = ["-p"]
        p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
        do { try p.run(); p.waitUntilExit(); return p.terminationStatus == 0 } catch { return false }
    }()

    // 多桌宠 用的（App+Companions.swift）：窗口按页面交来的 id 管
    var companions: [String: Companion] = [:]
    var leavingCompanions: [Companion] = []   // 收到 companionLeave、正在说 bye 的（等 gone 或 3 秒后关）
    var pageGathering = false                 // 主桌宠页面里正集合着（菜单显示「解散」；开关关着时也转发前台 / 在跑的程序）
    var companionExpected = 0
    var companionTarget = 0                   // 这一轮主桌宠页面发来的列表里一共几只额外桌宠：新开的那只按这个数排格子（companionOrigin）
    var eggAllowed = true                     // 有别的桌宠在场时页面发 false：右键「召唤彩蛋」变灰
    var friendshipRows: [Any] = []            // 主桌宠页面最后一次发来的友谊行，设置页显示
    // 小本子（App+Notebook.swift）
    var notebookPanel: NSPanel?
    var notebookWeb: WKWebView?
    var notebookCharacter: String?           // 面板上是谁的小本子
    var notebookOwner: String?               // 谁的右键打开的："main" 或额外那只的 id
    var notebookNear = NSRect.zero           // 打开时她窗口的位置（摆面板用）
    var notebookMonitors: [Any] = []         // 点外面收起的监听
    var notebookClosing = false
    var notebookBackfilling = false
    var clientStateSeen: Set<String> = []     // 读到过按客户端状态（<角色>@<客户端>-state.json）的角色
    var clientStates: [String: (text: String, at: Date)] = [:]   // key → 最后一次按客户端的状态（新开的窗口先演上）
    var charStates: [String: (text: String, at: Date)] = [:]     // 角色 → 最后一次按角色的状态（旧钩子没有按客户端的那份时给额外那只）
    var sessionsText: [String: String] = [:]  // 角色 → 最后一次的会话表（按客户端过滤后给额外那只）
    var quotaCode: [String: (seq: Int, code: String)] = [:]   // 「角色|函数名」→ 最后一次给主桌宠的额度调用和它的先后序号（显示额度的那只照样来一遍）
    var quotaSeq = 0
    var sentRunning: String?

    // 反馈问题 用的
    let launchedAt = Date()
    var diagText = ""   // 接入工具的诊断（integrate.py diagnose），反馈窗口打开时跑一次

    // MARK: 启动与桌宠窗口按需生命周期（隐藏时彻底不加载 / 销毁 WebKit，只留纯原生菜单栏进程）

    func ensurePetWindow() {
        guard panel == nil || web == nil else { return }
        if panel != nil || web != nil { teardownPetWindow() }
        petWindowGeneration &+= 1

        let size = NSSize(width: Self.baseSize.width * petScale, height: Self.baseSize.height * petScale)
        var origin = NSPoint.zero
        if let saved = defaults.array(forKey: "origin") as? [Double], saved.count == 2 {
            origin = NSPoint(x: saved[0], y: saved[1])
        } else if let screen = NSScreen.main?.visibleFrame {
            origin = NSPoint(x: screen.maxX - size.width - 40, y: screen.minY + 100)
        }
        let p = PetPanel(contentRect: NSRect(origin: origin, size: size),
                         styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false
        p.level = layerMode == "normal" ? .normal : .floating
        p.hidesOnDeactivate = false
        p.isReleasedWhenClosed = false
        panel = p
        applyFullscreenBehavior()

        let container = NSView(frame: NSRect(origin: .zero, size: size))
        let petConfig = WKWebViewConfiguration()
        petConfig.userContentController.add(DevBridge(app: self, kind: .pet), name: "pet")   // 桌宠页面 → App（「新功能」卡片的「去看看」）
        let w = WKWebView(frame: container.bounds, configuration: petConfig)
        w.setValue(false, forKey: "drawsBackground")
        w.autoresizingMask = [.width, .height]
        w.navigationDelegate = self
        w.pageZoom = petScale
        w.loadFileURL(root.appendingPathComponent("web/index.html"), allowingReadAccessTo: root)
        web = w
        container.addSubview(w)

        let drag = DragView(frame: container.bounds)
        drag.autoresizingMask = [.width, .height]
        // 点的位置换成网页坐标（CSS 像素：除掉人物大小的缩放，y 轴翻过来）
        drag.onClick = { [weak self, weak drag] pt in
            guard let self, let drag else { return }
            let z = max(self.web?.pageZoom ?? self.petScale, 0.01)
            self.js(String(format: "handleClick('pat', %.1f, %.1f)", pt.x / z, (drag.bounds.height - pt.y) / z))
        }
        drag.onMenu = { [weak self, weak drag] e in
            guard let self, let drag else { return }
            self.showMenu(e, in: drag)
        }
        drag.onDragStart = { [weak self] in self?.closeNotebook(); self?.undock() }   // 拖她：小本子收起
        drag.onDragEnd = { [weak self] in self?.checkDock() }
        drag.onShake = { [weak self] in self?.js("shaken()") }
        drag.topRoom = { [weak self] in self.map { s in (s.hitRects.map(\.minY).min() ?? 0) * (s.web?.pageZoom ?? s.petScale) } ?? 0 }   // 可点区域是画布坐标（左上角起），× 人物大小 = 窗口里的点
        container.addSubview(drag)

        p.contentView = container
        applyHiddenState()
        p.orderFrontRegardless()

        // 看不见时停动画：窗口被完全挡住、屏幕休眠、锁屏（锁屏时会话失活）
        occlusionObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didChangeOcclusionStateNotification, object: p, queue: .main
        ) { [weak self] _ in self?.updatePageHidden() }
    }

    /// 彻底销毁主桌宠窗口、WKWebView 与伴生桌宠窗口，释放全部 WebKit 渲染 / GPU / 网络进程
    func teardownPetWindow() {
        scaleTimer?.invalidate()
        scaleTimer = nil
        pendingSwitch?.cancel()
        pendingSwitch = nil
        clickThroughTimer?.invalidate()
        clickThroughTimer = nil
        runningTimer?.invalidate()
        runningTimer = nil
        if let obs = occlusionObserver {
            NotificationCenter.default.removeObserver(obs)
            occlusionObserver = nil
        }
        closeNotebook(animated: false)
        for c in Array(companions.values) + leavingCompanions { c.close() }
        companions.removeAll()
        leavingCompanions.removeAll()
        pageGathering = false
        eggAllowed = true
        sentRunning = nil

        if let w = web {
            w.configuration.userContentController.removeScriptMessageHandler(forName: "pet")
            w.navigationDelegate = nil
            w.stopLoading()
            w.removeFromSuperview()
            web = nil
        }
        if let p = panel {
            p.orderOut(nil)
            p.contentView = nil
            p.close()
            panel = nil
        }
        ready = false
        yielding = false
        hitRects = []
        hitRectsAt = .distantPast
        hiddenForFullscreen = false
        fullscreenOverride = false
        shownFootPt = 0
        petWindowGeneration &+= 1
        followEventGeneration &+= 1
    }

    /// 按桌宠是否隐藏切换定时器：隐藏时停掉 0.05s 点击穿透与 5s 运行态推送，状态检测降频到 2s 仅监听额度轮次结束事件
    func syncPetTimers() {
        timer?.invalidate()
        timer = nil
        clickThroughTimer?.invalidate()
        clickThroughTimer = nil
        runningTimer?.invalidate()
        runningTimer = nil

        if userHidden {
            timer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in self?.pollHiddenQuotaEvents() }
            return
        }
        timer = Timer.scheduledTimer(withTimeInterval: 0.3, repeats: true) { [weak self] _ in self?.pollStates() }
        clickThroughTimer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in
            self?.updateClickThrough()
            self?.companions.values.forEach { $0.updateClickThrough() }
        }
        // 多桌宠：每 5 秒告诉主桌宠页面哪些有窗口的 AI 程序在跑（开关打开或正集合时才做）
        runningTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in self?.pushRunning() }
    }

    /// 仅在前台激活打开（访达 / 启动台 / 聚焦搜索双击）时弹出额度面板；
    /// 后台静默拉起（如 AI 钩子执行 `open -g -b io.github.crosspet`）时 App 未激活，不弹面板、不抢焦点。
    static func shouldShowPopoverOnReopen(isActive: Bool) -> Bool {
        isActive
    }

    /// 在访达 / 启动台里再次点开正在运行的 CrossPet：弹出额度面板；后台静默拉起则只补齐 pet.pid
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        ensurePidFile()
        guard Self.shouldShowPopoverOnReopen(isActive: sender.isActive) else { return false }
        handleReopenRequest()
        return false
    }

    func applicationDidFinishLaunching(_ note: Notification) {
        launched = true
        syncBundledResources()
        markLaunched()
        try? FileManager.default.createDirectory(at: eventsDir, withIntermediateDirectories: true)   // 钩子 / 插件的事件记录写在这里（见 App+Log）
        appLog("启动 \(currentVersion)，macOS \(ProcessInfo.processInfo.operatingSystemVersionString)\(userHidden ? "（隐藏桌宠轻量模式）" : "")")

        if !userHidden {
            ensurePetWindow()
        }
        setupStatusItem()
        registerHotKey()

        DistributedNotificationCenter.default().addObserver(
            forName: Self.reopenNotification, object: nil, queue: .main) { [weak self] _ in
            self?.handleReopenRequest()
        }
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(appActivated(_:)),
            name: NSWorkspace.didActivateApplicationNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(spaceChanged(_:)),
            name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        let ws = NSWorkspace.shared.notificationCenter
        for (name, asleep) in [(NSWorkspace.screensDidSleepNotification, true), (NSWorkspace.screensDidWakeNotification, false),
                               (NSWorkspace.sessionDidResignActiveNotification, true), (NSWorkspace.sessionDidBecomeActiveNotification, false)] {
            ws.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                guard let self else { return }
                // 屏幕唤醒与会话激活常前后脚同时到达：只在真正「睡→醒」切换时刷新一次，避免连续冷启动两次 CLI
                let wasAsleep = self.screensAsleep
                self.screensAsleep = asleep
                self.updatePageHidden()
                if asleep {
                    self.agyWakeWorkItem?.cancel()
                    self.agyWakeWorkItem = nil
                } else if wasAsleep {
                    self.ensurePidFile()
                    self.scheduleAntigravityPostWakeRefresh()
                    self.refreshCodexQuota(.now)
                }
            }
        }
        ws.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self else { return }
            self.screensAsleep = true
            self.agyWakeWorkItem?.cancel()
            self.agyWakeWorkItem = nil
        }
        syncPetTimers()
        quotaTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.ensurePidFile()
            self.updateStatusBarButton()
            self.purgeExpiredQuotaDisplay()
            self.refreshCodexQuota(.tick)
            self.refreshAntigravityQuota(.tick)
            if self.quotaPopover?.isShown == true { self.refreshQuotaPopover() }
        }
        refreshCodexQuota(.now)
        refreshAntigravityQuota(.now)
        Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in self?.watchClaudeConfig() }
        // 检查更新：启动后 20 秒、之后每 3 小时，电脑从睡眠中醒来时也查一次（很多人的电脑一直不关机，只是合盖）
        Timer.scheduledTimer(withTimeInterval: 3 * 3600, repeats: true) { [weak self] _ in self?.checkForUpdate(manual: false) }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self else { return }
            // 系统唤醒晚于亮屏通知到达时顺延静默窗口，确保 Wi-Fi 与代理隧道完全恢复后再尝试 agy
            self.ensurePidFile()
            self.scheduleAntigravityPostWakeRefresh()
            DispatchQueue.main.asyncAfter(deadline: .now() + 30) { self.checkForUpdate(manual: false) }   // 等网络连上
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 20) { [weak self] in self?.checkForUpdate(manual: false) }
    }

    // MARK: 工具

    func js(_ code: String) { web?.evaluateJavaScript(code, completionHandler: nil) }

}

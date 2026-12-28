import Cocoa
import ServiceManagement

final class App: NSObject, NSApplicationDelegate {
    var quotaTimer: Timer?
    var powertoolsPollTimer: Timer?
    var screensAsleep = false

    // 菜单栏图标与原生弹层 / 偏好设置窗口
    var statusItem: NSStatusItem?
    var quotaPopover: NSPopover?
    var quotaPopoverController: NSViewController?
    var quotaPopoverView: QuotaPopoverView?
    var lastPopoverClosedEventNumber: Int?
    var popoverIsClosing = false
    var pendingReopenAnchorButton: NSStatusBarButton?
    var preferencesController: PreferencesWindowController?

    // GPT 额度状态（仅本机 Codex 登录态）
    enum GptSyncState: Equatable {
        case idle, syncing, ok, failed(String)
    }
    var gptSyncState: GptSyncState = .idle
    var codexLiveAt = Date.distantPast
    var codexBusyAt: Date?
    var codexNextRetryAt = Date.distantPast
    var codexConsecutiveFailures = 0
    var codexLastFailureCategory: SubprocessErrorCategory?
    var codexActiveInFlightGen: UInt64?
    var codexInFlight: Bool {
        get { codexActiveInFlightGen != nil }
        set { codexActiveInFlightGen = newValue ? codexRequestGen : nil }
    }
    var codexPendingFollowUp = false
    var codexMidFlightRetryCount = 0
    var codexWakeQuietUntil = Date.distantPast
    var codexRequestGen: UInt64 = 0
    var codexLast: (rateLimits: [String: Any], at: Date)?
    var codexActiveAccountDigest: String?
    var codexActiveAuthDigest: String?
    var codexNote = ""
    var codexLastLoggedSummary = ""
    var lastGptQuota = "还没读过"
    /// 本机 Codex 返回非常规周期（如 1 小时 / 24 小时 / 14 天）时的动态读数
    var codexExtraReadings: [CodexExtraReading] = []
    /// 上游已确认当前套餐不包含的 Codex 标准窗口（例如 ChatGPT Pro / Pro Lite 仅有周额度、无 5 小时窗口），弹窗直接隐藏且不计入缺失同步
    var codexNotReportedWindows: Set<MenuQuotaWindow> = []

    // Gemini / Claude（Antigravity）额度状态
    enum AgySyncState: Equatable {
        case idle, syncing, ok, binaryMissing, accountUnknown, failed(String)
    }
    var agyLiveAt = Date.distantPast
    var agyLastSuccessAt = Date.distantPast
    var agyNextRetryAt = Date.distantPast
    static let agyWakeQuietInterval: TimeInterval = 20
    var agyWakeQuietUntil = Date.distantPast
    var agyWakeWorkItem: DispatchWorkItem?
    var codexWakeWorkItem: DispatchWorkItem?
    var agyConsecutiveFailures = 0
    var agyRequestGen: UInt64 = 0
    var agyBusyAt: Date?
    var agyActiveInFlightGen: UInt64?
    var agyInFlight: Bool {
        get { agyActiveInFlightGen != nil }
        set { agyActiveInFlightGen = newValue ? agyRequestGen : nil }
    }
    var agyPendingFollowUpWhy: AgyWhy?
    var agyPendingFollowUp: Bool { agyPendingFollowUpWhy != nil }
    var agySyncState: AgySyncState = .idle
    var agyLastResult = ""
    var lastAgyNote = "还没查过"
    var agyNotReportedWindows: Set<MenuQuotaWindow> = []
    /// 记录各窗口最近一次被上游显式标记 `disabled: true` 的观测时间，防止更早的旧快照或慢 CLI 回包重新覆盖禁用状态
    var agyDisabledAt: [MenuQuotaWindow: Date] = [:]
    /// B-02 修复：记录周额度恢复后解除 5h 合成周封顶的最低有效采样时间下限（按账号隔离，防止第二次读盘时旧 5h 样本重新滑入）
    var agyWindowMinSampledAt: [MenuQuotaWindow: Date] = [:]
    /// B-03 修复：同步与异步 Powertools 读盘共用单调递增序号，防止后台慢读盘将账号或读数回退到旧状态
    var powertoolsReadSeq: UInt64 = 0
    var powertoolsLastAppliedReadSeq: UInt64 = 0
    /// R-10 修复：记录上次轮询确认的完整身份（区分「尚未轮询 nil」与「无时间线 .missing」），避免缺时间线时每 2 秒重复解析未变文件
    var agyLastPolledIdentity: PowertoolsQuotaCache.AccountIdentity?
    var powertoolsQuotaFingerprint: PowertoolsQuotaCache.FileFingerprint?
    var agyVerifiedIdentity: PowertoolsQuotaCache.AccountIdentity?
    var agyIdentityBadSince: Date?
    var hasPowertoolsLastScope = false
    var powertoolsLastScope: String?

    var menuQuotaReadings: [MenuQuotaWindow: MenuQuotaReading] = [:]
    static let reopenNotification = Notification.Name("io.github.quotum.reopen")

    /// 仅在前台激活打开（访达 / 启动台 / 聚焦搜索双击）时弹出额度面板；
    /// 后台静默拉起（如 `open -g -b io.github.quotum`）时 App 未激活，不弹面板、不抢焦点。
    static func shouldShowPopoverOnReopen(isActive: Bool) -> Bool {
        isActive
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard Self.shouldShowPopoverOnReopen(isActive: sender.isActive) else { return false }
        handleReopenRequest()
        return false
    }

    /// 为 `LSUIElement`（accessory）模式安装隐藏标准主菜单，支持 Cmd+W / Cmd+Q 及标准编辑快捷键。
    static func installMainMenuIfNeeded() {
        if let existing = NSApp.mainMenu,
           existing.items.contains(where: { item in
               item.submenu?.items.contains(where: { $0.action == #selector(NSText.paste(_:)) }) == true
           }) {
            return
        }
        let mainMenu = NSMenu()

        let appMenuItem = NSMenuItem()
        let appMenu = NSMenu(title: "Quotum")
        appMenu.addItem(withTitle: "关闭窗口", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "退出 Quotum", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appMenuItem.submenu = appMenu
        mainMenu.addItem(appMenuItem)

        let editMenuItem = NSMenuItem(title: "编辑", action: nil, keyEquivalent: "")
        let editMenu = NSMenu(title: "编辑")
        editMenu.addItem(withTitle: "撤销", action: Selector(("undo:")), keyEquivalent: "z")
        let redoItem = NSMenuItem(title: "重做", action: Selector(("redo:")), keyEquivalent: "Z")
        redoItem.keyEquivalentModifierMask = [.command, .shift]
        editMenu.addItem(redoItem)
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "剪切", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "拷贝", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "粘贴", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenuItem.submenu = editMenu
        mainMenu.addItem(editMenuItem)

        NSApp.mainMenu = mainMenu
    }

    func applicationDidFinishLaunching(_ note: Notification) {
        Self.installMainMenuIfNeeded()
        if migrateLegacyPreferencesFromStandardIfNeeded() {
            appLog("已从旧版偏好平滑迁移平台显示开关")
        }
        appLog("启动 \(Self.currentVersion)，macOS \(ProcessInfo.processInfo.operatingSystemVersionString)（纯原生菜单栏模式）")

        restoreCachedGptQuota()
        _ = syncAntigravityFromPowertoolsCache()
        setupStatusItem()
        // 启动时预热弹窗视图与布局，确保首次点击顶部图标也零冷启动延迟
        _ = ensureQuotaPopover()
        refreshQuotaPopover(force: true)

        DistributedNotificationCenter.default().addObserver(
            forName: Self.reopenNotification, object: nil, queue: .main
        ) { [weak self] _ in
            self?.handleReopenRequest()
        }

        let ws = NSWorkspace.shared.notificationCenter
        for (name, asleep) in [
            (NSWorkspace.screensDidSleepNotification, true),
            (NSWorkspace.screensDidWakeNotification, false),
            (NSWorkspace.sessionDidResignActiveNotification, true),
            (NSWorkspace.sessionDidBecomeActiveNotification, false)
        ] {
            ws.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                guard let self else { return }
                let wasAsleep = self.screensAsleep
                self.screensAsleep = asleep
                if asleep {
                    self.agyWakeWorkItem?.cancel()
                    self.agyWakeWorkItem = nil
                    self.codexWakeWorkItem?.cancel()
                    self.codexWakeWorkItem = nil
                } else if wasAsleep {
                    self.scheduleAntigravityPostWakeRefresh()
                    self.scheduleCodexPostWakeRefresh()
                }
            }
        }
        ws.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self else { return }
            self.screensAsleep = true
            self.agyWakeWorkItem?.cancel()
            self.agyWakeWorkItem = nil
            self.codexWakeWorkItem?.cancel()
            self.codexWakeWorkItem = nil
        }
        ws.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self else { return }
            self.scheduleAntigravityPostWakeRefresh()
            self.scheduleCodexPostWakeRefresh()
        }

        // 2 秒轻量监听 agy-powertools 本地缓存文件指纹变化（R7：文件读取与 JSON 解析全在后台串行队列完成，零子进程且不阻塞主线程）
        powertoolsPollTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            guard let self, !self.screensAsleep else { return }
            self.syncAntigravityFromPowertoolsCacheAsync(onlyIfFileChanged: true)
        }

        // 30 秒主额度定时器
        quotaTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.updateStatusBarButton()
            self.purgeExpiredQuotaDisplay()
            self.refreshCodexQuota(.tick)
            self.refreshAntigravityQuota(.tick)
            if self.quotaPopover?.isShown == true { self.refreshQuotaPopover() }
        }

        refreshCodexQuota(.now)
        refreshAntigravityQuota(.now)
    }
}

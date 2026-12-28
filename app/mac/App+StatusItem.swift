import Cocoa
import ServiceManagement

extension App: NSMenuDelegate, NSPopoverDelegate {
    // MARK: 纯原生菜单栏实时额度与快捷控制

    struct QuotaWindowUpdate {
        let window: MenuQuotaWindow
        let remaining: Double?
        let resetsAt: Date?
        let sampledAt: Date
        let stale: Bool
        var rolledOverFromReset: Bool = false
        var blockedByWeeklyLimit: Bool = false
    }

    func setupStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.autosaveName = "QuotumStatusItem"
        if let button = item.button {
            button.imagePosition = .imageOnly
            button.toolTip = "Quotum 实时额度"
            button.target = self
            button.action = #selector(statusItemClicked(_:))
            // 按下瞬间即触发（对齐原生菜单栏手感，消除抬手延迟）
            button.sendAction(on: [.leftMouseDown, .rightMouseDown])
        }
        statusItem = item
        updateStatusBarButton()
    }

    @objc func statusItemClicked(_ sender: NSStatusBarButton) {
        let event = NSApp.currentEvent
        let openMenu = event?.type == .rightMouseDown
            || event?.type == .rightMouseUp
            || event?.modifierFlags.contains(.control) == true
        if openMenu {
            // S-01 修复：打开右键菜单时清除任何排队中的弹层重开请求，避免右键菜单和弹层互相打架
            pendingReopenAnchorButton = nil
            quotaPopover?.performClose(nil)
            statusItem?.menu = buildStatusMenu()
            sender.performClick(nil)
            return
        }
        toggleQuotaPopover(relativeTo: sender)
    }

    /// 再次双击打开 App（已在运行）：弹出额度面板，而不是看起来「没反应」
    func handleReopenRequest() {
        guard let button = statusItem?.button else { return }
        if !popoverIsClosing && quotaPopover?.isShown == true { return }
        NSApp.activate(ignoringOtherApps: true)
        toggleQuotaPopover(relativeTo: button, isExternalReopen: true)
    }

    func popoverWillClose(_ notification: Notification) {
        popoverIsClosing = true
        if let ev = NSApp.currentEvent, ev.type == .leftMouseDown || ev.type == .rightMouseDown {
            lastPopoverClosedEventNumber = ev.eventNumber
        } else {
            lastPopoverClosedEventNumber = nil
        }
    }

    func popoverDidClose(_ notification: Notification) {
        popoverIsClosing = false
        if let btn = pendingReopenAnchorButton {
            pendingReopenAnchorButton = nil
            toggleQuotaPopover(relativeTo: btn, isExternalReopen: true)
        }
    }

    private func toggleQuotaPopover(relativeTo button: NSStatusBarButton, isExternalReopen: Bool = false) {
        // S-01 + R6 修复：优先按 NSEvent.eventNumber 去重触发关闭的同一次点击，其次优先处理关闭动画中状态（先于 isShown 检查）
        if !isExternalReopen,
           let ev = NSApp.currentEvent,
           (ev.type == .leftMouseDown || ev.type == .rightMouseDown),
           let closedNum = lastPopoverClosedEventNumber,
           ev.eventNumber == closedNum {
            lastPopoverClosedEventNumber = nil
            return
        }
        if popoverIsClosing {
            pendingReopenAnchorButton = button
            return
        }
        if let popover = quotaPopover, popover.isShown {
            pendingReopenAnchorButton = nil
            popover.performClose(nil)
            return
        }

        let popover = ensureQuotaPopover()
        refreshQuotaPopover(force: true)
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        if let view = quotaPopoverView {
            let postShowHeight = view.measuredHeight(forWidth: QuotaPopoverView.popoverWidth)
            if postShowHeight > 0, abs(popover.contentSize.height - postShowHeight) > 0.5 {
                popover.contentSize = NSSize(width: QuotaPopoverView.popoverWidth, height: postShowHeight)
            }
        }
        popover.contentViewController?.view.window?.makeKey()

        // R7 修复：弹窗立即可见后，Powertools 缓存读盘与 JSON 解析放到后台串行队列执行，主线程零阻塞
        syncAntigravityFromPowertoolsCacheAsync(onlyIfFileChanged: false) { [weak self] covered in
            self?.refreshAntigravityQuota(.menuOpen, precomputedCacheCovered: covered)
        }
        DispatchQueue.main.async { [weak self] in
            self?.refreshCodexQuota(.menuOpen)
        }
    }

    static let geminiApiCreditsURL = URL(string: "https://aistudio.google.com/spend")!

    @objc func openGeminiApiCredits() {
        NSWorkspace.shared.open(Self.geminiApiCreditsURL)
    }

    func ensureQuotaPopover() -> NSPopover {
        if let popover = quotaPopover { return popover }
        let view = QuotaPopoverView(
            onOpenGeminiCredits: { [weak self] in
                self?.quotaPopover?.performClose(nil)
                self?.openGeminiApiCredits()
            },
            onOpenPreferences: { [weak self] in
                guard let self else { return }
                self.quotaPopover?.performClose(nil)
                self.openPreferences()
            },
            onQuit: { [weak self] in
                self?.quotaPopover?.performClose(nil)
                self?.quit()
            }
        )
        let controller = NSViewController()
        controller.view = view

        let popover = NSPopover()
        popover.behavior = .transient
        popover.animates = true
        popover.delegate = self
        popover.contentViewController = controller

        quotaPopoverView = view
        quotaPopoverController = controller
        quotaPopover = popover
        return popover
    }

    func menuDidClose(_ menu: NSMenu) {
        if statusItem?.menu === menu { statusItem?.menu = nil }
    }

    /// 精简右键菜单：Gemini API 支出与赠金入口、各平台显示开关、开机自动启动、偏好设置…、退出。
    func buildStatusMenu() -> NSMenu {
        let menu = NSMenu()
        menu.delegate = self

        add(menu, "查看 Gemini API 支出与赠金…", #selector(openGeminiApiCredits))
        menu.addItem(.separator())

        let geminiItem = add(menu, "显示 Gemini 额度", #selector(toggleGeminiQuota))
        geminiItem.state = geminiQuotaEnabled ? .on : .off

        let claudeItem = add(menu, "显示 Claude 额度", #selector(toggleClaudeQuota))
        claudeItem.state = claudeQuotaEnabled ? .on : .off

        let gptItem = add(menu, "显示 GPT 额度", #selector(toggleGPTQuota))
        gptItem.state = gptQuotaEnabled ? .on : .off

        menu.addItem(.separator())

        let loginItem = add(menu, "开机自动启动", #selector(toggleLogin))
        loginItem.state = SMAppService.mainApp.status == .enabled ? .on : .off

        add(menu, "偏好设置…", #selector(openPreferences))
        menu.addItem(.separator())
        add(menu, "退出", #selector(quit))
        return menu
    }

    func enabledQuotaWindows() -> [MenuQuotaWindow] {
        MenuQuotaWindow.allCases.filter { $0.isEnabled() }
    }

    func updateMenuQuota(_ window: MenuQuotaWindow, remaining: Double?, resetsAt: Date? = nil, sampledAt: Date = Date(), stale: Bool = false, now: Date = Date()) {
        updateMenuQuotas([(window, remaining, resetsAt, sampledAt, stale)], now: now)
    }

    func updateMenuQuotas(_ updates: [(window: MenuQuotaWindow, remaining: Double?, resetsAt: Date?, sampledAt: Date, stale: Bool)], now: Date = Date()) {
        applyQuotaWindowUpdates(updates.map {
            QuotaWindowUpdate(window: $0.window, remaining: $0.remaining, resetsAt: $0.resetsAt, sampledAt: $0.sampledAt, stale: $0.stale)
        }, now: now)
    }

    func applyQuotaWindowUpdates(_ updates: [QuotaWindowUpdate], now: Date = Date()) {
        for item in updates {
            let window = item.window
            if !window.isEnabled() {
                menuQuotaReadings[window] = nil
            } else if let remaining = item.remaining, remaining.isFinite {
                let clamped = max(0.0, min(1.0, remaining))
                let candidate = MenuQuotaReading(
                    remaining: clamped,
                    resetsAt: item.resetsAt,
                    sampledAt: item.sampledAt,
                    stale: item.stale,
                    rolledOverFromReset: item.rolledOverFromReset,
                    blockedByWeeklyLimit: item.blockedByWeeklyLimit
                )
                menuQuotaReadings[window] = candidate.rolledOver(now: now)
            } else if item.stale {
                if var existing = menuQuotaReadings[window]?.rolledOver(now: now) {
                    existing.stale = true
                    menuQuotaReadings[window] = existing
                }
            } else {
                menuQuotaReadings[window] = nil
            }
        }
        updateStatusBarButton(now: now)
        if quotaPopover?.isShown == true {
            refreshQuotaPopover(now: now)
        }
    }

    func updateStatusBarButton(now: Date = Date()) {
        guard let button = statusItem?.button else { return }
        let enabled = enabledQuotaWindows()
        let items = MenuQuotaWindow.statusBarItems(readings: menuQuotaReadings, enabled: enabled, now: now)
        let summary = MenuQuotaWindow.statusBarAccessibilitySummary(readings: menuQuotaReadings, enabled: enabled, now: now)
        if let barImage = QuotaBrandIcons.statusBarImage(items: items) {
            button.image = barImage
            button.attributedTitle = NSAttributedString(string: "")
            button.imagePosition = .imageOnly
            button.toolTip = "剩余周额度：\(summary)"
            button.setAccessibilityLabel("剩余周额度 \(summary)")
        } else {
            let symbolConfig = NSImage.SymbolConfiguration(pointSize: 12.5, weight: .medium)
            let fallback = (NSImage(systemSymbolName: "gauge.with.dots.needle.67percent", accessibilityDescription: "Quotum")
                ?? NSImage(systemSymbolName: "chart.bar.fill", accessibilityDescription: "Quotum"))?
                .withSymbolConfiguration(symbolConfig)
            fallback?.isTemplate = true
            button.image = fallback
            button.attributedTitle = NSAttributedString(string: "")
            button.imagePosition = .imageOnly
            button.toolTip = "Quotum 实时额度"
            button.setAccessibilityLabel("Quotum 实时额度")
        }
    }

    func refreshQuotaPopover(force: Bool = false, now: Date = Date()) {
        guard let view = quotaPopoverView else { return }
        guard force || quotaPopover?.isShown == true else { return }
        let enabled = enabledQuotaWindows()
        view.update(windows: enabled,
                    readings: menuQuotaReadings,
                    codexExtraReadings: gptQuotaEnabled ? codexExtraReadings : [],
                    agySyncState: agySyncState,
                    gptSyncState: gptSyncState,
                    agyNotReported: agyNotReportedWindows,
                    codexNotReported: gptQuotaEnabled ? codexNotReportedWindows : [],
                    now: now)
        let targetHeight = view.measuredHeight(forWidth: QuotaPopoverView.popoverWidth)
        if targetHeight > 0 {
            quotaPopover?.contentSize = NSSize(width: QuotaPopoverView.popoverWidth, height: targetHeight)
        }
    }

    @discardableResult
    func add(_ menu: NSMenu, _ title: String, _ action: Selector) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        menu.addItem(item)
        return item
    }

    // MARK: 各平台显示开关

    @objc func toggleGeminiQuota() {
        setGeminiQuota(!geminiQuotaEnabled)
    }

    @objc func toggleClaudeQuota() {
        setClaudeQuota(!claudeQuotaEnabled)
    }

    @objc func toggleGPTQuota() {
        setGPTQuota(!gptQuotaEnabled)
    }

    func setGeminiQuota(_ on: Bool) {
        let currentClaude = claudeQuotaEnabled
        defaults.set(on, forKey: "geminiQuota")
        defaults.set(currentClaude, forKey: "claudeQuota")
        defaults.set(on || currentClaude, forKey: "agyQuota")
        handleAntigravityToggleChanged(enabledWindowsChanged: [.geminiFiveHour, .geminiWeekly], turnedOn: on)
        syncPreferencesWindow()
    }

    func setClaudeQuota(_ on: Bool) {
        let currentGemini = geminiQuotaEnabled
        defaults.set(currentGemini, forKey: "geminiQuota")
        defaults.set(on, forKey: "claudeQuota")
        defaults.set(currentGemini || on, forKey: "agyQuota")
        handleAntigravityToggleChanged(enabledWindowsChanged: [.claudeFiveHour, .claudeWeekly], turnedOn: on)
        syncPreferencesWindow()
    }

    private func handleAntigravityToggleChanged(enabledWindowsChanged: [MenuQuotaWindow], turnedOn: Bool) {
        if turnedOn {
            agyConsecutiveFailures = 0
            agyNextRetryAt = .distantPast
            for w in enabledWindowsChanged { agyNotReportedWindows.remove(w) }
            if agyInFlight {
                if agyActiveInFlightGen != agyRequestGen {
                    agySyncState = .syncing
                    enqueueAgyFollowUp(.now)
                }
                updateStatusBarButton()
                if quotaPopover?.isShown == true { refreshQuotaPopover() }
            } else {
                agyRequestGen &+= 1
                if agySyncState == .idle || agySyncState == .accountUnknown { agySyncState = .idle }
                updateStatusBarButton()
                refreshAntigravityQuota(.now)
            }
        } else {
            for w in enabledWindowsChanged { agyNotReportedWindows.remove(w) }
            updateMenuQuotas(enabledWindowsChanged.map { ($0, nil, nil, Date(), false) })
            if !anyAntigravityQuotaEnabled {
                agyRequestGen &+= 1
                agyConsecutiveFailures = 0
                agyNextRetryAt = .distantPast
                agyPendingFollowUpWhy = nil
                agySyncState = .idle
                agyVerifiedIdentity = nil
                agyLastPolledIdentity = nil
                agyWindowMinSampledAt.removeAll()
                hasPowertoolsLastScope = false
                powertoolsLastScope = nil
            }
        }
    }

    func setGPTQuota(_ on: Bool) {
        defaults.set(on, forKey: "gptQuota")
        codexRequestGen &+= 1
        if on {
            gptSyncState = .idle
            restoreCachedGptQuota()
            updateStatusBarButton()
            if codexInFlight {
                codexPendingFollowUp = true
            } else {
                refreshCodexQuota(.now)
            }
        } else {
            codexPendingFollowUp = false
            gptSyncState = .idle
            codexNote = ""
            codexExtraReadings = []
            codexNotReportedWindows = []
            updateMenuQuotas([
                (.codexFiveHour, nil, nil, Date(), false),
                (.codexWeekly, nil, nil, Date(), false)
            ])
        }
        syncPreferencesWindow()
    }

    @objc func toggleLogin() {
        do {
            if SMAppService.mainApp.status == .enabled { try SMAppService.mainApp.unregister() }
            else { try SMAppService.mainApp.register() }
        } catch {
            let alert = NSAlert()
            alert.messageText = "无法修改开机自启"
            alert.informativeText = "请把 Quotum.app 放入「应用程序」文件夹后再试。"
            alert.runModal()
        }
        syncPreferencesWindow()
    }
}

// MARK: 纯原生实时额度卡片（兼容 macOS 13..26 Liquid Glass 容器边距、左右对称零裁切）

final class QuotaPopoverView: NSView {
    static let popoverWidth: CGFloat = 324
    static let horizontalPadding: CGFloat = 18
    static let topPadding: CGFloat = 14
    static let bottomPadding: CGFloat = 11

    private let root = NSStackView()
    private let headerTitle = NSTextField(labelWithString: "剩余额度")
    private let liveDot = NSView()
    private var liveDotColor: NSColor = .tertiaryLabelColor
    let freshnessLabel = NSTextField(labelWithString: "自动同步中")
    private let rowsStack = NSStackView()
    private let emptyLabel = NSTextField(labelWithString: "尚未开启任何平台额度显示")
    private let divider = NSView()
    private let onOpenGeminiCredits: (() -> Void)?
    private let geminiCreditsSeparator: PopoverGroupSeparator?
    let geminiCreditsRow: PopoverLinkRow?
    let preferencesButton: HoverActionButton
    let quitButton: HoverActionButton

    init(onOpenGeminiCredits: (() -> Void)? = nil,
         onOpenPreferences: @escaping () -> Void,
         onQuit: @escaping () -> Void) {
        self.onOpenGeminiCredits = onOpenGeminiCredits
        if let openCredits = onOpenGeminiCredits {
            let sep = PopoverGroupSeparator()
            sep.isHidden = true
            let linkRow = PopoverLinkRow(
                title: "Gemini API 赠金",
                trailingText: "去查看 ↗",
                provider: .gemini,
                action: openCredits
            )
            linkRow.isHidden = true
            self.geminiCreditsSeparator = sep
            self.geminiCreditsRow = linkRow
        } else {
            self.geminiCreditsSeparator = nil
            self.geminiCreditsRow = nil
        }
        self.preferencesButton = HoverActionButton(title: "偏好设置…", action: onOpenPreferences)
        self.quitButton = HoverActionButton(title: "退出", action: onQuit)
        super.init(frame: NSRect(x: 0, y: 0, width: Self.popoverWidth, height: 220))
        setupLayout()
    }

    required init?(coder: NSCoder) { fatalError() }

    private func setupLayout() {
        // 关键：作为 NSPopover.contentViewController.view，必须保持 translatesAutoresizingMaskIntoConstraints = true，
        // 让 _NSPopoverWindow（尤其 macOS 26 Liquid Glass 容器）完全接管自身 frame 与圆角安全区，杜绝固定 widthAnchor 导致内容右移贴边被裁切！
        translatesAutoresizingMaskIntoConstraints = true
        autoresizingMask = [.width, .height]

        headerTitle.font = .systemFont(ofSize: 12, weight: .semibold)
        headerTitle.textColor = .secondaryLabelColor
        headerTitle.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)

        liveDot.translatesAutoresizingMaskIntoConstraints = false
        liveDot.wantsLayer = true
        liveDot.layer?.cornerRadius = 3
        NSLayoutConstraint.activate([
            liveDot.widthAnchor.constraint(equalToConstant: 6),
            liveDot.heightAnchor.constraint(equalToConstant: 6)
        ])

        freshnessLabel.font = .systemFont(ofSize: 11, weight: .regular)
        freshnessLabel.textColor = .tertiaryLabelColor
        freshnessLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        freshnessLabel.setContentHuggingPriority(.required, for: .horizontal)

        let statusGroup = NSStackView(views: [liveDot, freshnessLabel])
        statusGroup.orientation = .horizontal
        statusGroup.alignment = .centerY
        statusGroup.spacing = 5
        statusGroup.setContentCompressionResistancePriority(.required, for: .horizontal)
        statusGroup.setContentHuggingPriority(.required, for: .horizontal)

        let headerSpacer = NSView()
        headerSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        headerSpacer.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let header = NSStackView(views: [headerTitle, headerSpacer, statusGroup])
        header.orientation = .horizontal
        header.alignment = .centerY
        header.translatesAutoresizingMaskIntoConstraints = false

        rowsStack.orientation = .vertical
        rowsStack.alignment = .leading
        rowsStack.spacing = 11
        rowsStack.translatesAutoresizingMaskIntoConstraints = false

        emptyLabel.font = .systemFont(ofSize: 12.5, weight: .regular)
        emptyLabel.textColor = .secondaryLabelColor

        divider.translatesAutoresizingMaskIntoConstraints = false
        divider.wantsLayer = true
        divider.heightAnchor.constraint(equalToConstant: 1).isActive = true

        let footerSpacer = NSView()
        footerSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        footerSpacer.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let footer = NSStackView(views: [preferencesButton, footerSpacer, quitButton])
        footer.orientation = .horizontal
        footer.alignment = .centerY
        footer.translatesAutoresizingMaskIntoConstraints = false

        var rootViews: [NSView] = [header, rowsStack]
        if let sep = geminiCreditsSeparator, let linkRow = geminiCreditsRow {
            rootViews.append(sep)
            rootViews.append(linkRow)
        }
        rootViews.append(divider)
        rootViews.append(footer)

        root.setViews(rootViews, in: .leading)
        root.orientation = .vertical
        root.alignment = .leading
        root.spacing = 11
        root.setCustomSpacing(13, after: header)
        if let linkRow = geminiCreditsRow {
            root.setCustomSpacing(10, after: rowsStack)
            root.setCustomSpacing(10, after: linkRow)
        } else {
            root.setCustomSpacing(12, after: rowsStack)
        }
        root.setCustomSpacing(7, after: divider)
        root.translatesAutoresizingMaskIntoConstraints = false
        addSubview(root)

        let guide = safeAreaLayoutGuide
        var constraints: [NSLayoutConstraint] = [
            root.topAnchor.constraint(equalTo: guide.topAnchor, constant: Self.topPadding),
            root.leadingAnchor.constraint(equalTo: guide.leadingAnchor, constant: Self.horizontalPadding),
            root.trailingAnchor.constraint(equalTo: guide.trailingAnchor, constant: -Self.horizontalPadding),
            header.widthAnchor.constraint(equalTo: root.widthAnchor),
            rowsStack.widthAnchor.constraint(equalTo: root.widthAnchor),
            divider.widthAnchor.constraint(equalTo: root.widthAnchor),
            footer.widthAnchor.constraint(equalTo: root.widthAnchor)
        ]
        if let sep = geminiCreditsSeparator, let linkRow = geminiCreditsRow {
            constraints.append(sep.widthAnchor.constraint(equalTo: root.widthAnchor))
            constraints.append(linkRow.widthAnchor.constraint(equalTo: root.widthAnchor))
        }
        NSLayoutConstraint.activate(constraints)
        let bottomPin = root.bottomAnchor.constraint(lessThanOrEqualTo: guide.bottomAnchor, constant: -Self.bottomPadding)
        bottomPin.priority = .defaultHigh
        bottomPin.isActive = true

        refreshAppearanceColors()
    }

    /// 在真实容器宽度下测量内容所需总高度（避免把 root.bottom 强绑在旧高度 frame 上导致 fittingSize 锁死）。
    func measuredHeight(forWidth fallbackWidth: CGFloat = popoverWidth) -> CGFloat {
        if window == nil && abs(frame.width - fallbackWidth) > 0.5 {
            frame = NSRect(x: 0, y: 0, width: fallbackWidth, height: max(frame.height, 220))
        }
        needsLayout = true
        layoutSubtreeIfNeeded()
        let contentHeight = root.fittingSize.height
        let safeVertical = safeAreaInsets.top + safeAreaInsets.bottom
        return ceil(max(110, contentHeight + Self.topPadding + Self.bottomPadding + safeVertical))
    }

    override var fittingSize: NSSize {
        let w = bounds.width > 0 ? bounds.width : Self.popoverWidth
        return NSSize(width: w, height: measuredHeight(forWidth: w))
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshAppearanceColors()
    }

    private func refreshAppearanceColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            divider.layer?.backgroundColor = NSColor.separatorColor.cgColor
            liveDot.layer?.backgroundColor = liveDotColor.cgColor
        }
    }

    func update(windows: [MenuQuotaWindow],
                readings: [MenuQuotaWindow: MenuQuotaReading],
                codexExtraReadings: [CodexExtraReading] = [],
                agySyncState: App.AgySyncState,
                gptSyncState: App.GptSyncState = .idle,
                agyNotReported: Set<MenuQuotaWindow> = [],
                codexNotReported: Set<MenuQuotaWindow> = [],
                now: Date = Date()) {
        for v in rowsStack.arrangedSubviews {
            rowsStack.removeArrangedSubview(v)
            v.removeFromSuperview()
        }

        let hasGptWindow = windows.contains(where: { !$0.isAntigravity })
        let activeExtras = hasGptWindow ? codexExtraReadings : []
        // R-03 修复：若已开启 GPT 但所有标准 GPT 窗口都将被隐藏且当前无任何非常规读数（如 7 天后缓存全过期），保底保留周窗口状态行防止空白区域
        let gptStandardWindows = windows.filter { !$0.isAntigravity }
        let allGptHiddenWithNoExtras = hasGptWindow && activeExtras.isEmpty && gptStandardWindows.allSatisfy { w in
            codexNotReported.contains(w) && readings[w] == nil
        }
        var renderedReadings: [MenuQuotaReading?] = []

        if windows.isEmpty {
            rowsStack.addArrangedSubview(emptyLabel)
        } else {
            var addedAgyGroup = false
            var addedGptSeparator = false
            func ensureGptSeparator() {
                if addedAgyGroup && !addedGptSeparator {
                    let sep = PopoverGroupSeparator()
                    rowsStack.addArrangedSubview(sep)
                    sep.widthAnchor.constraint(equalTo: rowsStack.widthAnchor).isActive = true
                    addedGptSeparator = true
                }
            }
            for window in windows {
                if !window.isAntigravity {
                    if !activeExtras.isEmpty && readings[window] == nil {
                        continue
                    }
                    // Pro / Pro Lite 等单周期套餐上游已确认不包含该窗口（如无 5 小时窗口）时直接隐藏，不再展示「-- 正在同步…」并污染顶栏状态
                    if codexNotReported.contains(window) && readings[window] == nil {
                        if !(allGptHiddenWithNoExtras && window == .codexWeekly) {
                            continue
                        }
                    }
                    ensureGptSeparator()
                } else {
                    addedAgyGroup = true
                }
                let reading = readings[window]
                // 上游显式标记为当前套餐不适用的窗口（notReported 且无读数、整体同步已 ok），不计入缺失同步计数
                let isExplicitlyNotApplicable = window.isAntigravity && reading == nil && agyNotReported.contains(window) && agySyncState == .ok
                if !isExplicitlyNotApplicable {
                    renderedReadings.append(reading?.rolledOver(now: now))
                }
                let row = QuotaRowView(
                    title: window.displayTitle(for: reading),
                    provider: window.provider,
                    isAntigravity: window.isAntigravity,
                    reading: reading,
                    agySyncState: agySyncState,
                    gptSyncState: gptSyncState,
                    notReported: agyNotReported.contains(window),
                    now: now
                )
                rowsStack.addArrangedSubview(row)
                row.widthAnchor.constraint(equalTo: rowsStack.widthAnchor).isActive = true
            }
            for extra in activeExtras {
                ensureGptSeparator()
                let rolled = extra.reading.rolledOver(now: now)
                renderedReadings.append(rolled)
                let row = QuotaRowView(
                    title: extra.title,
                    provider: .gpt,
                    isAntigravity: false,
                    reading: extra.reading,
                    agySyncState: agySyncState,
                    gptSyncState: gptSyncState,
                    notReported: false,
                    now: now
                )
                rowsStack.addArrangedSubview(row)
                row.widthAnchor.constraint(equalTo: rowsStack.widthAnchor).isActive = true
            }
            // R7 修复：复用持久化的 Gemini 赠金链接行，仅切换显示状态，绝不在异步额度刷新时销毁重建打断悬停态与键盘焦点
            let showGeminiCredits = windows.contains(where: { $0.provider == .gemini })
            geminiCreditsSeparator?.isHidden = !showGeminiCredits
            geminiCreditsRow?.isHidden = !showGeminiCredits
        }
        if windows.isEmpty {
            geminiCreditsSeparator?.isHidden = true
            geminiCreditsRow?.isHidden = true
        }

        let validReadings = renderedReadings.compactMap { $0 }
        let freshReadings = validReadings.filter { !$0.stale }
        let staleReadings = validReadings.filter { $0.stale }
        let missingCount = renderedReadings.count - validReadings.count

        let hasAgy = windows.contains(where: { $0.isAntigravity })
        let hasGpt = windows.contains(where: { !$0.isAntigravity })
        let agyEffective: App.AgySyncState = hasAgy ? agySyncState : .idle
        let gptEffective: App.GptSyncState = hasGpt ? gptSyncState : .idle

        let anySyncing = agyEffective == .syncing || gptEffective == .syncing
        let gptErrorMsg: String? = {
            if case .failed(let msg) = gptEffective { return msg }
            return nil
        }()
        let agyError: Bool = {
            switch agyEffective {
            case .failed, .binaryMissing, .accountUnknown: return true
            default: return false
            }
        }()

        if windows.isEmpty {
            liveDotColor = .tertiaryLabelColor
            freshnessLabel.stringValue = "未开启监控"
        } else if !freshReadings.isEmpty && missingCount == 0 && staleReadings.isEmpty && !anySyncing && gptErrorMsg == nil && !agyError {
            liveDotColor = .systemGreen
            // R2 修复：取最旧启用窗口的采样时间而非最新，避免某平台已长时间未更新却被另一平台刚刷新掩盖成「刚刚更新」
            let oldestSample = freshReadings.map(\.sampledAt).min() ?? now
            let secs = max(0, Int(now.timeIntervalSince(oldestSample)))
            if secs < 45 { freshnessLabel.stringValue = "刚刚更新" }
            else if secs < 3600 { freshnessLabel.stringValue = "\(max(1, secs / 60)) 分钟前" }
            else { freshnessLabel.stringValue = "\(secs / 3600) 小时前" }
        } else if validReadings.isEmpty {
            if anySyncing {
                liveDotColor = .tertiaryLabelColor
                freshnessLabel.stringValue = "正在同步…"
            } else if let gptErr = gptErrorMsg, !hasAgy {
                liveDotColor = .systemOrange
                freshnessLabel.stringValue = gptErr
            } else {
                switch agyEffective {
                case .failed:
                    liveDotColor = .systemOrange
                    freshnessLabel.stringValue = "同步受阻，稍后重试"
                case .accountUnknown:
                    liveDotColor = .systemOrange
                    freshnessLabel.stringValue = "正在确认当前账号"
                case .binaryMissing:
                    liveDotColor = .systemOrange
                    freshnessLabel.stringValue = "未找到 Antigravity"
                default:
                    if let gptErr = gptErrorMsg {
                        liveDotColor = .systemOrange
                        freshnessLabel.stringValue = gptErr
                    } else {
                        liveDotColor = .tertiaryLabelColor
                        freshnessLabel.stringValue = "等待同步"
                    }
                }
            }
        } else if missingCount > 0 {
            liveDotColor = .systemOrange
            if anySyncing {
                freshnessLabel.stringValue = "部分窗口同步中"
            } else if gptErrorMsg != nil || agyError {
                freshnessLabel.stringValue = "部分同步受阻"
            } else {
                freshnessLabel.stringValue = "部分窗口待同步"
            }
        } else if !freshReadings.isEmpty && !staleReadings.isEmpty {
            liveDotColor = .systemOrange
            freshnessLabel.stringValue = "部分沿用上次记录"
        } else if anySyncing {
            liveDotColor = .tertiaryLabelColor
            freshnessLabel.stringValue = "正在刷新…"
        } else {
            liveDotColor = .systemOrange
            freshnessLabel.stringValue = "沿用上次记录"
        }
        refreshAppearanceColors()
        needsLayout = true
    }
}

private final class QuotaRowView: NSView {
    private let progressBar = QuotaProgressBar()

    init(title: String,
         provider: MenuQuotaProvider,
         isAntigravity: Bool,
         reading: MenuQuotaReading?,
         agySyncState: App.AgySyncState,
         gptSyncState: App.GptSyncState,
         notReported: Bool,
         now: Date) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false

        let reading = reading?.rolledOver(now: now)
        let percent = MenuQuotaWindow.percentValue(for: reading, now: now)
        let isStale = reading?.stale == true
        let isBlockedByWeekly = reading?.blockedByWeeklyLimit == true

        let iconView = NSImageView(image: QuotaBrandIcons.iconImage(for: provider, size: 14))
        iconView.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            iconView.widthAnchor.constraint(equalToConstant: 14),
            iconView.heightAnchor.constraint(equalToConstant: 14)
        ])

        let titleLabel = NSTextField(labelWithString: title)
        titleLabel.font = .systemFont(ofSize: 13, weight: .medium)
        titleLabel.textColor = .labelColor
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let leftGroup = NSStackView(views: [iconView, titleLabel])
        leftGroup.orientation = .horizontal
        leftGroup.alignment = .centerY
        leftGroup.spacing = 6
        leftGroup.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let valueLabel = NSTextField(labelWithString: percent.map { "\($0)%" } ?? "--")
        valueLabel.font = .monospacedDigitSystemFont(ofSize: 13.5, weight: .semibold)
        valueLabel.alignment = .right
        valueLabel.textColor = percent != nil ? .labelColor : .tertiaryLabelColor
        valueLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        valueLabel.setContentHuggingPriority(.required, for: .horizontal)

        let rowSpacer = NSView()
        rowSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        rowSpacer.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let topRow = NSStackView(views: [leftGroup, rowSpacer, valueLabel])
        topRow.orientation = .horizontal
        topRow.alignment = .centerY
        topRow.spacing = 8

        let fillColor: NSColor = percent != nil ? QuotaBrandIcons.brandColor(for: provider) : .clear
        progressBar.configure(fraction: percent.map { Double($0) / 100.0 } ?? 0, fillColor: fillColor)

        let subtitleText: String
        if let pct = percent {
            let resetDesc = MenuQuotaWindow.formatResetDescription(for: reading, now: now)
            if isBlockedByWeekly {
                if isStale, let reading {
                    let confirmedAt = MenuQuotaWindow.formatConfirmedTime(reading.sampledAt, now: now)
                    subtitleText = resetDesc.map { "本周额度已用尽 · \($0)（上次确认 \(confirmedAt)）" }
                        ?? "本周额度已用尽 · 上次确认 \(confirmedAt)"
                } else {
                    subtitleText = resetDesc.map { "本周额度已用尽 · \($0)" } ?? "本周额度已用尽 · 随周额度恢复"
                }
            } else if isStale, let reading {
                let confirmedAt = MenuQuotaWindow.formatConfirmedTime(reading.sampledAt, now: now)
                if reading.rolledOverFromReset {
                    if !isAntigravity, case .failed(let msg) = gptSyncState {
                        subtitleText = "已过重置点，待刷新确认（\(msg) · 上次确认 \(confirmedAt)）"
                    } else {
                        subtitleText = "已过重置点，待刷新确认 · 上次确认 \(confirmedAt)"
                    }
                } else if !isAntigravity, case .failed(let msg) = gptSyncState {
                    subtitleText = "\(msg)，暂显上次记录（\(confirmedAt)）"
                } else if notReported {
                    subtitleText = "本次未返回 · 上次确认 \(confirmedAt)"
                } else if let resetDesc {
                    subtitleText = "上次确认 \(confirmedAt) · \(resetDesc)"
                } else {
                    subtitleText = "上次确认 · \(confirmedAt)"
                }
            } else if let resetDesc {
                subtitleText = resetDesc
            } else if pct == 100 {
                subtitleText = "当前满额"
            } else {
                subtitleText = "实时同步中"
            }
        } else if isAntigravity {
            switch agySyncState {
            case .binaryMissing: subtitleText = "未找到 Antigravity 命令行"
            case .accountUnknown: subtitleText = "正在确认当前账号…"
            case .failed(let msg): subtitleText = "\(msg)，稍后重试"
            case .ok: subtitleText = notReported ? "当前套餐不适用该限额" : "等待同步"
            case .syncing: subtitleText = "正在同步…"
            case .idle: subtitleText = "等待同步"
            }
        } else {
            switch gptSyncState {
            case .syncing: subtitleText = "正在同步…"
            case .failed(let msg): subtitleText = msg
            case .ok: subtitleText = "本次未返回该窗口"
            case .idle: subtitleText = "等待同步"
            }
        }

        let subLabel = NSTextField(wrappingLabelWithString: subtitleText)
        subLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        subLabel.textColor = .secondaryLabelColor
        subLabel.maximumNumberOfLines = 2
        subLabel.lineBreakMode = .byTruncatingTail

        let stack = NSStackView(views: [topRow, progressBar, subLabel])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 5
        stack.setCustomSpacing(4, after: progressBar)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)

        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            topRow.widthAnchor.constraint(equalTo: stack.widthAnchor),
            progressBar.widthAnchor.constraint(equalTo: stack.widthAnchor),
            subLabel.widthAnchor.constraint(equalTo: stack.widthAnchor)
        ])
    }

    required init?(coder: NSCoder) { fatalError() }
}

private final class PopoverGroupSeparator: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false
        heightAnchor.constraint(equalToConstant: 1).isActive = true
    }

    required init?(coder: NSCoder) { fatalError() }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.separatorColor.withAlphaComponent(0.6).setFill()
        bounds.fill()
    }
}

private final class QuotaProgressBar: NSView {
    private var fraction: Double = 0
    private var fillColor: NSColor = .systemBlue

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false
        heightAnchor.constraint(equalToConstant: 4.5).isActive = true
    }

    required init?(coder: NSCoder) { fatalError() }

    func configure(fraction: Double, fillColor: NSColor) {
        self.fraction = max(0, min(1, fraction))
        self.fillColor = fillColor
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let radius = bounds.height / 2
        let trackPath = NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius)
        NSColor.labelColor.withAlphaComponent(0.08).setFill()
        trackPath.fill()

        guard fraction > 0 else { return }
        let width = max(bounds.height, bounds.width * CGFloat(fraction))
        let fillRect = NSRect(x: 0, y: 0, width: min(bounds.width, width), height: bounds.height)
        let fillPath = NSBezierPath(roundedRect: fillRect, xRadius: radius, yRadius: radius)
        fillColor.setFill()
        fillPath.fill()
    }
}

/// 继承原生 NSButton 保留键盘聚焦、回车/空格激活、VoiceOver 按钮语义与标准按下/拖出跟踪；
/// 仅用 tracking area 渲染轻量悬停底色。
final class HoverActionButton: NSButton {
    private let onClick: () -> Void
    private var hovered = false { didSet { updateStyle() } }
    private var tracking: NSTrackingArea?

    init(title: String, action: @escaping () -> Void) {
        self.onClick = action
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        isBordered = false
        setButtonType(.momentaryChange)
        focusRingType = .default
        wantsLayer = true
        layer?.cornerRadius = 5
        target = self
        self.action = #selector(handlePress)
        setLabel(title)
    }

    required init?(coder: NSCoder) { fatalError() }

    override var intrinsicContentSize: NSSize {
        let base = super.intrinsicContentSize
        return NSSize(width: base.width + 12, height: max(24, base.height + 8))
    }

    func setLabel(_ text: String) {
        self.title = text
        updateStyle()
        invalidateIntrinsicContentSize()
    }

    @objc private func handlePress() {
        onClick()
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden, isEnabled else { return nil }
        return super.hitTest(point) != nil ? self : nil
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways], owner: self)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) { hovered = true }
    override func mouseExited(with event: NSEvent) { hovered = false }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateStyle()
    }

    private func updateStyle() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = hovered ? NSColor.labelColor.withAlphaComponent(0.08).cgColor : NSColor.clear.cgColor
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 12, weight: .regular),
                .foregroundColor: hovered ? NSColor.labelColor : NSColor.secondaryLabelColor
            ]
            attributedTitle = NSAttributedString(string: title, attributes: attrs)
        }
    }
}

/// 弹层内紧凑单行外链按钮（保留 NSButton 键盘聚焦与辅助功能语义，悬停轻底色高亮）
final class PopoverLinkRow: NSButton {
    private let onClick: () -> Void
    private let titleLabel: NSTextField
    private let trailingLabel: NSTextField
    private var hovered = false { didSet { updateStyle() } }
    private var tracking: NSTrackingArea?

    init(title: String, trailingText: String, provider: MenuQuotaProvider, action: @escaping () -> Void) {
        self.onClick = action
        self.titleLabel = NSTextField(labelWithString: title)
        self.trailingLabel = NSTextField(labelWithString: trailingText)
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        isBordered = false
        setButtonType(.momentaryChange)
        focusRingType = .default
        self.title = ""
        setAccessibilityLabel("\(title)，\(trailingText)")
        wantsLayer = true
        layer?.cornerRadius = 6
        target = self
        self.action = #selector(handlePress)

        let iconView = NSImageView(image: QuotaBrandIcons.iconImage(for: provider, size: 13))
        iconView.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            iconView.widthAnchor.constraint(equalToConstant: 13),
            iconView.heightAnchor.constraint(equalToConstant: 13)
        ])

        titleLabel.font = .systemFont(ofSize: 12.5, weight: .medium)
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let leftGroup = NSStackView(views: [iconView, titleLabel])
        leftGroup.orientation = .horizontal
        leftGroup.alignment = .centerY
        leftGroup.spacing = 6
        leftGroup.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        trailingLabel.font = .systemFont(ofSize: 11.5, weight: .regular)
        trailingLabel.alignment = .right
        trailingLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        trailingLabel.setContentHuggingPriority(.required, for: .horizontal)

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        spacer.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let row = NSStackView(views: [leftGroup, spacer, trailingLabel])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 8
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 26),
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
            row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            row.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
        updateStyle()
    }

    required init?(coder: NSCoder) { fatalError() }

    @objc private func handlePress() {
        onClick()
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden, isEnabled else { return nil }
        return super.hitTest(point) != nil ? self : nil
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways], owner: self)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) { hovered = true }
    override func mouseExited(with event: NSEvent) { hovered = false }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateStyle()
    }

    private func updateStyle() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = hovered ? NSColor.labelColor.withAlphaComponent(0.06).cgColor : NSColor.clear.cgColor
            titleLabel.textColor = hovered ? .labelColor : .secondaryLabelColor
            trailingLabel.textColor = hovered ? .labelColor : .tertiaryLabelColor
        }
    }
}

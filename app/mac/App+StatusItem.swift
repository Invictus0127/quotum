import Carbon
import Cocoa
import ServiceManagement
import WebKit

extension App: NSMenuDelegate, NSPopoverDelegate {
    // MARK: 菜单栏实时额度与快捷控制
    // 顶部菜单栏直接显示实时剩余额度，单击展开克制清晰的进度条详情卡片，右键打开完整桌宠菜单。

    func setupStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.autosaveName = "CrossPetStatusItem"
        if let button = item.button {
            button.imagePosition = .imageOnly
            button.toolTip = "CrossPet 实时额度"
            button.target = self
            button.action = #selector(statusItemClicked(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }
        statusItem = item
        updateStatusBarButton()
    }

    @objc func statusItemClicked(_ sender: NSStatusBarButton) {
        let event = NSApp.currentEvent
        let fullMenu = event?.type == .rightMouseUp || event?.modifierFlags.contains(.control) == true
        if fullMenu {
            quotaPopover?.performClose(nil)
            refreshAntigravityQuota(.menuOpen)
            refreshCodexQuota(.tick)
            statusItem?.menu = buildStatusMenu(full: true)
            sender.performClick(nil)
            return
        }
        toggleQuotaPopover(relativeTo: sender)
    }

    /// 再次双击打开 App（已在运行）：弹出额度面板，而不是看起来「没反应」
    func handleReopenRequest() {
        guard let button = statusItem?.button else { return }
        if quotaPopover?.isShown == true { return }
        NSApp.activate(ignoringOtherApps: true)
        toggleQuotaPopover(relativeTo: button)
    }

    private func toggleQuotaPopover(relativeTo button: NSStatusBarButton) {
        if let popover = quotaPopover, popover.isShown {
            popover.performClose(nil)
            return
        }
        refreshAntigravityQuota(.menuOpen)
        refreshCodexQuota(.tick)

        let popover = ensureQuotaPopover()
        refreshQuotaPopover(force: true)
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        popover.contentViewController?.view.window?.makeKey()
    }

    func ensureQuotaPopover() -> NSPopover {
        if let popover = quotaPopover { return popover }
        let view = QuotaPopoverView(
            onTogglePet: { [weak self] in
                guard let self else { return }
                self.quotaPopover?.performClose(nil)
                if self.userHidden || self.hiddenForFullscreen {
                    self.bringToFront()
                } else {
                    self.toggleHidden()
                }
            },
            onOpenSettings: { [weak self] in
                guard let self else { return }
                self.quotaPopover?.performClose(nil)
                self.openSettings()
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

    func buildStatusMenu(full: Bool) -> NSMenu {
        let menu = NSMenu()
        menu.delegate = self
        if #available(macOS 14, *) {
            menu.addItem(.sectionHeader(title: "剩余额度"))
        } else {
            menu.addItem(withTitle: "剩余额度", action: nil, keyEquivalent: "")
        }
        let windows = enabledQuotaWindows()
        if windows.isEmpty {
            menu.addItem(withTitle: "尚未开启额度显示", action: nil, keyEquivalent: "")
        }
        for window in windows {
            let row = menu.addItem(withTitle: "", action: nil, keyEquivalent: "")
            row.identifier = NSUserInterfaceItemIdentifier(window.rawValue)
            row.title = window.title(for: menuQuotaReadings[window])
        }
        menu.addItem(.separator())
        add(menu, userHidden || hiddenForFullscreen ? "显示桌宠" : "将桌宠带到最前", #selector(bringToFront))
        if full {
            if characterIds.isEmpty { loadCharacters() }
            populatePetMenu(menu)
        } else {
            if !userHidden { add(menu, "隐藏桌宠", #selector(toggleHidden)) }
            add(menu, "设置…", #selector(openSettings))
        }
        return menu
    }

    func enabledQuotaWindows() -> [MenuQuotaWindow] {
        MenuQuotaWindow.allCases.filter { defaults.bool(forKey: $0.preference) }
    }

    /// 单个窗口更新入口（兼容测试与单来源回调）
    func updateMenuQuota(_ window: MenuQuotaWindow, remaining: Double?, resetsAt: Date? = nil, sampledAt: Date = Date(), stale: Bool = false, now: Date = Date()) {
        updateMenuQuotas([(window, remaining, resetsAt, sampledAt, stale)], now: now)
    }

    /// 批量提交多窗口更新，合并为一次状态栏与弹层重绘。
    func updateMenuQuotas(_ updates: [(window: MenuQuotaWindow, remaining: Double?, resetsAt: Date?, sampledAt: Date, stale: Bool)], now: Date = Date()) {
        for item in updates {
            let window = item.window
            if !defaults.bool(forKey: window.preference) {
                menuQuotaReadings[window] = nil
            } else if let remaining = item.remaining, remaining.isFinite, (0...1).contains(remaining) {
                let candidate = MenuQuotaReading(remaining: remaining, resetsAt: item.resetsAt, sampledAt: item.sampledAt, stale: item.stale)
                menuQuotaReadings[window] = candidate.rolledOver(now: now)
            } else if item.stale {
                // 本次没拿到：保留上次读数并标「上次确认」（过了重置时间则按满额继续显示），绝不清空成 --
                if var existing = menuQuotaReadings[window]?.rolledOver(now: now) {
                    existing.stale = true
                    menuQuotaReadings[window] = existing
                }
            } else {
                menuQuotaReadings[window] = nil
            }
            updateOpenQuotaRow(window, now: now)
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
        let summary = MenuQuotaWindow.statusBarSummary(readings: menuQuotaReadings, enabled: enabled, now: now)
        if let barImage = QuotaBrandIcons.statusBarImage(items: items) {
            button.image = barImage
            button.attributedTitle = NSAttributedString(string: "")
            button.imagePosition = .imageOnly
            button.toolTip = "剩余周额度：\(summary)"
            button.setAccessibilityLabel("剩余周额度 \(summary)")
        } else {
            // 尚无任何有效周额度或开关全关时兜底显示轻量占位图标，避免菜单栏入口不可见
            let symbolConfig = NSImage.SymbolConfiguration(pointSize: 12.5, weight: .medium)
            let fallback = NSImage(systemSymbolName: "pawprint.fill", accessibilityDescription: "CrossPet")?
                .withSymbolConfiguration(symbolConfig)
            fallback?.isTemplate = true
            button.image = fallback
            button.attributedTitle = NSAttributedString(string: "")
            button.imagePosition = .imageOnly
            button.toolTip = "CrossPet 实时额度"
            button.setAccessibilityLabel("CrossPet 实时额度")
        }
    }

    func refreshQuotaPopover(force: Bool = false, now: Date = Date()) {
        guard let view = quotaPopoverView else { return }
        guard force || quotaPopover?.isShown == true else { return }
        let enabled = enabledQuotaWindows()
        let petHidden = userHidden || hiddenForFullscreen
        view.update(windows: enabled,
                    readings: menuQuotaReadings,
                    petHidden: petHidden,
                    agySyncState: agySyncState,
                    agyNotReported: agyNotReportedWindows,
                    now: now)
        let fitting = view.fittingSize
        if fitting.width > 0, fitting.height > 0 {
            quotaPopover?.contentSize = NSSize(width: 288, height: fitting.height)
        }
    }

    func updateOpenQuotaRow(_ window: MenuQuotaWindow, now: Date = Date()) {
        guard let row = statusItem?.menu?.items.first(where: { $0.identifier?.rawValue == window.rawValue }) else { return }
        row.title = window.title(for: menuQuotaReadings[window], now: now)
    }

    /// 叫到最前面：在当前屏幕看不见（被拖出屏幕、换了显示器）就先回到右下角
    @objc func bringToFront() {
        userHidden = false
        ensurePetWindow()
        guard let panel else { return }
        let visible = NSScreen.screens.contains { $0.visibleFrame.intersects(panel.frame.insetBy(dx: 40, dy: 40)) }
        if !visible { resetPosition() }
        fullscreenOverride = true; hiddenForFullscreen = false   // 你主动叫她：全屏时也出来（切换空间 / 前台程序后再按规则收起来）
        panel.orderFrontRegardless()
        js("handleClick('pat')")
    }

    @discardableResult
    func add(_ menu: NSMenu, _ title: String, _ action: Selector) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        menu.addItem(item)
        return item
    }

    @objc func pat() { js("handleClick('pat')") }
    @objc func poke() { js("handleClick('poke')") }
    @objc func egg() { js("playEgg(true)") }
    @objc func askReset() { js("askReset()") }

    /// 右键「换角色」里点的那项：representedObject 是「角色|衣服」（衣服空 = 没有别的衣服，或原版）
    @objc func switchCharacter(_ sender: NSMenuItem) {
        guard let v = sender.representedObject as? String else { return }
        let parts = v.split(separator: "|", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
        guard let id = parts.first, characterIds.contains(id) else { return }
        let skin = parts.count > 1 ? parts[1] : ""
        if skinChoices[id]?.isEmpty == false {
            guard skin.isEmpty || skinChoices[id]?.contains(where: { $0.id == skin }) == true else { return }
            wear(id, skin)
            switchTo(id, why: "skin", via: skin)
        } else {
            switchTo(id, why: "manual", via: "menu")
        }
        pushSettings()
    }

    /// 换衣服（皮肤）：记下来，重新载入立绘；正在显示的就是她的话马上换上
    func wear(_ id: String, _ skin: String) {
        var skins = defaults.dictionary(forKey: "skins") as? [String: String] ?? [:]
        guard (skins[id] ?? "") != skin else { return }
        if skin.isEmpty { skins.removeValue(forKey: id) } else { skins[id] = skin }
        defaults.set(skins, forKey: "skins")
        loadCharacters()
        js("refreshLook(\(quote(id)))")
        companionsJS("refreshLook(\(quote(id)))")   // 额外那只是这个角色：也换上
        pushSettings()   // 设置页开着（角色页的衣服卡）时高亮跟着变：按时段自动换衣服也走这里
    }

    @objc func rename() {
        guard let id = currentId ?? characterIds.first else { return }
        let alert = NSAlert()
        alert.messageText = "给 \(displayNames[id] ?? id) 改名"
        alert.informativeText = "留空则恢复默认名字。"
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 220, height: 24))
        field.stringValue = displayNames[id] ?? ""
        alert.accessoryView = field
        alert.addButton(withTitle: "好")
        alert.addButton(withTitle: "取消")
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        var names = defaults.dictionary(forKey: "names") as? [String: String] ?? [:]
        let value = field.stringValue.trimmingCharacters(in: .whitespaces)
        if value.isEmpty { names.removeValue(forKey: id) } else { names[id] = value }
        defaults.set(names, forKey: "names")
        loadCharacters()
        js("setName(\(quote(id)), \(quote(displayNames[id] ?? id)))")
        companionsJS("setName(\(quote(id)), \(quote(displayNames[id] ?? id)))")
    }

    @objc func toggleAntigravityQuota() {
        let on = !defaults.bool(forKey: "agyQuota")
        defaults.set(on, forKey: "agyQuota")
        agyRequestGen &+= 1
        agyConsecutiveFailures = 0
        agyNextRetryAt = .distantPast
        agyNotReportedWindows.removeAll()
        if on {
            agySyncState = .idle
            updateStatusBarButton()
            refreshAntigravityQuota(.now)
        } else {
            agyPendingFollowUpWhy = nil
            agySyncState = .idle
            lastAgyRawQuota = nil
            agyVerifiedIdentity = nil
            hasPowertoolsLastScope = false
            powertoolsLastScope = nil
            updateMenuQuotas([
                (.geminiFiveHour, nil, nil, Date(), false),
                (.geminiWeekly, nil, nil, Date(), false),
                (.claudeFiveHour, nil, nil, Date(), false),
                (.claudeWeekly, nil, nil, Date(), false)
            ])
            quotaJS("gemini", "setQuota('gemini', null)")
        }
    }

    /// 背景光晕：auto（跟着系统深浅色，深色模式下关）/ on / off
    var auraMode: String { defaults.string(forKey: "auraMode") ?? "auto" }
    @objc func setAura(_ sender: NSMenuItem) {
        guard let mode = sender.representedObject as? String else { return }
        defaults.set(mode, forKey: "auraMode")
        js("setAuraMode(\(quote(mode)))")
        companionsJS("setAuraMode(\(quote(mode)))")
    }

    @objc func toggleGPTQuota() {
        let on = !defaults.bool(forKey: "gptQuota")
        defaults.set(on, forKey: "gptQuota")
        codexRequestGen &+= 1
        if on {
            updateStatusBarButton()
            if codexInFlight {
                codexPendingFollowUp = true
            } else {
                refreshCodexQuota(.now)
            }
        } else {
            codexPendingFollowUp = false
            updateMenuQuotas([
                (.codexFiveHour, nil, nil, Date(), false),
                (.codexWeekly, nil, nil, Date(), false)
            ])
            quotaJS("gpt", defaults.string(forKey: "sub2QuotaHost") != nil ? "setQuota('gpt', null)" : "setCodexQuota(null)")
        }
    }

    @objc func toggleLogin() {
        do {
            if SMAppService.mainApp.status == .enabled { try SMAppService.mainApp.unregister() }
            else { try SMAppService.mainApp.register() }
        } catch {
            let alert = NSAlert()
            alert.messageText = "设置失败"
            alert.informativeText = "请把 CrossPet.app 放进「应用程序」文件夹后再试。\n\(error.localizedDescription)"
            alert.runModal()
        }
    }

    @objc func openCharacters() { NSWorkspace.shared.open(charactersDir) }
    @objc func reload() { web?.reload() }
    @objc func resetPosition() {
        undock()
        guard let panel, let screen = NSScreen.main?.visibleFrame else { return }
        panel.setFrameOrigin(NSPoint(x: screen.maxX - panel.frame.width - 40, y: screen.minY + 100))
        defaults.removeObject(forKey: "origin")
    }
}

// MARK: 极简实时额度卡片（原生按钮语义与深浅色自适应，无手动刷新按钮）

final class QuotaPopoverView: NSView {
    private let headerTitle = NSTextField(labelWithString: "剩余额度")
    private let liveDot = NSView()
    private var liveDotColor: NSColor = .tertiaryLabelColor
    let freshnessLabel = NSTextField(labelWithString: "自动同步中")
    private let rowsStack = NSStackView()
    private let emptyLabel = NSTextField(labelWithString: "尚未开启额度显示")
    private let divider = NSView()
    let togglePetButton: HoverActionButton
    let settingsButton: HoverActionButton

    init(onTogglePet: @escaping () -> Void, onOpenSettings: @escaping () -> Void) {
        self.togglePetButton = HoverActionButton(title: "显示桌宠", action: onTogglePet)
        self.settingsButton = HoverActionButton(title: "设置…", action: onOpenSettings)
        super.init(frame: NSRect(x: 0, y: 0, width: 288, height: 220))
        setupLayout()
    }

    required init?(coder: NSCoder) { fatalError() }

    private func setupLayout() {
        translatesAutoresizingMaskIntoConstraints = false
        widthAnchor.constraint(equalToConstant: 288).isActive = true

        headerTitle.font = .systemFont(ofSize: 12, weight: .semibold)
        headerTitle.textColor = .secondaryLabelColor

        liveDot.translatesAutoresizingMaskIntoConstraints = false
        liveDot.wantsLayer = true
        liveDot.layer?.cornerRadius = 3
        NSLayoutConstraint.activate([
            liveDot.widthAnchor.constraint(equalToConstant: 6),
            liveDot.heightAnchor.constraint(equalToConstant: 6)
        ])

        freshnessLabel.font = .systemFont(ofSize: 11, weight: .regular)
        freshnessLabel.textColor = .tertiaryLabelColor

        let statusGroup = NSStackView(views: [liveDot, freshnessLabel])
        statusGroup.orientation = .horizontal
        statusGroup.alignment = .centerY
        statusGroup.spacing = 5

        let header = NSStackView(views: [headerTitle, NSView(), statusGroup])
        header.orientation = .horizontal
        header.alignment = .centerY
        header.translatesAutoresizingMaskIntoConstraints = false

        rowsStack.orientation = .vertical
        rowsStack.alignment = .leading
        rowsStack.spacing = 10
        rowsStack.translatesAutoresizingMaskIntoConstraints = false

        emptyLabel.font = .systemFont(ofSize: 12.5, weight: .regular)
        emptyLabel.textColor = .secondaryLabelColor

        divider.translatesAutoresizingMaskIntoConstraints = false
        divider.wantsLayer = true
        divider.heightAnchor.constraint(equalToConstant: 1).isActive = true

        let footer = NSStackView(views: [togglePetButton, NSView(), settingsButton])
        footer.orientation = .horizontal
        footer.alignment = .centerY
        footer.translatesAutoresizingMaskIntoConstraints = false

        let root = NSStackView(views: [header, rowsStack, divider, footer])
        root.orientation = .vertical
        root.alignment = .leading
        root.spacing = 11
        root.setCustomSpacing(13, after: header)
        root.setCustomSpacing(12, after: rowsStack)
        root.setCustomSpacing(7, after: divider)
        root.translatesAutoresizingMaskIntoConstraints = false
        addSubview(root)

        NSLayoutConstraint.activate([
            root.topAnchor.constraint(equalTo: topAnchor, constant: 13),
            root.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -9),
            root.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            root.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
            header.widthAnchor.constraint(equalTo: root.widthAnchor),
            rowsStack.widthAnchor.constraint(equalTo: root.widthAnchor),
            divider.widthAnchor.constraint(equalTo: root.widthAnchor),
            footer.widthAnchor.constraint(equalTo: root.widthAnchor)
        ])
        refreshAppearanceColors()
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
                petHidden: Bool,
                agySyncState: App.AgySyncState,
                agyNotReported: Set<MenuQuotaWindow> = [],
                now: Date = Date()) {
        for v in rowsStack.arrangedSubviews {
            rowsStack.removeArrangedSubview(v)
            v.removeFromSuperview()
        }
        if windows.isEmpty {
            rowsStack.addArrangedSubview(emptyLabel)
        } else {
            var addedAgyGroup = false
            for window in windows {
                if !window.isAntigravity && addedAgyGroup {
                    let sep = PopoverGroupSeparator()
                    rowsStack.addArrangedSubview(sep)
                    sep.widthAnchor.constraint(equalTo: rowsStack.widthAnchor).isActive = true
                }
                if window.isAntigravity { addedAgyGroup = true }
                let row = QuotaRowView(window: window,
                                       reading: readings[window],
                                       agySyncState: agySyncState,
                                       notReported: agyNotReported.contains(window),
                                       now: now)
                rowsStack.addArrangedSubview(row)
                row.widthAnchor.constraint(equalTo: rowsStack.widthAnchor).isActive = true
            }
        }

        let validReadings = windows.compactMap { w -> MenuQuotaReading? in
            guard let r = readings[w]?.rolledOver(now: now) else { return nil }
            return r
        }
        let freshReadings = validReadings.filter { !$0.stale }
        let staleReadings = validReadings.filter { $0.stale }
        let missingCount = windows.count - validReadings.count
        // 只开了 GPT 时，不拿 Antigravity 的同步状态写文案
        let syncState: App.AgySyncState = windows.contains(where: { $0.isAntigravity }) ? agySyncState : .idle

        if !windows.isEmpty && missingCount == 0 && staleReadings.isEmpty {
            liveDotColor = .systemGreen
            // 取最旧的那条：只要有一项不是刚更新的，就不显示「刚刚更新」
            let oldestSample = freshReadings.map(\.sampledAt).min() ?? now
            let secs = max(0, Int(now.timeIntervalSince(oldestSample)))
            if secs < 45 { freshnessLabel.stringValue = "刚刚更新" }
            else if secs < 3600 { freshnessLabel.stringValue = "\(max(1, secs / 60)) 分钟前" }
            else { freshnessLabel.stringValue = "\(secs / 3600) 小时前" }
        } else if validReadings.isEmpty {
            switch syncState {
            case .syncing:
                liveDotColor = .tertiaryLabelColor
                freshnessLabel.stringValue = "自动同步中"
            case .failed:
                liveDotColor = .systemOrange
                freshnessLabel.stringValue = "同步超时，稍后重试"
            case .accountUnknown:
                liveDotColor = .systemOrange
                freshnessLabel.stringValue = "正在确认当前账号"
            case .binaryMissing:
                liveDotColor = .systemOrange
                freshnessLabel.stringValue = "未找到命令行"
            case .idle, .ok:
                liveDotColor = .tertiaryLabelColor
                freshnessLabel.stringValue = "等待同步"
            }
        } else if missingCount > 0 {
            liveDotColor = .systemOrange
            switch syncState {
            case .syncing: freshnessLabel.stringValue = "部分窗口同步中"
            case .failed: freshnessLabel.stringValue = "部分同步超时，稍后重试"
            case .accountUnknown: freshnessLabel.stringValue = "正在确认当前账号"
            default: freshnessLabel.stringValue = "部分窗口待同步"
            }
        } else if !freshReadings.isEmpty && !staleReadings.isEmpty {
            liveDotColor = .systemOrange
            freshnessLabel.stringValue = "部分沿用上次"
        } else {
            liveDotColor = .systemOrange
            freshnessLabel.stringValue = "沿用上次读数"
        }
        refreshAppearanceColors()

        togglePetButton.setLabel(petHidden ? "显示桌宠" : "隐藏桌宠")
        needsLayout = true
        layoutSubtreeIfNeeded()
    }
}

private final class QuotaRowView: NSView {
    private let progressBar = QuotaProgressBar()

    init(window: MenuQuotaWindow, reading: MenuQuotaReading?, agySyncState: App.AgySyncState, notReported: Bool, now: Date) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false

        let reading = reading?.rolledOver(now: now)
        let percent = window.percent(for: reading, now: now)
        let isStale = reading?.stale == true

        let iconView = NSImageView(image: QuotaBrandIcons.iconImage(for: window.provider, size: 14))
        iconView.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            iconView.widthAnchor.constraint(equalToConstant: 14),
            iconView.heightAnchor.constraint(equalToConstant: 14)
        ])

        let titleLabel = NSTextField(labelWithString: window.rawValue)
        titleLabel.font = .systemFont(ofSize: 13, weight: .medium)
        titleLabel.textColor = .labelColor

        let leftGroup = NSStackView(views: [iconView, titleLabel])
        leftGroup.orientation = .horizontal
        leftGroup.alignment = .centerY
        leftGroup.spacing = 6

        let valueLabel = NSTextField(labelWithString: percent.map { "\($0)%" } ?? "--")
        valueLabel.font = .monospacedDigitSystemFont(ofSize: 13.5, weight: .semibold)
        valueLabel.textColor = percent != nil ? .labelColor : .tertiaryLabelColor

        let topRow = NSStackView(views: [leftGroup, NSView(), valueLabel])
        topRow.orientation = .horizontal
        topRow.alignment = .centerY

        let fillColor: NSColor = percent != nil ? QuotaBrandIcons.brandColor(for: window.provider) : .clear
        progressBar.configure(fraction: percent.map { Double($0) / 100.0 } ?? 0, fillColor: fillColor)

        let subtitleText: String
        if let pct = percent {
            let resetDesc = window.resetDescription(for: reading, now: now)
            if isStale, let reading {
                let confirmedAt = App.hm(reading.sampledAt)
                if notReported {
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
        } else if window.isAntigravity {
            switch agySyncState {
            case .binaryMissing: subtitleText = "未找到 Antigravity 命令行"
            case .accountUnknown: subtitleText = "正在确认当前账号…"
            case .failed(let msg): subtitleText = "\(msg)，稍后重试"
            case .ok: subtitleText = notReported ? "本次未返回该窗口" : "等待同步"
            case .syncing: subtitleText = "正在同步…"
            case .idle: subtitleText = "等待同步"
            }
        } else {
            subtitleText = "正在同步…"
        }

        let subLabel = NSTextField(labelWithString: subtitleText)
        subLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        subLabel.textColor = .secondaryLabelColor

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
            progressBar.widthAnchor.constraint(equalTo: stack.widthAnchor)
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
        return NSSize(width: base.width + 14, height: max(24, base.height + 8))
    }

    func setLabel(_ text: String) {
        self.title = text
        updateStyle()
        invalidateIntrinsicContentSize()
    }

    @objc private func handlePress() {
        onClick()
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

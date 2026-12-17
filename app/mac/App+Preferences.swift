import Cocoa
import ServiceManagement

extension App {
    /// 打开纯原生「偏好设置」窗口（单例复用，重复打开直接前置激活不重复创建；窗口已打开时不覆盖未保存草稿）。
    @objc func openPreferences() {
        Self.installMainMenuIfNeeded()
        if preferencesController == nil {
            preferencesController = PreferencesWindowController(app: self)
        } else if preferencesController?.window?.isVisible != true {
            preferencesController?.reloadFromDefaults()
        } else {
            preferencesController?.syncTogglesFromDefaults()
        }
        NSApp.activate(ignoringOtherApps: true)
        preferencesController?.showWindow(nil)
        preferencesController?.window?.makeKeyAndOrderFront(nil)
    }

    func syncPreferencesWindow() {
        // 仅同步开关状态，绝不清空用户尚未点保存的主机/端口/用户名输入草稿或模式选择
        preferencesController?.syncTogglesFromDefaults()
    }

    /// 供偏好设置保存与单元测试调用的远端服务配置校验与持久化入口。
    @discardableResult
    func saveGptPreferences(mode: GptSourceMode,
                            hostInput: String,
                            portInput: String,
                            userInput: String,
                            store: UserDefaults = defaults,
                            triggerRefresh: Bool = true) -> String? {
        let host = hostInput.trimmingCharacters(in: .whitespacesAndNewlines)
        let port = portInput.trimmingCharacters(in: .whitespacesAndNewlines)
        let user = userInput.trimmingCharacters(in: .whitespacesAndNewlines)

        if !host.isEmpty && Sub2WeeklyQuota.validatedHost(host) == nil {
            return "主机地址格式不正确，仅支持字母、数字及 . _ : -，且不能以 - 开头"
        }
        if !Sub2WeeklyQuota.isValidPortInput(port) {
            return "端口需填写 1 到 65535 之间的数字，或留空沿用本机配置"
        }
        if !Sub2WeeklyQuota.isValidUserInput(user) {
            return "登录用户格式不正确，仅支持字母、数字及 . _ -，且不能以 - 开头"
        }

        store.set(mode.rawValue, forKey: "gptQuotaSourceMode")
        if host.isEmpty { store.removeObject(forKey: "sub2QuotaHost") }
        else { store.set(host, forKey: "sub2QuotaHost") }

        if port.isEmpty { store.removeObject(forKey: "sub2QuotaPort") }
        else { store.set(port, forKey: "sub2QuotaPort") }

        if user.isEmpty { store.removeObject(forKey: "sub2QuotaUser") }
        else { store.set(user, forKey: "sub2QuotaUser") }

        // 切换数据源或远端目标时递增代次，丢弃旧在途回调，并恢复新通道缓存
        codexRequestGen &+= 1
        codexActiveInFlightGen = nil
        codexPendingFollowUp = false
        sub2Pending.removeAll()
        sub2PendingFiveHour.removeAll()
        sub2ActiveAccountId.removeAll()
        codexLast = nil
        codexNote = ""
        codexExtraReadings = []
        gptSyncState = .idle

        updateMenuQuotas([
            (.codexFiveHour, nil, nil, Date(), false),
            (.codexWeekly, nil, nil, Date(), false)
        ])
        restoreCachedGptQuota(store: store)
        if triggerRefresh && MenuQuotaWindow.codexWeekly.isEnabled(in: store) {
            refreshCodexQuota(.now)
        }
        return nil
    }
}

// MARK: 纯原生 AppKit 偏好设置窗口

final class PreferencesWindowController: NSWindowController {
    private weak var app: App?

    let geminiCheckbox = NSButton(checkboxWithTitle: "Gemini 额度", target: nil, action: nil)
    let claudeCheckbox = NSButton(checkboxWithTitle: "Claude 额度", target: nil, action: nil)
    let gptCheckbox = NSButton(checkboxWithTitle: "GPT 额度", target: nil, action: nil)

    let sourcePopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let sourceHintLabel = NSTextField(wrappingLabelWithString: "")

    let hostField = NSTextField(string: "")
    let portField = NSTextField(string: "")
    let userField = NSTextField(string: "")
    let statusLabel = NSTextField(wrappingLabelWithString: "")
    private let clearRemoteButton = NSButton(title: "清空远端配置", target: nil, action: nil)
    private let saveButton = NSButton(title: "保存并刷新", target: nil, action: nil)

    private let loginCheckbox = NSButton(checkboxWithTitle: "开机自动启动", target: nil, action: nil)

    init(app: App) {
        self.app = app
        App.installMainMenuIfNeeded()
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 460, height: 470),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        win.title = "CrossPet 偏好设置"
        win.isReleasedWhenClosed = false
        win.center()
        super.init(window: win)
        setupUI()
        reloadFromDefaults()
    }

    required init?(coder: NSCoder) { fatalError() }

    private func setupUI() {
        guard let contentView = window?.contentView else { return }

        // 1. 平台显示卡片
        geminiCheckbox.target = self
        geminiCheckbox.action = #selector(platformToggleChanged(_:))
        claudeCheckbox.target = self
        claudeCheckbox.action = #selector(platformToggleChanged(_:))
        gptCheckbox.target = self
        gptCheckbox.action = #selector(platformToggleChanged(_:))

        let platformRow = NSStackView(views: [geminiCheckbox, claudeCheckbox, gptCheckbox])
        platformRow.orientation = .horizontal
        platformRow.alignment = .centerY
        platformRow.spacing = 22
        let platformCard = makeSectionCard(title: "平台显示", content: platformRow)

        // 2. GPT 额度来源与远端服务配置卡片
        for mode in GptSourceMode.allCases {
            sourcePopup.addItem(withTitle: mode.displayName)
            sourcePopup.lastItem?.representedObject = mode.rawValue
        }
        sourcePopup.target = self
        sourcePopup.action = #selector(sourceModeChanged(_:))

        sourceHintLabel.font = .systemFont(ofSize: 11.5)
        sourceHintLabel.textColor = .secondaryLabelColor

        hostField.placeholderString = "服务器别名、域名或地址（如 my-vps）"
        portField.placeholderString = "留空沿用本机 SSH 配置"
        userField.placeholderString = "留空沿用本机 SSH 配置"
        for field in [hostField, portField, userField] {
            field.font = .systemFont(ofSize: 12.5)
            field.usesSingleLineMode = true
            field.lineBreakMode = .byTruncatingTail
        }

        let formGrid = NSGridView(views: [
            [makeFieldLabel("主机地址"), hostField],
            [makeFieldLabel("端口（可选）"), portField],
            [makeFieldLabel("登录用户（可选）"), userField]
        ])
        formGrid.rowSpacing = 8
        formGrid.columnSpacing = 12
        formGrid.column(at: 0).xPlacement = .trailing
        formGrid.column(at: 0).width = 98
        formGrid.column(at: 1).xPlacement = .fill
        formGrid.translatesAutoresizingMaskIntoConstraints = false

        statusLabel.font = .systemFont(ofSize: 11.5)
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.stringValue = ""

        clearRemoteButton.bezelStyle = .rounded
        clearRemoteButton.target = self
        clearRemoteButton.action = #selector(clearRemoteTapped)

        saveButton.bezelStyle = .rounded
        saveButton.keyEquivalent = "\r"
        saveButton.target = self
        saveButton.action = #selector(saveAndRefreshTapped)

        let actionRow = NSStackView(views: [clearRemoteButton, NSView(), saveButton])
        actionRow.orientation = .horizontal
        actionRow.alignment = .centerY

        let gptStack = NSStackView(views: [sourcePopup, sourceHintLabel, formGrid, statusLabel, actionRow])
        gptStack.orientation = .vertical
        gptStack.alignment = .leading
        gptStack.spacing = 10
        gptStack.setCustomSpacing(6, after: sourcePopup)
        gptStack.setCustomSpacing(8, after: formGrid)
        gptStack.translatesAutoresizingMaskIntoConstraints = false

        let gptCard = makeSectionCard(title: "GPT 额度来源与远端服务", content: gptStack)

        // 3. 通用卡片
        loginCheckbox.target = self
        loginCheckbox.action = #selector(loginToggleChanged)
        let generalCard = makeSectionCard(title: "通用", content: loginCheckbox)

        let root = NSStackView(views: [platformCard, gptCard, generalCard])
        root.orientation = .vertical
        root.alignment = .leading
        root.spacing = 14
        root.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(root)

        NSLayoutConstraint.activate([
            root.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 18),
            root.bottomAnchor.constraint(lessThanOrEqualTo: contentView.bottomAnchor, constant: -18),
            root.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 18),
            root.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -18),
            platformCard.widthAnchor.constraint(equalTo: root.widthAnchor),
            gptCard.widthAnchor.constraint(equalTo: root.widthAnchor),
            generalCard.widthAnchor.constraint(equalTo: root.widthAnchor),
            sourcePopup.widthAnchor.constraint(equalTo: gptStack.widthAnchor),
            sourceHintLabel.widthAnchor.constraint(equalTo: gptStack.widthAnchor),
            formGrid.widthAnchor.constraint(equalTo: gptStack.widthAnchor),
            statusLabel.widthAnchor.constraint(equalTo: gptStack.widthAnchor),
            actionRow.widthAnchor.constraint(equalTo: gptStack.widthAnchor)
        ])

        contentView.layoutSubtreeIfNeeded()
        let fit = root.fittingSize
        if fit.height > 0 {
            window?.setContentSize(NSSize(width: 460, height: fit.height + 36))
        }
    }

    private func makeFieldLabel(_ text: String) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.font = .systemFont(ofSize: 12.5, weight: .regular)
        label.textColor = .secondaryLabelColor
        label.alignment = .right
        return label
    }

    private func makeSectionCard(title: String, content: NSView) -> NSView {
        let box = NSBox()
        box.boxType = .custom
        box.cornerRadius = 8
        box.borderWidth = 1
        box.borderColor = NSColor.separatorColor.withAlphaComponent(0.55)
        box.fillColor = NSColor.controlBackgroundColor.withAlphaComponent(0.55)
        box.contentViewMargins = NSSize(width: 14, height: 12)
        box.translatesAutoresizingMaskIntoConstraints = false

        let heading = NSTextField(labelWithString: title)
        heading.font = .systemFont(ofSize: 12, weight: .semibold)
        heading.textColor = .secondaryLabelColor

        let stack = NSStackView(views: [heading, content])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.translatesAutoresizingMaskIntoConstraints = false

        if let boxContent = box.contentView {
            boxContent.addSubview(stack)
            NSLayoutConstraint.activate([
                stack.topAnchor.constraint(equalTo: boxContent.topAnchor),
                stack.bottomAnchor.constraint(equalTo: boxContent.bottomAnchor),
                stack.leadingAnchor.constraint(equalTo: boxContent.leadingAnchor),
                stack.trailingAnchor.constraint(equalTo: boxContent.trailingAnchor),
                content.widthAnchor.constraint(lessThanOrEqualTo: stack.widthAnchor)
            ])
            if content is NSStackView {
                content.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
            }
        }
        return box
    }

    func syncTogglesFromDefaults() {
        guard let app else { return }
        geminiCheckbox.state = app.geminiQuotaEnabled ? .on : .off
        claudeCheckbox.state = app.claudeQuotaEnabled ? .on : .off
        gptCheckbox.state = app.gptQuotaEnabled ? .on : .off
        loginCheckbox.state = SMAppService.mainApp.status == .enabled ? .on : .off
    }

    func reloadFromDefaults() {
        syncTogglesFromDefaults()
        let mode = GptSourceMode.current()
        if let idx = GptSourceMode.allCases.firstIndex(of: mode) {
            sourcePopup.selectItem(at: idx)
        }
        hostField.stringValue = defaults.string(forKey: "sub2QuotaHost") ?? ""
        portField.stringValue = defaults.string(forKey: "sub2QuotaPort") ?? ""
        userField.stringValue = defaults.string(forKey: "sub2QuotaUser") ?? ""
        updateSourceModeHint(mode)
    }

    private func selectedMode() -> GptSourceMode {
        let idx = sourcePopup.indexOfSelectedItem
        if idx >= 0, idx < GptSourceMode.allCases.count {
            return GptSourceMode.allCases[idx]
        }
        return .auto
    }

    private func updateSourceModeHint(_ mode: GptSourceMode) {
        let remoteActive = (mode != .codex)
        for field in [hostField, portField, userField] {
            field.isEnabled = remoteActive
        }
        switch mode {
        case .auto:
            sourceHintLabel.stringValue = "填写远端主机后优先查询远端服务；清空主机后自动回退到本机 Codex。"
        case .sub2:
            sourceHintLabel.stringValue = "仅从远端服务读取；端口与登录用户留空时自动沿用本机免密配置。"
        case .codex:
            sourceHintLabel.stringValue = "仅使用本机 Codex 登录态查询，下方远端配置暂不生效。"
        }
    }

    @objc private func platformToggleChanged(_ sender: NSButton) {
        guard let app else { return }
        let on = sender.state == .on
        if sender === geminiCheckbox {
            app.setGeminiQuota(on)
        } else if sender === claudeCheckbox {
            app.setClaudeQuota(on)
        } else if sender === gptCheckbox {
            app.setGPTQuota(on)
        }
    }

    @objc private func sourceModeChanged(_ sender: NSPopUpButton) {
        let mode = selectedMode()
        updateSourceModeHint(mode)
        statusLabel.stringValue = ""
    }

    @objc private func clearRemoteTapped() {
        hostField.stringValue = ""
        portField.stringValue = ""
        userField.stringValue = ""
        if selectedMode() == .sub2, let idx = GptSourceMode.allCases.firstIndex(of: .auto) {
            sourcePopup.selectItem(at: idx)
            updateSourceModeHint(.auto)
        }
        saveAndRefreshTapped()
    }

    @objc func saveAndRefreshTapped() {
        guard let app else { return }
        let mode = selectedMode()
        if let err = app.saveGptPreferences(
            mode: mode,
            hostInput: hostField.stringValue,
            portInput: portField.stringValue,
            userInput: userField.stringValue
        ) {
            statusLabel.textColor = .systemRed
            statusLabel.stringValue = err
        } else {
            statusLabel.textColor = .secondaryLabelColor
            statusLabel.stringValue = app.gptQuotaEnabled ? "已保存，正在刷新额度…" : "已保存"
        }
    }

    @objc private func loginToggleChanged() {
        app?.toggleLogin()
        loginCheckbox.state = SMAppService.mainApp.status == .enabled ? .on : .off
    }
}

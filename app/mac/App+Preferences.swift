import Cocoa
import ServiceManagement

extension App {
    /// 打开纯原生「偏好设置」窗口（单例复用，重复打开直接前置激活不重复创建）。
    @objc func openPreferences() {
        Self.installMainMenuIfNeeded()
        if preferencesController == nil {
            preferencesController = PreferencesWindowController(app: self)
        } else {
            preferencesController?.syncTogglesFromDefaults()
        }
        NSApp.activate(ignoringOtherApps: true)
        preferencesController?.showWindow(nil)
        preferencesController?.window?.makeKeyAndOrderFront(nil)
    }

    func syncPreferencesWindow() {
        preferencesController?.syncTogglesFromDefaults()
    }
}

// MARK: 纯原生极简偏好设置窗口（仅保留三家平台开关与开机自启，即点即生效）

final class PreferencesWindowController: NSWindowController {
    private weak var app: App?

    let geminiCheckbox = NSButton(checkboxWithTitle: "Gemini 额度", target: nil, action: nil)
    let claudeCheckbox = NSButton(checkboxWithTitle: "Claude 额度", target: nil, action: nil)
    let gptCheckbox = NSButton(checkboxWithTitle: "GPT 额度", target: nil, action: nil)
    let loginCheckbox = NSButton(checkboxWithTitle: "开机自动启动", target: nil, action: nil)

    init(app: App) {
        self.app = app
        App.installMainMenuIfNeeded()
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 360, height: 240),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        win.title = "Quotum 偏好设置"
        win.isReleasedWhenClosed = false
        win.center()
        super.init(window: win)
        setupUI()
        syncTogglesFromDefaults()
    }

    required init?(coder: NSCoder) { fatalError() }

    private func setupUI() {
        guard let contentView = window?.contentView else { return }

        geminiCheckbox.target = self
        geminiCheckbox.action = #selector(platformToggleChanged(_:))
        claudeCheckbox.target = self
        claudeCheckbox.action = #selector(platformToggleChanged(_:))
        gptCheckbox.target = self
        gptCheckbox.action = #selector(platformToggleChanged(_:))

        let platformHint = NSTextField(wrappingLabelWithString: "Gemini 与 Claude 通过本机 Antigravity 同步，GPT 通过本机 Codex 登录态同步。")
        platformHint.font = .systemFont(ofSize: 11.5)
        platformHint.textColor = .secondaryLabelColor

        let checkboxRow = NSStackView(views: [geminiCheckbox, claudeCheckbox, gptCheckbox])
        checkboxRow.orientation = .horizontal
        checkboxRow.alignment = .centerY
        checkboxRow.spacing = 20

        let platformStack = NSStackView(views: [checkboxRow, platformHint])
        platformStack.orientation = .vertical
        platformStack.alignment = .leading
        platformStack.spacing = 8
        platformStack.translatesAutoresizingMaskIntoConstraints = false
        platformHint.widthAnchor.constraint(equalTo: platformStack.widthAnchor).isActive = true

        let platformCard = makeSectionCard(title: "平台显示", content: platformStack)

        loginCheckbox.target = self
        loginCheckbox.action = #selector(loginToggleChanged)
        let generalCard = makeSectionCard(title: "通用", content: loginCheckbox)

        let root = NSStackView(views: [platformCard, generalCard])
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
            generalCard.widthAnchor.constraint(equalTo: root.widthAnchor)
        ])

        contentView.layoutSubtreeIfNeeded()
        let fit = root.fittingSize
        if fit.height > 0 {
            window?.setContentSize(NSSize(width: 360, height: fit.height + 36))
        }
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

    @objc private func loginToggleChanged() {
        app?.toggleLogin()
        loginCheckbox.state = SMAppService.mainApp.status == .enabled ? .on : .off
    }
}

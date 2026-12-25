# 更新记录

## 2.1.0 · 对齐 CodexBar 修复额度失真与弹窗裁切，并彻底移除 Sub2API（2026-12-25）

- **彻底移除 Sub2API 远端通道**：GPT 额度全面精简为仅读取本机 `codex app-server` 登录态，移除全部 SSH/PostgreSQL 查询代码与远端配置表单，启动时自动清理历史残留的 `sub2*` 配置键，「偏好设置」窗口精简为纯粹的平台开关与开机自启。
- **修复 Gemini 周额度回升后卡在 `1%` 的问题**：`PowertoolsQuotaCache` 新增 `quota-snapshots.json` 快照读取，并在解析 `quota-samples.json` 时对齐官方 `lastRecordedFraction` 逻辑优先读取 `curve.last` 实时曲线（而非只降不升的 `checkpoints`），解决加入家庭组扩容或周期内额度回升后仍显示历史最低点的问题。
- **修复周额度耗尽（`0%`）时 5 小时窗口误显 `100% 当前满额` 的问题**：参考 GitHub 开源项目 [`steipete/CodexBar`](https://github.com/steipete/CodexBar)（`AntigravityStatusProbe`），严格识别上游 `disabled: true` 标记与周限额封顶语义（`blockedByWeeklyLimit`），当本周额度耗尽时 5 小时窗口诚实显示 `0% · 本周额度已用尽`，并切换至更轻量的官方直连命令 `agy usage --json`（自动兼容旧版回退）。
- **修复 macOS 26 弹窗右侧文字贴边裁切与打开刷新滞后**：`QuotaPopoverView` 改为标准 `NSPopover` 容器 `autoresizingMask` + `safeAreaLayoutGuide` 对称边距布局并锁定右侧百分比抗压缩优先级，消除 `%` 与状态文字右侧被切问题；点开菜单栏卡片时对超过节流阈值的本地 Codex 与 Antigravity 立即触发静默刷新。

## 2.0.0 · 正式更名为 Quotum，独立演进为纯原生 macOS 菜单栏 AI 额度工具（2026-12-23）

- **品牌与标识焕新**：项目正式更名为 **Quotum**（`Quotum.app`，Bundle ID `io.github.quotum`），配套全新极简苹果风三色 Q 形仪表盘原生图标，支持旧版开关平滑迁移。
- **纯原生菜单栏架构**：移除桌宠立绘、WebKit / Carbon 依赖、Windows 外壳与旧文档素材，仅链接 `Cocoa` 与 `ServiceManagement`，打包为轻量 Universal 二进制。

---

*早期 1.x 版本历史源自上游 CrossPet 桌宠项目，完整提交记录保留于 Git 历史中。*

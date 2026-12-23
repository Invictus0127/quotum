# 更新记录

## 2.0.0 · 正式更名为 Quotum，独立演进为纯原生 macOS 菜单栏 AI 额度工具（2026-12-23）

- **品牌与标识焕新**：项目正式由原桌宠改造版更名为 **Quotum**（`Quotum.app`，Bundle ID `io.github.quotum`），配套全新绘制的极简苹果风三色 Q 形仪表盘原生图标；首次启动自动一次性白名单迁移旧版 `io.github.crosspet` 平台开关与 GPT 数据源设置。
- **彻底去桌宠与清理遗产**：全面移除桌宠立绘、WebKit / Carbon 依赖、Windows 外壳、小本子与旧版桌宠文档/素材，仅链接 `Cocoa` 与 `ServiceManagement`，打包为轻量 Universal（Apple Silicon + Intel）原生菜单栏应用。
- **纯原生 AppKit 偏好设置与卡片体验**：新增单例复用的原生偏好设置窗口，支持 Gemini / Claude / GPT 独立显示开关、GPT 数据源切换（自动 / 远端 Sub2API / 本机 Codex）、远端主机/端口/用户配置与开机自启；补齐 `LSUIElement` 隐藏主菜单标准编辑快捷键。
- **多轮安全与边界加固**：
  - 运行日志（`~/Library/Logs/Quotum.log`）全面改为纯白名单枚举结构化记录，杜绝任何子进程原始或脱敏输出落盘；
  - 远端 Sub2API 接入严格 SSH 参数防注入校验、`(user, host, port)` + 纯数字账号 ID 缓存隔离、5 小时与 7 天双窗口独立解析及字段级回退；
  - 本机 Codex 严格按真实窗口时长展示周期标签，修复 Foundation `Bool` 桥接与高精度小数校验边界；
  - Antigravity 通道保留断网 OAuth 预检、休眠唤醒静默窗与 `agy-powertools` 账号时间线隔离；
  - 安装 / 更新 / 卸载脚本全面支持原子替换、回滚校验、`pgrep` 异常保护及双层沙箱回归测试。

---

*早期 1.x 版本历史源自上游 CrossPet 桌宠项目，完整提交记录保留于 Git 历史中。*

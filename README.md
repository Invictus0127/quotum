# Quotum · 纯原生 macOS 菜单栏 AI 额度监控工具

![macOS 13+](https://img.shields.io/badge/macOS-13%2B-lightgrey)
[![代码 MIT](https://img.shields.io/badge/%E4%BB%A3%E7%A0%81-MIT-blue)](LICENSE)

**Quotum** 是一款轻量、纯原生 AppKit 编写的 macOS 顶部菜单栏 AI 额度监控工具（零 WebKit / 零 Carbon 依赖，Universal Apple Silicon + Intel 二进制）。

顶部菜单栏以官方彩色品牌图标等距展示 **Gemini**、**Claude**、**GPT** 的周剩余额度百分比；左键展开原生进度条卡片查看各周期详情与重置时间，右键提供 Gemini API 支出与赠金入口、平台开关、开机自启与偏好设置。

## 核心能力

- **三家独立开关与顶部周额度总览**：Gemini、Claude、GPT 均可单独开关；已开启的品牌始终在菜单栏保留固定位置（暂缺周额度读数时显示 `--`）。
- **Antigravity 实时快照 + `agy usage --json` 直连补齐（Gemini / Claude）**：
  - 优先零子进程读取本机 `agy-powertools` 实时快照与实时曲线（`quota-snapshots.json` + `quota-samples.json` `curve`），准确追踪家庭组扩容或周期内额度回升，按账号身份严格隔离缓存；
  - 参考 [`steipete/CodexBar`](https://github.com/steipete/CodexBar)，直连调用轻量官方命令 `agy usage --json`（不建交互会话、0 token 消耗、不读登录凭据），准确识别周额度耗尽后 5 小时窗口的封顶状态（`disabled: true`），并具备断网 OAuth 预检与休眠唤醒静默窗保护。
- **本机 Codex 实时额度（GPT）**：
  - 直接通过本机 `codex app-server` 登录态毫秒级读取实时额度（不对话、不耗额度、无需额外远端服务配置），周期文案严格匹配真实时长（5 小时 / 本周 / 1 小时 / 24 小时 / 14 天等）。
- **适配 macOS 13–26 原生弹窗与克制隐私设计**：
  - 遵循 `NSPopover` 容器规范与安全区布局，兼容 macOS 26 Liquid Glass 圆角边距，左右留白对称零裁切；
  - 用户级 `flock` 单实例锁，运行日志（`~/Library/Logs/Quotum.log`）采用纯白名单结构化记录，绝不将子进程输出写入日志。

## 安装与使用

### 系统要求

- macOS 13 及以上（Apple 芯片 / Intel 通用版）

### 方式一：一条命令安装（推荐，无需编译环境）

打开 macOS「终端」，复制运行下面这条命令即可自动下载校验、装入应用程序目录并启动到顶部菜单栏：

```bash
curl -fsSL https://raw.githubusercontent.com/Invictus0127/quotum/main/get.sh | bash
```

- 以后更新：再运行一次同一条命令即可平滑升级
- 卸载：

```bash
curl -fsSL https://raw.githubusercontent.com/Invictus0127/quotum/main/get.sh | bash -s -- uninstall
```

### 方式二：从源码编译安装（开发者）

需要 Xcode Command Line Tools（`xcode-select --install`）：

```bash
./install.sh          # 编译通用版并安装到 ~/Applications/Quotum.app
./update.sh           # 拉取最新代码、重新编译替换并重启
./uninstall.sh        # 停止进程并卸载
./app/build.sh --zip  # 仅编译并生成发布包与 .sha256 校验文件
```

## 操作说明

- **左键点击菜单栏图标**：展开实时额度卡片并自动静默同步，查看各窗口剩余百分比、进度条与重置时间；开启 Gemini 时附带「Gemini API 赠金」支出/赠金直达入口，底部提供「偏好设置…」「退出」。
- **右键点击菜单栏图标**：快速查看 Gemini API 支出与赠金、切换 Gemini / Claude / GPT 显示开关、切换「开机自动启动」、打开「偏好设置…」或「退出」。
- **偏好设置…**：极简集中管理三家平台显示开关与开机自启。

## 授权

- 代码采用 [MIT License](LICENSE) 开源（前身源自 CrossPet 项目的 MIT 源码，现已独立演进为纯原生菜单栏额度工具 Quotum）。
- 「Gemini」「Claude」「GPT」「Codex」「Antigravity」为各自公司的商标，本项目仅用于指代对应服务。

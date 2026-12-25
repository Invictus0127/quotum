# Quotum · 纯原生 macOS 菜单栏 AI 额度监控工具

![macOS 13+](https://img.shields.io/badge/macOS-13%2B-lightgrey)
[![代码 MIT](https://img.shields.io/badge/%E4%BB%A3%E7%A0%81-MIT-blue)](LICENSE)

**Quotum** 是一款轻量、纯原生 AppKit 编写的 macOS 顶部菜单栏 AI 额度监控工具（零 WebKit / 零 Carbon 依赖，Universal Apple Silicon + Intel 二进制）。

顶部菜单栏以官方彩色品牌图标等距展示 **Gemini**、**Claude**、**GPT** 的周剩余额度百分比；左键展开原生进度条卡片查看各周期详情与重置时间，右键提供快捷刷新、平台开关、开机自启与偏好设置。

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

- macOS 13 及以上（Apple 芯片 / Intel 通用）
- 从源码编译需要 Xcode Command Line Tools（`xcode-select --install`）

### 方式一：从源码安装（推荐）

```bash
./install.sh
```

脚本会编译通用版 `build/Quotum.app`、安装到 `~/Applications/Quotum.app` 并自动启动。

### 方式二：仅编译

```bash
./app/build.sh          # 编译到 build/Quotum.app
./app/build.sh --zip    # 编译并打包 build/Quotum-macOS.zip
```

### 更新与卸载

- **源码更新**：`./update.sh`（拉取更新、重新编译替换并重启 Quotum）
- **卸载**：`./uninstall.sh`（停止进程、删除应用与运行锁，并可选清理偏好设置与日志）
- **Release 一键脚本**：`get.sh`（支持 `install` 与 `uninstall`；需先在公开仓库创建正式 GitHub Release 并同时上传 `Quotum-macOS.zip` 与 `Quotum-macOS.zip.sha256` 校验文件后才可用，当前私有仓库请使用源码安装 `./install.sh`）

## 操作说明

- **左键点击菜单栏图标**：展开实时额度卡片并触发按需静默刷新，查看各窗口剩余百分比、进度条与重置时间，底部提供「立即刷新」「偏好设置…」「退出」。
- **右键点击菜单栏图标**：快速执行「立即刷新」、切换 Gemini / Claude / GPT 显示开关、切换「开机自动启动」、打开「偏好设置…」或「退出」。
- **偏好设置…**：极简集中管理三家平台显示开关与开机自启。

## 授权

- 代码采用 [MIT License](LICENSE) 开源（前身源自 CrossPet 项目的 MIT 源码，现已独立演进为纯原生菜单栏额度工具 Quotum）。
- 「Gemini」「Claude」「GPT」「Codex」「Antigravity」为各自公司的商标，本项目仅用于指代对应服务。

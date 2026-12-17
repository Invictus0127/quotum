#!/usr/bin/env bash
# CrossPet 一键安装（源码编译）：检查编译环境 → 编译纯原生菜单栏 App → 装入应用程序目录并启动
set -euo pipefail
cd "$(dirname "$0")"

say() { printf "\n\033[1m%s\033[0m\n" "$1"; }
die() { printf "\n\033[31m%s\033[0m\n" "$1" >&2; exit 1; }

[ "$(uname)" = "Darwin" ] || die "CrossPet 只支持 macOS。"
major=$(sw_vers -productVersion | cut -d. -f1)
[ "$major" -ge 13 ] || die "CrossPet 需要 macOS 13 或以上（当前为 $(sw_vers -productVersion)）。"

say "1/2 检查编译环境"
if ! xcode-select -p >/dev/null 2>&1 || ! command -v swiftc >/dev/null 2>&1; then
  echo "需要苹果的命令行工具。请先运行下面这条命令，装好后再重新执行本脚本："
  echo "  xcode-select --install"
  exit 1
fi
echo "OK"

say "2/2 编译并安装 CrossPet.app"
./app/build.sh

DEST="${CROSSPET_APP_DIR:-$HOME/Applications}"
mkdir -p "$DEST"

if [ -z "${CROSSPET_APP_DIR:-}" ]; then
  pkill -x CrossPet 2>/dev/null || true
  for _ in 1 2 3 4 5; do
    pgrep -x CrossPet >/dev/null 2>&1 || break
    sleep 0.2
  done
fi

rm -rf "$DEST/CrossPet.app"
ditto build/CrossPet.app "$DEST/CrossPet.app"
xattr -dr com.apple.quarantine "$DEST/CrossPet.app" 2>/dev/null || true
echo "已安装到 $DEST/CrossPet.app"

if [ -z "${CROSSPET_NO_OPEN:-}" ]; then
  open "$DEST/CrossPet.app"
fi

say "安装完成！CrossPet 已在顶部菜单栏启动。"
echo "· 左键点击菜单栏图标：查看 Gemini / Claude / GPT 实时额度进度条"
echo "· 右键点击菜单栏图标：立即刷新、开关各平台显示、设置开机自启或打开「偏好设置…」"
echo "· 后续源码更新：./update.sh"
echo "· 卸载：./uninstall.sh"

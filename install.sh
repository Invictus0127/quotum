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

normalize_dir() {
  local p="$1"
  while [ "$p" != "/" ] && [ "${p%/}" != "$p" ]; do
    p="${p%/}"
  done
  printf '%s' "$p"
}

is_custom_app_dir() {
  [ -n "${CROSSPET_APP_DIR:-}" ] || return 1
  local norm_custom norm_home_apps
  norm_custom=$(normalize_dir "$CROSSPET_APP_DIR")
  norm_home_apps=$(normalize_dir "$HOME/Applications")
  [ "$norm_custom" != "$norm_home_apps" ] && [ "$norm_custom" != "/Applications" ]
}

install_app_atomically() {
  local src="$1"
  local dest_dir="$2"
  local target="$dest_dir/CrossPet.app"
  local staging="$dest_dir/CrossPet.app.new.$$"
  local backup="$dest_dir/CrossPet.app.old.$$"

  rm -rf "$staging" "$backup"
  if ! ditto "$src" "$staging"; then
    rm -rf "$staging"
    die "错误：复制新版本到临时目录失败，已保留原有应用。"
  fi
  xattr -dr com.apple.quarantine "$staging" 2>/dev/null || true

  if [ -e "$target" ] || [ -L "$target" ]; then
    if ! mv "$target" "$backup"; then
      rm -rf "$staging"
      die "错误：无法备份现有 $target，已保留原有应用。"
    fi
    if ! mv "$staging" "$target"; then
      mv "$backup" "$target" 2>/dev/null || true
      rm -rf "$staging"
      die "错误：无法替换 $target，已回滚保留原有应用。"
    fi
    rm -rf "$backup"
  else
    if ! mv "$staging" "$target"; then
      rm -rf "$staging"
      die "错误：无法安装到 $target。"
    fi
  fi
}

DEST="${CROSSPET_APP_DIR:-$HOME/Applications}"
mkdir -p "$DEST"

if ! is_custom_app_dir; then
  pkill -x CrossPet 2>/dev/null || true
  for _ in 1 2 3 4 5 6 7 8 9 10; do
    pgrep -x CrossPet >/dev/null 2>&1 || break
    sleep 0.2
  done
fi

install_app_atomically "build/CrossPet.app" "$DEST"
echo "已安装到 $DEST/CrossPet.app"

if [ -z "${CROSSPET_NO_OPEN:-}" ]; then
  open "$DEST/CrossPet.app"
  say "安装完成！CrossPet 已在顶部菜单栏启动。"
else
  say "安装完成！已安装（未自动启动）：$DEST/CrossPet.app"
fi
echo "· 左键点击菜单栏图标：查看 Gemini / Claude / GPT 实时额度进度条"
echo "· 右键点击菜单栏图标：立即刷新、开关各平台显示、设置开机自启或打开「偏好设置…」"
echo "· 后续源码更新：./update.sh"
echo "· 卸载：./uninstall.sh"

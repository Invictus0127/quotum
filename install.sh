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

strip_trailing_slashes() {
  local p="$1"
  while [ "$p" != "/" ] && [ "${p%/}" != "$p" ]; do
    p="${p%/}"
  done
  printf '%s' "$p"
}

normalize_dir() {
  local p cur tail base parent resolved out
  p=$(strip_trailing_slashes "$1")
  if [ -z "$p" ]; then
    printf ''
    return 0
  fi
  if [ -d "$p" ]; then
    resolved=$(cd -P "$p" 2>/dev/null && pwd -P) || resolved="$p"
    strip_trailing_slashes "$resolved"
    return 0
  fi
  cur="$p"
  tail=""
  while [ ! -d "$cur" ]; do
    base="${cur##*/}"
    parent="${cur%/*}"
    if [ "$parent" = "$cur" ]; then
      parent="."
    elif [ -z "$parent" ]; then
      parent="/"
    fi
    tail="$base${tail:+/$tail}"
    cur="$parent"
    if [ "$cur" = "/" ] || [ "$cur" = "." ]; then
      break
    fi
  done
  if [ -d "$cur" ]; then
    resolved=$(cd -P "$cur" 2>/dev/null && pwd -P) || resolved="$cur"
  else
    resolved="$cur"
  fi
  resolved=$(strip_trailing_slashes "$resolved")
  if [ -n "$tail" ]; then
    if [ "$resolved" = "/" ]; then
      out="/$tail"
    else
      out="$resolved/$tail"
    fi
  else
    out="$resolved"
  fi
  strip_trailing_slashes "$out"
}

app_bundle_path() {
  local dir
  dir=$(normalize_dir "$1")
  if [ "$dir" = "/" ]; then
    printf '/CrossPet.app'
  else
    printf '%s/CrossPet.app' "$dir"
  fi
}

is_same_path() {
  local a="$1" b="$2"
  if [ -e "$a" ] && [ -e "$b" ] && [ "$a" -ef "$b" ]; then
    return 0
  fi
  local na nb
  na=$(normalize_dir "$a")
  nb=$(normalize_dir "$b")
  [ -n "$na" ] && [ "$na" = "$nb" ]
}

SYSTEM_APP_DIR=$(normalize_dir "${CROSSPET_SYSTEM_APP_DIR:-/Applications}")
[ -n "$SYSTEM_APP_DIR" ] || SYSTEM_APP_DIR="/Applications"

APP_DIR=""
if [ -n "${CROSSPET_APP_DIR:-}" ]; then
  APP_DIR=$(normalize_dir "$CROSSPET_APP_DIR")
fi

is_custom_app_dir() {
  [ -n "${APP_DIR:-}" ] || return 1
  ! is_same_path "$APP_DIR" "$HOME/Applications" && ! is_same_path "$APP_DIR" "$SYSTEM_APP_DIR"
}

is_crosspet_running() {
  local rc=0
  pgrep -x CrossPet >/dev/null 2>&1 || rc=$?
  case "$rc" in
    0) return 0 ;;
    1) return 1 ;;
    *) die "错误：进程检测（pgrep）异常退出（退出码 ${rc}），已中止操作以保护应用与运行锁。" ;;
  esac
}

stop_crosspet_checked() {
  if is_crosspet_running; then
    pkill -x CrossPet 2>/dev/null || true
    for _ in 1 2 3 4 5 6 7 8 9 10; do
      is_crosspet_running || break
      sleep 0.2
    done
    if is_crosspet_running; then
      pkill -9 -x CrossPet 2>/dev/null || true
      for _ in 1 2 3 4 5; do
        is_crosspet_running || break
        sleep 0.2
      done
    fi
    if is_crosspet_running; then
      die "错误：无法停止正在运行的 CrossPet 进程，已中止操作以避免损坏运行中的实例。"
    fi
  fi
}

install_app_atomically() {
  local src="$1"
  local dest_dir target staging backup
  dest_dir=$(normalize_dir "$2")
  target=$(app_bundle_path "$dest_dir")
  staging="${target}.new.$$"
  backup="${target}.old.$$"

  rm -rf "$staging" "$backup"
  if ! ditto "$src" "$staging"; then
    rm -rf "$staging"
    die "错误：复制新版本到临时目录失败，已保留原有应用。"
  fi
  xattr -dr com.apple.quarantine "$staging" 2>/dev/null || true

  if [ -e "$target" ] || [ -L "$target" ]; then
    if ! mv "$target" "$backup"; then
      rm -rf "$staging"
      die "错误：无法备份现有 ${target}，已保留原有应用。"
    fi
    if ! mv "$staging" "$target"; then
      rm -rf "$staging" 2>/dev/null || true
      if mv "$backup" "$target" 2>/dev/null && [ -d "$target" ]; then
        die "错误：无法替换 ${target}，已回滚恢复原有应用。"
      else
        die "错误：无法替换 ${target}，且自动回滚失败！原应用备份仍保存在：${backup}，请手动恢复。"
      fi
    fi
    rm -rf "$backup"
  else
    if ! mv "$staging" "$target"; then
      rm -rf "$staging"
      die "错误：无法安装到 ${target}。"
    fi
  fi

  [ -d "$target" ] || die "错误：安装完成后未检测到目标应用 ${target}。"
}

DEST="${APP_DIR:-$(normalize_dir "$HOME/Applications")}"
mkdir -p "$DEST"
DEST=$(normalize_dir "$DEST")
TARGET_APP=$(app_bundle_path "$DEST")

if ! is_custom_app_dir; then
  stop_crosspet_checked
fi

install_app_atomically "build/CrossPet.app" "$DEST"
[ -d "$TARGET_APP" ] || die "错误：安装完成后未检测到目标应用 ${TARGET_APP}。"
echo "已安装到 $TARGET_APP"

if [ -z "${CROSSPET_NO_OPEN:-}" ]; then
  open "$TARGET_APP"
  say "安装完成！CrossPet 已在顶部菜单栏启动。"
else
  say "安装完成！已安装（未自动启动）：$TARGET_APP"
fi
echo "· 左键点击菜单栏图标：查看 Gemini / Claude / GPT 实时额度进度条"
echo "· 右键点击菜单栏图标：立即刷新、开关各平台显示、设置开机自启或打开「偏好设置…」"
echo "· 后续源码更新：./update.sh"
echo "· 卸载：./uninstall.sh"

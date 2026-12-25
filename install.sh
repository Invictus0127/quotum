#!/usr/bin/env bash
# Quotum 一键安装（源码编译）：检查编译环境 → 编译纯原生菜单栏 App → 装入应用程序目录并启动
set -euo pipefail
cd "$(dirname "$0")"

say() { printf "\n\033[1m%s\033[0m\n" "$1"; }
die() { printf "\n\033[31m%s\033[0m\n" "$1" >&2; exit 1; }

[ "$(uname)" = "Darwin" ] || die "Quotum 只支持 macOS。"
major=$(sw_vers -productVersion | cut -d. -f1)
[ "$major" -ge 13 ] || die "Quotum 需要 macOS 13 或以上（当前为 $(sw_vers -productVersion)）。"

say "1/2 检查编译环境"
if ! xcode-select -p >/dev/null 2>&1 || ! command -v swiftc >/dev/null 2>&1; then
  echo "需要苹果的命令行工具。请先运行下面这条命令，装好后再重新执行本脚本："
  echo "  xcode-select --install"
  exit 1
fi
echo "OK"

say "2/2 编译并安装 Quotum.app"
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
    printf '/Quotum.app'
  else
    printf '%s/Quotum.app' "$dir"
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

SYSTEM_APP_DIR=$(normalize_dir "${QUOTUM_SYSTEM_APP_DIR:-/Applications}")
[ -n "$SYSTEM_APP_DIR" ] || SYSTEM_APP_DIR="/Applications"

APP_DIR=""
if [ -n "${QUOTUM_APP_DIR:-}" ]; then
  APP_DIR=$(normalize_dir "$QUOTUM_APP_DIR")
fi

is_custom_app_dir() {
  [ -n "${APP_DIR:-}" ] || return 1
  ! is_same_path "$APP_DIR" "$HOME/Applications" && ! is_same_path "$APP_DIR" "$SYSTEM_APP_DIR"
}

is_quotum_running() {
  local rc=0
  pgrep -x Quotum >/dev/null 2>&1 || rc=$?
  case "$rc" in
    0) return 0 ;;
    1) return 1 ;;
    *) die "错误：进程检测（pgrep）异常退出（退出码 ${rc}），已中止操作以保护应用与运行锁。" ;;
  esac
}

stop_quotum_checked() {
  if is_quotum_running; then
    pkill -x Quotum 2>/dev/null || true
    for _ in 1 2 3 4 5 6 7 8 9 10; do
      is_quotum_running || break
      sleep 0.2
    done
    if is_quotum_running; then
      pkill -9 -x Quotum 2>/dev/null || true
      for _ in 1 2 3 4 5; do
        is_quotum_running || break
        sleep 0.2
      done
    fi
    if is_quotum_running; then
      die "错误：无法停止正在运行的 Quotum 进程，已中止操作以避免损坏运行中的实例。"
    fi
  fi
}

BUILD_BINARY_SHA256=""
[ -f "build/Quotum.app.sha256" ] || die "错误：未找到构建产物校验文件 build/Quotum.app.sha256，请重新执行编译。"
BUILD_BINARY_SHA256=$(awk '{print $1}' "build/Quotum.app.sha256" | tr 'A-F' 'a-f')
printf '%s' "$BUILD_BINARY_SHA256" | grep -Eq '^[0-9a-f]{64}$' || die "错误：build/Quotum.app.sha256 格式无效。"

verify_app_bundle() {
  local bundle="$1" bid="" actual_sha=""
  [ -d "$bundle" ] || return 1
  [ -f "$bundle/Contents/MacOS/Quotum" ] && [ ! -L "$bundle/Contents/MacOS/Quotum" ] && [ -x "$bundle/Contents/MacOS/Quotum" ] || return 1
  actual_sha=$(shasum -a 256 "$bundle/Contents/MacOS/Quotum" | awk '{print $1}' | tr 'A-F' 'a-f')
  [ "$actual_sha" = "$BUILD_BINARY_SHA256" ] || return 1
  [ -f "$bundle/Contents/Info.plist" ] && [ ! -L "$bundle/Contents/Info.plist" ] || return 1
  plutil -lint "$bundle/Contents/Info.plist" >/dev/null 2>&1 || return 1
  bid=$(plutil -extract CFBundleIdentifier raw -o - "$bundle/Contents/Info.plist" 2>/dev/null || true)
  [ "$bid" = "io.github.quotum" ] || return 1
  codesign --verify --deep --strict "$bundle" >/dev/null 2>&1 || return 1
  "$bundle/Contents/MacOS/Quotum" --codex-tick-probe 120 -1 >/dev/null 2>&1 || return 1
  return 0
}

find_target_quotum_pids() {
  local target_bin="$1/Contents/MacOS/Quotum"
  local pids="" pid="" comm="" matched="" rc=0
  pids=$(pgrep -x Quotum 2>/dev/null) || rc=$?
  case "$rc" in
    0) ;;
    1) return 1 ;;
    *) die "错误：目标进程检测（pgrep）异常退出（退出码 ${rc}）。" ;;
  esac
  for pid in $pids; do
    comm=$(ps -ww -o comm= -p "$pid" 2>/dev/null | sed 's/^[[:space:]]*//;s/[[:space:]]*$//') || continue
    if [ "$comm" = "$target_bin" ] || { [ -n "$comm" ] && [ -e "$comm" ] && [ -e "$target_bin" ] && [ "$comm" -ef "$target_bin" ]; }; then
      matched="${matched}${matched:+ }${pid}"
    fi
  done
  [ -n "$matched" ] || return 1
  printf '%s' "$matched"
  return 0
}

is_target_quotum_running() {
  find_target_quotum_pids "$1" >/dev/null
}

ACTIVE_BACKUP=""
rollback_from_backup() {
  local target="$1" reason="$2" pids="" pid=""
  pids=$(find_target_quotum_pids "$target" 2>/dev/null) || pids=""
  for pid in $pids; do
    kill "$pid" 2>/dev/null || true
  done
  if [ -n "$ACTIVE_BACKUP" ] && [ -d "$ACTIVE_BACKUP" ]; then
    rm -rf "$target" 2>/dev/null || true
    if [ ! -e "$target" ] && [ ! -L "$target" ] && mv "$ACTIVE_BACKUP" "$target" 2>/dev/null && [ ! -e "$ACTIVE_BACKUP" ] && [ -d "$target" ]; then
      ACTIVE_BACKUP=""
      die "错误：${reason}，已自动回滚恢复原有应用。"
    else
      die "错误：${reason}，且自动回滚失败！原应用备份仍保存在：${ACTIVE_BACKUP}，请手动恢复。"
    fi
  fi
  rm -rf "$target" 2>/dev/null || true
  die "错误：${reason}。"
}

launch_and_verify_quotum() {
  local target="$1" started_ok=0
  if ! open "$target"; then
    rollback_from_backup "$target" "新版本启动命令执行失败"
  fi
  for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do
    if is_target_quotum_running "$target"; then
      started_ok=1
      break
    fi
    sleep 0.2
  done
  if [ "$started_ok" -eq 1 ]; then
    sleep 0.3
    is_target_quotum_running "$target" || started_ok=0
  fi
  if [ "$started_ok" -ne 1 ]; then
    rollback_from_backup "$target" "新版本启动后未能稳定运行"
  fi
}

install_app_atomically() {
  local src="$1"
  local dest_dir target staging backup
  verify_app_bundle "$src" || die "错误：待安装的应用包不完整或签名校验未通过（${src}），已保留原有应用。"
  dest_dir=$(normalize_dir "$2")
  target=$(app_bundle_path "$dest_dir")
  staging="${target}.new.$$"
  backup="${target}.old.$$"
  ACTIVE_BACKUP=""

  rm -rf "$staging" "$backup"
  if ! ditto "$src" "$staging"; then
    rm -rf "$staging"
    die "错误：复制新版本到临时目录失败，已保留原有应用。"
  fi
  xattr -dr com.apple.quarantine "$staging" 2>/dev/null || true
  if ! verify_app_bundle "$staging"; then
    rm -rf "$staging"
    die "错误：临时应用包校验未通过，已保留原有应用。"
  fi

  if [ -e "$target" ] || [ -L "$target" ]; then
    if ! mv "$target" "$backup"; then
      rm -rf "$staging"
      die "错误：无法备份现有 ${target}，已保留原有应用。"
    fi
    if ! mv "$staging" "$target"; then
      rm -rf "$staging" "$target" 2>/dev/null || true
      if [ ! -e "$target" ] && [ ! -L "$target" ] && mv "$backup" "$target" 2>/dev/null && [ ! -e "$backup" ] && [ -d "$target" ]; then
        die "错误：无法替换 ${target}，已回滚恢复原有应用。"
      else
        die "错误：无法替换 ${target}，且自动回滚失败！原应用备份仍保存在：${backup}，请手动恢复。"
      fi
    fi
    ACTIVE_BACKUP="$backup"
  else
    if ! mv "$staging" "$target"; then
      rm -rf "$staging"
      die "错误：无法安装到 ${target}。"
    fi
  fi

  if ! verify_app_bundle "$target"; then
    rollback_from_backup "$target" "安装后应用完整性或签名校验未通过"
  fi
}

DEST="${APP_DIR:-$(normalize_dir "$HOME/Applications")}"
mkdir -p "$DEST"
DEST=$(normalize_dir "$DEST")
TARGET_APP=$(app_bundle_path "$DEST")

if ! is_custom_app_dir; then
  stop_quotum_checked
fi

install_app_atomically "build/Quotum.app" "$DEST"
[ -d "$TARGET_APP" ] || die "错误：安装完成后未检测到目标应用 ${TARGET_APP}。"
echo "已安装到 $TARGET_APP"

SKIPPED_OPEN_DUE_TO_RUNNING=0
if [ -z "${QUOTUM_NO_OPEN:-}" ]; then
  if is_custom_app_dir && is_quotum_running; then
    SKIPPED_OPEN_DUE_TO_RUNNING=1
  else
    launch_and_verify_quotum "$TARGET_APP"
  fi
fi
[ -z "$ACTIVE_BACKUP" ] || rm -rf "$ACTIVE_BACKUP"

if [ "$SKIPPED_OPEN_DUE_TO_RUNNING" -eq 1 ]; then
  say "已安装到 ${TARGET_APP}，当前已有 Quotum 在运行，未自动切换。"
elif [ -z "${QUOTUM_NO_OPEN:-}" ]; then
  say "安装完成！Quotum 已在顶部菜单栏启动。"
else
  say "安装完成！已安装（未自动启动）：$TARGET_APP"
fi
echo "· 左键点击菜单栏图标：查看 Gemini / Claude / GPT 实时额度进度条"
echo "· 右键点击菜单栏图标：查看 Gemini API 支出与赠金、开关各平台显示、设置开机自启或打开「偏好设置…」"
echo "· 后续源码更新：./update.sh"
echo "· 卸载：./uninstall.sh"

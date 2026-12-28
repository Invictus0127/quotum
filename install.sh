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

is_owned_quotum_bundle() {
  local target="$1" bid=""
  # B-04 修复：严禁包根、Contents、Contents/MacOS、Contents/Info.plist 任一层级为符号链接，且 Bundle ID 必须为 io.github.quotum
  [ ! -L "$target" ] && [ -d "$target" ] || return 1
  [ ! -L "$target/Contents" ] && [ -d "$target/Contents" ] || return 1
  [ ! -L "$target/Contents/MacOS" ] && [ -d "$target/Contents/MacOS" ] || return 1
  [ ! -L "$target/Contents/Info.plist" ] && [ -f "$target/Contents/Info.plist" ] || return 1
  bid=$(plutil -extract CFBundleIdentifier raw -o - "$target/Contents/Info.plist" 2>/dev/null || true)
  [ "$bid" = "io.github.quotum" ]
}

is_quotum_running() {
  local rc=0
  pgrep -u "$(id -u)" -x Quotum >/dev/null 2>&1 || rc=$?
  case "$rc" in
    0) return 0 ;;
    1) return 1 ;;
    *) return 2 ;;
  esac
}

find_managed_quotum_pids() {
  local pids="" pid="" comm="" matched="" rc=0 bundle="" expected=""
  local expected_bins=()
  for bundle in "$(app_bundle_path "$HOME/Applications")" "$(app_bundle_path "$SYSTEM_APP_DIR")" "${1:-}"; do
    [ -n "$bundle" ] || continue
    if is_owned_quotum_bundle "$bundle"; then
      expected_bins+=("$bundle/Contents/MacOS/Quotum")
    fi
  done
  pids=$(pgrep -u "$(id -u)" -x Quotum 2>/dev/null) || rc=$?
  case "$rc" in
    0) ;;
    1) return 1 ;;
    *) return 2 ;;
  esac
  if [ -z "$pids" ]; then
    return 0
  fi
  [ "${#expected_bins[@]}" -gt 0 ] || return 1
  for pid in $pids; do
    comm=$(ps -ww -o comm= -p "$pid" 2>/dev/null | sed 's/^[[:space:]]*//;s/[[:space:]]*$//') || comm=""
    if [ -z "$comm" ]; then
      if kill -0 "$pid" 2>/dev/null; then
        return 2
      fi
      continue
    fi
    for expected in "${expected_bins[@]}"; do
      if [ "$comm" = "$expected" ] || { [ -e "$comm" ] && [ -e "$expected" ] && [ "$comm" -ef "$expected" ]; }; then
        matched="${matched}${matched:+ }${pid}"
        break
      fi
    done
  done
  [ -n "$matched" ] || return 1
  printf '%s' "$matched"
  return 0
}

stop_quotum_checked() {
  local extra_target="${1:-}" pids="" pid="" rc=0
  pids=$(find_managed_quotum_pids "$extra_target") || rc=$?
  [ "$rc" -lt 2 ] || die "错误：进程检测（pgrep）异常退出，已中止操作以保护应用与运行锁。"
  if [ "$rc" -eq 0 ]; then
    for pid in $pids; do
      kill "$pid" 2>/dev/null || true
    done
    for _ in 1 2 3 4 5 6 7 8 9 10; do
      rc=0
      pids=$(find_managed_quotum_pids "$extra_target") || rc=$?
      [ "$rc" -lt 2 ] || die "错误：进程检测（pgrep）异常退出，已中止操作以保护应用与运行锁。"
      [ "$rc" -ne 0 ] && break
      sleep 0.2
    done
    if [ "$rc" -eq 0 ]; then
      for pid in $pids; do
        kill -9 "$pid" 2>/dev/null || true
      done
      for _ in 1 2 3 4 5; do
        rc=0
        pids=$(find_managed_quotum_pids "$extra_target") || rc=$?
        [ "$rc" -lt 2 ] || die "错误：进程检测（pgrep）异常退出，已中止操作以保护应用与运行锁。"
        [ "$rc" -ne 0 ] && break
        sleep 0.2
      done
    fi
    if [ "$rc" -eq 0 ]; then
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
  pids=$(pgrep -u "$(id -u)" -x Quotum 2>/dev/null) || rc=$?
  case "$rc" in
    0) ;;
    1) return 1 ;;
    *) return 2 ;;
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
  local rc=0
  find_target_quotum_pids "$1" >/dev/null || rc=$?
  return "$rc"
}

ACTIVE_BACKUP=""
rollback_from_backup() {
  local target="$1" reason="$2" pids="" pid="" rc=0
  pids=$(find_target_quotum_pids "$target" 2>/dev/null) || rc=$?
  if [ "$rc" -eq 0 ] && [ -n "$pids" ]; then
    for pid in $pids; do
      kill "$pid" 2>/dev/null || true
    done
    for _ in 1 2 3 4 5 6 7 8 9 10; do
      pids=$(find_target_quotum_pids "$target" 2>/dev/null) || break
      sleep 0.2
    done
    pids=$(find_target_quotum_pids "$target" 2>/dev/null) || pids=""
    for pid in $pids; do
      kill -9 "$pid" 2>/dev/null || true
    done
  fi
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
  local target="$1" started_ok=0 rc=0
  if ! open "$target"; then
    rollback_from_backup "$target" "新版本启动命令执行失败"
  fi
  for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do
    rc=0
    is_target_quotum_running "$target" || rc=$?
    if [ "$rc" -eq 0 ]; then
      started_ok=1
      break
    elif [ "$rc" -ge 2 ]; then
      rollback_from_backup "$target" "新版本启动检测（pgrep）异常退出"
    fi
    sleep 0.2
  done
  if [ "$started_ok" -eq 1 ]; then
    sleep 0.3
    rc=0
    is_target_quotum_running "$target" || rc=$?
    if [ "$rc" -ge 2 ]; then
      rollback_from_backup "$target" "新版本启动稳定性检测（pgrep）异常退出"
    elif [ "$rc" -ne 0 ]; then
      started_ok=0
    fi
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

  if [ -e "$target" ] || [ -L "$target" ]; then
    if ! is_owned_quotum_bundle "$target"; then
      die "错误：目标路径 ${target} 已存在且不是有效的 Quotum.app（CFBundleIdentifier != io.github.quotum 或为符号链接/普通文件），已中止安装并原样保留。"
    fi
  fi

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

if [ -e "$TARGET_APP" ] || [ -L "$TARGET_APP" ]; then
  is_owned_quotum_bundle "$TARGET_APP" || die "错误：目标路径 ${TARGET_APP} 已存在且不是有效的 Quotum.app（CFBundleIdentifier != io.github.quotum 或存在符号链接/普通文件），已中止安装并原样保留。"
fi

if ! is_custom_app_dir; then
  stop_quotum_checked "$TARGET_APP"
fi

install_app_atomically "build/Quotum.app" "$DEST"
[ -d "$TARGET_APP" ] || die "错误：安装完成后未检测到目标应用 ${TARGET_APP}。"
echo "已安装到 $TARGET_APP"

SKIPPED_OPEN_DUE_TO_RUNNING=0
if [ -z "${QUOTUM_NO_OPEN:-}" ]; then
  if is_custom_app_dir; then
    running_rc=0
    is_quotum_running || running_rc=$?
    if [ "$running_rc" -eq 0 ]; then
      SKIPPED_OPEN_DUE_TO_RUNNING=1
    elif [ "$running_rc" -ge 2 ]; then
      rollback_from_backup "$TARGET_APP" "进程检测（pgrep）异常退出，无法确认是否已有运行实例"
    else
      launch_and_verify_quotum "$TARGET_APP"
    fi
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

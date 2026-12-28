#!/usr/bin/env bash
# Quotum 卸载：停止运行进程 → 删除应用包与运行锁 → 可选清理偏好设置与日志（真实反映成功/失败，不假报成功）
set -uo pipefail
cd "$(dirname "$0")"

failed=0

ask_purge() {
  if [ "${QUOTUM_PURGE_DATA:-}" = "1" ]; then
    return 0
  fi
  if [ "${QUOTUM_PURGE_DATA:-}" = "0" ]; then
    return 1
  fi
  local a=""
  if [ -t 0 ]; then
    printf "是否一并删除偏好设置与运行日志（~/Library/Application Support/Quotum、~/Library/Logs/Quotum.log 与 io.github.quotum 配置）？[y/N] "
    read -r a || a=""
  elif [ -r /dev/tty ]; then
    printf "是否一并删除偏好设置与运行日志（~/Library/Application Support/Quotum、~/Library/Logs/Quotum.log 与 io.github.quotum 配置）？[y/N] " > /dev/tty
    read -r a < /dev/tty || a=""
  fi
  [ "$a" = "y" ] || [ "$a" = "Y" ]
}

remove_path_checked() {
  local target="$1"
  if [ ! -e "$target" ] && [ ! -L "$target" ]; then
    return 0
  fi
  if ! rm -rf "$target"; then
    echo "错误：无法删除 $target" >&2
    failed=1
    return 1
  fi
  if [ -e "$target" ] || [ -L "$target" ]; then
    echo "错误：删除后仍残留 $target" >&2
    failed=1
    return 1
  fi
  return 0
}

die() { printf "%s\n" "$1" >&2; exit 1; }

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

is_lock_file_busy() {
  local lock_file="$1" rc=0
  [ -f "$lock_file" ] && [ ! -L "$lock_file" ] || return 1
  if command -v python3 >/dev/null 2>&1; then
    python3 -c '
import fcntl, os, sys
try:
    fd = os.open(sys.argv[1], os.O_RDONLY)
except OSError:
    sys.exit(1)
try:
    fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    fcntl.flock(fd, fcntl.LOCK_UN)
    sys.exit(1)
except BlockingIOError:
    sys.exit(0)
except OSError:
    sys.exit(2)
finally:
    os.close(fd)
' "$lock_file" >/dev/null 2>&1 || rc=$?
    return "$rc"
  fi
  return 2
}

is_any_quotum_running() {
  local rc=0
  pgrep -u "$(id -u)" -x Quotum >/dev/null 2>&1 || rc=$?
  case "$rc" in
    0) return 0 ;;
    1) return 1 ;;
    *) return 2 ;;
  esac
}

remove_quotum_bundle_checked() {
  local target="$1"
  if [ ! -e "$target" ] && [ ! -L "$target" ]; then
    return 0
  fi
  if ! is_owned_quotum_bundle "$target"; then
    echo "错误：跳过删除 ${target}（不是有效的 Quotum.app 或存在符号链接/普通文件，已原样保留）。" >&2
    failed=1
    return 1
  fi
  remove_path_checked "$target"
}

find_managed_quotum_pids() {
  local pids="" pid="" comm="" matched="" rc=0 bundle="" expected=""
  local expected_bins=()
  for bundle in "$(app_bundle_path "$HOME/Applications")" "$(app_bundle_path "$SYSTEM_APP_DIR")"; do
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
  local pids="" pid="" rc=0
  pids=$(find_managed_quotum_pids) || rc=$?
  [ "$rc" -lt 2 ] || die "错误：进程检测（pgrep）异常退出，已中止卸载以保护应用与运行锁。"
  if [ "$rc" -eq 0 ]; then
    for pid in $pids; do
      kill "$pid" 2>/dev/null || true
    done
    for _ in 1 2 3 4 5 6 7 8 9 10; do
      rc=0
      pids=$(find_managed_quotum_pids) || rc=$?
      [ "$rc" -lt 2 ] || die "错误：进程检测（pgrep）异常退出，已中止卸载以保护应用与运行锁。"
      [ "$rc" -ne 0 ] && break
      sleep 0.2
    done
    if [ "$rc" -eq 0 ]; then
      for pid in $pids; do
        kill -9 "$pid" 2>/dev/null || true
      done
      for _ in 1 2 3 4 5; do
        rc=0
        pids=$(find_managed_quotum_pids) || rc=$?
        [ "$rc" -lt 2 ] || die "错误：进程检测（pgrep）异常退出，已中止卸载以保护应用与运行锁。"
        [ "$rc" -ne 0 ] && break
        sleep 0.2
      done
    fi
    if [ "$rc" -eq 0 ]; then
      die "错误：无法停止正在运行的 Quotum 进程，已中止卸载以避免损坏运行中的实例。"
    fi
  fi
}

# 自定义目录卸载：仅移除经归属校验的 Quotum.app，绝不碰默认运行实例、instance.lock、开机自启项或全局偏好/支持目录
if is_custom_app_dir; then
  TARGET_APP=$(app_bundle_path "$APP_DIR")
  remove_quotum_bundle_checked "$TARGET_APP"
  if [ "$failed" -ne 0 ]; then
    echo "Quotum 卸载未完全成功，请根据上方错误提示检查权限后重试。" >&2
    exit 1
  fi
  echo "已卸载指定目录的 Quotum（${TARGET_APP}），未改动全局配置与运行状态。"
  exit 0
fi

# 0. B-04 修复：先核验所有候选应用包归属，再停止进程，绝不在目标非受管时提前终止进程
if [ -n "${APP_DIR:-}" ]; then
  cand="$(app_bundle_path "$APP_DIR")"
  if { [ -e "$cand" ] || [ -L "$cand" ]; } && ! is_owned_quotum_bundle "$cand"; then
    die "错误：跳过删除 ${cand}（不是有效的 Quotum.app 或存在符号链接/普通文件，已中止卸载并原样保留）。"
  fi
else
  for cand in "$(app_bundle_path "$HOME/Applications")" "$(app_bundle_path "$SYSTEM_APP_DIR")"; do
    if { [ -e "$cand" ] || [ -L "$cand" ]; } && ! is_owned_quotum_bundle "$cand"; then
      die "错误：跳过删除 ${cand}（不是有效的 Quotum.app 或存在符号链接/普通文件，已中止卸载并原样保留）。"
    fi
  done
fi

# 1. 停止正在运行的受管 Quotum（仅默认目录卸载；若无法停止或 pgrep 探测异常必须立即中止，绝不在进程存活或状态不明时删除 instance.lock 或应用目录）
stop_quotum_checked

# 2. 删除应用包（均经过 io.github.quotum 归属核验）
if [ -n "${APP_DIR:-}" ]; then
  remove_quotum_bundle_checked "$(app_bundle_path "$APP_DIR")"
else
  remove_quotum_bundle_checked "$(app_bundle_path "$HOME/Applications")"
  remove_quotum_bundle_checked "$(app_bundle_path "$SYSTEM_APP_DIR")"
fi

# 3. B-05 修复：清理单实例锁前检测是否仍有自定义目录实例在运行或锁正被持有，避免破坏单实例互斥
LOCK_FILE="$HOME/Library/Application Support/Quotum/instance.lock"
lock_in_use=0
other_rc=0
is_any_quotum_running || other_rc=$?
if [ "$other_rc" -eq 0 ] || [ "$other_rc" -ge 2 ]; then
  lock_in_use=1
else
  busy_rc=0
  is_lock_file_busy "$LOCK_FILE" || busy_rc=$?
  if [ "$busy_rc" -eq 0 ] || [ "$busy_rc" -ge 2 ]; then
    lock_in_use=1
  fi
fi
if [ "$lock_in_use" -eq 1 ]; then
  echo "提示：检测到仍有其他位置的 Quotum 实例正在运行或锁文件被占用，已保留单实例锁 ${LOCK_FILE}。"
else
  remove_path_checked "$LOCK_FILE"
fi

# 4. 可选清理偏好设置、应用支持目录与日志文件
if ask_purge; then
  if [ "$lock_in_use" -eq 1 ]; then
    echo "提示：单实例锁仍在被其他运行实例占用，已保留 ~/Library/Application Support/Quotum。"
  else
    remove_path_checked "$HOME/Library/Application Support/Quotum"
  fi
  remove_path_checked "$HOME/Library/Logs/Quotum.log"
  if defaults read io.github.quotum >/dev/null 2>&1; then
    if ! defaults delete io.github.quotum 2>/dev/null; then
      echo "错误：无法删除偏好域 io.github.quotum" >&2
      failed=1
    fi
  fi
fi

if [ "$failed" -ne 0 ]; then
  echo "Quotum 卸载未完全成功，请根据上方错误提示检查权限后重试。" >&2
  exit 1
fi

echo "已卸载 Quotum。"

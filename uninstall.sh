#!/usr/bin/env bash
# CrossPet 卸载：停止运行进程 → 删除应用包与运行锁 → 可选清理偏好设置与日志（真实反映成功/失败，不假报成功）
set -uo pipefail
cd "$(dirname "$0")"

failed=0

ask_purge() {
  if [ "${CROSSPET_PURGE_DATA:-}" = "1" ]; then
    return 0
  fi
  if [ "${CROSSPET_PURGE_DATA:-}" = "0" ]; then
    return 1
  fi
  local a=""
  if [ -t 0 ]; then
    printf "是否一并删除偏好设置与运行日志（~/Library/Application Support/CrossPet、~/Library/Logs/CrossPet.log 与 io.github.crosspet 配置）？[y/N] "
    read -r a || a=""
  elif [ -r /dev/tty ]; then
    printf "是否一并删除偏好设置与运行日志（~/Library/Application Support/CrossPet、~/Library/Logs/CrossPet.log 与 io.github.crosspet 配置）？[y/N] " > /dev/tty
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
LEGACY_TMP_DIR=$(normalize_dir "${CROSSPET_TMP_DIR:-/tmp/crosspet}")
[ -n "$LEGACY_TMP_DIR" ] || LEGACY_TMP_DIR="/tmp/crosspet"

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
    *) die "错误：进程检测（pgrep）异常退出（退出码 ${rc}），已中止卸载以保护应用与运行锁。" ;;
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
      die "错误：无法停止正在运行的 CrossPet 进程，已中止卸载以避免损坏运行中的实例。"
    fi
  fi
}

# 自定义目录卸载：仅移除指定目录下的 CrossPet.app，绝不碰默认运行实例、instance.lock、开机自启项或全局偏好/支持目录
if is_custom_app_dir; then
  TARGET_APP=$(app_bundle_path "$APP_DIR")
  remove_path_checked "$TARGET_APP"
  if [ "$failed" -ne 0 ]; then
    echo "CrossPet 卸载未完全成功，请根据上方错误提示检查权限后重试。" >&2
    exit 1
  fi
  echo "已卸载指定目录的 CrossPet（${TARGET_APP}），未改动全局配置与运行状态。"
  exit 0
fi

# 1. 停止正在运行的 CrossPet（仅默认目录卸载；若无法停止或 pgrep 探测异常必须立即中止，绝不在进程存活或状态不明时删除 instance.lock 或应用目录）
stop_crosspet_checked

# 2. 删除应用包
if [ -n "${APP_DIR:-}" ]; then
  remove_path_checked "$(app_bundle_path "$APP_DIR")"
else
  remove_path_checked "$(app_bundle_path "$HOME/Applications")"
  remove_path_checked "$(app_bundle_path "$SYSTEM_APP_DIR")"
fi

# 3. 清理临时运行文件与单实例锁
remove_path_checked "$LEGACY_TMP_DIR"
remove_path_checked "$HOME/Library/Application Support/CrossPet/instance.lock"

# 4. 可选清理偏好设置、应用支持目录与日志文件
if ask_purge; then
  remove_path_checked "$HOME/Library/Application Support/CrossPet"
  remove_path_checked "$HOME/Library/Logs/CrossPet.log"
  if defaults read io.github.crosspet >/dev/null 2>&1; then
    if ! defaults delete io.github.crosspet 2>/dev/null; then
      echo "错误：无法删除偏好域 io.github.crosspet" >&2
      failed=1
    fi
  fi
fi

if [ "$failed" -ne 0 ]; then
  echo "CrossPet 卸载未完全成功，请根据上方错误提示检查权限后重试。" >&2
  exit 1
fi

echo "已卸载 CrossPet。"

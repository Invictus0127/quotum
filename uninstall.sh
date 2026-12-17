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

# 自定义目录卸载：仅移除指定目录下的 CrossPet.app，绝不碰默认运行实例、instance.lock、开机自启项或全局偏好/支持目录
if is_custom_app_dir; then
  remove_path_checked "$CROSSPET_APP_DIR/CrossPet.app"
  if [ "$failed" -ne 0 ]; then
    echo "CrossPet 卸载未完全成功，请根据上方错误提示检查权限后重试。" >&2
    exit 1
  fi
  echo "已卸载指定目录的 CrossPet（$CROSSPET_APP_DIR/CrossPet.app），未改动全局配置与运行状态。"
  exit 0
fi

# 1. 停止正在运行的 CrossPet（仅默认目录卸载；若无法停止必须立即中止，绝不在进程存活时删除 instance.lock 或应用目录）
if pgrep -x CrossPet >/dev/null 2>&1; then
  pkill -x CrossPet 2>/dev/null || true
  for _ in 1 2 3 4 5 6 7 8 9 10; do
    pgrep -x CrossPet >/dev/null 2>&1 || break
    sleep 0.2
  done
  if pgrep -x CrossPet >/dev/null 2>&1; then
    pkill -9 -x CrossPet 2>/dev/null || true
    for _ in 1 2 3 4 5; do
      pgrep -x CrossPet >/dev/null 2>&1 || break
      sleep 0.2
    done
  fi
  if pgrep -x CrossPet >/dev/null 2>&1; then
    echo "错误：无法停止正在运行的 CrossPet 进程，已中止卸载以避免损坏运行中的实例。" >&2
    exit 1
  fi
fi

# 2. 删除应用包
if [ -n "${CROSSPET_APP_DIR:-}" ]; then
  remove_path_checked "$CROSSPET_APP_DIR/CrossPet.app"
else
  remove_path_checked "$HOME/Applications/CrossPet.app"
  remove_path_checked "/Applications/CrossPet.app"
fi

# 3. 清理临时运行文件与单实例锁
remove_path_checked "/tmp/crosspet"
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

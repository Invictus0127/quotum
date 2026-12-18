#!/usr/bin/env bash
# CrossPet 一条命令安装 / 更新 / 卸载（纯原生 macOS 菜单栏 AI 额度监控工具）
#
#   安装或更新：curl -fsSL https://raw.githubusercontent.com/lokicorvus/crosspet/main/get.sh | bash
#   卸载：      curl -fsSL https://raw.githubusercontent.com/lokicorvus/crosspet/main/get.sh | bash -s -- uninstall
#
# 可选环境变量：
#   CROSSPET_APP_DIR=/path         装到指定目录（此时不关闭正在运行的默认位置 CrossPet，也不动其他位置旧版）
#   CROSSPET_PREFER_DIR=/path      优先安装目录（系统应用目录或 $HOME/Applications）
#   CROSSPET_SYSTEM_APP_DIR=/path  覆写系统应用目录（默认 /Applications，供测试/隔离环境使用）
#   CROSSPET_NO_OPEN=1         装完不自动启动
#   CROSSPET_TAG=vX.Y.Z        安装指定版本标签；默认最新正式版
#   CROSSPET_PURGE_DATA=1|0    卸载时是否自动清理偏好设置与日志（1=清理，0=保留，未设则终端询问）
set -euo pipefail

REPO_SLUG="lokicorvus/crosspet"
ACTION="${1:-install}"

bold() { printf "\n\033[1m%s\033[0m\n" "$1"; }
die() { printf "\n\033[31m%s\033[0m\n" "$1" >&2; exit 1; }

# 通过 curl | bash 运行时，标准输入是脚本本身，提问要从终端读
ask() {
  local a=""
  if [ -r /dev/tty ]; then
    printf "%s [y/N] " "$1" > /dev/tty
    read -r a < /dev/tty || a=""
  fi
  [ "$a" = "y" ] || [ "$a" = "Y" ]
}

[ "$(uname)" = "Darwin" ] || die "CrossPet 只支持 macOS。"
major=$(sw_vers -productVersion | cut -d. -f1)
[ "$major" -ge 13 ] || die "CrossPet 需要 macOS 13 或以上（你的是 $(sw_vers -productVersion)）。"

if [ -n "${TMPDIR:-}" ]; then
  TMP=$(mktemp -d "${TMPDIR%/}/crosspet.XXXXXXXXXX")
else
  TMP=$(mktemp -d)
fi
trap 'rm -rf "$TMP"' EXIT

latest_tag() {
  curl -fsSLI -o /dev/null -w '%{url_effective}' "https://github.com/$REPO_SLUG/releases/latest" | sed 's#.*/tag/##'
}

remove_path_checked() {
  local target="$1"
  if [ ! -e "$target" ] && [ ! -L "$target" ]; then
    return 0
  fi
  if ! rm -rf "$target"; then
    echo "错误：无法删除 $target" >&2
    return 1
  fi
  if [ -e "$target" ] || [ -L "$target" ]; then
    echo "错误：删除后仍残留 $target" >&2
    return 1
  fi
  return 0
}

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

if [ "$ACTION" = "uninstall" ]; then
  bold "卸载 CrossPet"
  failed=0

  # 自定义目录卸载：仅删除目标目录下的 CrossPet.app，绝不碰默认运行实例、instance.lock、开机自启项或全局偏好/支持目录
  if is_custom_app_dir; then
    TARGET_APP=$(app_bundle_path "$APP_DIR")
    remove_path_checked "$TARGET_APP" || failed=1
    if [ "$failed" -ne 0 ]; then
      die "卸载未完全成功，请检查上方权限报错后重试。"
    fi
    bold "已卸载指定目录的 CrossPet（${TARGET_APP}），未改动全局配置与运行状态。"
    exit 0
  fi

  # 默认目录卸载：若停止进程失败或 pgrep 探测异常，必须立即中止并非 0 退出，绝不在进程仍存活或状态不明时删除 instance.lock 或应用目录
  stop_crosspet_checked

  if [ -n "${APP_DIR:-}" ]; then
    remove_path_checked "$(app_bundle_path "$APP_DIR")" || failed=1
  else
    remove_path_checked "$(app_bundle_path "$SYSTEM_APP_DIR")" || failed=1
    remove_path_checked "$(app_bundle_path "$HOME/Applications")" || failed=1
  fi

  remove_path_checked "$LEGACY_TMP_DIR" || failed=1
  remove_path_checked "$HOME/Library/Application Support/CrossPet/instance.lock" || failed=1

  should_purge=0
  if [ "${CROSSPET_PURGE_DATA:-}" = "1" ]; then
    should_purge=1
  elif [ "${CROSSPET_PURGE_DATA:-}" != "0" ]; then
    if ask "要一并删除偏好设置与运行日志吗（~/Library/Application Support/CrossPet、~/Library/Logs/CrossPet.log）？"; then
      should_purge=1
    fi
  fi

  if [ "$should_purge" -eq 1 ]; then
    remove_path_checked "$HOME/Library/Application Support/CrossPet" || failed=1
    remove_path_checked "$HOME/Library/Logs/CrossPet.log" || failed=1
    if defaults read io.github.crosspet >/dev/null 2>&1; then
      if ! defaults delete io.github.crosspet 2>/dev/null; then
        echo "错误：无法删除偏好域 io.github.crosspet" >&2
        failed=1
      fi
    fi
  fi

  if [ "$failed" -ne 0 ]; then
    die "卸载未完全成功，请检查上方权限报错后重试。"
  fi
  bold "已卸载 CrossPet。"
  exit 0
fi

[ "$ACTION" = "install" ] || die "不认识的参数：${ACTION}（可用 install 或 uninstall）"

bold "1/2 下载最新版"
TAG=${CROSSPET_TAG:-$(latest_tag)}
[ -n "$TAG" ] || die "查不到最新版本，请检查网络。"
echo "最新版本：$TAG"

ASSET="https://github.com/$REPO_SLUG/releases/download/$TAG/CrossPet-macOS.zip"
curl -fsIL -o /dev/null "$ASSET" || ASSET="https://github.com/$REPO_SLUG/releases/download/$TAG/CrossPet.zip"
if [ -n "${CROSSPET_PROGRESS_FILE:-}" ]; then
  curl -fL --progress-bar -o "$TMP/CrossPet.zip" "$ASSET" 2>"$CROSSPET_PROGRESS_FILE" || die "下载失败，请检查网络后重试。"
else
  curl -fL --progress-bar -o "$TMP/CrossPet.zip" "$ASSET"
fi
ditto -x -k "$TMP/CrossPet.zip" "$TMP/app"
[ -d "$TMP/app/CrossPet.app" ] || die "下载的安装包不完整，请重试。"

bold "2/2 安装"
if [ -n "${APP_DIR:-}" ]; then
  DEST="$APP_DIR"
elif [ -n "${CROSSPET_PREFER_DIR:-}" ] && { is_same_path "$CROSSPET_PREFER_DIR" "$SYSTEM_APP_DIR" || is_same_path "$CROSSPET_PREFER_DIR" "$HOME/Applications"; }; then
  DEST=$(normalize_dir "$CROSSPET_PREFER_DIR")
elif [ -d "$(app_bundle_path "$HOME/Applications")" ] && [ ! -d "$(app_bundle_path "$SYSTEM_APP_DIR")" ]; then
  DEST=$(normalize_dir "$HOME/Applications")
elif [ -w "$SYSTEM_APP_DIR" ]; then
  DEST=$(normalize_dir "$SYSTEM_APP_DIR")
else
  DEST=$(normalize_dir "$HOME/Applications")
fi
mkdir -p "$DEST"
DEST=$(normalize_dir "$DEST")
TARGET_APP=$(app_bundle_path "$DEST")

if ! is_custom_app_dir; then
  stop_crosspet_checked
fi

install_app_atomically "$TMP/app/CrossPet.app" "$DEST"

if ! is_custom_app_dir; then
  for other in "$SYSTEM_APP_DIR" "$HOME/Applications"; do
    other_norm=$(normalize_dir "$other")
    candidate=$(app_bundle_path "$other_norm")
    if ! is_same_path "$other_norm" "$DEST" && { [ -d "$candidate" ] || [ -L "$candidate" ]; } && [ ! "$candidate" -ef "$TARGET_APP" ]; then
      rm -rf "$candidate"
      echo "已删除旧位置的 $candidate"
    fi
  done
fi

[ -d "$TARGET_APP" ] || die "错误：安装完成后未检测到目标应用 ${TARGET_APP}。"

echo "已安装到 $TARGET_APP"
if [ -z "${CROSSPET_NO_OPEN:-}" ]; then
  open "$TARGET_APP"
  bold "装好了！CrossPet 已在顶部菜单栏启动。"
else
  bold "已安装（未自动启动）：$TARGET_APP"
fi
echo "· 左键点击菜单栏图标：查看 Gemini / Claude / GPT 实时额度进度条"
echo "· 右键点击菜单栏图标：立即刷新、开关各平台显示、设置开机自启或打开「偏好设置…」"
echo "· 以后更新：再运行一次同一条安装命令"
echo "· 卸载：curl -fsSL https://raw.githubusercontent.com/$REPO_SLUG/main/get.sh | bash -s -- uninstall"

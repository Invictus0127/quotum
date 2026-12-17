#!/usr/bin/env bash
# CrossPet 一条命令安装 / 更新 / 卸载（纯原生 macOS 菜单栏 AI 额度监控工具）
#
#   安装或更新：curl -fsSL https://raw.githubusercontent.com/lokicorvus/crosspet/main/get.sh | bash
#   卸载：      curl -fsSL https://raw.githubusercontent.com/lokicorvus/crosspet/main/get.sh | bash -s -- uninstall
#
# 可选环境变量：
#   CROSSPET_APP_DIR=/path     装到指定目录（此时不关闭正在运行的默认位置 CrossPet，也不动其他位置旧版）
#   CROSSPET_PREFER_DIR=/path  优先安装目录（/Applications 或 $HOME/Applications）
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

TMP=$(mktemp -d)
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

if [ "$ACTION" = "uninstall" ]; then
  bold "卸载 CrossPet"
  failed=0

  # 自定义目录卸载：仅删除目标目录下的 CrossPet.app，绝不碰默认运行实例、instance.lock、开机自启项或全局偏好/支持目录
  if is_custom_app_dir; then
    remove_path_checked "$CROSSPET_APP_DIR/CrossPet.app" || failed=1
    if [ "$failed" -ne 0 ]; then
      die "卸载未完全成功，请检查上方权限报错后重试。"
    fi
    bold "已卸载指定目录的 CrossPet（$CROSSPET_APP_DIR/CrossPet.app），未改动全局配置与运行状态。"
    exit 0
  fi

  # 默认目录卸载：若停止进程失败，必须立即中止并非 0 退出，绝不在进程仍存活时删除 instance.lock 或应用目录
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
      die "错误：无法停止正在运行的 CrossPet 进程，已中止卸载以避免损坏运行中的实例。"
    fi
  fi

  if [ -n "${CROSSPET_APP_DIR:-}" ]; then
    remove_path_checked "$CROSSPET_APP_DIR/CrossPet.app" || failed=1
  else
    remove_path_checked "/Applications/CrossPet.app" || failed=1
    remove_path_checked "$HOME/Applications/CrossPet.app" || failed=1
  fi

  remove_path_checked "/tmp/crosspet" || failed=1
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
if [ -n "${CROSSPET_APP_DIR:-}" ]; then
  DEST="$CROSSPET_APP_DIR"
elif [ "${CROSSPET_PREFER_DIR:-}" = "/Applications" ] || [ "${CROSSPET_PREFER_DIR:-}" = "$HOME/Applications" ]; then
  DEST="$CROSSPET_PREFER_DIR"
elif [ -d "$HOME/Applications/CrossPet.app" ] && [ ! -d /Applications/CrossPet.app ]; then
  DEST="$HOME/Applications"
elif [ -w /Applications ]; then
  DEST="/Applications"
else
  DEST="$HOME/Applications"
fi
mkdir -p "$DEST"

if ! is_custom_app_dir; then
  pkill -a -x CrossPet 2>/dev/null || true
  for _ in 1 2 3 4 5 6 7 8 9 10; do
    pgrep -x CrossPet >/dev/null 2>&1 || break
    sleep 0.2
  done
fi

install_app_atomically "$TMP/app/CrossPet.app" "$DEST"

if ! is_custom_app_dir; then
  for other in /Applications "$HOME/Applications"; do
    if [ "$other" != "$DEST" ] && [ -d "$other/CrossPet.app" ]; then
      rm -rf "$other/CrossPet.app"
      echo "已删除旧位置的 $other/CrossPet.app"
    fi
  done
fi

echo "已安装到 $DEST/CrossPet.app"
if [ -z "${CROSSPET_NO_OPEN:-}" ]; then
  open "$DEST/CrossPet.app"
  bold "装好了！CrossPet 已在顶部菜单栏启动。"
else
  bold "已安装（未自动启动）：$DEST/CrossPet.app"
fi
echo "· 左键点击菜单栏图标：查看 Gemini / Claude / GPT 实时额度进度条"
echo "· 右键点击菜单栏图标：立即刷新、开关各平台显示、设置开机自启或打开「偏好设置…」"
echo "· 以后更新：再运行一次同一条安装命令"
echo "· 卸载：curl -fsSL https://raw.githubusercontent.com/$REPO_SLUG/main/get.sh | bash -s -- uninstall"

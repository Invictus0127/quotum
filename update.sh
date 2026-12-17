#!/usr/bin/env bash
# CrossPet 源码更新：拉取最新代码 → 重新编译纯原生菜单栏 App → 替换安装并重启
set -euo pipefail
cd "$(dirname "$0")"

die() { printf "\n\033[31m%s\033[0m\n" "$1" >&2; exit 1; }

[ "$(uname)" = "Darwin" ] || die "CrossPet 只支持 macOS。"
command -v swiftc >/dev/null 2>&1 || die "未找到 swiftc，请先安装命令行工具：xcode-select --install"

if [ -z "${CROSSPET_SKIP_PULL:-}" ]; then
  git pull --ff-only
fi

./app/build.sh

if [ -n "${CROSSPET_APP_DIR:-}" ]; then
  DEST="$CROSSPET_APP_DIR"
elif [ -d "$HOME/Applications/CrossPet.app" ]; then
  DEST="$HOME/Applications"
elif [ -d "/Applications/CrossPet.app" ] && [ -w "/Applications" ]; then
  DEST="/Applications"
else
  DEST="$HOME/Applications"
fi
mkdir -p "$DEST"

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

if ! is_custom_app_dir; then
  pkill -x CrossPet 2>/dev/null || true
  for _ in 1 2 3 4 5 6 7 8 9 10; do
    pgrep -x CrossPet >/dev/null 2>&1 || break
    sleep 0.2
  done
fi

install_app_atomically "build/CrossPet.app" "$DEST"

VERSION=$(cat VERSION 2>/dev/null || echo "dev")
if [ -z "${CROSSPET_NO_OPEN:-}" ]; then
  open "$DEST/CrossPet.app"
  echo "已更新到 ${VERSION}（$DEST/CrossPet.app）并重启 CrossPet。"
else
  echo "已更新到 ${VERSION}（$DEST/CrossPet.app，未自动启动）。"
fi

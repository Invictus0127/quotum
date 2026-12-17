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

if [ -z "${CROSSPET_APP_DIR:-}" ]; then
  pkill -x CrossPet 2>/dev/null || true
  for _ in 1 2 3 4 5; do
    pgrep -x CrossPet >/dev/null 2>&1 || break
    sleep 0.2
  done
fi

rm -rf "$DEST/CrossPet.app"
ditto build/CrossPet.app "$DEST/CrossPet.app"
xattr -dr com.apple.quarantine "$DEST/CrossPet.app" 2>/dev/null || true

if [ -z "${CROSSPET_NO_OPEN:-}" ]; then
  open "$DEST/CrossPet.app"
fi

VERSION=$(cat VERSION 2>/dev/null || echo "dev")
echo "已更新到 ${VERSION}（$DEST/CrossPet.app）并重启 CrossPet。"

#!/usr/bin/env bash
# Quotum 一条命令安装 / 更新 / 卸载（纯原生 macOS 菜单栏 AI 额度监控工具）
#
#   安装或更新：curl -fsSL https://raw.githubusercontent.com/Invictus0127/quotum/main/get.sh | bash
#   卸载：      curl -fsSL https://raw.githubusercontent.com/Invictus0127/quotum/main/get.sh | bash -s -- uninstall
#
# 可选环境变量：
#   QUOTUM_APP_DIR=/path         装到指定目录（此时不关闭正在运行的默认位置 Quotum，也不动其他位置旧版）
#   QUOTUM_PREFER_DIR=/path      优先安装目录（系统应用目录或 $HOME/Applications）
#   QUOTUM_SYSTEM_APP_DIR=/path  覆写系统应用目录（默认 /Applications，供测试/隔离环境使用）
#   QUOTUM_NO_OPEN=1             装完不自动启动
#   QUOTUM_TAG=vX.Y.Z            安装指定版本标签；默认最新正式版
#   QUOTUM_PURGE_DATA=1|0        卸载时是否自动清理偏好设置与日志（1=清理，0=保留，未设则终端询问）
set -euo pipefail

REPO_SLUG="Invictus0127/quotum"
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

[ "$(uname)" = "Darwin" ] || die "Quotum 只支持 macOS。"
major=$(sw_vers -productVersion | cut -d. -f1)
[ "$major" -ge 13 ] || die "Quotum 需要 macOS 13 或以上（你的是 $(sw_vers -productVersion)）。"

if [ -n "${TMPDIR:-}" ]; then
  TMP=$(mktemp -d "${TMPDIR%/}/quotum.XXXXXXXXXX")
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
  # B4 修复：所有破坏性替换/删除前必须核验旧目标确为真实目录（绝不跟随软链接、绝不删普通文件）且 Bundle ID 为 io.github.quotum
  [ ! -L "$target" ] && [ -d "$target" ] || return 1
  [ -f "$target/Contents/Info.plist" ] && [ ! -L "$target/Contents/Info.plist" ] || return 1
  bid=$(plutil -extract CFBundleIdentifier raw -o - "$target/Contents/Info.plist" 2>/dev/null || true)
  [ "$bid" = "io.github.quotum" ]
}

remove_quotum_bundle_checked() {
  local target="$1"
  if [ ! -e "$target" ] && [ ! -L "$target" ]; then
    return 0
  fi
  if ! is_owned_quotum_bundle "$target"; then
    echo "错误：跳过删除 ${target}（不是有效的 Quotum.app 或为符号链接/普通文件，已原样保留）。" >&2
    return 1
  fi
  remove_path_checked "$target"
}

is_quotum_running() {
  local rc=0
  pgrep -u "$(id -u)" -x Quotum >/dev/null 2>&1 || rc=$?
  case "$rc" in
    0) return 0 ;;
    1) return 1 ;;
    *) die "错误：进程检测（pgrep）异常退出（退出码 ${rc}），已中止操作以保护应用与运行锁。" ;;
  esac
}

find_managed_quotum_pids() {
  local pids="" pid="" comm="" matched="" rc=0
  local bin_home bin_sys bin_extra=""
  bin_home="$(app_bundle_path "$HOME/Applications")/Contents/MacOS/Quotum"
  bin_sys="$(app_bundle_path "$SYSTEM_APP_DIR")/Contents/MacOS/Quotum"
  if [ -n "${1:-}" ]; then
    bin_extra="$1/Contents/MacOS/Quotum"
  fi
  pids=$(pgrep -u "$(id -u)" -x Quotum 2>/dev/null) || rc=$?
  case "$rc" in
    0) ;;
    1) return 1 ;;
    *) return 2 ;;
  esac
  # 若外部测试 stub 仅返回 0 而无 PID 列表，向上层返回 0 以便保持轮询/诊断语义
  if [ -z "$pids" ]; then
    return 0
  fi
  for pid in $pids; do
    comm=$(ps -ww -o comm= -p "$pid" 2>/dev/null | sed 's/^[[:space:]]*//;s/[[:space:]]*$//') || continue
    for expected in "$bin_home" "$bin_sys" "$bin_extra"; do
      [ -n "$expected" ] || continue
      if [ "$comm" = "$expected" ] || { [ -n "$comm" ] && [ -e "$comm" ] && [ -e "$expected" ] && [ "$comm" -ef "$expected" ]; }; then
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

verify_app_bundle() {
  local bundle="$1" bid=""
  [ -d "$bundle" ] || return 1
  [ -f "$bundle/Contents/MacOS/Quotum" ] && [ ! -L "$bundle/Contents/MacOS/Quotum" ] && [ -x "$bundle/Contents/MacOS/Quotum" ] || return 1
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
      # R10 修复：pgrep 返回异常码（如 3）时必须进入回滚恢复旧包，绝不直接 die 跳过回滚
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
  verify_app_bundle "$src" || die "错误：下载的应用包不完整或签名校验未通过，请重试。"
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

if [ "$ACTION" = "uninstall" ]; then
  bold "卸载 Quotum"
  failed=0

  # 自定义目录卸载：仅删除经归属校验的 Quotum.app，绝不碰默认运行实例、instance.lock、开机自启项或全局偏好/支持目录
  if is_custom_app_dir; then
    TARGET_APP=$(app_bundle_path "$APP_DIR")
    remove_quotum_bundle_checked "$TARGET_APP" || failed=1
    if [ "$failed" -ne 0 ]; then
      die "卸载未完全成功，请检查上方报错后重试。"
    fi
    bold "已卸载指定目录的 Quotum（${TARGET_APP}），未改动全局配置与运行状态。"
    exit 0
  fi

  # 默认目录卸载：若停止进程失败或 pgrep 探测异常，必须立即中止并非 0 退出，绝不在进程仍存活或状态不明时删除 instance.lock 或应用目录
  stop_quotum_checked

  if [ -n "${APP_DIR:-}" ]; then
    remove_quotum_bundle_checked "$(app_bundle_path "$APP_DIR")" || failed=1
  else
    remove_quotum_bundle_checked "$(app_bundle_path "$SYSTEM_APP_DIR")" || failed=1
    remove_quotum_bundle_checked "$(app_bundle_path "$HOME/Applications")" || failed=1
  fi

  remove_path_checked "$HOME/Library/Application Support/Quotum/instance.lock" || failed=1

  should_purge=0
  if [ "${QUOTUM_PURGE_DATA:-}" = "1" ]; then
    should_purge=1
  elif [ "${QUOTUM_PURGE_DATA:-}" != "0" ]; then
    if ask "要一并删除偏好设置与运行日志吗（~/Library/Application Support/Quotum、~/Library/Logs/Quotum.log）？"; then
      should_purge=1
    fi
  fi

  if [ "$should_purge" -eq 1 ]; then
    remove_path_checked "$HOME/Library/Application Support/Quotum" || failed=1
    remove_path_checked "$HOME/Library/Logs/Quotum.log" || failed=1
    if defaults read io.github.quotum >/dev/null 2>&1; then
      if ! defaults delete io.github.quotum 2>/dev/null; then
        echo "错误：无法删除偏好域 io.github.quotum" >&2
        failed=1
      fi
    fi
  fi

  if [ "$failed" -ne 0 ]; then
    die "卸载未完全成功，请检查上方权限报错后重试。"
  fi
  bold "已卸载 Quotum。"
  exit 0
fi

[ "$ACTION" = "install" ] || die "不认识的参数：${ACTION}（可用 install 或 uninstall）"

bold "1/2 下载最新版"
TAG=${QUOTUM_TAG:-$(latest_tag)}
[ -n "$TAG" ] || die "查不到最新版本，请检查网络。"
echo "最新版本：$TAG"

ASSET="https://github.com/$REPO_SLUG/releases/download/$TAG/Quotum-macOS.zip"
curl -fsIL -o /dev/null "$ASSET" || ASSET="https://github.com/$REPO_SLUG/releases/download/$TAG/Quotum.zip"
if [ -n "${QUOTUM_PROGRESS_FILE:-}" ]; then
  curl -fL --progress-bar -o "$TMP/Quotum.zip" "$ASSET" 2>"$QUOTUM_PROGRESS_FILE" || die "下载失败，请检查网络后重试。"
else
  curl -fL --progress-bar -o "$TMP/Quotum.zip" "$ASSET"
fi
EXPECTED_SHA256="${QUOTUM_EXPECTED_SHA256:-}"
if [ -z "$EXPECTED_SHA256" ]; then
  curl -fsSL -o "$TMP/Quotum.zip.sha256" "${ASSET}.sha256" || die "错误：无法获取发布包 SHA-256 校验文件（${ASSET}.sha256），已中止安装。"
  EXPECTED_SHA256=$(awk '{print $1}' "$TMP/Quotum.zip.sha256" | tr 'A-F' 'a-f')
fi
EXPECTED_LOWER=$(printf '%s' "$EXPECTED_SHA256" | tr 'A-F' 'a-f')
printf '%s' "$EXPECTED_LOWER" | grep -Eq '^[0-9a-f]{64}$' || die "错误：发布包 SHA-256 校验摘要格式无效，已中止安装。"
ACTUAL_SHA256=$(shasum -a 256 "$TMP/Quotum.zip" | awk '{print $1}' | tr 'A-F' 'a-f')
[ "$ACTUAL_SHA256" = "$EXPECTED_LOWER" ] || die "错误：下载包 SHA-256 校验不匹配（期望 ${EXPECTED_LOWER}，实际 ${ACTUAL_SHA256}），已中止安装。"
ditto -x -k "$TMP/Quotum.zip" "$TMP/app"
verify_app_bundle "$TMP/app/Quotum.app" || die "下载的安装包不完整或签名校验未通过，请重试。"

bold "2/2 安装"
if [ -n "${APP_DIR:-}" ]; then
  DEST="$APP_DIR"
elif [ -n "${QUOTUM_PREFER_DIR:-}" ] && { is_same_path "$QUOTUM_PREFER_DIR" "$SYSTEM_APP_DIR" || is_same_path "$QUOTUM_PREFER_DIR" "$HOME/Applications"; }; then
  DEST=$(normalize_dir "$QUOTUM_PREFER_DIR")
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
  stop_quotum_checked
fi

install_app_atomically "$TMP/app/Quotum.app" "$DEST"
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
if ! is_custom_app_dir; then
  for other in "$SYSTEM_APP_DIR" "$HOME/Applications"; do
    other_norm=$(normalize_dir "$other")
    candidate=$(app_bundle_path "$other_norm")
    if ! is_same_path "$other_norm" "$DEST" && { [ -e "$candidate" ] || [ -L "$candidate" ]; } && [ ! "$candidate" -ef "$TARGET_APP" ]; then
      if is_owned_quotum_bundle "$candidate"; then
        rm -rf "$candidate"
        echo "已删除旧位置的 $candidate"
      else
        echo "跳过旧位置 ${candidate}（不是有效的 Quotum.app，已保留）" >&2
      fi
    fi
  done
fi

if [ "$SKIPPED_OPEN_DUE_TO_RUNNING" -eq 1 ]; then
  bold "已安装到 ${TARGET_APP}，当前已有 Quotum 在运行，未自动切换。"
elif [ -z "${QUOTUM_NO_OPEN:-}" ]; then
  bold "装好了！Quotum 已在顶部菜单栏启动。"
else
  bold "已安装（未自动启动）：$TARGET_APP"
fi
echo "· 左键点击菜单栏图标：查看 Gemini / Claude / GPT 实时额度进度条"
echo "· 右键点击菜单栏图标：查看 Gemini API 支出与赠金、开关各平台显示、设置开机自启或打开「偏好设置…」"
echo "· 以后更新：再运行一次同一条安装命令"
echo "· 卸载：curl -fsSL https://raw.githubusercontent.com/$REPO_SLUG/main/get.sh | bash -s -- uninstall"

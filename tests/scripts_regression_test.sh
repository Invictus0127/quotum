#!/usr/bin/env bash
# 隔离脚本回归测试（强制双层宿主机写边界防护：PATH 级受限 wrapper + macOS sandbox-exec，100% 零宿主机副作用）：
# - B0（四审 Blocker）：QUOTUM_SYSTEM_APP_DIR 参数化隔离、旧系统包清理、同路径（含尾斜杠/软链接）防误删、强制越界写/删拦截
# - B1：get.sh / install.sh / update.sh / uninstall.sh 尾斜杠与软链接目录规范化 + -ef 同对象保护 + 安装后 [ -d "$TARGET_APP" ] 校验
# - B2：uninstall.sh 与 get.sh 严格区分 pgrep 退出码 0 / 1 / >=2（stub pgrep 返回 3 时立即非 0 中止且保留应用包与 instance.lock）
# - R1：get.sh / install.sh / update.sh 替换与回滚双重 mv 失败时如实报错并打印备份路径，绝不谎称已回滚
set -euo pipefail

# 清空外层 shell 继承的覆盖环境变量，仅在各测试用例内按需显式注入
unset QUOTUM_APP_DIR QUOTUM_SYSTEM_APP_DIR QUOTUM_TMP_DIR QUOTUM_NO_OPEN \
  QUOTUM_PREFER_DIR QUOTUM_TAG QUOTUM_PURGE_DATA QUOTUM_PROGRESS_FILE QUOTUM_SKIP_PULL

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP_ROOT="$(mktemp -d)"
TMP_ROOT_REAL="$(cd -P "$TMP_ROOT" && pwd -P)"
WORK="$TMP_ROOT_REAL"
trap '/bin/rm -rf "$TMP_ROOT_REAL"' EXIT

ISOLATED_TMPDIR="$WORK/tmp"
DEFAULT_SYSTEM_APP_DIR="$WORK/SystemApplications"
mkdir -p "$ISOLATED_TMPDIR" "$DEFAULT_SYSTEM_APP_DIR"

export PYTHONDONTWRITEBYTECODE=1

pass() { printf "PASS %s\n" "$1"; }
fail() { printf "FAIL %s\n" "$1" >&2; exit 1; }

# 0. bash -n 全部脚本语法检查
for s in get.sh install.sh update.sh uninstall.sh; do
  bash -n "$ROOT/$s" || fail "bash -n $s"
done
pass "bash -n syntax check (get.sh / install.sh / update.sh / uninstall.sh)"

# === 构造强制宿主机边界防护层（Layer 1: PATH 级受限 wrapper；Layer 2: macOS sandbox-exec 内核写隔离）===
GUARD_BIN="$WORK/guard-bin"
mkdir -p "$GUARD_BIN"

cat > "$GUARD_BIN/_assert_in_root.py" <<'PY'
import os
import sys

root = os.path.realpath(sys.argv[1])
cmd = sys.argv[2]
mode = sys.argv[3]  # "all" | "dest"
raw_args = sys.argv[4:]

def is_strictly_within(path: str, base: str) -> bool:
    return path.startswith(base + "/")

def is_at_or_within(path: str, base: str) -> bool:
    return path == base or path.startswith(base + "/")

paths = []
end_opts = False
for arg in raw_args:
    if not end_opts and arg == "--":
        end_opts = True
        continue
    if not end_opts and arg.startswith("-") and arg != "-":
        continue
    paths.append(arg)

if mode == "dest":
    targets = paths[-1:] if paths else []
else:
    targets = paths

for raw in targets:
    if not raw:
        continue
    abs_p = os.path.abspath(raw)
    real_p = os.path.realpath(raw)
    stripped = abs_p.rstrip("/") or "/"
    parent_real = os.path.realpath(os.path.dirname(stripped) or "/")
    if not (is_strictly_within(real_p, root) and is_at_or_within(parent_real, root)):
        sys.stderr.write(
            f"HOST_BOUNDARY_VIOLATION: {cmd} attempted to touch '{raw}' "
            f"(resolved='{real_p}', parent='{parent_real}') outside '{root}'\n"
        )
        sys.exit(99)
PY

cat > "$GUARD_BIN/rm" <<EOF
#!/usr/bin/env bash
set -euo pipefail
/usr/bin/python3 "$GUARD_BIN/_assert_in_root.py" "$WORK" "rm" "all" "\$@"
exec /bin/rm "\$@"
EOF

cat > "$GUARD_BIN/mv" <<EOF
#!/usr/bin/env bash
set -euo pipefail
/usr/bin/python3 "$GUARD_BIN/_assert_in_root.py" "$WORK" "mv" "all" "\$@"
exec /bin/mv "\$@"
EOF

cat > "$GUARD_BIN/cp" <<EOF
#!/usr/bin/env bash
set -euo pipefail
/usr/bin/python3 "$GUARD_BIN/_assert_in_root.py" "$WORK" "cp" "dest" "\$@"
exec /bin/cp "\$@"
EOF

cat > "$GUARD_BIN/mkdir" <<EOF
#!/usr/bin/env bash
set -euo pipefail
/usr/bin/python3 "$GUARD_BIN/_assert_in_root.py" "$WORK" "mkdir" "all" "\$@"
exec /bin/mkdir "\$@"
EOF

cat > "$GUARD_BIN/ditto" <<EOF
#!/usr/bin/env bash
set -euo pipefail
/usr/bin/python3 "$GUARD_BIN/_assert_in_root.py" "$WORK" "ditto" "dest" "\$@"
exec /usr/bin/ditto "\$@"
EOF

cat > "$GUARD_BIN/mktemp" <<EOF
#!/usr/bin/env bash
set -euo pipefail
if [ "\$#" -eq 1 ] && [ "\$1" = "-d" ]; then
  exec /usr/bin/mktemp -d "$ISOLATED_TMPDIR/tmp.XXXXXXXXXX"
fi
exec /usr/bin/mktemp "\$@"
EOF

chmod +x "$GUARD_BIN/rm" "$GUARD_BIN/mv" "$GUARD_BIN/cp" "$GUARD_BIN/mkdir" "$GUARD_BIN/ditto" "$GUARD_BIN/mktemp"

SANDBOX_PROFILE="$WORK/write-boundary.sb"
cat > "$SANDBOX_PROFILE" <<EOF
(version 1)
(allow default)
(deny file-write*)
(allow file-write*
  (subpath "$WORK")
  (literal "/dev/null")
  (literal "/dev/tty"))
EOF

USE_SANDBOX=0
if command -v sandbox-exec >/dev/null 2>&1; then
  if sandbox-exec -f "$SANDBOX_PROFILE" /bin/echo ok >/dev/null 2>&1; then
    USE_SANDBOX=1
  fi
fi
[ "$USE_SANDBOX" -eq 1 ] || fail "sandbox-exec write-boundary profile failed to initialize on macOS"

# 统一受保护执行入口：双层防护（sandbox-exec + GUARD_BIN），强制隔离 TMPDIR / QUOTUM_SYSTEM_APP_DIR
run_guarded() {
  local stub_dir="$1"
  shift
  TMPDIR="$ISOLATED_TMPDIR" \
  QUOTUM_SYSTEM_APP_DIR="${QUOTUM_SYSTEM_APP_DIR:-$DEFAULT_SYSTEM_APP_DIR}" \
  PATH="$stub_dir:$GUARD_BIN:$PATH" \
  sandbox-exec -f "$SANDBOX_PROFILE" "$@"
}

# 构造合法签名的最小假 Quotum.app 与发布 zip（含 Info.plist、Bundle ID io.github.quotum、ad-hoc codesign 与 .sha256）
make_signed_fake_bundle() {
  local app_path="$1" marker_val="$2"
  rm -rf "$app_path"
  mkdir -p "$app_path/Contents/MacOS" "$app_path/Contents/Resources"
  cat > "$app_path/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>Quotum</string>
  <key>CFBundleIdentifier</key><string>io.github.quotum</string>
  <key>CFBundleExecutable</key><string>Quotum</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>2.1.1</string>
  <key>CFBundleVersion</key><string>2.1.1</string>
</dict></plist>
PLIST
  printf '#!/bin/sh\nexit 0\n' > "$app_path/Contents/MacOS/Quotum"
  chmod +x "$app_path/Contents/MacOS/Quotum"
  printf '%s\n' "$marker_val" > "$app_path/Contents/Resources/marker.txt"
  codesign --force --deep -s - "$app_path" >/dev/null 2>&1
}

FAKE_SRC="$WORK/fake-src"
mkdir -p "$FAKE_SRC"
make_signed_fake_bundle "$FAKE_SRC/Quotum.app" "new-version"
(cd "$FAKE_SRC" && ditto -c -k --norsrc --noextattr --keepParent Quotum.app "$WORK/Quotum-macOS.zip")
(cd "$WORK" && shasum -a 256 Quotum-macOS.zip > "$WORK/Quotum-macOS.zip.sha256")

# 构造通用无害 stub：pgrep 默认返回 1（无运行实例）、curl 返回本地 zip、open/defaults 禁止碰宿主机
make_base_stubs() {
  local stub_dir="$1"
  mkdir -p "$stub_dir"
  cat > "$stub_dir/pgrep" <<'EOF'
#!/usr/bin/env bash
exit 1
EOF
  cat > "$stub_dir/pkill" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
  cat > "$stub_dir/open" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
  cat > "$stub_dir/defaults" <<'EOF'
#!/usr/bin/env bash
exit 1
EOF
  cat > "$stub_dir/curl" <<EOF
#!/usr/bin/env bash
out=""
prev=""
for arg in "\$@"; do
  if [ "\$prev" = "-o" ]; then
    out="\$arg"
  fi
  prev="\$arg"
done
for arg in "\$@"; do
  if [ "\$arg" = "-fsSLI" ]; then
    printf 'https://github.com/Invictus0127/quotum/releases/tag/v2.0.0-test'
    exit 0
  fi
  if [ "\$arg" = "-fsIL" ]; then
    exit 0
  fi
done
if [ -n "\$out" ] && [ "\$out" != "/dev/null" ]; then
  last_arg="\${@: -1}"
  case "\$last_arg" in
    *.sha256)
      cp "$WORK/Quotum-macOS.zip.sha256" "\$out"
      exit 0
      ;;
  esac
  cp "$WORK/Quotum-macOS.zip" "\$out"
  exit 0
fi
exit 0
EOF
  chmod +x "$stub_dir/pgrep" "$stub_dir/pkill" "$stub_dir/open" "$stub_dir/defaults" "$stub_dir/curl"
}

# === B0-0：越界防护自检（验证 PATH wrapper 与 sandbox-exec 均真实生效且绝不放行宿主机路径）===
GUARD_SELF_STUBS="$WORK/guard-self-stubs"
make_base_stubs "$GUARD_SELF_STUBS"

rc=0
OUT=$(run_guarded "$GUARD_SELF_STUBS" bash -c 'rm -rf /Applications/Quotum.app' 2>&1) || rc=$?
[ "$rc" -eq 99 ] || fail "B0-0a guarded rm did not reject /Applications/Quotum.app (rc=$rc): $OUT"
printf '%s' "$OUT" | grep -q "HOST_BOUNDARY_VIOLATION" || fail "B0-0a missing HOST_BOUNDARY_VIOLATION: $OUT"

rc=0
OUT=$(run_guarded "$GUARD_SELF_STUBS" bash -c "rm -rf '$WORK/../../../Applications/Quotum.app'" 2>&1) || rc=$?
[ "$rc" -eq 99 ] || fail "B0-0b guarded rm did not reject .. traversal (rc=$rc): $OUT"

rc=0
OUT=$(run_guarded "$GUARD_SELF_STUBS" /bin/mkdir "/tmp/quotum-sandbox-escape-$$" 2>&1) || rc=$?
[ "$rc" -ne 0 ] || fail "B0-0c sandbox-exec failed to block direct /bin/mkdir outside TMP_ROOT"
[ ! -e "/tmp/quotum-sandbox-escape-$$" ] || fail "B0-0c direct /bin/mkdir created file on host"

# 模拟漏设/错设 QUOTUM_SYSTEM_APP_DIR=/Applications 且命中系统目录写入时，强制捕获并失败
MISCFG_HOME="$WORK/b0-miscfg-home"
mkdir -p "$MISCFG_HOME/Applications"
rc=0
OUT=$(HOME="$MISCFG_HOME" QUOTUM_SYSTEM_APP_DIR="/Applications" QUOTUM_PREFER_DIR="/Applications" QUOTUM_NO_OPEN=1 run_guarded "$GUARD_SELF_STUBS" bash "$ROOT/get.sh" 2>&1) || rc=$?
[ "$rc" -ne 0 ] || fail "B0-0d misconfigured /Applications target was NOT caught by host boundary guard"
printf '%s' "$OUT" | grep -q "HOST_BOUNDARY_VIOLATION" || fail "B0-0d expected HOST_BOUNDARY_VIOLATION, got: $OUT"
pass "B0-0 host write boundary guard (PATH wrapper + sandbox-exec) catches /Applications and .. escape attempts"

# === B0-1：对照用例 ① —— QUOTUM_SYSTEM_APP_DIR/Quotum.app 存在旧包时，装入默认用户目录后旧包被正常清理 ===
B0_CLEAN_HOME="$WORK/b0-clean-home"
B0_CLEAN_SYS="$WORK/b0-clean-sysapps"
B0_STUBS="$WORK/b0-stubs"
mkdir -p "$B0_CLEAN_HOME/Applications" "$B0_CLEAN_SYS"
make_signed_fake_bundle "$B0_CLEAN_SYS/Quotum.app" "old-system-bundle"
make_base_stubs "$B0_STUBS"

OUT=$(HOME="$B0_CLEAN_HOME" QUOTUM_SYSTEM_APP_DIR="$B0_CLEAN_SYS" QUOTUM_APP_DIR="$B0_CLEAN_HOME/Applications" QUOTUM_NO_OPEN=1 run_guarded "$B0_STUBS" bash "$ROOT/get.sh" 2>&1) || {
  echo "$OUT" >&2
  fail "B0-1 get.sh user-dir install with old system bundle failed"
}
[ -d "$B0_CLEAN_HOME/Applications/Quotum.app" ] || fail "B0-1 user-dir target app missing"
[ "$(cat "$B0_CLEAN_HOME/Applications/Quotum.app/Contents/Resources/marker.txt")" = "new-version" ] || fail "B0-1 user-dir target marker mismatch"
[ ! -e "$B0_CLEAN_SYS/Quotum.app" ] || fail "B0-1 old bundle in QUOTUM_SYSTEM_APP_DIR was NOT cleaned up"
printf '%s' "$OUT" | grep -q "已删除旧位置的" || fail "B0-1 expected cleanup log message: $OUT"
pass "B0-1 get.sh cleans up old QUOTUM_SYSTEM_APP_DIR/Quotum.app after installing into user Applications"

# === B0-2：对照用例 ② —— QUOTUM_SYSTEM_APP_DIR 与目标安装目录为同一路径（尾斜杠 + 软链接）时，目标新包绝不被误删 ===
# 2a: 同路径 + 尾斜杠
B0_SAME_HOME="$WORK/b0-same-home"
B0_SAME_SYS="$WORK/b0-same-sysapps"
mkdir -p "$B0_SAME_HOME/Applications" "$B0_SAME_SYS"
OUT=$(HOME="$B0_SAME_HOME" QUOTUM_SYSTEM_APP_DIR="$B0_SAME_SYS/" QUOTUM_APP_DIR="$B0_SAME_SYS///" QUOTUM_NO_OPEN=1 run_guarded "$B0_STUBS" bash "$ROOT/get.sh" 2>&1) || {
  echo "$OUT" >&2
  fail "B0-2a get.sh same system/target dir with trailing slashes failed"
}
[ -d "$B0_SAME_SYS/Quotum.app" ] || fail "B0-2a target app was mistakenly deleted when SYSTEM_APP_DIR == TARGET"
[ "$(cat "$B0_SAME_SYS/Quotum.app/Contents/Resources/marker.txt")" = "new-version" ] || fail "B0-2a marker mismatch"
if printf '%s' "$OUT" | grep -q "已删除旧位置的"; then
  fail "B0-2a should not attempt old-location deletion when SYSTEM_APP_DIR == TARGET: $OUT"
fi

# 2b: QUOTUM_SYSTEM_APP_DIR 通过软链接指向 $HOME/Applications（带尾斜杠）
B0_SYMLINK_HOME="$WORK/b0-symlink-home"
mkdir -p "$B0_SYMLINK_HOME/Applications"
ln -s "$B0_SYMLINK_HOME/Applications" "$WORK/b0-sys-link"
OUT=$(HOME="$B0_SYMLINK_HOME" QUOTUM_SYSTEM_APP_DIR="$WORK/b0-sys-link/" QUOTUM_APP_DIR="$B0_SYMLINK_HOME/Applications/" QUOTUM_NO_OPEN=1 run_guarded "$B0_STUBS" bash "$ROOT/get.sh" 2>&1) || {
  echo "$OUT" >&2
  fail "B0-2b get.sh symlinked SYSTEM_APP_DIR -> user Applications failed"
}
[ -d "$B0_SYMLINK_HOME/Applications/Quotum.app" ] || fail "B0-2b target app deleted when SYSTEM_APP_DIR symlinked to target"
[ "$(cat "$B0_SYMLINK_HOME/Applications/Quotum.app/Contents/Resources/marker.txt")" = "new-version" ] || fail "B0-2b marker mismatch"
if printf '%s' "$OUT" | grep -q "已删除旧位置的"; then
  fail "B0-2b should not delete target when SYSTEM_APP_DIR is a symlink to target: $OUT"
fi
pass "B0-2 get.sh preserves target app when QUOTUM_SYSTEM_APP_DIR matches target (trailing slashes & symlink)"

# === B0-3：uninstall.sh 与 get.sh uninstall 在隔离 QUOTUM_SYSTEM_APP_DIR 下完整卸载 ===
for umode in uninstall-sh get-sh-uninstall; do
  B0_UN_HOME="$WORK/b0-un-$umode-home"
  B0_UN_SYS="$WORK/b0-un-$umode-sys"
  mkdir -p "$B0_UN_HOME/Applications" "$B0_UN_SYS" "$B0_UN_HOME/Library/Application Support/Quotum"
  make_signed_fake_bundle "$B0_UN_HOME/Applications/Quotum.app" "user-installed"
  make_signed_fake_bundle "$B0_UN_SYS/Quotum.app" "sys-installed"
  printf 'lock\n' > "$B0_UN_HOME/Library/Application Support/Quotum/instance.lock"
  if [ "$umode" = "uninstall-sh" ]; then
    OUT=$(HOME="$B0_UN_HOME" QUOTUM_SYSTEM_APP_DIR="$B0_UN_SYS" QUOTUM_PURGE_DATA=0 run_guarded "$B0_STUBS" bash "$ROOT/uninstall.sh" 2>&1) || {
      echo "$OUT" >&2
      fail "B0-3 ($umode) failed"
    }
  else
    OUT=$(HOME="$B0_UN_HOME" QUOTUM_SYSTEM_APP_DIR="$B0_UN_SYS" QUOTUM_PURGE_DATA=0 run_guarded "$B0_STUBS" bash "$ROOT/get.sh" uninstall 2>&1) || {
      echo "$OUT" >&2
      fail "B0-3 ($umode) failed"
    }
  fi
  [ ! -e "$B0_UN_HOME/Applications/Quotum.app" ] || fail "B0-3 ($umode) user app not removed"
  [ ! -e "$B0_UN_SYS/Quotum.app" ] || fail "B0-3 ($umode) isolated system app not removed"
  [ ! -e "$B0_UN_HOME/Library/Application Support/Quotum/instance.lock" ] || fail "B0-3 ($umode) instance.lock not removed"
done
pass "B0-3 uninstall.sh & get.sh uninstall remove isolated QUOTUM_SYSTEM_APP_DIR and user app cleanly"

# === B0-5：恶意 QUOTUM_TMP_DIR（目录 / 软链接 / 尾斜杠软链接）在卸载路径中绝不被删除 ===
for umode in uninstall-sh get-sh-uninstall; do
  for tcase in dir symlink symlink-slash; do
    B0_TMP_HOME="$WORK/b0-tmp-$umode-$tcase-home"
    B0_TMP_SYS="$WORK/b0-tmp-$umode-$tcase-sys"
    B0_VICTIM_DIR="$WORK/b0-tmp-$umode-$tcase-victim"
    B0_VICTIM_LINK="$WORK/b0-tmp-$umode-$tcase-link"
    mkdir -p "$B0_TMP_HOME/Applications" "$B0_TMP_SYS" \
      "$B0_TMP_HOME/Library/Application Support/Quotum" "$B0_VICTIM_DIR"
    make_signed_fake_bundle "$B0_TMP_HOME/Applications/Quotum.app" "tmp-user"
    make_signed_fake_bundle "$B0_TMP_SYS/Quotum.app" "tmp-sys"
    printf 'lock\n' > "$B0_TMP_HOME/Library/Application Support/Quotum/instance.lock"
    printf 'do-not-delete\n' > "$B0_VICTIM_DIR/sentinel.txt"

    case "$tcase" in
      dir)
        MALICIOUS_TMP="$B0_VICTIM_DIR"
        ;;
      symlink)
        ln -s "$B0_VICTIM_DIR" "$B0_VICTIM_LINK"
        MALICIOUS_TMP="$B0_VICTIM_LINK"
        ;;
      symlink-slash)
        ln -s "$B0_VICTIM_DIR" "$B0_VICTIM_LINK"
        MALICIOUS_TMP="$B0_VICTIM_LINK/"
        ;;
    esac

    if [ "$umode" = "uninstall-sh" ]; then
      OUT=$(HOME="$B0_TMP_HOME" QUOTUM_SYSTEM_APP_DIR="$B0_TMP_SYS" QUOTUM_TMP_DIR="$MALICIOUS_TMP" QUOTUM_PURGE_DATA=0 run_guarded "$B0_STUBS" bash "$ROOT/uninstall.sh" 2>&1) || {
        echo "$OUT" >&2
        fail "B0-5 ($umode/$tcase) failed"
      }
    else
      OUT=$(HOME="$B0_TMP_HOME" QUOTUM_SYSTEM_APP_DIR="$B0_TMP_SYS" QUOTUM_TMP_DIR="$MALICIOUS_TMP" QUOTUM_PURGE_DATA=0 run_guarded "$B0_STUBS" bash "$ROOT/get.sh" uninstall 2>&1) || {
        echo "$OUT" >&2
        fail "B0-5 ($umode/$tcase) failed"
      }
    fi

    [ ! -e "$B0_TMP_HOME/Applications/Quotum.app" ] || fail "B0-5 ($umode/$tcase) user app not removed"
    [ ! -e "$B0_TMP_SYS/Quotum.app" ] || fail "B0-5 ($umode/$tcase) isolated system app not removed"
    [ ! -e "$B0_TMP_HOME/Library/Application Support/Quotum/instance.lock" ] || fail "B0-5 ($umode/$tcase) instance.lock not removed"
    [ -d "$B0_VICTIM_DIR" ] || fail "B0-5 ($umode/$tcase) victim directory was deleted!"
    [ -f "$B0_VICTIM_DIR/sentinel.txt" ] || fail "B0-5 ($umode/$tcase) victim sentinel file was deleted!"
    [ "$(cat "$B0_VICTIM_DIR/sentinel.txt")" = "do-not-delete" ] || fail "B0-5 ($umode/$tcase) victim sentinel file corrupted!"
    if [ "$tcase" != "dir" ]; then
      [ -L "$B0_VICTIM_LINK" ] || fail "B0-5 ($umode/$tcase) symlink itself was deleted!"
    fi
  done
done
pass "B0-5 uninstall.sh & get.sh uninstall completely ignore malicious QUOTUM_TMP_DIR (dir / symlink / symlink-slash)"

# === B1-1：get.sh 带尾斜杠 QUOTUM_APP_DIR="$TMP_HOME/Applications/" 防误删 + 无多余斜杠 ===
B1_HOME="$WORK/b1-trailing-home"
B1_STUBS="$WORK/b1-stubs"
mkdir -p "$B1_HOME/Applications"
make_base_stubs "$B1_STUBS"

OUT=$(HOME="$B1_HOME" QUOTUM_APP_DIR="$B1_HOME/Applications/" QUOTUM_NO_OPEN=1 run_guarded "$B1_STUBS" bash "$ROOT/get.sh" 2>&1) || {
  echo "$OUT" >&2
  fail "B1-1 get.sh with trailing slash failed"
}
[ -d "$B1_HOME/Applications/Quotum.app" ] || fail "B1-1 target app missing after trailing-slash get.sh"
[ "$(cat "$B1_HOME/Applications/Quotum.app/Contents/Resources/marker.txt")" = "new-version" ] || fail "B1-1 target app marker mismatch"
if printf '%s' "$OUT" | grep -q "//Quotum.app"; then
  fail "B1-1 output still contains double slash //Quotum.app: $OUT"
fi
pass "B1-1 get.sh trailing slash QUOTUM_APP_DIR preserves installed app with clean path"

# === B1-2：get.sh 软链接别名 QUOTUM_APP_DIR="$TMP_HOME/AppsAlias/" -> "$TMP_HOME/Applications" 防误删 ===
B1_LINK_HOME="$WORK/b1-symlink-home"
mkdir -p "$B1_LINK_HOME/Applications"
ln -s "$B1_LINK_HOME/Applications" "$B1_LINK_HOME/AppsAlias"

OUT=$(HOME="$B1_LINK_HOME" QUOTUM_APP_DIR="$B1_LINK_HOME/AppsAlias/" QUOTUM_NO_OPEN=1 run_guarded "$B1_STUBS" bash "$ROOT/get.sh" 2>&1) || {
  echo "$OUT" >&2
  fail "B1-2 get.sh with symlink alias failed"
}
[ -d "$B1_LINK_HOME/Applications/Quotum.app" ] || fail "B1-2 target app deleted by symlink alias mismatch"
[ -d "$B1_LINK_HOME/AppsAlias/Quotum.app" ] || fail "B1-2 symlink view of target app missing"
[ "$(cat "$B1_LINK_HOME/Applications/Quotum.app/Contents/Resources/marker.txt")" = "new-version" ] || fail "B1-2 marker mismatch"
pass "B1-2 get.sh symlink alias QUOTUM_APP_DIR preserves installed app via canonical + -ef guard"

# === B1-3：get.sh 尚未创建的带多重尾斜杠自定义目录规范化 ===
B1_NEW_HOME="$WORK/b1-newdir-home"
mkdir -p "$B1_NEW_HOME"
OUT=$(HOME="$B1_NEW_HOME" QUOTUM_APP_DIR="$B1_NEW_HOME/Custom/Sub///" QUOTUM_NO_OPEN=1 run_guarded "$B1_STUBS" bash "$ROOT/get.sh" 2>&1) || {
  echo "$OUT" >&2
  fail "B1-3 get.sh non-existent custom dir with trailing slashes failed"
}
[ -d "$B1_NEW_HOME/Custom/Sub/Quotum.app" ] || fail "B1-3 custom nested app missing"
if printf '%s' "$OUT" | grep -q "//Quotum.app"; then
  fail "B1-3 output contains double slash: $OUT"
fi
pass "B1-3 get.sh normalizes non-existent nested dir with multiple trailing slashes"

# === B2-1 & B2-2：stub pgrep 返回 3 时，uninstall.sh 与 get.sh 均立即非 0 中止且保留默认包与 instance.lock ===
for mode in uninstall-sh get-sh-uninstall get-sh-install; do
  B2_HOME="$WORK/b2-$mode-home"
  B2_STUBS="$WORK/b2-$mode-stubs"
  mkdir -p "$B2_HOME/Applications" "$B2_HOME/Library/Application Support/Quotum"
  make_signed_fake_bundle "$B2_HOME/Applications/Quotum.app" "keep-app"
  printf 'lock-held\n' > "$B2_HOME/Library/Application Support/Quotum/instance.lock"
  make_base_stubs "$B2_STUBS"
  cat > "$B2_STUBS/pgrep" <<'EOF'
#!/usr/bin/env bash
exit 3
EOF
  chmod +x "$B2_STUBS/pgrep"

  rc=0
  case "$mode" in
    uninstall-sh)
      OUT=$(HOME="$B2_HOME" QUOTUM_PURGE_DATA=0 run_guarded "$B2_STUBS" bash "$ROOT/uninstall.sh" 2>&1) || rc=$?
      ;;
    get-sh-uninstall)
      OUT=$(HOME="$B2_HOME" QUOTUM_PURGE_DATA=0 run_guarded "$B2_STUBS" bash "$ROOT/get.sh" uninstall 2>&1) || rc=$?
      ;;
    get-sh-install)
      OUT=$(HOME="$B2_HOME" QUOTUM_APP_DIR="$B2_HOME/Applications" QUOTUM_NO_OPEN=1 run_guarded "$B2_STUBS" bash "$ROOT/get.sh" install 2>&1) || rc=$?
      ;;
  esac

  [ "$rc" -ne 0 ] || fail "B2 ($mode) expected non-zero exit when pgrep returns 3, got 0: $OUT"
  [ "$(cat "$B2_HOME/Applications/Quotum.app/Contents/Resources/marker.txt")" = "keep-app" ] || fail "B2 ($mode) app bundle was modified/deleted despite pgrep=3"
  [ -f "$B2_HOME/Library/Application Support/Quotum/instance.lock" ] || fail "B2 ($mode) instance.lock was deleted despite pgrep=3"
  printf '%s' "$OUT" | grep -q "pgrep" || fail "B2 ($mode) error output missing pgrep diagnostic: $OUT"
  pass "B2 ($mode) aborts non-zero on pgrep exit 3 while preserving app and instance.lock"
done

# === B2-3：轮询阶段 pgrep 突然返回 3（先 0 后 3）也必须立即非 0 中止且护锁 ===
B2_POLL_HOME="$WORK/b2-poll-home"
B2_POLL_STUBS="$WORK/b2-poll-stubs"
B2_COUNT="$WORK/b2-poll-count"
mkdir -p "$B2_POLL_HOME/Applications" "$B2_POLL_HOME/Library/Application Support/Quotum"
make_signed_fake_bundle "$B2_POLL_HOME/Applications/Quotum.app" "keep-app"
printf 'lock-held\n' > "$B2_POLL_HOME/Library/Application Support/Quotum/instance.lock"
make_base_stubs "$B2_POLL_STUBS"
printf '0\n' > "$B2_COUNT"
cat > "$B2_POLL_STUBS/pgrep" <<EOF
#!/usr/bin/env bash
n=\$(cat "$B2_COUNT")
n=\$((n + 1))
printf '%s\n' "\$n" > "$B2_COUNT"
if [ "\$n" -eq 1 ]; then
  printf '44444\n'
  exit 0
fi
exit 3
EOF
cat > "$B2_POLL_STUBS/ps" <<EOF
#!/usr/bin/env bash
printf '%s/Applications/Quotum.app/Contents/MacOS/Quotum\n' "$B2_POLL_HOME"
exit 0
EOF
chmod +x "$B2_POLL_STUBS/pgrep" "$B2_POLL_STUBS/ps"

rc=0
OUT=$(HOME="$B2_POLL_HOME" QUOTUM_PURGE_DATA=0 run_guarded "$B2_POLL_STUBS" bash "$ROOT/uninstall.sh" 2>&1) || rc=$?
[ "$rc" -ne 0 ] || fail "B2-3 poll pgrep=3 expected non-zero exit"
[ "$(cat "$B2_POLL_HOME/Applications/Quotum.app/Contents/Resources/marker.txt")" = "keep-app" ] || fail "B2-3 app deleted after poll pgrep=3"
[ -f "$B2_POLL_HOME/Library/Application Support/Quotum/instance.lock" ] || fail "B2-3 lock deleted after poll pgrep=3"
pass "B2-3 uninstall.sh aborts non-zero when pgrep returns 3 during stop polling"

# === R1：双重 mv 失败（替换失败 + 回滚也失败）与单重 mv 失败（回滚成功）隔离回归测试 ===
# 构造临时沙箱副本用于测 install.sh / update.sh（免重编译整个 Swift 项目）
FAKE_REPO="$WORK/fake-repo"
mkdir -p "$FAKE_REPO/app" "$FAKE_REPO/build"
cp "$ROOT/install.sh" "$ROOT/update.sh" "$FAKE_REPO/"
printf '2.0.0-test\n' > "$FAKE_REPO/VERSION"
cat > "$FAKE_REPO/app/build.sh" <<EOF
#!/usr/bin/env bash
set -euo pipefail
rm -rf build/Quotum.app build/Quotum.app.sha256
ditto "$FAKE_SRC/Quotum.app" build/Quotum.app
shasum -a 256 build/Quotum.app/Contents/MacOS/Quotum | awk '{print \$1}' > build/Quotum.app.sha256
EOF
chmod +x "$FAKE_REPO/app/build.sh"

# 补充验证 update.sh 在仅存在 QUOTUM_SYSTEM_APP_DIR/Quotum.app 时自动命中系统目录更新
B0_UPD_HOME="$WORK/b0-upd-home"
B0_UPD_SYS="$WORK/b0-upd-sys"
mkdir -p "$B0_UPD_HOME/Applications" "$B0_UPD_SYS"
make_signed_fake_bundle "$B0_UPD_SYS/Quotum.app" "old-sys"
OUT=$(HOME="$B0_UPD_HOME" QUOTUM_SYSTEM_APP_DIR="$B0_UPD_SYS" QUOTUM_NO_OPEN=1 QUOTUM_SKIP_PULL=1 run_guarded "$B0_STUBS" bash "$FAKE_REPO/update.sh" 2>&1) || {
  echo "$OUT" >&2
  fail "B0-4 update.sh targeting isolated QUOTUM_SYSTEM_APP_DIR failed"
}
[ "$(cat "$B0_UPD_SYS/Quotum.app/Contents/Resources/marker.txt")" = "new-version" ] || fail "B0-4 update.sh did not update isolated system app"
pass "B0-4 update.sh respects QUOTUM_SYSTEM_APP_DIR when existing app lives in system dir"

run_r1_double_mv_fail() {
  local label="$1"
  local script_cmd="$2"
  local r1_home="$WORK/r1-double-$label-home"
  local r1_stubs="$WORK/r1-double-$label-stubs"
  local r1_count="$WORK/r1-double-$label-count"
  mkdir -p "$r1_home/Applications"
  make_signed_fake_bundle "$r1_home/Applications/Quotum.app" "old-app"
  make_base_stubs "$r1_stubs"
  printf '0\n' > "$r1_count"
  cat > "$r1_stubs/mv" <<EOF
#!/usr/bin/env bash
n=\$(cat "$r1_count")
n=\$((n + 1))
printf '%s\n' "\$n" > "$r1_count"
if [ "\$n" -eq 1 ]; then
  exec "$GUARD_BIN/mv" "\$@"
fi
exit 1
EOF
  chmod +x "$r1_stubs/mv"

  local rc=0 out=""
  out=$(HOME="$r1_home" QUOTUM_APP_DIR="$r1_home/Applications/" QUOTUM_NO_OPEN=1 QUOTUM_SKIP_PULL=1 run_guarded "$r1_stubs" bash -c "$script_cmd" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "R1 double-mv ($label) expected non-zero exit"
  if printf '%s' "$out" | grep -q "已回滚"; then
    fail "R1 double-mv ($label) lied about rollback succeeding: $out"
  fi
  printf '%s' "$out" | grep -q "Quotum.app.old." || fail "R1 double-mv ($label) did not print backup path: $out"
  local backup_found
  backup_found=$(ls -d "$r1_home/Applications"/Quotum.app.old.* 2>/dev/null | head -n 1 || true)
  [ -n "$backup_found" ] && [ -f "$backup_found/Contents/Resources/marker.txt" ] || fail "R1 double-mv ($label) backup missing on disk"
  [ "$(cat "$backup_found/Contents/Resources/marker.txt")" = "old-app" ] || fail "R1 double-mv ($label) backup contents mismatch"
  pass "R1 double-mv failure ($label) reports rollback failure honestly and prints backup path"
}

run_r1_double_mv_fail "get-sh" "bash '$ROOT/get.sh'"
run_r1_double_mv_fail "install-sh" "bash '$FAKE_REPO/install.sh'"
run_r1_double_mv_fail "update-sh" "bash '$FAKE_REPO/update.sh'"

# R1 补充：替换失败但回滚成功时，校验原目标包已恢复且退出非 0
R1_OK_HOME="$WORK/r1-rollback-ok-home"
R1_OK_STUBS="$WORK/r1-rollback-ok-stubs"
R1_OK_COUNT="$WORK/r1-rollback-ok-count"
mkdir -p "$R1_OK_HOME/Applications"
make_signed_fake_bundle "$R1_OK_HOME/Applications/Quotum.app" "old-app"
make_base_stubs "$R1_OK_STUBS"
printf '0\n' > "$R1_OK_COUNT"
cat > "$R1_OK_STUBS/mv" <<EOF
#!/usr/bin/env bash
n=\$(cat "$R1_OK_COUNT")
n=\$((n + 1))
printf '%s\n' "\$n" > "$R1_OK_COUNT"
if [ "\$n" -eq 2 ]; then
  exit 1
fi
exec "$GUARD_BIN/mv" "\$@"
EOF
chmod +x "$R1_OK_STUBS/mv"

rc=0
OUT=$(HOME="$R1_OK_HOME" QUOTUM_APP_DIR="$R1_OK_HOME/Applications/" QUOTUM_NO_OPEN=1 run_guarded "$R1_OK_STUBS" bash "$ROOT/get.sh" 2>&1) || rc=$?
[ "$rc" -ne 0 ] || fail "R1 single-mv rollback expected non-zero exit"
printf '%s' "$OUT" | grep -q "已回滚恢复原有应用" || fail "R1 single-mv rollback missing rollback confirmation: $OUT"
[ -f "$R1_OK_HOME/Applications/Quotum.app/Contents/Resources/marker.txt" ] || fail "R1 single-mv rollback target missing"
[ "$(cat "$R1_OK_HOME/Applications/Quotum.app/Contents/Resources/marker.txt")" = "old-app" ] || fail "R1 single-mv rollback did not restore original app"
pass "R1 single-mv failure restores original app and verifies [ -d TARGET_APP ]"

# === R7：无签名/损坏包及 SHA-256 篡改拒绝覆盖现有应用；open 失败或启动后崩溃（pgrep 未存活）均自动回滚备份并保留其他目录旧版 ===
R7_BAD_HOME="$WORK/r7-bad-bundle-home"
R7_BAD_STUBS="$WORK/r7-bad-bundle-stubs"
R7_UNSIGNED_SRC="$WORK/r7-unsigned-src"
mkdir -p "$R7_BAD_HOME/Applications" "$R7_UNSIGNED_SRC/Quotum.app/Contents/MacOS" "$R7_UNSIGNED_SRC/Quotum.app/Contents/Resources"
make_signed_fake_bundle "$R7_BAD_HOME/Applications/Quotum.app" "healthy-existing"
cat > "$R7_UNSIGNED_SRC/Quotum.app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>io.github.quotum</string>
  <key>CFBundleExecutable</key><string>Quotum</string>
  <key>CFBundlePackageType</key><string>APPL</string>
</dict></plist>
PLIST
printf '#!/bin/sh\nexit 0\n' > "$R7_UNSIGNED_SRC/Quotum.app/Contents/MacOS/Quotum"
chmod +x "$R7_UNSIGNED_SRC/Quotum.app/Contents/MacOS/Quotum"
printf 'unsigned-bundle\n' > "$R7_UNSIGNED_SRC/Quotum.app/Contents/Resources/marker.txt"
(cd "$R7_UNSIGNED_SRC" && ditto -c -k --norsrc --noextattr --keepParent Quotum.app "$WORK/Quotum-unsigned.zip")
(cd "$WORK" && shasum -a 256 Quotum-unsigned.zip > "$WORK/Quotum-unsigned.zip.sha256")
make_base_stubs "$R7_BAD_STUBS"
cat > "$R7_BAD_STUBS/curl" <<EOF
#!/usr/bin/env bash
out=""
prev=""
for arg in "\$@"; do
  [ "\$prev" = "-o" ] && out="\$arg"
  prev="\$arg"
done
for arg in "\$@"; do
  if [ "\$arg" = "-fsSLI" ]; then
    printf 'https://github.com/Invictus0127/quotum/releases/tag/v2.1.1-unsigned'
    exit 0
  fi
  [ "\$arg" = "-fsIL" ] && exit 0
done
if [ -n "\$out" ] && [ "\$out" != "/dev/null" ]; then
  last_arg="\${@: -1}"
  case "\$last_arg" in
    *.sha256) cp "$WORK/Quotum-unsigned.zip.sha256" "\$out"; exit 0 ;;
  esac
  cp "$WORK/Quotum-unsigned.zip" "\$out"
fi
exit 0
EOF
chmod +x "$R7_BAD_STUBS/curl"

rc=0
OUT=$(HOME="$R7_BAD_HOME" QUOTUM_APP_DIR="$R7_BAD_HOME/Applications" QUOTUM_NO_OPEN=1 run_guarded "$R7_BAD_STUBS" bash "$ROOT/get.sh" 2>&1) || rc=$?
[ "$rc" -ne 0 ] || fail "R7 unsigned zip without _CodeSignature must be rejected"
[ "$(cat "$R7_BAD_HOME/Applications/Quotum.app/Contents/Resources/marker.txt")" = "healthy-existing" ] || fail "R7 unsigned zip overwrote healthy existing app"

# SHA-256 校验失败拒绝安装
rc=0
OUT=$(HOME="$R7_BAD_HOME" QUOTUM_APP_DIR="$R7_BAD_HOME/Applications" QUOTUM_EXPECTED_SHA256="0000000000000000000000000000000000000000000000000000000000000000" QUOTUM_NO_OPEN=1 run_guarded "$B0_STUBS" bash "$ROOT/get.sh" 2>&1) || rc=$?
[ "$rc" -ne 0 ] || fail "R7 SHA-256 mismatch must abort install"
[ "$(cat "$R7_BAD_HOME/Applications/Quotum.app/Contents/Resources/marker.txt")" = "healthy-existing" ] || fail "R7 SHA-256 mismatch touched existing app"

# 新包替换后 open 返回 0 但新进程崩溃未存活（pgrep 返回 1），必须自动将原备份回滚恢复，且绝不误删 QUOTUM_SYSTEM_APP_DIR 中的旧版本
R7_CRASH_HOME="$WORK/r7-crash-home"
R7_CRASH_SYS="$WORK/r7-crash-sys"
R7_CRASH_STUBS="$WORK/r7-crash-stubs"
mkdir -p "$R7_CRASH_HOME/Applications" "$R7_CRASH_SYS"
make_signed_fake_bundle "$R7_CRASH_HOME/Applications/Quotum.app" "healthy-before-crash"
make_signed_fake_bundle "$R7_CRASH_SYS/Quotum.app" "system-old-preserved"
make_base_stubs "$R7_CRASH_STUBS"
# 加速测试：sleep 设为空操作，open 返回 0 但 pgrep 保持返回 1（模拟启动即退出/崩溃）
cat > "$R7_CRASH_STUBS/sleep" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
chmod +x "$R7_CRASH_STUBS/sleep"

rc=0
OUT=$(HOME="$R7_CRASH_HOME" QUOTUM_SYSTEM_APP_DIR="$R7_CRASH_SYS" QUOTUM_APP_DIR="$R7_CRASH_HOME/Applications" run_guarded "$R7_CRASH_STUBS" bash "$ROOT/get.sh" 2>&1) || rc=$?
[ "$rc" -ne 0 ] || fail "R7 post-open crash must exit non-zero"
printf '%s' "$OUT" | grep -q "已自动回滚恢复原有应用" || fail "R7 post-open crash missing rollback confirmation: $OUT"
[ "$(cat "$R7_CRASH_HOME/Applications/Quotum.app/Contents/Resources/marker.txt")" = "healthy-before-crash" ] || fail "R7 post-open crash did not roll back original app"
[ -d "$R7_CRASH_SYS/Quotum.app" ] || fail "R7 post-open crash deleted system-dir copy prematurely!"
pass "R7 strict codesign/Info.plist/SHA-256 verification & post-launch crash rollback"

# === R4-1：默认实例运行中 + 自定义目录安装（不带 QUOTUM_NO_OPEN）必须跳过自启与存活确认、正常退出 0 且不回滚 ===
R4_CUSTOM_HOME="$WORK/r4-custom-running-home"
R4_CUSTOM_DEST="$WORK/r4-custom-dest"
R4_CUSTOM_STUBS="$WORK/r4-custom-stubs"
mkdir -p "$R4_CUSTOM_HOME/Applications" "$R4_CUSTOM_DEST"
make_signed_fake_bundle "$R4_CUSTOM_DEST/Quotum.app" "old-custom-version"
make_base_stubs "$R4_CUSTOM_STUBS"
cat > "$R4_CUSTOM_STUBS/pgrep" <<'EOF'
#!/usr/bin/env bash
printf '42424\n'
exit 0
EOF
cat > "$R4_CUSTOM_STUBS/ps" <<EOF
#!/usr/bin/env bash
printf '%s/Applications/Quotum.app/Contents/MacOS/Quotum\n' "$R4_CUSTOM_HOME"
exit 0
EOF
cat > "$R4_CUSTOM_STUBS/open" <<'EOF'
#!/usr/bin/env bash
echo "OPEN_SHOULD_NOT_BE_CALLED" >&2
exit 99
EOF
chmod +x "$R4_CUSTOM_STUBS/pgrep" "$R4_CUSTOM_STUBS/ps" "$R4_CUSTOM_STUBS/open"

for mode in get-sh install-sh update-sh; do
  make_signed_fake_bundle "$R4_CUSTOM_DEST/Quotum.app" "old-custom-$mode"
  if [ "$mode" = "get-sh" ]; then
    OUT=$(HOME="$R4_CUSTOM_HOME" QUOTUM_APP_DIR="$R4_CUSTOM_DEST" run_guarded "$R4_CUSTOM_STUBS" bash "$ROOT/get.sh" 2>&1) || {
      echo "$OUT" >&2
      fail "R4-1 ($mode) custom dir install while default Quotum running failed"
    }
  elif [ "$mode" = "install-sh" ]; then
    OUT=$(HOME="$R4_CUSTOM_HOME" QUOTUM_APP_DIR="$R4_CUSTOM_DEST" run_guarded "$R4_CUSTOM_STUBS" bash "$FAKE_REPO/install.sh" 2>&1) || {
      echo "$OUT" >&2
      fail "R4-1 ($mode) custom dir install while default Quotum running failed"
    }
  else
    OUT=$(HOME="$R4_CUSTOM_HOME" QUOTUM_APP_DIR="$R4_CUSTOM_DEST" QUOTUM_SKIP_PULL=1 run_guarded "$R4_CUSTOM_STUBS" bash "$FAKE_REPO/update.sh" 2>&1) || {
      echo "$OUT" >&2
      fail "R4-1 ($mode) custom dir update while default Quotum running failed"
    }
  fi
  [ "$(cat "$R4_CUSTOM_DEST/Quotum.app/Contents/Resources/marker.txt")" = "new-version" ] || fail "R4-1 ($mode) rolled back or did not install new version"
  printf '%s' "$OUT" | grep -q "当前已有 Quotum 在运行，未自动切换" || fail "R4-1 ($mode) missing skip-open notice: $OUT"
  if ls -d "$R4_CUSTOM_DEST"/Quotum.app.old.* >/dev/null 2>&1; then
    fail "R4-1 ($mode) leaked backup directory"
  fi
done
pass "R4-1 custom-dir install/update skips auto-open without rolling back when another Quotum is running"

# === R4-2 / S3：路径含括号与加号（My Apps (v2+1)）时，用 pgrep -x + ps -ww -o comm= 精确匹配目标可执行路径 ===
R4_SPECIAL_HOME="$WORK/r4-special-home"
R4_SPECIAL_DEST="$WORK/My Apps (v2+1)"
R4_SPECIAL_STUBS="$WORK/r4-special-stubs"
R4_SPECIAL_FLAG="$WORK/r4-special-opened"
mkdir -p "$R4_SPECIAL_HOME/Applications" "$R4_SPECIAL_DEST"
make_base_stubs "$R4_SPECIAL_STUBS"
cat > "$R4_SPECIAL_STUBS/sleep" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
cat > "$R4_SPECIAL_STUBS/open" <<EOF
#!/usr/bin/env bash
touch "$R4_SPECIAL_FLAG"
exit 0
EOF
cat > "$R4_SPECIAL_STUBS/pgrep" <<EOF
#!/usr/bin/env bash
if [ -f "$R4_SPECIAL_FLAG" ]; then
  printf '11111\n22222\n'
  exit 0
fi
exit 1
EOF
cat > "$R4_SPECIAL_STUBS/ps" <<EOF
#!/usr/bin/env bash
pid=""
for arg in "\$@"; do
  pid="\$arg"
done
if [ "\$pid" = "11111" ]; then
  printf '/Applications/Other/Quotum.app/Contents/MacOS/Quotum\n'
elif [ "\$pid" = "22222" ]; then
  printf '%s/Quotum.app/Contents/MacOS/Quotum\n' "$R4_SPECIAL_DEST"
fi
exit 0
EOF
chmod +x "$R4_SPECIAL_STUBS/sleep" "$R4_SPECIAL_STUBS/open" "$R4_SPECIAL_STUBS/pgrep" "$R4_SPECIAL_STUBS/ps"

OUT=$(HOME="$R4_SPECIAL_HOME" QUOTUM_APP_DIR="$R4_SPECIAL_DEST" run_guarded "$R4_SPECIAL_STUBS" bash "$ROOT/get.sh" 2>&1) || {
  echo "$OUT" >&2
  fail "R4-2 special-char dir install with exact ps comm matching failed"
}
[ "$(cat "$R4_SPECIAL_DEST/Quotum.app/Contents/Resources/marker.txt")" = "new-version" ] || fail "R4-2 marker mismatch"
pass "R4-2 / S3 exact executable path matching works with parentheses and plus signs in target directory"

# === B4：所有安装/更新/卸载脚本严禁覆盖或删除非 io.github.quotum 的同名目录 / 普通文件 / 符号链接 ===
B4_VICTIM="$WORK/b4-symlink-victim"
mkdir -p "$B4_VICTIM"
printf 'keep-victim\n' > "$B4_VICTIM/secret.txt"

for kind in plain-dir foreign-app regular-file symlink; do
  B4_HOME="$WORK/b4-$kind-home"
  B4_SYS="$WORK/b4-$kind-sys"
  mkdir -p "$B4_HOME/Applications" "$B4_SYS"
  case "$kind" in
    plain-dir)
      mkdir -p "$B4_HOME/Applications/Quotum.app"
      printf 'user-data\n' > "$B4_HOME/Applications/Quotum.app/important.txt"
      ;;
    foreign-app)
      mkdir -p "$B4_HOME/Applications/Quotum.app/Contents"
      cat > "$B4_HOME/Applications/Quotum.app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>com.example.other-app</string>
</dict></plist>
PLIST
      printf 'foreign\n' > "$B4_HOME/Applications/Quotum.app/important.txt"
      ;;
    regular-file)
      printf 'plain-file\n' > "$B4_HOME/Applications/Quotum.app"
      ;;
    symlink)
      ln -s "$B4_VICTIM" "$B4_HOME/Applications/Quotum.app"
      ;;
  esac

  for mode in get-install install-sh update-sh uninstall-sh get-uninstall; do
    rc=0
    case "$mode" in
      get-install)
        OUT=$(HOME="$B4_HOME" QUOTUM_SYSTEM_APP_DIR="$B4_SYS" QUOTUM_APP_DIR="$B4_HOME/Applications" QUOTUM_NO_OPEN=1 run_guarded "$B0_STUBS" bash "$ROOT/get.sh" 2>&1) || rc=$?
        ;;
      install-sh)
        OUT=$(HOME="$B4_HOME" QUOTUM_SYSTEM_APP_DIR="$B4_SYS" QUOTUM_APP_DIR="$B4_HOME/Applications" QUOTUM_NO_OPEN=1 run_guarded "$B0_STUBS" bash "$FAKE_REPO/install.sh" 2>&1) || rc=$?
        ;;
      update-sh)
        OUT=$(HOME="$B4_HOME" QUOTUM_SYSTEM_APP_DIR="$B4_SYS" QUOTUM_APP_DIR="$B4_HOME/Applications" QUOTUM_NO_OPEN=1 QUOTUM_SKIP_PULL=1 run_guarded "$B0_STUBS" bash "$FAKE_REPO/update.sh" 2>&1) || rc=$?
        ;;
      uninstall-sh)
        OUT=$(HOME="$B4_HOME" QUOTUM_SYSTEM_APP_DIR="$B4_SYS" QUOTUM_APP_DIR="$B4_HOME/Applications" QUOTUM_PURGE_DATA=0 run_guarded "$B0_STUBS" bash "$ROOT/uninstall.sh" 2>&1) || rc=$?
        ;;
      get-uninstall)
        OUT=$(HOME="$B4_HOME" QUOTUM_SYSTEM_APP_DIR="$B4_SYS" QUOTUM_APP_DIR="$B4_HOME/Applications" QUOTUM_PURGE_DATA=0 run_guarded "$B0_STUBS" bash "$ROOT/get.sh" uninstall 2>&1) || rc=$?
        ;;
    esac
    [ "$rc" -ne 0 ] || fail "B4 ($kind / $mode) MUST refuse non-Quotum target, got exit 0: $OUT"
    if [ "$kind" = "symlink" ]; then
      [ -L "$B4_HOME/Applications/Quotum.app" ] || fail "B4 (symlink / $mode) removed symlink!"
      [ -f "$B4_VICTIM/secret.txt" ] || fail "B4 (symlink / $mode) deleted symlink target contents!"
    elif [ "$kind" = "regular-file" ]; then
      [ -f "$B4_HOME/Applications/Quotum.app" ] && [ ! -L "$B4_HOME/Applications/Quotum.app" ] || fail "B4 (regular-file / $mode) damaged regular file!"
    else
      [ -f "$B4_HOME/Applications/Quotum.app/important.txt" ] || fail "B4 ($kind / $mode) deleted user/foreign directory contents!"
    fi
  done
done

# B4 旧位置清理：若 SYSTEM_APP_DIR/Quotum.app 是非 Quotum 普通目录，安装到 $HOME/Applications 时必须跳过保留
B4_LEGACY_HOME="$WORK/b4-legacy-home"
B4_LEGACY_SYS="$WORK/b4-legacy-sys"
mkdir -p "$B4_LEGACY_HOME/Applications" "$B4_LEGACY_SYS/Quotum.app"
printf 'keep-me\n' > "$B4_LEGACY_SYS/Quotum.app/user.txt"
OUT=$(HOME="$B4_LEGACY_HOME" QUOTUM_SYSTEM_APP_DIR="$B4_LEGACY_SYS" QUOTUM_APP_DIR="$B4_LEGACY_HOME/Applications" QUOTUM_NO_OPEN=1 run_guarded "$B0_STUBS" bash "$ROOT/get.sh" 2>&1) || {
  echo "$OUT" >&2
  fail "B4 legacy skip test failed"
}
[ -f "$B4_LEGACY_SYS/Quotum.app/user.txt" ] || fail "B4 get.sh old-location cleanup deleted non-Quotum directory!"
printf '%s' "$OUT" | grep -q "跳过旧位置" || fail "B4 expected skip warning for non-Quotum legacy dir: $OUT"
pass "B4 all scripts strictly verify io.github.quotum ownership and refuse plain-dir / foreign-app / regular-file / symlink targets"

# === R10：替换完成后启动检测阶段 pgrep 返回 3，绝不绕过自动回滚，必须恢复原有健康应用 ===
for mode in get-sh install-sh update-sh; do
  R10_HOME="$WORK/r10-$mode-home"
  R10_STUBS="$WORK/r10-$mode-stubs"
  R10_OPENED="$WORK/r10-$mode-opened"
  mkdir -p "$R10_HOME/Applications"
  make_signed_fake_bundle "$R10_HOME/Applications/Quotum.app" "healthy-before-pgrep3"
  make_base_stubs "$R10_STUBS"
  cat > "$R10_STUBS/sleep" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
  cat > "$R10_STUBS/open" <<EOF
#!/usr/bin/env bash
touch "$R10_OPENED"
exit 0
EOF
  cat > "$R10_STUBS/pgrep" <<EOF
#!/usr/bin/env bash
if [ -f "$R10_OPENED" ]; then
  exit 3
fi
exit 1
EOF
  chmod +x "$R10_STUBS/sleep" "$R10_STUBS/open" "$R10_STUBS/pgrep"

  rc=0
  if [ "$mode" = "get-sh" ]; then
    OUT=$(HOME="$R10_HOME" QUOTUM_APP_DIR="$R10_HOME/Applications" run_guarded "$R10_STUBS" bash "$ROOT/get.sh" 2>&1) || rc=$?
  elif [ "$mode" = "install-sh" ]; then
    OUT=$(HOME="$R10_HOME" QUOTUM_APP_DIR="$R10_HOME/Applications" run_guarded "$R10_STUBS" bash "$FAKE_REPO/install.sh" 2>&1) || rc=$?
  else
    OUT=$(HOME="$R10_HOME" QUOTUM_APP_DIR="$R10_HOME/Applications" QUOTUM_SKIP_PULL=1 run_guarded "$R10_STUBS" bash "$FAKE_REPO/update.sh" 2>&1) || rc=$?
  fi
  [ "$rc" -ne 0 ] || fail "R10 ($mode) expected non-zero exit on post-launch pgrep=3"
  printf '%s' "$OUT" | grep -q "已自动回滚恢复原有应用" || fail "R10 ($mode) bypassed rollback on post-launch pgrep=3! out=$OUT"
  [ "$(cat "$R10_HOME/Applications/Quotum.app/Contents/Resources/marker.txt")" = "healthy-before-pgrep3" ] || fail "R10 ($mode) failed to restore original app after post-launch pgrep=3"
done
pass "R10 post-launch pgrep exit 3 triggers automatic rollback across get.sh / install.sh / update.sh"

# === B-04 (a)：中间软链接 Quotum.app/Contents -> 真实 Quotum/Contents 必须被所有脚本拒绝且保留用户文件 ===
B04_REAL="$WORK/b04-real-bundle"
B04_MID_HOME="$WORK/b04-mid-home"
B04_MID_SYS="$WORK/b04-mid-sys"
mkdir -p "$B04_REAL" "$B04_MID_HOME/Applications/Quotum.app" "$B04_MID_SYS"
make_signed_fake_bundle "$B04_REAL/Quotum.app" "real-quotum"
ln -s "$B04_REAL/Quotum.app/Contents" "$B04_MID_HOME/Applications/Quotum.app/Contents"
printf 'precious-user-file\n' > "$B04_MID_HOME/Applications/Quotum.app/user-secret.txt"

for mode in get-install install-sh update-sh uninstall-sh get-uninstall; do
  rc=0
  case "$mode" in
    get-install)
      OUT=$(HOME="$B04_MID_HOME" QUOTUM_SYSTEM_APP_DIR="$B04_MID_SYS" QUOTUM_APP_DIR="$B04_MID_HOME/Applications" QUOTUM_NO_OPEN=1 run_guarded "$B0_STUBS" bash "$ROOT/get.sh" 2>&1) || rc=$?
      ;;
    install-sh)
      OUT=$(HOME="$B04_MID_HOME" QUOTUM_SYSTEM_APP_DIR="$B04_MID_SYS" QUOTUM_APP_DIR="$B04_MID_HOME/Applications" QUOTUM_NO_OPEN=1 run_guarded "$B0_STUBS" bash "$FAKE_REPO/install.sh" 2>&1) || rc=$?
      ;;
    update-sh)
      OUT=$(HOME="$B04_MID_HOME" QUOTUM_SYSTEM_APP_DIR="$B04_MID_SYS" QUOTUM_APP_DIR="$B04_MID_HOME/Applications" QUOTUM_NO_OPEN=1 QUOTUM_SKIP_PULL=1 run_guarded "$B0_STUBS" bash "$FAKE_REPO/update.sh" 2>&1) || rc=$?
      ;;
    uninstall-sh)
      OUT=$(HOME="$B04_MID_HOME" QUOTUM_SYSTEM_APP_DIR="$B04_MID_SYS" QUOTUM_APP_DIR="$B04_MID_HOME/Applications" QUOTUM_PURGE_DATA=0 run_guarded "$B0_STUBS" bash "$ROOT/uninstall.sh" 2>&1) || rc=$?
      ;;
    get-uninstall)
      OUT=$(HOME="$B04_MID_HOME" QUOTUM_SYSTEM_APP_DIR="$B04_MID_SYS" QUOTUM_APP_DIR="$B04_MID_HOME/Applications" QUOTUM_PURGE_DATA=0 run_guarded "$B0_STUBS" bash "$ROOT/get.sh" uninstall 2>&1) || rc=$?
      ;;
  esac
  [ "$rc" -ne 0 ] || fail "B-04a ($mode) MUST reject intermediate Contents symlink, got exit 0: $OUT"
  [ -f "$B04_MID_HOME/Applications/Quotum.app/user-secret.txt" ] || fail "B-04a ($mode) deleted user-secret.txt inside intermediate-symlink dir!"
done
pass "B-04a all scripts reject intermediate Contents symlink and preserve user files"

# === B-04 (b)：默认路径是指向运行中自定义实例的软链接 -> 先验归属再停进程，绝不向自定义实例发 kill ===
B04_KILL_HOME="$WORK/b04-kill-home"
B04_KILL_SYS="$WORK/b04-kill-sys"
B04_KILL_CUSTOM="$WORK/b04-kill-custom"
B04_KILL_STUBS="$WORK/b04-kill-stubs"
B04_KILL_LOG="$WORK/b04-kill.log"
mkdir -p "$B04_KILL_HOME/Applications" "$B04_KILL_SYS" "$B04_KILL_CUSTOM"
make_signed_fake_bundle "$B04_KILL_CUSTOM/Quotum.app" "running-custom"
ln -s "$B04_KILL_CUSTOM/Quotum.app" "$B04_KILL_HOME/Applications/Quotum.app"
make_base_stubs "$B04_KILL_STUBS"
: > "$B04_KILL_LOG"
cat > "$B04_KILL_STUBS/pgrep" <<'EOF'
#!/usr/bin/env bash
printf '55555\n'
exit 0
EOF
cat > "$B04_KILL_STUBS/ps" <<EOF
#!/usr/bin/env bash
printf '%s/Quotum.app/Contents/MacOS/Quotum\n' "$B04_KILL_CUSTOM"
exit 0
EOF
cat > "$B04_KILL_STUBS/kill" <<EOF
#!/usr/bin/env bash
printf 'KILL %s\n' "\$*" >> "$B04_KILL_LOG"
exit 0
EOF
chmod +x "$B04_KILL_STUBS/pgrep" "$B04_KILL_STUBS/ps" "$B04_KILL_STUBS/kill"

for mode in get-install install-sh update-sh uninstall-sh get-uninstall; do
  rc=0
  case "$mode" in
    get-install)
      OUT=$(HOME="$B04_KILL_HOME" QUOTUM_SYSTEM_APP_DIR="$B04_KILL_SYS" QUOTUM_APP_DIR="$B04_KILL_HOME/Applications" QUOTUM_NO_OPEN=1 run_guarded "$B04_KILL_STUBS" bash "$ROOT/get.sh" 2>&1) || rc=$?
      ;;
    install-sh)
      OUT=$(HOME="$B04_KILL_HOME" QUOTUM_SYSTEM_APP_DIR="$B04_KILL_SYS" QUOTUM_APP_DIR="$B04_KILL_HOME/Applications" QUOTUM_NO_OPEN=1 run_guarded "$B04_KILL_STUBS" bash "$FAKE_REPO/install.sh" 2>&1) || rc=$?
      ;;
    update-sh)
      OUT=$(HOME="$B04_KILL_HOME" QUOTUM_SYSTEM_APP_DIR="$B04_KILL_SYS" QUOTUM_APP_DIR="$B04_KILL_HOME/Applications" QUOTUM_NO_OPEN=1 QUOTUM_SKIP_PULL=1 run_guarded "$B04_KILL_STUBS" bash "$FAKE_REPO/update.sh" 2>&1) || rc=$?
      ;;
    uninstall-sh)
      OUT=$(HOME="$B04_KILL_HOME" QUOTUM_SYSTEM_APP_DIR="$B04_KILL_SYS" QUOTUM_APP_DIR="$B04_KILL_HOME/Applications" QUOTUM_PURGE_DATA=0 run_guarded "$B04_KILL_STUBS" bash "$ROOT/uninstall.sh" 2>&1) || rc=$?
      ;;
    get-uninstall)
      OUT=$(HOME="$B04_KILL_HOME" QUOTUM_SYSTEM_APP_DIR="$B04_KILL_SYS" QUOTUM_APP_DIR="$B04_KILL_HOME/Applications" QUOTUM_PURGE_DATA=0 run_guarded "$B04_KILL_STUBS" bash "$ROOT/get.sh" uninstall 2>&1) || rc=$?
      ;;
  esac
  [ "$rc" -ne 0 ] || fail "B-04b ($mode) MUST refuse symlink before stopping processes"
  [ ! -s "$B04_KILL_LOG" ] || fail "B-04b ($mode) sent kill signal to custom instance through symlink: $(cat "$B04_KILL_LOG")"
done
pass "B-04b ownership verified before stopping processes; custom instance never killed via default symlink"

# === B-05：另一自定义实例持有全局 instance.lock 时，默认目录卸载（无论 QUOTUM_PURGE_DATA=0 还是 1）必须完整保留 instance.lock ===
for mode in uninstall-sh-keep uninstall-sh-purge get-uninstall-keep get-uninstall-purge; do
  B05_HOME="$WORK/b05-$mode-home"
  B05_SYS="$WORK/b05-$mode-sys"
  B05_LOCK="$B05_HOME/Library/Application Support/Quotum/instance.lock"
  B05_READY="$WORK/b05-$mode-ready"
  mkdir -p "$B05_HOME/Applications" "$B05_SYS" "$B05_HOME/Library/Application Support/Quotum"
  make_signed_fake_bundle "$B05_HOME/Applications/Quotum.app" "default-installed"
  printf 'active-lock\n' > "$B05_LOCK"

  /usr/bin/python3 -c '
import fcntl, os, sys, time
fd = os.open(sys.argv[1], os.O_RDWR | os.O_CREAT, 0o600)
fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
open(sys.argv[2], "w").write("locked\n")
time.sleep(30)
' "$B05_LOCK" "$B05_READY" &
  HOLDER_PID=$!
  for _ in $(seq 1 40); do
    [ -f "$B05_READY" ] && break
    sleep 0.05
  done
  [ -f "$B05_READY" ] || { kill "$HOLDER_PID" 2>/dev/null || true; fail "B-05 ($mode) failed to acquire test flock"; }
  LOCK_INODE_BEFORE=$(stat -f '%i' "$B05_LOCK")

  rc=0
  case "$mode" in
    uninstall-sh-keep)
      OUT=$(HOME="$B05_HOME" QUOTUM_SYSTEM_APP_DIR="$B05_SYS" QUOTUM_PURGE_DATA=0 run_guarded "$B0_STUBS" bash "$ROOT/uninstall.sh" 2>&1) || rc=$?
      ;;
    uninstall-sh-purge)
      OUT=$(HOME="$B05_HOME" QUOTUM_SYSTEM_APP_DIR="$B05_SYS" QUOTUM_PURGE_DATA=1 run_guarded "$B0_STUBS" bash "$ROOT/uninstall.sh" 2>&1) || rc=$?
      ;;
    get-uninstall-keep)
      OUT=$(HOME="$B05_HOME" QUOTUM_SYSTEM_APP_DIR="$B05_SYS" QUOTUM_PURGE_DATA=0 run_guarded "$B0_STUBS" bash "$ROOT/get.sh" uninstall 2>&1) || rc=$?
      ;;
    get-uninstall-purge)
      OUT=$(HOME="$B05_HOME" QUOTUM_SYSTEM_APP_DIR="$B05_SYS" QUOTUM_PURGE_DATA=1 run_guarded "$B0_STUBS" bash "$ROOT/get.sh" uninstall 2>&1) || rc=$?
      ;;
  esac
  kill "$HOLDER_PID" 2>/dev/null || true
  wait "$HOLDER_PID" 2>/dev/null || true

  [ "$rc" -eq 0 ] || fail "B-05 ($mode) uninstall failed unexpectedly: $OUT"
  [ ! -e "$B05_HOME/Applications/Quotum.app" ] || fail "B-05 ($mode) default app should be uninstalled"
  [ -f "$B05_LOCK" ] || fail "B-05 ($mode) deleted active instance.lock held by custom instance! out=$OUT"
  LOCK_INODE_AFTER=$(stat -f '%i' "$B05_LOCK")
  [ "$LOCK_INODE_BEFORE" = "$LOCK_INODE_AFTER" ] || fail "B-05 ($mode) replaced instance.lock inode!"
done
pass "B-05 uninstall.sh and get.sh uninstall preserve active instance.lock held by another Quotum instance"

# === R-11：自定义目录替换完成后 pgrep 返回 3，必须走 rollback_from_backup 恢复原自定义目录健康应用 ===
for mode in get-sh install-sh update-sh; do
  R11_HOME="$WORK/r11-$mode-home"
  R11_DEST="$WORK/r11-$mode-custom"
  R11_STUBS="$WORK/r11-$mode-stubs"
  mkdir -p "$R11_HOME/Applications" "$R11_DEST"
  make_signed_fake_bundle "$R11_DEST/Quotum.app" "healthy-custom-before-pgrep3"
  make_base_stubs "$R11_STUBS"
  cat > "$R11_STUBS/sleep" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
  cat > "$R11_STUBS/pgrep" <<EOF
#!/usr/bin/env bash
if ls -d "$R11_DEST"/Quotum.app.old.* >/dev/null 2>&1; then
  exit 3
fi
exit 1
EOF
  chmod +x "$R11_STUBS/sleep" "$R11_STUBS/pgrep"

  rc=0
  if [ "$mode" = "get-sh" ]; then
    OUT=$(HOME="$R11_HOME" QUOTUM_APP_DIR="$R11_DEST" run_guarded "$R11_STUBS" bash "$ROOT/get.sh" 2>&1) || rc=$?
  elif [ "$mode" = "install-sh" ]; then
    OUT=$(HOME="$R11_HOME" QUOTUM_APP_DIR="$R11_DEST" run_guarded "$R11_STUBS" bash "$FAKE_REPO/install.sh" 2>&1) || rc=$?
  else
    OUT=$(HOME="$R11_HOME" QUOTUM_APP_DIR="$R11_DEST" QUOTUM_SKIP_PULL=1 run_guarded "$R11_STUBS" bash "$FAKE_REPO/update.sh" 2>&1) || rc=$?
  fi
  [ "$rc" -ne 0 ] || fail "R-11 ($mode) expected non-zero exit when post-swap pgrep=3 in custom dir"
  printf '%s' "$OUT" | grep -q "已自动回滚恢复原有应用" || fail "R-11 ($mode) bypassed rollback on custom-dir pgrep=3! out=$OUT"
  [ "$(cat "$R11_DEST/Quotum.app/Contents/Resources/marker.txt")" = "healthy-custom-before-pgrep3" ] || fail "R-11 ($mode) failed to restore custom app after pgrep=3"
done
pass "R-11 custom-dir post-swap pgrep exit 3 triggers rollback across get.sh / install.sh / update.sh"

# === R-12：真实 app/build.sh 后置摘要移动失败时，必须完整回滚恢复旧版 build/Quotum.app 与 build/Quotum.app.sha256 ===
R12_REPO="$WORK/r12-build-repo"
R12_STUBS="$WORK/r12-build-stubs"
mkdir -p "$R12_REPO/app/mac" "$R12_REPO/app/icon" "$R12_REPO/build" "$R12_STUBS"
cp "$ROOT/app/build.sh" "$R12_REPO/app/build.sh"
cp "$ROOT/VERSION" "$R12_REPO/VERSION"
printf '// stub\n' > "$R12_REPO/app/mac/main.swift"
printf 'png\n' > "$R12_REPO/app/icon/AppIcon.png"
make_signed_fake_bundle "$R12_REPO/build/Quotum.app" "prev-build-app"
printf 'prev-build-sha256\n' > "$R12_REPO/build/Quotum.app.sha256"

cat > "$R12_STUBS/sips" <<'EOF'
#!/usr/bin/env bash
out=""
prev=""
for arg in "$@"; do
  [ "$prev" = "--out" ] && out="$arg"
  prev="$arg"
done
[ -n "$out" ] && printf 'png\n' > "$out"
exit 0
EOF
cat > "$R12_STUBS/iconutil" <<'EOF'
#!/usr/bin/env bash
out=""
prev=""
for arg in "$@"; do
  [ "$prev" = "-o" ] && out="$arg"
  prev="$arg"
done
[ -n "$out" ] && printf 'icns\n' > "$out"
exit 0
EOF
cat > "$R12_STUBS/swiftc" <<'EOF'
#!/usr/bin/env bash
out=""
prev=""
for arg in "$@"; do
  [ "$prev" = "-o" ] && out="$arg"
  prev="$arg"
done
printf '#!/bin/sh\nexit 0\n' > "$out"
chmod +x "$out"
EOF
cat > "$R12_STUBS/lipo" <<'EOF'
#!/usr/bin/env bash
out=""
prev=""
for arg in "$@"; do
  [ "$prev" = "-output" ] && out="$arg"
  prev="$arg"
done
printf '#!/bin/sh\nexit 0\n' > "$out"
chmod +x "$out"
EOF
cat > "$R12_STUBS/codesign" <<'EOF'
#!/usr/bin/env bash
# 兼容 --sign 与 --verify
for arg in "$@"; do
  if [ "$arg" = "--verify" ]; then
    exit 0
  fi
done
target="${@: -1}"
mkdir -p "$target/Contents/_CodeSignature"
printf 'signed\n' > "$target/Contents/_CodeSignature/CodeResources"
exit 0
EOF
cat > "$R12_STUBS/mv" <<EOF
#!/usr/bin/env bash
for arg in "\$@"; do
  case "\$arg" in
    *"build/Quotum.app.sha256")
      # 仅拦截新摘要落位，允许回滚阶段从 .backup. 恢复
      for s in "\$@"; do
        case "\$s" in
          *.backup.*/*) exec "$GUARD_BIN/mv" "\$@" ;;
        esac
      done
      exit 1
      ;;
  esac
done
exec "$GUARD_BIN/mv" "\$@"
EOF
chmod +x "$R12_STUBS/sips" "$R12_STUBS/iconutil" "$R12_STUBS/swiftc" "$R12_STUBS/lipo" "$R12_STUBS/codesign" "$R12_STUBS/mv"

rc=0
OUT=$(cd "$R12_REPO" && PATH="$R12_STUBS:$GUARD_BIN" bash "$R12_REPO/app/build.sh" 2>&1) || rc=$?
[ "$rc" -ne 0 ] || fail "R-12 real app/build.sh expected non-zero exit when sha256 mv fails: $OUT"
[ "$(cat "$R12_REPO/build/Quotum.app/Contents/Resources/marker.txt")" = "prev-build-app" ] || fail "R-12 real app/build.sh did NOT restore previous build/Quotum.app!"
[ "$(cat "$R12_REPO/build/Quotum.app.sha256")" = "prev-build-sha256" ] || fail "R-12 real app/build.sh did NOT restore previous build/Quotum.app.sha256!"
pass "R-12 real app/build.sh atomically rolls back Quotum.app and .sha256 when post-swap mv fails"

echo "ALL SCRIPT REGRESSION TESTS PASSED"

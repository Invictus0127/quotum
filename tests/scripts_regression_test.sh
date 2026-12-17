#!/usr/bin/env bash
# 隔离脚本回归测试（零修改本机真实环境）：
# - B1：get.sh / install.sh / update.sh / uninstall.sh 尾斜杠与软链接目录规范化 + -ef 同对象保护 + 安装后 [ -d "$TARGET_APP" ] 校验
# - B2：uninstall.sh 与 get.sh 严格区分 pgrep 退出码 0 / 1 / >=2（stub pgrep 返回 3 时立即非 0 中止且保留应用包与 instance.lock）
# - R1：get.sh / install.sh / update.sh 替换与回滚双重 mv 失败时如实报错并打印备份路径，绝不谎称已回滚
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

pass() { printf "PASS %s\n" "$1"; }
fail() { printf "FAIL %s\n" "$1" >&2; exit 1; }

# 0. bash -n 全部脚本语法检查
for s in get.sh install.sh update.sh uninstall.sh; do
  bash -n "$ROOT/$s" || fail "bash -n $s"
done
pass "bash -n syntax check (get.sh / install.sh / update.sh / uninstall.sh)"

# 构造最小假 CrossPet.app 与发布 zip（供 get.sh / install.sh / update.sh 离线隔离测试）
FAKE_SRC="$WORK/fake-src"
mkdir -p "$FAKE_SRC/CrossPet.app/Contents/MacOS"
printf '#!/bin/sh\nexit 0\n' > "$FAKE_SRC/CrossPet.app/Contents/MacOS/CrossPet"
chmod +x "$FAKE_SRC/CrossPet.app/Contents/MacOS/CrossPet"
printf 'new-version\n' > "$FAKE_SRC/CrossPet.app/Contents/marker.txt"
(cd "$FAKE_SRC" && ditto -c -k --norsrc --noextattr --keepParent CrossPet.app "$WORK/CrossPet-macOS.zip")

# 构造通用无害 stub：pgrep 默认返回 1（无运行实例）、curl 返回本地 zip、open 禁止真拉起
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
    printf 'https://github.com/lokicorvus/crosspet/releases/tag/v1.9.9-test'
    exit 0
  fi
  if [ "\$arg" = "-fsIL" ]; then
    exit 0
  fi
done
if [ -n "\$out" ] && [ "\$out" != "/dev/null" ]; then
  cp "$WORK/CrossPet-macOS.zip" "\$out"
  exit 0
fi
exit 0
EOF
  chmod +x "$stub_dir/pgrep" "$stub_dir/pkill" "$stub_dir/open" "$stub_dir/curl"
}

# === B1-1：get.sh 带尾斜杠 CROSSPET_APP_DIR="$TMP_HOME/Applications/" 防误删 + 无多余斜杠 ===
B1_HOME="$WORK/b1-trailing-home"
B1_STUBS="$WORK/b1-stubs"
mkdir -p "$B1_HOME/Applications"
make_base_stubs "$B1_STUBS"

OUT=$(HOME="$B1_HOME" CROSSPET_APP_DIR="$B1_HOME/Applications/" CROSSPET_NO_OPEN=1 PATH="$B1_STUBS:$PATH" bash "$ROOT/get.sh" 2>&1) || {
  echo "$OUT" >&2
  fail "B1-1 get.sh with trailing slash failed"
}
[ -d "$B1_HOME/Applications/CrossPet.app" ] || fail "B1-1 target app missing after trailing-slash get.sh"
[ "$(cat "$B1_HOME/Applications/CrossPet.app/Contents/marker.txt")" = "new-version" ] || fail "B1-1 target app marker mismatch"
if printf '%s' "$OUT" | grep -q "//CrossPet.app"; then
  fail "B1-1 output still contains double slash //CrossPet.app: $OUT"
fi
pass "B1-1 get.sh trailing slash CROSSPET_APP_DIR preserves installed app with clean path"

# === B1-2：get.sh 软链接别名 CROSSPET_APP_DIR="$TMP_HOME/AppsAlias/" -> "$TMP_HOME/Applications" 防误删 ===
B1_LINK_HOME="$WORK/b1-symlink-home"
mkdir -p "$B1_LINK_HOME/Applications"
ln -s "$B1_LINK_HOME/Applications" "$B1_LINK_HOME/AppsAlias"

OUT=$(HOME="$B1_LINK_HOME" CROSSPET_APP_DIR="$B1_LINK_HOME/AppsAlias/" CROSSPET_NO_OPEN=1 PATH="$B1_STUBS:$PATH" bash "$ROOT/get.sh" 2>&1) || {
  echo "$OUT" >&2
  fail "B1-2 get.sh with symlink alias failed"
}
[ -d "$B1_LINK_HOME/Applications/CrossPet.app" ] || fail "B1-2 target app deleted by symlink alias mismatch"
[ -d "$B1_LINK_HOME/AppsAlias/CrossPet.app" ] || fail "B1-2 symlink view of target app missing"
[ "$(cat "$B1_LINK_HOME/Applications/CrossPet.app/Contents/marker.txt")" = "new-version" ] || fail "B1-2 marker mismatch"
pass "B1-2 get.sh symlink alias CROSSPET_APP_DIR preserves installed app via canonical + -ef guard"

# === B1-3：get.sh 尚未创建的带多重尾斜杠自定义目录规范化 ===
B1_NEW_HOME="$WORK/b1-newdir-home"
mkdir -p "$B1_NEW_HOME"
OUT=$(HOME="$B1_NEW_HOME" CROSSPET_APP_DIR="$B1_NEW_HOME/Custom/Sub///" CROSSPET_NO_OPEN=1 PATH="$B1_STUBS:$PATH" bash "$ROOT/get.sh" 2>&1) || {
  echo "$OUT" >&2
  fail "B1-3 get.sh non-existent custom dir with trailing slashes failed"
}
[ -d "$B1_NEW_HOME/Custom/Sub/CrossPet.app" ] || fail "B1-3 custom nested app missing"
if printf '%s' "$OUT" | grep -q "//CrossPet.app"; then
  fail "B1-3 output contains double slash: $OUT"
fi
pass "B1-3 get.sh normalizes non-existent nested dir with multiple trailing slashes"

# === B2-1 & B2-2：stub pgrep 返回 3 时，uninstall.sh 与 get.sh 均立即非 0 中止且保留默认包与 instance.lock ===
for mode in uninstall-sh get-sh-uninstall get-sh-install; do
  B2_HOME="$WORK/b2-$mode-home"
  B2_STUBS="$WORK/b2-$mode-stubs"
  mkdir -p "$B2_HOME/Applications/CrossPet.app/Contents" "$B2_HOME/Library/Application Support/CrossPet"
  printf 'keep-app\n' > "$B2_HOME/Applications/CrossPet.app/Contents/keep.txt"
  printf 'lock-held\n' > "$B2_HOME/Library/Application Support/CrossPet/instance.lock"
  make_base_stubs "$B2_STUBS"
  cat > "$B2_STUBS/pgrep" <<'EOF'
#!/usr/bin/env bash
exit 3
EOF
  chmod +x "$B2_STUBS/pgrep"

  rc=0
  case "$mode" in
    uninstall-sh)
      OUT=$(HOME="$B2_HOME" CROSSPET_PURGE_DATA=0 PATH="$B2_STUBS:$PATH" bash "$ROOT/uninstall.sh" 2>&1) || rc=$?
      ;;
    get-sh-uninstall)
      OUT=$(HOME="$B2_HOME" CROSSPET_PURGE_DATA=0 PATH="$B2_STUBS:$PATH" bash "$ROOT/get.sh" uninstall 2>&1) || rc=$?
      ;;
    get-sh-install)
      OUT=$(HOME="$B2_HOME" CROSSPET_APP_DIR="$B2_HOME/Applications" CROSSPET_NO_OPEN=1 PATH="$B2_STUBS:$PATH" bash "$ROOT/get.sh" install 2>&1) || rc=$?
      ;;
  esac

  [ "$rc" -ne 0 ] || fail "B2 ($mode) expected non-zero exit when pgrep returns 3, got 0: $OUT"
  [ -f "$B2_HOME/Applications/CrossPet.app/Contents/keep.txt" ] || fail "B2 ($mode) app bundle was modified/deleted despite pgrep=3"
  [ -f "$B2_HOME/Library/Application Support/CrossPet/instance.lock" ] || fail "B2 ($mode) instance.lock was deleted despite pgrep=3"
  printf '%s' "$OUT" | grep -q "pgrep" || fail "B2 ($mode) error output missing pgrep diagnostic: $OUT"
  pass "B2 ($mode) aborts non-zero on pgrep exit 3 while preserving app and instance.lock"
done

# === B2-3：轮询阶段 pgrep 突然返回 3（先 0 后 3）也必须立即非 0 中止且护锁 ===
B2_POLL_HOME="$WORK/b2-poll-home"
B2_POLL_STUBS="$WORK/b2-poll-stubs"
B2_COUNT="$WORK/b2-poll-count"
mkdir -p "$B2_POLL_HOME/Applications/CrossPet.app/Contents" "$B2_POLL_HOME/Library/Application Support/CrossPet"
printf 'keep-app\n' > "$B2_POLL_HOME/Applications/CrossPet.app/Contents/keep.txt"
printf 'lock-held\n' > "$B2_POLL_HOME/Library/Application Support/CrossPet/instance.lock"
make_base_stubs "$B2_POLL_STUBS"
printf '0\n' > "$B2_COUNT"
cat > "$B2_POLL_STUBS/pgrep" <<EOF
#!/usr/bin/env bash
n=\$(cat "$B2_COUNT")
n=\$((n + 1))
printf '%s\n' "\$n" > "$B2_COUNT"
if [ "\$n" -eq 1 ]; then
  exit 0
fi
exit 3
EOF
chmod +x "$B2_POLL_STUBS/pgrep"

rc=0
OUT=$(HOME="$B2_POLL_HOME" CROSSPET_PURGE_DATA=0 PATH="$B2_POLL_STUBS:$PATH" bash "$ROOT/uninstall.sh" 2>&1) || rc=$?
[ "$rc" -ne 0 ] || fail "B2-3 poll pgrep=3 expected non-zero exit"
[ -f "$B2_POLL_HOME/Applications/CrossPet.app/Contents/keep.txt" ] || fail "B2-3 app deleted after poll pgrep=3"
[ -f "$B2_POLL_HOME/Library/Application Support/CrossPet/instance.lock" ] || fail "B2-3 lock deleted after poll pgrep=3"
pass "B2-3 uninstall.sh aborts non-zero when pgrep returns 3 during stop polling"

# === R1：双重 mv 失败（替换失败 + 回滚也失败）与单重 mv 失败（回滚成功）隔离回归测试 ===
# 构造临时沙箱副本用于测 install.sh / update.sh（免重编译整个 Swift 项目）
FAKE_REPO="$WORK/fake-repo"
mkdir -p "$FAKE_REPO/app" "$FAKE_REPO/build"
cp "$ROOT/install.sh" "$ROOT/update.sh" "$FAKE_REPO/"
printf '1.9.9-test\n' > "$FAKE_REPO/VERSION"
cat > "$FAKE_REPO/app/build.sh" <<EOF
#!/usr/bin/env bash
set -euo pipefail
rm -rf build/CrossPet.app
ditto "$FAKE_SRC/CrossPet.app" build/CrossPet.app
EOF
chmod +x "$FAKE_REPO/app/build.sh"

run_r1_double_mv_fail() {
  local label="$1"
  local script_cmd="$2"
  local r1_home="$WORK/r1-double-$label-home"
  local r1_stubs="$WORK/r1-double-$label-stubs"
  local r1_count="$WORK/r1-double-$label-count"
  mkdir -p "$r1_home/Applications/CrossPet.app/Contents"
  printf 'old-app\n' > "$r1_home/Applications/CrossPet.app/Contents/marker.txt"
  make_base_stubs "$r1_stubs"
  printf '0\n' > "$r1_count"
  cat > "$r1_stubs/mv" <<EOF
#!/usr/bin/env bash
n=\$(cat "$r1_count")
n=\$((n + 1))
printf '%s\n' "\$n" > "$r1_count"
if [ "\$n" -eq 1 ]; then
  exec /bin/mv "\$@"
fi
exit 1
EOF
  chmod +x "$r1_stubs/mv"

  local rc=0 out=""
  out=$(HOME="$r1_home" CROSSPET_APP_DIR="$r1_home/Applications/" CROSSPET_NO_OPEN=1 CROSSPET_SKIP_PULL=1 PATH="$r1_stubs:$PATH" bash -c "$script_cmd" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "R1 double-mv ($label) expected non-zero exit"
  if printf '%s' "$out" | grep -q "已回滚"; then
    fail "R1 double-mv ($label) lied about rollback succeeding: $out"
  fi
  printf '%s' "$out" | grep -q "CrossPet.app.old." || fail "R1 double-mv ($label) did not print backup path: $out"
  local backup_found
  backup_found=$(ls -d "$r1_home/Applications"/CrossPet.app.old.* 2>/dev/null | head -n 1 || true)
  [ -n "$backup_found" ] && [ -f "$backup_found/Contents/marker.txt" ] || fail "R1 double-mv ($label) backup missing on disk"
  [ "$(cat "$backup_found/Contents/marker.txt")" = "old-app" ] || fail "R1 double-mv ($label) backup contents mismatch"
  pass "R1 double-mv failure ($label) reports rollback failure honestly and prints backup path"
}

run_r1_double_mv_fail "get-sh" "bash '$ROOT/get.sh'"
run_r1_double_mv_fail "install-sh" "bash '$FAKE_REPO/install.sh'"
run_r1_double_mv_fail "update-sh" "bash '$FAKE_REPO/update.sh'"

# R1 补充：替换失败但回滚成功时，校验原目标包已恢复且退出非 0
R1_OK_HOME="$WORK/r1-rollback-ok-home"
R1_OK_STUBS="$WORK/r1-rollback-ok-stubs"
R1_OK_COUNT="$WORK/r1-rollback-ok-count"
mkdir -p "$R1_OK_HOME/Applications/CrossPet.app/Contents"
printf 'old-app\n' > "$R1_OK_HOME/Applications/CrossPet.app/Contents/marker.txt"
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
exec /bin/mv "\$@"
EOF
chmod +x "$R1_OK_STUBS/mv"

rc=0
OUT=$(HOME="$R1_OK_HOME" CROSSPET_APP_DIR="$R1_OK_HOME/Applications/" CROSSPET_NO_OPEN=1 PATH="$R1_OK_STUBS:$PATH" bash "$ROOT/get.sh" 2>&1) || rc=$?
[ "$rc" -ne 0 ] || fail "R1 single-mv rollback expected non-zero exit"
printf '%s' "$OUT" | grep -q "已回滚恢复原有应用" || fail "R1 single-mv rollback missing rollback confirmation: $OUT"
[ -f "$R1_OK_HOME/Applications/CrossPet.app/Contents/marker.txt" ] || fail "R1 single-mv rollback target missing"
[ "$(cat "$R1_OK_HOME/Applications/CrossPet.app/Contents/marker.txt")" = "old-app" ] || fail "R1 single-mv rollback did not restore original app"
pass "R1 single-mv failure restores original app and verifies [ -d TARGET_APP ]"

echo "ALL SCRIPT REGRESSION TESTS PASSED"

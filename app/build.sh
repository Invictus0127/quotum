#!/bin/sh
# 编译 Quotum.app（Apple 芯片 + Intel 通用版，纯原生菜单栏额度工具，无 WebKit / Carbon 依赖）到 build/Quotum.app
# 用法：app/build.sh           只编译
#       app/build.sh --zip     编译后再打一个发布用的 build/Quotum-macOS.zip
set -e
cd "$(dirname "$0")/.."
ROOT=$(pwd)
mkdir -p "$ROOT/build"
APP="$ROOT/build/Quotum.app"
STAGE_ROOT=$(mktemp -d "$ROOT/build/.stage.XXXXXXXXXX")
STAGE="$STAGE_ROOT/Quotum.app"
ICONSET="$STAGE_ROOT/AppIcon.iconset"
BACKUP_ROOT=$(mktemp -d "$ROOT/build/.backup.XXXXXXXXXX")
COMMITTED_ALL=0
restore_if_backed_up() {
  name="$1"
  dest="$ROOT/build/$name"
  bak="$BACKUP_ROOT/$name"
  if [ -e "$bak" ] || [ -L "$bak" ]; then
    rm -rf "$dest" 2>/dev/null || true
    mv "$bak" "$dest" 2>/dev/null || echo "警告：构建替换失败，旧产物保留在：$bak" >&2
  fi
}
cleanup_stage() {
  # R-12 修复：直到 App、sha256 与（--zip 时）发布包及校验文件全部成功就位才提交；任一步失败均原子回滚全部旧产物，绝不留下跨版本混搭
  if [ "$COMMITTED_ALL" -eq 0 ] && [ -d "$BACKUP_ROOT" ]; then
    restore_if_backed_up "Quotum.app"
    restore_if_backed_up "Quotum.app.sha256"
    restore_if_backed_up "Quotum-macOS.zip"
    restore_if_backed_up "Quotum-macOS.zip.sha256"
  fi
  rm -rf "$STAGE_ROOT"
  if [ "$COMMITTED_ALL" -eq 1 ]; then
    rm -rf "$BACKUP_ROOT"
  else
    rmdir "$BACKUP_ROOT" 2>/dev/null || true
  fi
}
trap cleanup_stage EXIT
mkdir -p "$STAGE/Contents/MacOS" "$STAGE/Contents/Resources"

VERSION=$(cat VERSION 2>/dev/null || echo 2.0.0)
CORE_VERSION=${VERSION%%-*}   # 苹果要求的版本号只能是数字：2.0.0-beta.1 → 2.0.0，完整的另存在 QuotumVersion
cat > "$STAGE/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>Quotum</string>
  <key>CFBundleDisplayName</key><string>Quotum</string>
  <key>CFBundleIdentifier</key><string>io.github.quotum</string>
  <key>CFBundleExecutable</key><string>Quotum</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$CORE_VERSION</string>
  <key>CFBundleVersion</key><string>$CORE_VERSION</string>
  <key>QuotumVersion</key><string>$VERSION</string>
  <key>LSUIElement</key><true/>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
</dict></plist>
PLIST

# 两种芯片各编一份，再合成一个通用二进制（仅链接 Cocoa 与 ServiceManagement，零 WebKit/Carbon）
for arch in arm64 x86_64; do
  swiftc -O -target "$arch-apple-macos13.0" app/mac/*.swift -o "$STAGE_ROOT/Quotum-$arch" \
    -framework Cocoa -framework ServiceManagement
done
lipo -create "$STAGE_ROOT/Quotum-arm64" "$STAGE_ROOT/Quotum-x86_64" -output "$STAGE/Contents/MacOS/Quotum"
rm -f "$STAGE_ROOT/Quotum-arm64" "$STAGE_ROOT/Quotum-x86_64"

# 图标：从 app/icon/AppIcon.png（1024，已带圆角）生成全套尺寸
mkdir -p "$ICONSET"
for s in 16 32 128 256 512; do
  sips -z $s $s app/icon/AppIcon.png --out "$ICONSET/icon_${s}x${s}.png" >/dev/null
  sips -z $((s*2)) $((s*2)) app/icon/AppIcon.png --out "$ICONSET/icon_${s}x${s}@2x.png" >/dev/null
done
iconutil -c icns "$ICONSET" -o "$STAGE/Contents/Resources/AppIcon.icns"
rm -rf "$ICONSET"

xattr -cr "$STAGE" 2>/dev/null || true   # 去掉文件来源标记之类的扩展属性，免得打进发布包
codesign --force --deep -s - "$STAGE"
plutil -lint "$STAGE/Contents/Info.plist" >/dev/null
codesign --verify --deep --strict "$STAGE"
[ -f "$STAGE/Contents/MacOS/Quotum" ] && [ -x "$STAGE/Contents/MacOS/Quotum" ]
RAW_BIN_SHA=$(shasum -a 256 "$STAGE/Contents/MacOS/Quotum")
[ -n "$RAW_BIN_SHA" ]
printf '%s\n' "$RAW_BIN_SHA" | awk '{print $1}' > "$STAGE_ROOT/Quotum.app.sha256"
grep -Eq '^[0-9a-fA-F]{64}$' "$STAGE_ROOT/Quotum.app.sha256"

if [ "$1" = "--zip" ]; then
  (cd "$STAGE_ROOT" && ditto -c -k --norsrc --noextattr --keepParent Quotum.app Quotum-macOS.zip)
  (cd "$STAGE_ROOT" && shasum -a 256 Quotum-macOS.zip > Quotum-macOS.zip.sha256)
  grep -Eq '^[0-9a-fA-F]{64}[[:space:]]+Quotum-macOS\.zip$' "$STAGE_ROOT/Quotum-macOS.zip.sha256"
fi

backup_if_exists() {
  name="$1"
  src="$ROOT/build/$name"
  if [ -e "$src" ] || [ -L "$src" ]; then
    mv "$src" "$BACKUP_ROOT/$name"
  fi
}

backup_if_exists "Quotum.app"
backup_if_exists "Quotum.app.sha256"
if [ "$1" = "--zip" ]; then
  backup_if_exists "Quotum-macOS.zip"
  backup_if_exists "Quotum-macOS.zip.sha256"
fi

mv "$STAGE" "$APP"
mv -f "$STAGE_ROOT/Quotum.app.sha256" "$ROOT/build/Quotum.app.sha256"
if [ "$1" = "--zip" ]; then
  mv -f "$STAGE_ROOT/Quotum-macOS.zip" "$ROOT/build/Quotum-macOS.zip"
  mv -f "$STAGE_ROOT/Quotum-macOS.zip.sha256" "$ROOT/build/Quotum-macOS.zip.sha256"
fi
COMMITTED_ALL=1
echo "已编译：$APP"
if [ "$1" = "--zip" ]; then
  echo "发布包：$ROOT/build/Quotum-macOS.zip"
fi

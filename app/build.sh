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
OLD_APP=""
COMMITTED_NEW_APP=0
cleanup_stage() {
  # R10 修复：若旧 build/Quotum.app 已移至备份但新包尚未提交就位，退出清理前优先恢复旧包，绝不随临时目录一并删除
  if [ "$COMMITTED_NEW_APP" -eq 0 ] && [ -n "$OLD_APP" ] && [ -e "$OLD_APP" ]; then
    if [ ! -e "$APP" ] && [ ! -L "$APP" ]; then
      if mv "$OLD_APP" "$APP" 2>/dev/null; then
        OLD_APP=""
      else
        echo "警告：构建替换失败，原有构建已保留在：$OLD_APP" >&2
        OLD_APP=""
      fi
    else
      echo "警告：构建替换失败，原有构建已保留在：$OLD_APP" >&2
      OLD_APP=""
    fi
  fi
  rm -rf "$STAGE_ROOT"
  [ -z "$OLD_APP" ] || rm -rf "$OLD_APP"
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
shasum -a 256 "$STAGE/Contents/MacOS/Quotum" | awk '{print $1}' > "$STAGE_ROOT/Quotum.app.sha256"

if [ "$1" = "--zip" ]; then
  (cd "$STAGE_ROOT" && ditto -c -k --norsrc --noextattr --keepParent Quotum.app Quotum-macOS.zip)
  (cd "$STAGE_ROOT" && shasum -a 256 Quotum-macOS.zip > Quotum-macOS.zip.sha256)
fi

if [ -e "$APP" ] || [ -L "$APP" ]; then
  OLD_APP="$ROOT/build/.prev-Quotum.app.$$"
  rm -rf "$OLD_APP"
  mv "$APP" "$OLD_APP"
fi
mv "$STAGE" "$APP"
COMMITTED_NEW_APP=1
mv -f "$STAGE_ROOT/Quotum.app.sha256" "$ROOT/build/Quotum.app.sha256"
rm -rf "$OLD_APP"
OLD_APP=""
echo "已编译：$APP"

if [ "$1" = "--zip" ]; then
  mv -f "$STAGE_ROOT/Quotum-macOS.zip" "$ROOT/build/Quotum-macOS.zip"
  mv -f "$STAGE_ROOT/Quotum-macOS.zip.sha256" "$ROOT/build/Quotum-macOS.zip.sha256"
  echo "发布包：$ROOT/build/Quotum-macOS.zip"
fi

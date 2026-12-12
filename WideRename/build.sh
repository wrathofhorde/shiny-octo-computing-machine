#!/bin/zsh
# Wide Rename .app 빌드 스크립트
set -e
cd "$(dirname "$0")"

APP="build/Wide Rename.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

swiftc -O -swift-version 5 -parse-as-library \
  -target arm64-apple-macosx14.0 \
  -o "$APP/Contents/MacOS/WideRename" Sources/main.swift

# (actool은 상주 프로세스가 다른 작업 폴더를 기억할 수 있어 절대 경로로 넘긴다)
# 앱 아이콘: macOS 26 형식(.icon)을 actool로 컴파일 → Assets.car + 구형용 AppIcon.icns
[[ -f Icon/AppIcon.icon/Assets/glyph.png ]] || swift Icon/make_icon.swift glyph Icon/AppIcon.icon/Assets/glyph.png
xcrun actool "$PWD/Icon/AppIcon.icon" --compile "$PWD/$APP/Contents/Resources" \
  --app-icon AppIcon --platform macosx --minimum-deployment-target 14.0 --target-device mac \
  --output-partial-info-plist "$PWD/build/icon-partial.plist" >/dev/null
rm -f build/icon-partial.plist

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>Wide Rename</string>
  <key>CFBundleDisplayName</key><string>Wide Rename</string>
  <key>CFBundleIdentifier</key><string>local.personal.widerename</string>
  <key>CFBundleExecutable</key><string>WideRename</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundleIconName</key><string>AppIcon</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>CFBundleDocumentTypes</key>
  <array>
    <dict>
      <key>CFBundleTypeName</key><string>사진·영상·폴더</string>
      <key>CFBundleTypeRole</key><string>Viewer</string>
      <key>LSHandlerRank</key><string>Alternate</string>
      <key>LSItemContentTypes</key>
      <array><string>public.image</string><string>public.movie</string><string>public.folder</string></array>
    </dict>
  </array>
  <key>CFBundleDevelopmentRegion</key><string>ko</string>
</dict>
</plist>
PLIST

codesign --force --sign - "$APP" >/dev/null 2>&1 || true
echo "빌드 완료: $(pwd)/$APP"

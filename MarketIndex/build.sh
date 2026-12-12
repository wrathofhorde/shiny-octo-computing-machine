#!/bin/zsh
# 시장 지표 .app 빌드 스크립트
set -e
cd "$(dirname "$0")"

APP="build/시장 지표.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

swiftc -O -swift-version 5 -parse-as-library \
  -target arm64-apple-macosx14.0 \
  -o "$APP/Contents/MacOS/MarketIndex" \
  -lsqlite3 Sources/main.swift

# 앱 아이콘: macOS 26 형식(.icon)을 actool로 컴파일 → Assets.car + 구형용 AppIcon.icns
for layer in back gold; do
  [[ -f Icon/AppIcon.icon/Assets/$layer.png ]] || swift Icon/make_icon.swift $layer Icon/AppIcon.icon/Assets/$layer.png
done
# actool 데몬은 다른 폴더 기준으로 상대 경로를 해석할 수 있어 절대 경로 사용
xcrun actool "$PWD/Icon/AppIcon.icon" --compile "$PWD/$APP/Contents/Resources" \
  --app-icon AppIcon --platform macosx --minimum-deployment-target 14.0 --target-device mac \
  --output-partial-info-plist "$PWD/build/icon-partial.plist" >/dev/null
rm -f build/icon-partial.plist

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>시장 지표</string>
  <key>CFBundleDisplayName</key><string>시장 지표</string>
  <key>CFBundleIdentifier</key><string>local.personal.marketindex</string>
  <key>CFBundleExecutable</key><string>MarketIndex</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundleIconName</key><string>AppIcon</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>CFBundleDevelopmentRegion</key><string>ko</string>
</dict>
</plist>
PLIST

codesign --force --sign - "$APP" >/dev/null 2>&1 || true
echo "빌드 완료: $(pwd)/$APP"

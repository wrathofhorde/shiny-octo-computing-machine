#!/bin/zsh
# 자막 생성기 .app 빌드 스크립트
#   ./build.sh            빌드만 (build/자막 생성기.app)
#   ./build.sh install    빌드 후 /Applications 에 설치
set -e
cd "$(dirname "$0")"

JSUB_DIR="$(cd .. && pwd)"
APP="build/자막 생성기.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

swiftc -O -swift-version 5 -parse-as-library \
  -target arm64-apple-macosx14.0 \
  -o "$APP/Contents/MacOS/SubtitleMaker" \
  Sources/main.swift

# ---------------------------------------------------------------- 내장 엔진
# 독립 실행형 파이썬(python-build-standalone) + 라이브러리 + jsub 스크립트
# 라이브러리 설치는 시간이 걸리므로 build/engine 에 캐시하고, uv.lock 이 바뀌면 다시 만듦
ENGINE_CACHE="build/engine"
LOCK_SUM=$(shasum "$JSUB_DIR/uv.lock" | cut -c1-12)
if [[ ! -f "$ENGINE_CACHE/.lock-$LOCK_SUM" ]]; then
  echo "엔진 준비 중 (최초 1회, 1~2분)…"
  rm -rf "$ENGINE_CACHE"
  mkdir -p "$ENGINE_CACHE"
  uv python install 3.12 --managed-python >/dev/null
  PY_SRC="$(uv python dir)/$(ls "$(uv python dir)" | grep '^cpython-3\.12\.[0-9]*-macos-aarch64-none$' | sort -V | tail -1)"
  cp -R "$PY_SRC" "$ENGINE_CACHE/python"
  PY="$ENGINE_CACHE/python/bin/python3"
  # 실행에 필요 없는 torch(약 600MB)와 그 의존성은 제외
  (cd "$JSUB_DIR" && uv pip freeze) \
    | grep -v -E '^(torch|sympy|mpmath|networkx|setuptools)==' > build/requirements.txt
  uv pip install --python "$PY" --break-system-packages --no-deps -q -r build/requirements.txt
  # 표준 라이브러리 중 불필요한 부분 정리
  SP_ROOT="$ENGINE_CACHE/python/lib/python3.12"
  rm -rf "$SP_ROOT/test" "$SP_ROOT/idlelib" "$SP_ROOT/tkinter" "$SP_ROOT/turtledemo" \
         "$ENGINE_CACHE/python/lib/tcl"* "$ENGINE_CACHE/python/lib/tk"* \
         "$ENGINE_CACHE/python/include" "$ENGINE_CACHE/python/share"
  rm -rf "$SP_ROOT/site-packages/pip" "$SP_ROOT/site-packages/pip-"*
  # .pyc는 앱 안에 두지 않음 (실행 시 ~/Library/Caches 에 생성)
  find "$ENGINE_CACHE/python" -name __pycache__ -type d -prune -exec rm -rf {} +
  touch "$ENGINE_CACHE/.lock-$LOCK_SUM"
fi
mkdir -p "$APP/Contents/Resources/engine/jsub"
cp -R "$ENGINE_CACHE/python" "$APP/Contents/Resources/engine/python"
cp "$JSUB_DIR/jsub.py" "$JSUB_DIR/translate.py" "$JSUB_DIR/reading.py" "$APP/Contents/Resources/engine/jsub/"

# 앱 아이콘: macOS 26 형식(.icon)을 actool로 컴파일 → Assets.car + 구형용 AppIcon.icns
for layer in screen captions; do
  [[ -f Icon/AppIcon.icon/Assets/$layer.png ]] || swift Icon/make_icon.swift $layer Icon/AppIcon.icon/Assets/$layer.png
done
# 절대 경로로 넘김: actool은 떠 있는 백그라운드 프로세스가 처리해서, 상대 경로면 다른 폴더 기준으로 풀릴 수 있음
HERE="$(pwd)"
xcrun actool "$HERE/Icon/AppIcon.icon" --compile "$HERE/$APP/Contents/Resources" \
  --app-icon AppIcon --platform macosx --minimum-deployment-target 14.0 --target-device mac \
  --output-partial-info-plist "$HERE/build/icon-partial.plist" >/dev/null
rm -f build/icon-partial.plist

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>자막 생성기</string>
  <key>CFBundleDisplayName</key><string>자막 생성기</string>
  <key>CFBundleIdentifier</key><string>local.personal.subtitlemaker</string>
  <key>CFBundleExecutable</key><string>SubtitleMaker</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundleIconName</key><string>AppIcon</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>CFBundleDevelopmentRegion</key><string>ko</string>
  <key>CFBundleDocumentTypes</key>
  <array>
    <dict>
      <key>CFBundleTypeName</key><string>동영상/음성</string>
      <key>CFBundleTypeRole</key><string>Viewer</string>
      <key>LSHandlerRank</key><string>Alternate</string>
      <key>LSItemContentTypes</key>
      <array>
        <string>public.movie</string>
        <string>public.audiovisual-content</string>
        <string>public.audio</string>
        <string>public.folder</string>
      </array>
    </dict>
  </array>
</dict>
</plist>
PLIST

codesign --force --sign - "$APP" >/dev/null 2>&1 || true
echo "빌드 완료: $(pwd)/$APP"

if [[ "$1" == "install" ]]; then
  rm -rf "/Applications/자막 생성기.app"
  cp -R "$APP" /Applications/
  /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "/Applications/자막 생성기.app" 2>/dev/null || true
  echo "설치 완료: /Applications/자막 생성기.app"
fi

#!/bin/zsh
# Builds Tonal.app with the Command Line Tools (no Xcode needed).
#   ./build.sh            build into ./build/Tonal.app
#   ./build.sh install    build, copy to ~/Applications and launch
# Environment (used by the Hub release workflow in CI):
#   HUB_VERSION=1.0.42       stamp the built bundle as version 1.0.42 (build 42)
#   HUB_SIGN_IDENTITY=<id>   sign with exactly this identity ("-" = ad hoc), skipping the lookup
set -euo pipefail
cd "$(dirname "$0")"

CONFIG=${CONFIG:-release}
TARGET=arm64-apple-macos26.0
APP=build/Tonal.app
OBJ=build/obj
rm -rf build/Tonal.app   # start clean so stale files never ship
mkdir -p "$OBJ" "$APP/Contents/MacOS" "$APP/Contents/Resources"

if [[ $CONFIG == release ]]; then SWIFT_OPT=(-O -wmo); C_OPT=(-O3); else SWIFT_OPT=(-Onone -g); C_OPT=(-O1 -g); fi

# Command Line Tools 26 ship two module maps that both define SwiftBridging, which
# breaks every Swift import. Hide the duplicate with a VFS overlay instead of
# deleting system files.
OVERLAY=()
DUP=/Library/Developer/CommandLineTools/usr/include/swift/module.modulemap
if [[ -f $DUP && -f /Library/Developer/CommandLineTools/usr/include/swift/bridging.modulemap ]] \
   && grep -q "module SwiftBridging" $DUP; then
  : > build/empty.modulemap
  cat > build/overlay.yaml <<YAML
{ "version": 0, "case-sensitive": "false", "roots": [ { "type": "directory",
  "name": "/Library/Developer/CommandLineTools/usr/include/swift",
  "contents": [ { "type": "file", "name": "module.modulemap",
                  "external-contents": "$PWD/build/empty.modulemap" } ] } ] }
YAML
  OVERLAY=(-vfsoverlay "$PWD/build/overlay.yaml")
fi

echo "› Compiling DSP core"
clang -target $TARGET "${C_OPT[@]}" -std=c11 -Wall -Wextra -Wno-unused-parameter \
  -I Sources/TonalDSP/include -c Sources/TonalDSP/TonalDSP.c -o "$OBJ/TonalDSP.o"

echo "› Compiling app"
swiftc -target $TARGET -swift-version 5 "${SWIFT_OPT[@]}" "${OVERLAY[@]}" \
  -I Sources/TonalDSP/include \
  -framework AppKit -framework SwiftUI -framework CoreAudio -framework AudioToolbox \
  -framework Accelerate -framework Carbon -framework ServiceManagement \
  $(find Sources/Tonal -name '*.swift' | sort) "$OBJ/TonalDSP.o" \
  -o "$APP/Contents/MacOS/Tonal"

cp Resources/Info.plist "$APP/Contents/Info.plist"
[[ -f Resources/AppIcon.icns ]] && cp Resources/AppIcon.icns "$APP/Contents/Resources/"

# Stamp the release version into the bundle's copy of Info.plist (never the committed one).
if [[ -n ${HUB_VERSION:-} ]]; then
  /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $HUB_VERSION" "$APP/Contents/Info.plist"
  /usr/libexec/PlistBuddy -c "Set :CFBundleVersion ${HUB_VERSION##*.}" "$APP/Contents/Info.plist"
  echo "› Version $HUB_VERSION"
fi

# Sign with the local "Tonal Local Signing" certificate when it exists, so macOS sees
# every build as the same app and keeps the audio permission. Falls back to ad-hoc.
# HUB_SIGN_IDENTITY (set by CI) skips the lookup and signs with exactly that identity.
if [[ -n ${HUB_SIGN_IDENTITY:-} ]]; then
  IDENTITY=$HUB_SIGN_IDENTITY LABEL=$HUB_SIGN_IDENTITY
else
  IDENTITY=$(security find-identity -p codesigning 2>/dev/null | awk '/"Tonal Local Signing"/ {print $2; exit}')
  LABEL="Tonal Local Signing"
fi
if [[ -n $IDENTITY ]]; then
  echo "› Signing with $LABEL"
  codesign --force --sign "$IDENTITY" --identifier local.tonal.eq "$APP"
else
  echo "› Signing (ad-hoc; permission resets on every rebuild)"
  codesign --force --sign - --identifier local.tonal.eq "$APP"
fi

if [[ ${1:-} == install ]]; then
  echo "› Installing to ~/Applications"
  pkill -x Tonal 2>/dev/null && sleep 0.5 || true
  mkdir -p ~/Applications
  rm -rf ~/Applications/Tonal.app
  cp -R "$APP" ~/Applications/
  open ~/Applications/Tonal.app --args --show
fi
echo "✓ $APP"

#!/bin/zsh
# Builds NX Launcher+.app (Apple silicon, release) into ./build
set -euo pipefail
cd "${0:A:h}/.."
CONFIG=${CONFIG:-release}
swift build -c "$CONFIG" --arch arm64
BIN=$(swift build -c "$CONFIG" --arch arm64 --show-bin-path)
APP="build/NX Launcher+.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Frameworks" "$APP/Contents/Resources"
cp "$BIN/NXLauncherPlus" "$APP/Contents/MacOS/"
cp "$BIN/libNXRemote.dylib" "$APP/Contents/Frameworks/"
cp Resources/Info.plist "$APP/Contents/"
# App icon: the Icon Composer document compiles to Assets.car (Liquid Glass) plus AppIcon.icns for older consumers
xcrun actool --compile "$APP/Contents/Resources" --platform macosx --minimum-deployment-target 26.0 --app-icon AppIcon \
  --output-partial-info-plist "build/AppIcon-partial.plist" --output-format human-readable-text Resources/AppIcon.icon >/dev/null
printf 'APPL????' > "$APP/Contents/PkgInfo"
# Sign with the stable local identity (scripts/setup-signing.sh) so macOS permissions survive rebuilds;
# ADHOC=1 signs ad-hoc instead. NXRemote is loaded into game hosts without library validation, so either works for it.
if [[ "${ADHOC:-0}" == 1 ]]; then
  SIGN=(--sign -)
else
  KC=$(./scripts/setup-signing.sh | tail -1)
  security unlock-keychain -p "$(<"$HOME/Library/Application Support/NXLauncherPlus/signing/keychain-password")" "$KC"
  SIGN=(--sign "NX Launcher+ Local Signing" --keychain "$KC")
fi
codesign --force "${SIGN[@]}" "$APP/Contents/Frameworks/libNXRemote.dylib"
codesign --force "${SIGN[@]}" --entitlements Resources/NXLauncherPlus.entitlements "$APP"
echo "built $APP"

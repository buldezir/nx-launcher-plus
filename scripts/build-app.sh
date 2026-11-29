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
# SDL3 (zlib license; `brew install sdl3`), for controllers macOS does not read: bundled, so the app runs without Homebrew
SDL_LIB=$(otool -L "$APP/Contents/MacOS/NXLauncherPlus" | awk '/libSDL3/ { print $1; exit }')
if [[ -z "$SDL_LIB" ]]; then echo "NXLauncherPlus does not link SDL3" >&2; exit 1; fi
cp -L "$SDL_LIB" "$APP/Contents/Frameworks/libSDL3.0.dylib"
chmod u+w "$APP/Contents/Frameworks/libSDL3.0.dylib"
install_name_tool -id @rpath/libSDL3.0.dylib "$APP/Contents/Frameworks/libSDL3.0.dylib" 2>/dev/null
install_name_tool -change "$SDL_LIB" @executable_path/../Frameworks/libSDL3.0.dylib "$APP/Contents/MacOS/NXLauncherPlus"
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
codesign --force "${SIGN[@]}" "$APP/Contents/Frameworks/libSDL3.0.dylib"
codesign --force "${SIGN[@]}" --entitlements Resources/NXLauncherPlus.entitlements "$APP"
echo "built $APP"

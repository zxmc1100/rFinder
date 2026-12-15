#!/bin/bash
# Builds build/rFinder.app.
#   ./build.sh install   also copies it to /Applications
#   ./build.sh dev       adds the scripted test hooks (build/dev/rFinder.app)
#   ./build.sh release   makes build/rFinder-VERSION.zip, signed ad hoc so that it carries nobody's name
set -euo pipefail
cd "$(dirname "$0")"
app=build/rFinder.app
[[ "${1:-}" == dev ]] && app=build/dev/rFinder.app
res="$app/Contents/Resources"
flags=(); [[ "${1:-}" == dev ]] && flags=(-D DEVTOOLS)

# Keeps the builder's home folder out of the binary.
export RUSTFLAGS="--remap-path-prefix=$HOME=~"
MACOSX_DEPLOYMENT_TARGET=26.0 cargo build --release --manifest-path engine/Cargo.toml
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$res"
xcrun swiftc -O -whole-module-optimization -swift-version 5 -target arm64-apple-macosx26.0 ${flags[@]+"${flags[@]}"} \
  -I engine/include -L engine/target/release -lrfengine -larchive app/*.swift -o "$app/Contents/MacOS/rFinder"
cp app/Info.plist "$app/Contents/Info.plist"
# macOS ties permissions and the login item to one signature per identifier, so a build signed by you and the released
# one can't share theirs. Tests also keep their own settings this way.
case "${1:-}" in release) ;; dev) suffix=dev ;; *) suffix=local ;; esac
[[ -z "${suffix:-}" ]] || plutil -replace CFBundleIdentifier -string "io.github.zxmc1100.rFinder.$suffix" "$app/Contents/Info.plist"
xcrun actool app/Assets.xcassets --compile "$res" --platform macosx --minimum-deployment-target 26.0 \
  --accent-color AccentColor --output-partial-info-plist build/partial.plist >/dev/null
if [[ ! -f build/AppIcon.icns || scripts/icon.swift -nt build/AppIcon.icns ]]; then
  xcrun swift scripts/icon.swift build/AppIcon.iconset
  iconutil -c icns build/AppIcon.iconset -o build/AppIcon.icns
fi
cp build/AppIcon.icns LICENSE THIRD-PARTY-LICENSES.txt "$res/"
# A real identity keeps macOS folder permissions across rebuilds; ad-hoc signing asks again every time.
identity=
[[ "${1:-}" == release ]] || identity=$(security find-identity -v -p codesigning | awk 'NR==1 && /\)/ {print $2}')
codesign --force --sign "${identity:--}" "$app"
echo "Built $app"
if [[ "${1:-}" == install ]]; then
  ditto "$app" /Applications/rFinder.app
  echo "Installed /Applications/rFinder.app"
fi
if [[ "${1:-}" == release ]]; then
  zip="build/rFinder-$(plutil -extract CFBundleShortVersionString raw app/Info.plist).zip"
  rm -f "$zip"
  ditto -c -k --norsrc --noextattr --keepParent "$app" "$zip"
  shasum -a 256 "$zip"
fi

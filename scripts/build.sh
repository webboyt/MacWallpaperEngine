#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

if [[ ! -f upstream/src/WallpaperEngine/Data/Parsers/PackageParser.cpp ]]; then
  git submodule update --init -- upstream
fi

app=build/MacWallpaperEngine.app
make APP="$app" all
plist="$app/Contents/Info.plist"
plutil -lint "$plist"
icon=$(plutil -extract CFBundleIconFile raw "$plist")
cmp .build/AppIcon.icns "$app/Contents/Resources/$icon"
lipo -verify_arch arm64 "$app/Contents/MacOS/MacWallpaperEngine"
codesign --verify --strict --verbose "$app"
echo "Built $PWD/$app"

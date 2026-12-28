#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

# Regenerate the icon and compile every source file for a release.
make APP=build/MacWallpaperEngine.app clean
./scripts/build.sh
archive=build/MacWallpaperEngine-arm64.zip
cp build/MacWallpaperEngine.app/Contents/Resources/MacWallpaperEngine-source.tar.gz build/
ditto -c -k --keepParent --norsrc build/MacWallpaperEngine.app "$archive"
unzip -tq "$archive"
echo "Publish $PWD/$archive alongside $PWD/build/MacWallpaperEngine-source.tar.gz"

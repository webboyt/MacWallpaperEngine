#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

# Regenerate the icon and compile every source file for a release.
make APP=build/MacWallpaperEngine.app clean
./scripts/build.sh
archive=build/MacWallpaperEngine-arm64.zip
ditto -c -k --keepParent --norsrc build/MacWallpaperEngine.app "$archive"
unzip -tq "$archive"
echo "Packaged $PWD/$archive"

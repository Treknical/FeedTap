#!/usr/bin/env bash
# FeedTap — one-command build.
# Produces:   build/FeedTap.app   and   build/FeedTap.dmg
# Requires:   Xcode (full install), git, hdiutil (bundled with macOS).
# On first run it needs the Blackmagic DeckLink SDK (downloaded by you — see
# step 1 below) and clones + builds Syphon; both are then cached in vendor/.

set -euo pipefail

cd "$(dirname "$0")"
ROOT="$(pwd)"
BUILD="$ROOT/build"
APP="$BUILD/FeedTap.app"
EXE="$APP/Contents/MacOS/FeedTap"
RES="$APP/Contents/Resources"
VENDOR="$ROOT/vendor"
SDK="$VENDOR/DeckLinkSDK"

say() { printf "\033[1;36m==>\033[0m %s\n" "$*"; }
die() { printf "\033[1;31mxx\033[0m %s\n" "$*" >&2; exit 1; }

#------------------------------------------------------------------------------
# 0. toolchain checks
#------------------------------------------------------------------------------
say "checking toolchain"
command -v xcrun     >/dev/null || die "xcrun missing"
command -v swiftc    >/dev/null || die "swiftc missing"
command -v hdiutil   >/dev/null || die "hdiutil missing"
xcrun -sdk macosx metal --version >/dev/null 2>&1 \
  || die "metal compiler missing — install full Xcode (not just Command Line Tools) and run: sudo xcode-select -s /Applications/Xcode.app/Contents/Developer"

SDK_PATH="$(xcrun -sdk macosx --show-sdk-path)"
say "macOS SDK: $SDK_PATH"

#------------------------------------------------------------------------------
# 1. locate the Blackmagic DeckLink SDK (user-downloaded, one-time)
#    search order:
#      a) vendor/DeckLinkSDK/Mac/include/DeckLinkAPI.h          (cached copy)
#      b) $DECKLINK_SDK_PATH/Mac/include/DeckLinkAPI.h          (env override)
#      c) ~/Downloads/Blackmagic_DeckLink_SDK_*/Mac/include/…   (auto-detect)
#
#    If none are found, print the download link and bail. First successful
#    build caches the headers into vendor/DeckLinkSDK so later builds are
#    zero-interaction.
#------------------------------------------------------------------------------
SDK_SRC=""
if [ -f "$SDK/Mac/include/DeckLinkAPI.h" ]; then
  SDK_SRC="$SDK"
  say "DeckLink SDK (cached): $SDK/Mac/include"
elif [ -n "${DECKLINK_SDK_PATH:-}" ] && [ -f "$DECKLINK_SDK_PATH/Mac/include/DeckLinkAPI.h" ]; then
  SDK_SRC="$DECKLINK_SDK_PATH"
  say "DeckLink SDK (env):    $DECKLINK_SDK_PATH/Mac/include"
else
  # Match both "Blackmagic_DeckLink_SDK_14.0" (zip name style) and
  # "Blackmagic DeckLink SDK 16.6" (extracted folder style, with spaces).
  CAND=""
  while IFS= read -r -d '' dir; do
    if [ -f "$dir/Mac/include/DeckLinkAPI.h" ]; then
      CAND="$dir"
    fi
  done < <(find "$HOME/Downloads" -maxdepth 1 -type d \
             \( -iname 'Blackmagic*DeckLink*SDK*' -o -iname 'Blackmagic_DeckLink_SDK_*' \) \
             -print0 2>/dev/null | sort -z)
  if [ -n "$CAND" ]; then
    SDK_SRC="$CAND"
    say "DeckLink SDK (found):  $CAND/Mac/include"
  fi
fi

if [ -z "$SDK_SRC" ]; then
  cat >&2 <<EOF

xx  DeckLink SDK not found. One-time setup:

    1. Download the Blackmagic DeckLink SDK (free, requires their form):
         https://www.blackmagicdesign.com/support/family/capture-and-playback
       Pick "Desktop Video SDK" under the Latest Downloads section.

    2. Unzip it. The unzipped folder is named like
       'Blackmagic DeckLink SDK 14.x' and contains a 'Mac/' subdirectory.

    3. Either:
         a) leave it in ~/Downloads (this script auto-finds it there), or
         b) run:   export DECKLINK_SDK_PATH="/path/to/Blackmagic DeckLink SDK 14.x"
            and re-run ./build.sh

    After the first successful build, the headers are cached in
    vendor/DeckLinkSDK/ and you won't need the download again.

EOF
  exit 1
fi

# Cache into vendor/DeckLinkSDK so subsequent builds don't depend on the
# original download location.
if [ "$SDK_SRC" != "$SDK" ]; then
  say "caching SDK headers into vendor/DeckLinkSDK"
  mkdir -p "$SDK/Mac/include"
  cp -R "$SDK_SRC/Mac/include/." "$SDK/Mac/include/"
fi

[ -f "$SDK/Mac/include/DeckLinkAPIDispatch.cpp" ] \
  || die "SDK is missing DeckLinkAPIDispatch.cpp in Mac/include/ — the SDK zip may be truncated. Re-download from Blackmagic."

#------------------------------------------------------------------------------
# 1b. Syphon framework (for Mac-local IOSurface input).
# The last tagged Syphon SDK release (5, 2019) is OpenGL-only — Metal
# support lives on the main branch. We clone and build once, then cache the
# resulting Syphon.framework in vendor/.
#------------------------------------------------------------------------------
SYPHON_FW="$VENDOR/Syphon/Syphon.framework"
if [ ! -d "$SYPHON_FW" ]; then
  say "fetching + building Syphon framework (first run only)"
  SYPHON_SRC="$VENDOR/Syphon/src"
  rm -rf "$SYPHON_SRC" "$VENDOR/Syphon/Build"
  mkdir -p "$VENDOR/Syphon"
  git clone --depth 1 https://github.com/Syphon/Syphon-Framework.git "$SYPHON_SRC" 2>&1 | tail -3
  xcodebuild -project "$SYPHON_SRC/Syphon.xcodeproj" \
    -scheme Syphon -configuration Release \
    -derivedDataPath "$VENDOR/Syphon/Build" \
    MACOSX_DEPLOYMENT_TARGET=12.0 ARCHS=arm64 ONLY_ACTIVE_ARCH=NO \
    build 2>&1 | tail -5
  cp -R "$VENDOR/Syphon/Build/Build/Products/Release/Syphon.framework" "$VENDOR/Syphon/"
  rm -rf "$SYPHON_SRC" "$VENDOR/Syphon/Build"
  [ -d "$SYPHON_FW" ] || die "Syphon framework build failed; check output above."
fi
say "Syphon.framework: $SYPHON_FW"

#------------------------------------------------------------------------------
# 2. clean build directory
#------------------------------------------------------------------------------
rm -rf "$BUILD"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
MODULE_CACHE="$BUILD/ModuleCache"
mkdir -p "$MODULE_CACHE"

#------------------------------------------------------------------------------
# 3. compile Metal shaders
#------------------------------------------------------------------------------
say "compiling Metal shaders"
# -mmacosx-version-min pins the AIR target to a macOS runtime compatible with
# our deployment floor. Without it, the toolchain targets the SDK host OS
# (e.g. darwin25.6 / macOS 15.x) and the resulting metallib fails to load on
# older OSes with 'failed to load metallib' at runtime.
xcrun -sdk macosx metal -std=macos-metal2.2 -O \
  -fmodules-cache-path="$MODULE_CACHE" \
  -mmacosx-version-min=12.0 \
  -c "$ROOT/Sources/Render/Shaders.metal" \
  -o "$BUILD/Shaders.air"
xcrun -sdk macosx metallib "$BUILD/Shaders.air" -o "$RES/default.metallib"

#------------------------------------------------------------------------------
# 4. compile Obj-C++ DeckLink bridge + the SDK dispatcher
#------------------------------------------------------------------------------
say "compiling DeckLink bridge"
CLANGXX_FLAGS=(
  -x objective-c++
  -std=c++17
  -fobjc-arc
  -O2
  -fmodules-cache-path="$MODULE_CACHE"
  -isysroot "$SDK_PATH"
  -I "$ROOT/Sources/Bridge"
  -I "$SDK/Mac/include"
  -mmacosx-version-min=12.0
)
xcrun clang++ "${CLANGXX_FLAGS[@]}" -c "$ROOT/Sources/Bridge/DLBridge.mm"      -o "$BUILD/DLBridge.o"
xcrun clang++ "${CLANGXX_FLAGS[@]}" -c "$SDK/Mac/include/DeckLinkAPIDispatch.cpp" -o "$BUILD/DeckLinkAPIDispatch.o"

#------------------------------------------------------------------------------
# 5. compile Swift sources (uses bridging header to see DLBridge.h)
#------------------------------------------------------------------------------
say "compiling Swift sources"
SWIFT_SOURCES=(
  "$ROOT/Sources/App/main.swift"
  "$ROOT/Sources/App/AppDelegate.swift"
  "$ROOT/Sources/App/ScopeViewController.swift"
  "$ROOT/Sources/UI/TopBar.swift"
  "$ROOT/Sources/UI/ModeCardStack.swift"
  "$ROOT/Sources/UI/ControlPanels.swift"
  "$ROOT/Sources/Render/MetalRenderer.swift"
  "$ROOT/Sources/Model/Settings.swift"
  "$ROOT/Sources/Model/BarsSource.swift"
  "$ROOT/Sources/Model/SyphonSource.swift"
)

swiftc \
  -sdk "$SDK_PATH" \
  -module-cache-path "$MODULE_CACHE" \
  -target arm64-apple-macos12.0 \
  -O \
  -framework AppKit \
  -framework Metal \
  -framework MetalKit \
  -framework CoreVideo \
  -framework CoreGraphics \
  -framework Foundation \
  -F "$VENDOR/Syphon" \
  -framework Syphon \
  -Xlinker -rpath -Xlinker "@executable_path/../Frameworks" \
  -import-objc-header "$ROOT/Sources/Bridging-Header.h" \
  -I "$ROOT/Sources/Bridge" \
  "${SWIFT_SOURCES[@]}" \
  "$BUILD/DLBridge.o" \
  "$BUILD/DeckLinkAPIDispatch.o" \
  -lc++ \
  -o "$EXE"

#------------------------------------------------------------------------------
# 6. bundle resources
#------------------------------------------------------------------------------
cp "$ROOT/Resources/Info.plist" "$APP/Contents/Info.plist"
# App icon.
if [ -f "$ROOT/Resources/AppIcon.icns" ]; then
  cp "$ROOT/Resources/AppIcon.icns" "$RES/AppIcon.icns"
fi
# Copy vendored icons (mode tab SVGs, etc.).
if [ -d "$ROOT/Resources/Icons" ]; then
  mkdir -p "$RES/Icons"
  cp "$ROOT/Resources/Icons/"*.svg "$RES/Icons/" 2>/dev/null || true
fi
# Ensure the app bundle has the right executable bit and PkgInfo stub.
printf 'APPL????' > "$APP/Contents/PkgInfo"
chmod +x "$EXE"

# Bundle the Syphon runtime inside Contents/Frameworks so end-users don't
# need a system-wide install. rpath above wires @executable_path/../Frameworks
# into the dyld search path.
mkdir -p "$APP/Contents/Frameworks"
rm -rf "$APP/Contents/Frameworks/Syphon.framework"
cp -R "$SYPHON_FW" "$APP/Contents/Frameworks/"

#------------------------------------------------------------------------------
# 7. ad-hoc code sign (lets macOS launch it locally without Gatekeeper fuss
#    on first-run right-click → Open). Replace `-` with a Developer ID to
#    sign for distribution.
#------------------------------------------------------------------------------
say "code-signing ad-hoc"
codesign --force --deep --sign - "$APP"
codesign --verify --deep --strict "$APP"

#------------------------------------------------------------------------------
# 8. build a dmg
#------------------------------------------------------------------------------
say "building dmg"
DMG="$BUILD/FeedTap.dmg"
rm -f "$DMG"
STAGING="$BUILD/.dmg-staging"
rm -rf "$STAGING"; mkdir -p "$STAGING"
cp -R "$APP" "$STAGING/"
ln -s /Applications "$STAGING/Applications"
# Detach any stale mount of a previous DMG with the same volume name — a
# lingering /Volumes/FeedTap (e.g. from a Finder window left open after an
# earlier build) makes `hdiutil create` fail with a vague 'Resource busy'
# or 'unable to create mount point' error.
if [ -d "/Volumes/FeedTap" ]; then
  hdiutil detach "/Volumes/FeedTap" -force >/dev/null 2>&1 || true
fi
if ! hdiutil create \
  -volname "FeedTap" \
  -srcfolder "$STAGING" \
  -ov -format UDZO \
  "$DMG" >/dev/null; then
  # Restricted environments may not allow temporary disk devices. Build an
  # HFS image directly from the staging folder, then compress it without mounting.
  say "building dmg without a temporary disk device"
  INTERMEDIATE="$BUILD/FeedTap-uncompressed.dmg"
  hdiutil makehybrid -hfs -hfs-volume-name "FeedTap" \
    -o "$INTERMEDIATE" "$STAGING" >/dev/null
  hdiutil convert "$INTERMEDIATE" -format UDZO -ov -o "$DMG" >/dev/null
  rm -f "$INTERMEDIATE"
fi
hdiutil verify "$DMG" >/dev/null
rm -rf "$STAGING"

say "done"
echo
echo "  App:  $APP"
echo "  DMG:  $DMG"
echo
echo "Drag 'FeedTap.app' from the dmg into /Applications and launch."
echo "On first launch macOS may say 'unidentified developer' — right-click → Open once."

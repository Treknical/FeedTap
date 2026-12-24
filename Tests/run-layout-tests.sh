#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."

# ./build.sh produces these before packaging the app/DMG.
for object in build/DLBridge.o build/DeckLinkAPIDispatch.o; do
  if [ ! -f "$object" ]; then
    echo "Missing $object; run ./build.sh first." >&2
    exit 1
  fi
done
mkdir -p build/ModuleCache
swiftc \
  -sdk "$(xcrun -sdk macosx --show-sdk-path)" \
  -target arm64-apple-macos12.0 \
  -module-cache-path build/ModuleCache \
  -parse-as-library \
  -framework AppKit -framework Metal -framework MetalKit \
  -framework CoreVideo -framework CoreGraphics \
  -F vendor/Syphon -framework Syphon \
  -Xlinker -rpath -Xlinker "@executable_path/../vendor/Syphon" \
  -import-objc-header Sources/Bridging-Header.h -I Sources/Bridge \
  Sources/App/AppDelegate.swift Sources/App/ScopeViewController.swift \
  Sources/UI/TopBar.swift Sources/UI/ModeCardStack.swift Sources/UI/ControlPanels.swift \
  Sources/Model/Settings.swift Sources/Render/MetalRenderer.swift \
  Sources/Model/BarsSource.swift Sources/Model/SyphonSource.swift \
  Tests/LayoutRegression.swift \
  build/DLBridge.o build/DeckLinkAPIDispatch.o -lc++ \
  -o build/LayoutRegression

# Preserve native diagnostics for failures without flooding successful output.
if ! build/LayoutRegression 2>build/LayoutRegression.log; then
  cat build/LayoutRegression.log >&2
  exit 1
fi

**Building from source:**

1. Install Xcode (App Store) and run `sudo xcode-select -s /Applications/Xcode.app/Contents/Developer`.
2. **One-time:** download the Blackmagic DeckLink SDK zip from https://www.blackmagicdesign.com/support/family/capture-and-playback (pick "Desktop Video SDK" — free, requires their form). Unzip it. Leave the unzipped folder in `~/Downloads` and the build script auto-finds it; or set `DECKLINK_SDK_PATH` to its location.
3. `./build.sh`
4. Grab `build/FeedTap.app` and/or `build/FeedTap.dmg`.

The first successful build caches the SDK headers into `vendor/DeckLinkSDK/` so you don't need the download sitting around after that.

Settings persist via `UserDefaults` — survives app restarts.

UI layout regressions can be checked after building with `./Tests/run-layout-tests.sh`.
This checks startup in each mode, control hit testing and actions after tab switches,
and resizing down to 600 × 450 with logs open or closed. Preview checks cover wide,
tall, and square inputs and windows: the entire input keeps its original aspect ratio,
fills the limiting dimension, and leaves the app background visible in unused space.
The window's width and height are independent. Tests do not start SDI capture/output.

## Signal path

```
SDI IN  → DeckLink framework → UYVY bytes (BT.709 limited)
        → Metal compute: UYVY → BGRA
        → Metal fragment: one of {peaking, zebra, falseColor}
        → Metal fragment: passthrough → drawable (preview)
        → Metal compute: BGRA → UYVY
        → DeckLink framework → SDI OUT
```

Everything after ingest runs on the GPU. The only CPU-visible copy of the frame is the initial UYVY buffer and the final UYVY buffer handed back to DeckLink, both in shared-storage MTLBuffers so there's no readback stall.

## Architecture

```
Sources/
├── App/                      AppKit lifecycle, window setup, root view controller
├── Bridge/                   Obj-C++ DeckLink wrapper (DLBridge.mm) + Swift bridging header
├── Model/                    Settings model persisted to UserDefaults
├── Render/                   Metal renderer and .metal shader source
└── UI/                       Top bar, 3 giant mode cards, control panels
Resources/Info.plist
build.sh                      one-command: fetch SDK headers, compile, bundle, dmg
```

The Obj-C++ side owns all DeckLink interface pointers, marshals frames to Swift via a `DLCaptureDelegate` on a dedicated serial queue, and keeps a single-buffer ring for output-frame allocation. Swift never sees a raw C++ interface pointer.

## Runtime requirements

- macOS 12+
- Blackmagic Desktop Video installed (provides `/Library/Frameworks/DeckLinkAPI.framework`)
- Any DeckLink or UltraStudio device with at least one SDI input + one SDI output

The app launches without Desktop Video (you'll see "DeckLink framework not found" in the status bar) so you can still poke around the UI.

## Caveats

- SDI format defaults to 1080p59.94 8-bit YUV; the input auto-detects format and the framework renegotiates after the first frame. 720p and 2160p are handled; other modes (interlaced, 10-bit, 24p) need code in `DLBridge.mm` to add the corresponding `BMDDisplayMode` mapping.
- Ad-hoc signed by default. For distribution to other Macs, swap the `-` in `build.sh`'s `codesign` step for a Developer ID and run `xcrun notarytool submit`.

# FeedTap

FeedTap taps into an SDI feed from a Decklink/UltraStudio source and outputs on a Decklink or UltraStudio Port, but with Focus Peaking, Zebra-ing, or False Color.

## Install & run

1. Make sure Desktop Video is installed.
2. Open `FeedTap.dmg`, drag `FeedTap.app` to `/Applications`.
3. First launch: right-click → Open (ad-hoc signed, so Gatekeeper asks once). Gatekeeper might block it.
4. In Settings, make Gatekeeper open it.
5. Pick your source and port for input and output.

## Modes

- **Focus Peaking** — Sobel edge detection on BT.709 luma. Peak color picker, 0–1000 sensitivity, B&W toggle, background brightness.
- **Zebra** — animated diagonal stripes over pixels at or above a given IRE threshold (−20 to 120). Background brightness.
- **False Color** — luma binned in 10-IRE groups (< 10, 10–20, …, 90–100, ≥ 100). Each bin has its own color well.

## Other Features

1. Color Bars and Black (0 or 7 IRE)
2. Logging
3. Syphon Input
4. Runs on macOS Metal

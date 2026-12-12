# Tab

A hyper-fast, Windows-style `Cmd+Tab` list switcher for macOS built in Swift + C with private SkyLight/CoreGraphics APIs for sub-millisecond switching across all Spaces, fullscreen apps, and minimized/hidden windows.

## Why It's Instant

1. **Zero IPC on `Cmd+Tab` Press**: An event-driven MRU window table stays warm in RAM via `NSWorkspace`, dedicated background `AXObserver` callbacks (250ms messaging timeout), and SkyLight Space queries. Reading the sorted list on keypress takes **~1 µs**.
2. **Direct HID-Thread Focus**: `CGEventTap` (`.cghidEventTap`) runs on a dedicated `.userInteractive` thread, hijacking native `Cmd+Tab`. Releasing `Cmd` invokes `_SLPSSetFrontProcessWithOptions(..., 0x200)` + `SLPSPostEventRecordTo` **directly from the event tap thread** without waiting for AppKit or the main thread.
3. **True Single-Window Focus (Windows Semantics)**: Passing `0x200` (`kCPSUserGenerated`) focuses **only** the selected window instead of raising every window of that app.
4. **Zero-Flicker Fast-Tap**: If you tap and release `Cmd+Tab` before the main thread draws the overlay, the session counter cancels rendering while the switch still completes immediately.
5. **Pre-Warmed Zero-Animation Panel**: Borderless `.nonactivatingPanel` with a pre-allocated manual-layout row pool, `CATransaction.setDisableActions(true)`, and a single `CALayer` selection highlight for O(1) `Tab` stepping.
6. **All Spaces Without Screen Recording Permission**: Combines `SLSCopyManagedDisplaySpaces` + `SLSCopyWindowsWithOptionsAndTags` with background `_AXUIElementCreateWithRemoteToken` discovery to fetch window titles and `AXUIElement` handles across non-active Spaces.

## Build & Run

```bash
./build.sh
open build/Tab.app
```

On first launch, grant **Accessibility** permission in **System Settings → Privacy & Security → Accessibility** (the menu bar icon automatically turns active as soon as permission is enabled).

## Controls

| Shortcut | Action |
|---|---|
| `⌘ + Tab` | Open switcher / next window |
| `⌘ + ⇧ + Tab` or `⌘ + \`` | Previous window |
| `↑` / `↓` (while holding `⌘`) | Navigate list |
| Release `⌘` or `Return` or Click | Switch immediately |
| `Esc` | Cancel without switching |
| `⌘ + W` (while open) | Close selected window |
| `⌘ + Q` (while open) | Quit selected app |

## Benchmark / Diagnostics

```bash
./build/Tab.app/Contents/MacOS/Tab --bench
```

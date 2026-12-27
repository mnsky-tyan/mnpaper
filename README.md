# mnPaper

A soft, generated paper texture that settles over your whole screen.
Release builds cover Windows (`mnPaper.exe`), Linux Wayland
(`mnpaper-<version>`, see [linux/](linux/README.md)), and macOS universal
(`mnPaper-<version>-macos-universal.zip`, `macos/`). A beta GNOME Shell
extension (45-49, no background daemon) lives in [gnome/](gnome/README.md).
Windows includes both paper and e-ink modes; Linux, macOS, and GNOME are paper
mode only for now. All platforms share `paper_core.h` and six curated
presets (`subtle`, `wove`, `warm`, `newsprint`, `parchment`, `dark`) right in
the tray/menu bar. Local, lightweight and free. Download the asset for your OS
(plus `SHA256SUMS.txt`) from the
[Releases page](https://github.com/mnsky-tyan/mnpaper/releases).

![Paper texture over a YouTube page](assets/screenshot-youtube.png)

![Editing a text file under the texture](assets/screenshot-editor.png)

![Reading a PDF under the texture](assets/screenshot-pdf.png)

![The settings window floating above the texture](assets/screenshot-gui-taskbar.png)

Expected usage: **paper mode** - roughly 40 MB per monitor (the texture is
kept in memory at full resolution), near-zero CPU when nothing is changing,
no GPU (it draws with plain GDI, no Direct3D). **E-ink mode** - memory
scales with your total screen area: five full-desktop buffers plus one
texture per monitor (about 120 MB on a 2880x1800 desktop, more with more or
bigger monitors), near-zero CPU when nothing is changing, one small D3D11
desktop-duplication setup on the GPU.

## Features

- Lays a warm, procedurally generated paper texture over every monitor.
- **E-ink mode** turns the entire screen into a greyscale, Kindle-style
  reader view (shades / contrast / dither).
- The texture can be shown or hidden from screenshots and screen shares
  (a checkbox; e-ink mode is always hidden from captures, because Desktop
  Duplication would otherwise capture its own output).
- Adjust parameters like strength, warmth, grain, fibre, blotch on your own.
- **Keyboard:** On Windows, **Ctrl+Alt+P** toggles the texture and **Ctrl+Alt+E** switches modes. On macOS, **Ctrl+Option+P** toggles the texture (no Accessibility prompt). On Wayland compositors, bind `mnpaper --toggle` in your compositor shortcut settings.

## Requirements

- Windows 10 (version 2004+) or Windows 11, x64.
- Linux: Wayland compositor with `zwlr_layer_shell_v1` (see [linux/README.md](linux/README.md)), or GNOME Shell 45-49 via [gnome/](gnome/README.md) (beta, syntax-checked only).
- macOS 12.0+ (universal `x86_64` + `arm64`, menu bar app with no Dock icon).

## Install and run

Download links are at the top of this page. Prefer building from source?
`git clone` this repo and follow
[Building from source](#building-from-source) - the built exe lands in the
repo root as `mnPaper.exe`.

Uninstall: quit from the tray and delete the exe. (Settings live in
`HKEY_CURRENT_USER\Software\mnPaper`; delete that key too if you want a
completely clean removal.)

Updating: mnPaper reads a tiny version file about once a day (you can turn
that off) and tells you in the tray when a new release exists. The
**Check for updates** button then offers a one-click update: it downloads
the new exe, verifies it against a published SHA-256 fingerprint, swaps it
in place of the old one and restarts. Your settings are kept. If anything
fails, nothing is changed - you can always download manually from the
[Releases page](https://github.com/mnsky-tyan/mnpaper/releases) and replace
the exe yourself (quit from the tray first).

## Privacy

- No telemetry, no analytics, no accounts.
- Outbound network is limited to updating: a version-file check about once
  a day (toggle in settings, or from the tray menu) plus whenever you press
  **Check for updates**, and the exe download itself only happens after you
  confirm the update prompt. Downloads are fetched over HTTPS and verified
  against a published fingerprint before anything is replaced. Everything
  else stays on your machine.
- Settings live in the registry key named under **Uninstall** above.

## Building from source

- Visual Studio 2022 (any edition), x64 Native Tools command prompt.
- No third-party dependencies.

```bat
git clone https://github.com/mnsky-tyan/mnpaper.git
cd mnpaper
rc /nologo mnPaper.rc
cl /nologo /O2 /W3 mnPaper.c mnPaper.res /FemnPaper.exe
```

The build produces `mnPaper.exe` in the repo root.

On Linux/Wayland (`libwayland-dev`, `libsystemd-dev`; `dbus` for tests): `cd linux && make && make test`.
On macOS (Xcode Command Line Tools): `cd macos && make && make test` (produces `mnPaper.app`).

## Architecture and footprint

All three platforms compile the same pure-C core ([paper_core.h](paper_core.h),
326 lines) with zero external runtime frameworks or texture assets. Each port
uploads premultiplied BGRA bytes directly into its native compositor surface:

- **Windows** (`mnPaper.c`): Win32 layered overlay strips (GDI, HiDPI-scaled via
  `GetDpiForMonitor` to match Linux/macOS grain size), unified `Presets >` /
  `Tune >` tray menu, plus optional live D3D11/DXGI e-ink mode (4 KB
  integer/Bayer lookup table).
- **Linux** (`linux/`): Wayland `zwlr_layer_shell_v1` + `wp_fractional_scale_v1`
  + triple-buffer `wl_shm` swap (with a `1x1` transparent `wp_viewport` hide
  buffer, ~33% less shared memory) + minimalist sd-bus tray (`Presets >`,
  `Tune >`, `Cover panel`).
- **macOS** (`macos/`): AppKit accessory menu-bar app (no dedicated settings
  window; `Presets >`, `Tune >`, `Cover menu bar and Dock`),
  `NSWindowSharingNone` / `NSWindowSharingReadOnly` capture exclusion,
  `LaunchAgent` login autostart, and global `Ctrl+Option+P` hotkey (Carbon, no
  Accessibility permission prompt).
- **GNOME Shell** (`gnome/`, beta): minimalist GJS extension (45-49) that calls
  `mnpaper --dump-rgba` one-shot with no background daemon, persists the chosen
  preset, and marks the overlay hidden from actor picking.

Measured `v2.8.1` release sizes (and live Linux memory):

- `mnPaper.exe`: 298,496 bytes (291 KiB)
- `mnpaper-2.8.1` (Linux Wayland): 215,224 bytes (210 KiB); `39.6 MiB` `wl_shm` backing on 2880x1800 (`41,472,004` B, down from `59.3 MiB` in `v2.7.31`)
- `mnPaper-2.8.1-macos-universal.zip`: 106,454 bytes (104 KiB), universal `x86_64` + `arm64`

GitHub Actions builds and tests all three OSes on every PR and `v*` tag:
MSVC + 9 Windows regression suites, Linux Wayland core/tray suites,
ASan + UBSan on Linux and macOS, GNOME extension JSON/syntax checks, and live
macOS Aqua `screencapture` diffing.
Related open-source projects in this space include
[Deckle](https://github.com/Kelvanic/deckle) (macOS),
[MattePulp](https://github.com/SueBwj/MattePulp) (Windows/macOS), and
[PaperShell](https://github.com/LaloVene/PaperShell) (GNOME Shell); mnPaper's
focus is a tiny shared pure-C engine with native 3-OS parity including Wayland.

## Known limitations

- The texture cannot cover the secure desktop (Ctrl+Alt+Delete, UAC prompts,
  the login screen): Windows forbids drawing there by design.
- The Start menu, search and notification center run in shell z-order bands
  ordinary apps cannot enter, so they stay untextured.
- The taskbar: how the paper meets a revealed taskbar is your choice, on the
  `Taskbar:` row in Settings or in the tray's `Taskbar` submenu. It never
  applies to the thin sliver a parked auto-hidden taskbar keeps on screen
  (roughly 16 pixels, on any edge): that always carries the texture like the
  rest of the desktop.
    - **Cover**: the paper texture covers the whole screen including the
      taskbar, so the entire desktop reads as one uniform paper surface. The
      taskbar keeps working underneath: every click and hover still reaches
      it through the click-through texture.
    - **Not cover** (default): the taskbar is lifted above the paper while it
      is up, so its buttons show completely crisp; the moment it hides again,
      the paper covers the spot again.
      If the taskbar ever seems stuck under the texture, pick Not cover - it
      lifts the bar back above the paper immediately.
  Both choices only move windows around: the texture itself is never cut open,
  so no frame or sliver of the desktop can ever show through either way.
  Taskbars shown on secondary displays get the same treatment either way.
- The settings window keeps a compact fixed-size layout rather than scaling
  with your display DPI, so it looks small on a high-DPI screen; every
  control still fits and works.
- E-ink mode can shimmer on content-heavy screens at low shade counts.
- Release binaries are not code-signed yet: Windows may show a SmartScreen
  warning ("More info" -> "Run anyway"), and the macOS app is ad-hoc signed
  (not notarized), so Gatekeeper may prompt on first launch (clear the
  quarantine attribute with `xattr -dr com.apple.quarantine mnPaper.app` if
  needed).

## License

MIT - see [LICENSE](LICENSE).

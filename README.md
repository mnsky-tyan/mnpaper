<div align="center">
  <img src="assets/icon.png" width="88" height="88" alt="mnPaper icon" />
  <h1>mnPaper</h1>
  <p>A tiny, zero-dependency procedural paper texture overlay for Windows, Linux Wayland, and macOS - compiled from one shared pure-C header.</p>

  <p>
    <a href="https://github.com/mnsky-tyan/mnpaper/actions/workflows/ci.yml"><img src="https://github.com/mnsky-tyan/mnpaper/actions/workflows/ci.yml/badge.svg" alt="CI" /></a>
    <a href="https://github.com/mnsky-tyan/mnpaper/releases/latest"><img src="https://img.shields.io/github/v/release/mnsky-tyan/mnpaper?label=release&color=4f5d4f" alt="Latest release" /></a>
    <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-6b655c" alt="MIT license" /></a>
    <img src="https://img.shields.io/badge/platforms-Windows%20%7C%20Wayland%20%7C%20macOS%20%7C%20GNOME-8c7b65" alt="Platforms" />
  </p>

  <p>
    <a href="https://github.com/mnsky-tyan/mnpaper/releases/latest"><strong>Download</strong></a> &middot;
    <a href="#features">Features</a> &middot;
    <a href="#architecture-and-footprint">Architecture</a> &middot;
    <a href="#building-from-source">Build</a> &middot;
    <a href="#known-limitations">Limitations</a>
  </p>
</div>

Release builds cover **Windows** (`mnPaper.exe`), **Linux Wayland**
(`mnpaper-<version>`, see [linux/](linux/README.md)), and **macOS universal**
(`mnPaper-<version>-macos-universal.zip`, `macos/`). A minimalist **GNOME Shell**
extension (no background daemon) lives in [gnome/](gnome/README.md). Windows
includes both paper and e-ink modes; Linux, macOS, and GNOME are paper mode
only. Download the asset for your OS plus `SHA256SUMS.txt` from the
[Releases page](https://github.com/mnsky-tyan/mnpaper/releases).

## Screenshots

<table>
  <tr>
    <td align="center"><strong>macOS Aqua - paper on (menu bar &amp; Dock uncovered)</strong></td>
    <td align="center"><strong>macOS Aqua - excluded from capture (<code>share=0</code>)</strong></td>
  </tr>
  <tr>
    <td><img src="assets/screenshot-macos-paper.jpg" alt="mnPaper running over a light reading card on macOS Aqua" /></td>
    <td><img src="assets/screenshot-macos-excluded.jpg" alt="Same macOS Aqua screen with NSWindowSharingNone hiding the overlay from capture" /></td>
  </tr>
</table>

<p><sub>Captured live on GitHub Actions <code>macos-26-intel</code> (Aqua 26.7.3) with <code>intensity=24 warmth=55 grain=4 fibre=45 blotch=30</code>: 98.90% changed when visible, 0.00% changed when excluded from screenshots.</sub></p>

![Paper texture over a YouTube page](assets/screenshot-youtube.png)

![Editing a text file under the texture](assets/screenshot-editor.png)

![Reading a PDF under the texture](assets/screenshot-pdf.png)

![The settings window floating above the texture](assets/screenshot-gui-taskbar.png)

Expected Windows usage: **paper mode** - roughly 40 MB per monitor (the texture
is kept in memory at full resolution), near-zero CPU when nothing is changing,
no GPU (plain GDI, no Direct3D). **E-ink mode** - memory scales with your total
screen area: five full-desktop buffers plus one texture per monitor (about
120 MB on a 2880x1800 desktop), near-zero CPU when nothing is changing, one
small D3D11 desktop-duplication setup on the GPU.

## Features

- **Unified minimalist tray / menu-bar controls** on Windows, Linux Wayland, and macOS: `Show paper`, `Presets >`, and a single `Tune >` submenu (`Strength`, `Warmth`, `Grain`, `Fibre`, `Blotch`) with no dedicated window required.
- **Six curated presets** shared across every platform: `subtle`, `wove`, `warm`, `newsprint`, `parchment`, and `dark`.
- **Capture exclusion** on Windows (`WDA_EXCLUDEFROMCAPTURE`) and macOS (`NSWindowSharingNone`) so screenshots and screen shares stay clean while the tray icon stays visible.
- **E-ink mode (Windows)** turns the entire screen into a greyscale, Kindle-style reader view (shades / contrast / Bayer dither via a 4 KB integer lookup table).
- **Keyboard:** On Windows, **Ctrl+Alt+P** toggles the texture and **Ctrl+Alt+E** switches modes. On macOS, **Ctrl+Option+P** toggles the texture (Carbon hotkey, no Accessibility permission prompt). On Wayland compositors, bind `mnpaper --toggle` in your compositor shortcut settings.

## Requirements

- Windows 10 (version 2004+) or Windows 11, x64.
- Linux: Wayland compositor with `zwlr_layer_shell_v1` (see [linux/README.md](linux/README.md)), or GNOME Shell via [gnome/](gnome/README.md).
- macOS 12.0+ (universal `x86_64` + `arm64`, menu-bar app with no Dock icon).

## Install and run

Download links are at the top of this page. Prefer building from source?
`git clone` this repo and follow [Building from source](#building-from-source).

- **Windows uninstall:** quit from the tray and delete the exe. (Settings live in `HKEY_CURRENT_USER\Software\mnPaper`; delete that key for a clean removal.)
- **Windows updating:** mnPaper reads `version.txt` about once a day (toggleable) and offers a one-click HTTPS update verified against the published SHA-256 fingerprint before swapping the exe in place.
- **macOS first run:** because the bundle is ad-hoc signed rather than Apple Developer ID notarized, clear quarantine if Gatekeeper prompts: `xattr -dr com.apple.quarantine mnPaper.app`.

## Architecture and footprint

All platforms compile the same pure-C core ([paper_core.h](paper_core.h),
326 lines) with zero external runtime frameworks or texture assets. Each port
uploads premultiplied BGRA bytes directly into its native compositor surface:

- **Windows** (`mnPaper.c`): Win32 layered overlay strips (GDI, HiDPI-scaled via `GetDpiForMonitor` to match Linux/macOS grain size), unified `Presets >` / `Tune >` tray menu, plus optional live D3D11/DXGI e-ink mode (4 KB integer/Bayer lookup table).
- **Linux** (`linux/`): Wayland `zwlr_layer_shell_v1` + `wp_fractional_scale_v1` + triple-buffer `wl_shm` swap (with a `1x1` transparent `wp_viewport` hide buffer, ~33% less shared memory) + minimalist sd-bus tray (`Presets >`, `Tune >`, `Cover panel`).
- **macOS** (`macos/`): AppKit accessory menu-bar app (no dedicated settings window; `Presets >`, `Tune >`, `Cover menu bar and Dock`), `NSWindowSharingNone` / `NSWindowSharingReadOnly` capture exclusion, `LaunchAgent` login autostart, and global `Ctrl+Option+P` hotkey.
- **GNOME Shell** (`gnome/`): minimalist GJS extension that calls `mnpaper --dump-rgba` one-shot with no background daemon, persists the chosen preset, and marks the overlay hidden from actor picking.

Measured `v2.8.2` release sizes (and live Linux memory on 2880x1800 KWin):

- `mnPaper.exe`: 300,032 bytes (293 KiB)
- `mnpaper-2.8.2` (Linux Wayland): 211,272 bytes (206 KiB); `39.6 MiB` `wl_shm` backing (`41,472,004` B, down from `59.3 MiB` in `v2.7.31`)
- `mnPaper-2.8.2-macos-universal.zip`: 106,714 bytes (104 KiB), universal `x86_64` + `arm64`

GitHub Actions builds and tests every PR and `v*` tag: MSVC + 9 Windows
regression suites, Linux Wayland core/tray suites, ASan + UBSan on Linux and
macOS, headless GNOME Shell extension verification, and live macOS Aqua
`screencapture` diffing.

Inspired by tools like Paperman and related open-source overlays including
[Deckle](https://github.com/Kelvanic/deckle) (MIT, macOS),
[MattePulp](https://github.com/SueBwj/MattePulp) (MIT, Windows/macOS), and
[PaperShell](https://github.com/LaloVene/PaperShell) (GPLv3, GNOME Shell);
mnPaper focuses on a tiny shared pure-C engine with native cross-OS parity
including Wayland.

## Privacy

- No telemetry, no analytics, no accounts.
- On Windows, outbound network is limited to the optional daily `version.txt` check and confirmed exe downloads over HTTPS (verified by SHA-256 before replacing). Linux, macOS, and GNOME make no network requests.

## Building from source

**Windows** (Visual Studio 2022, x64 Native Tools prompt, no third-party deps):

```bat
git clone https://github.com/mnsky-tyan/mnpaper.git
cd mnpaper
rc /nologo mnPaper.rc
cl /nologo /O2 /W3 mnPaper.c mnPaper.res /FemnPaper.exe
```

**Linux Wayland** (`libwayland-dev`, `libsystemd-dev`; `dbus` for tests):

```sh
cd linux && make && make test
```

**macOS** (Xcode Command Line Tools):

```sh
cd macos && make && make test   # produces mnPaper.app
```

## Known limitations

- **Secure desktop & shell bands (Windows):** the texture cannot cover Ctrl+Alt+Delete, UAC prompts, the login screen, Start menu, search, or notification center by Windows design.
- **Taskbar modes (Windows):** `Cover taskbar` wraps the taskbar (clicks still pass through); unchecked (default) lifts the revealed taskbar above the paper so its buttons stay crisp. A parked auto-hidden taskbar sliver (~16 px) always carries the texture.
- **Wayland capture exclusion:** `zwlr_layer_shell_v1` has no standard capture-exclusion protocol, so Linux Wayland overlays remain visible in screenshots and screen shares.
- **Windows Settings dialog & e-ink:** the optional Windows Settings dialog uses a compact fixed layout rather than scaling with DPI, and e-ink mode can shimmer on content-heavy screens at low shade counts.
- **Code signing:** release binaries are not signed yet. Windows may show SmartScreen ("More info" -> "Run anyway"), and macOS is ad-hoc signed rather than notarized (`xattr -dr com.apple.quarantine mnPaper.app` if prompted).

## License

MIT - see [LICENSE](LICENSE).

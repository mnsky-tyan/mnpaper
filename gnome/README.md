# mnPaper for GNOME Shell (beta)

Minimalist GNOME Shell extension (45-49) that renders click-through paper
overlays using the shared pure-C `mnpaper --dump-rgba` binary. There is no
background daemon and no duplicated noise engine in JavaScript.

## Install

1. Install the Linux `mnpaper` binary to `~/.local/bin/mnpaper` (or anywhere in `PATH`).
2. Copy or symlink this folder to `~/.local/share/gnome-shell/extensions/mnpaper@mnsky`.
3. Enable with `gnome-extensions enable mnpaper@mnsky` (log out and back in if needed on Wayland).

## Controls

Top-bar panel menu only (no separate settings window):

- **Show paper** toggle
- **Presets**: Subtle Matte, Crisp Wove, Warm Book, Cool Newsprint, Aged Parchment, Soft Dark (saved to `~/.config/mnpaper/gnome-preset`)
- **Reload** (re-renders for the current monitor layout)

Overlays set `reactive: false`, `can_focus: false`, and
`Shell.util_set_hidden_from_pick(actor, true)` for click-through across GNOME
Shell 45-49.

## Status

Verified headlessly by syntax validation and C `--dump-rgba` byte-parity tests.
Live testing on a GNOME Shell 45-49 session has not been run yet (developed on
KDE Plasma/KWin).

// mnPaper GNOME Shell extension (45-50, ESM).
// Renders click-through procedural paper overlays one-shot using the shared
// pure-C `mnpaper --dump-rgba` binary so there is zero background daemon and
// identical pixel math to Windows, KWin/Sway Wayland, and macOS.

import Clutter from 'gi://Clutter';
import Cogl from 'gi://Cogl';
import GLib from 'gi://GLib';
import Gio from 'gi://Gio';
import Shell from 'gi://Shell';
import St from 'gi://St';

import {Extension} from 'resource:///org/gnome/shell/extensions/extension.js';
import * as Main from 'resource:///org/gnome/shell/ui/main.js';
import * as PanelMenu from 'resource:///org/gnome/shell/ui/panelMenu.js';
import * as PopupMenu from 'resource:///org/gnome/shell/ui/popupMenu.js';

const PRESETS = [
    ['subtle', 'Subtle Matte'],
    ['wove', 'Crisp Wove'],
    ['warm', 'Warm Book'],
    ['newsprint', 'Cool Newsprint'],
    ['parchment', 'Aged Parchment'],
    ['dark', 'Soft Dark'],
];

function findBinary() {
    const inPath = GLib.find_program_in_path('mnpaper');
    if (inPath)
        return inPath;
    const local = GLib.build_filenamev([GLib.get_home_dir(), '.local', 'bin', 'mnpaper']);
    if (GLib.file_test(local, GLib.FileTest.IS_EXECUTABLE))
        return local;
    return null;
}

function presetFilePath() {
    const base = GLib.get_user_config_dir();
    return GLib.build_filenamev([base, 'mnpaper', 'gnome-preset']);
}

function loadSavedPreset() {
    try {
        const [ok, data] = GLib.file_get_contents(presetFilePath());
        if (ok) {
            const id = new TextDecoder().decode(data).trim();
            if (PRESETS.some(([pid]) => pid === id))
                return id;
        }
    } catch (_e) {
        // missing file is normal on first run
    }
    return 'subtle';
}

function savePreset(id) {
    try {
        const path = presetFilePath();
        GLib.mkdir_with_parents(GLib.path_get_dirname(path), 0o755);
        GLib.file_set_contents(path, `${id}\n`);
    } catch (e) {
        console.warn(`[mnpaper] failed saving preset: ${e}`);
    }
}

export default class MnPaperExtension extends Extension {
    enable() {
        this._enabled = true;
        this._preset = loadSavedPreset();
        this._overlays = [];
        this._renderSeq = 0;
        this._procs = new Set();

        this._indicator = new PanelMenu.Button(0.0, 'mnPaper', false);
        this._indicator.add_child(new St.Icon({
            icon_name: 'applications-graphics-symbolic',
            style_class: 'system-status-icon',
        }));

        this._showItem = new PopupMenu.PopupSwitchMenuItem('Show paper', this._enabled);
        this._showItem.connect('toggled', (_item, state) => {
            this._enabled = state;
            this._applyVisibility();
            if (this._enabled && this._overlays.length === 0)
                this._rebuild();
        });
        this._indicator.menu.addMenuItem(this._showItem);
        this._indicator.menu.addMenuItem(new PopupMenu.PopupSeparatorMenuItem());

        this._presetItems = new Map();
        for (const [id, label] of PRESETS) {
            const item = new PopupMenu.PopupMenuItem(label);
            item.setOrnament(id === this._preset
                ? PopupMenu.Ornament.DOT
                : PopupMenu.Ornament.NONE);
            item.connect('activate', () => {
                this._preset = id;
                savePreset(id);
                this._syncPresetOrnaments();
                if (this._enabled)
                    this._rebuild();
            });
            this._indicator.menu.addMenuItem(item);
            this._presetItems.set(id, item);
        }

        this._indicator.menu.addMenuItem(new PopupMenu.PopupSeparatorMenuItem());
        const reloadItem = new PopupMenu.PopupMenuItem('Reload');
        reloadItem.connect('activate', () => this._rebuild());
        this._indicator.menu.addMenuItem(reloadItem);

        Main.panel.addToStatusArea(this.uuid, this._indicator);

        this._monitorsChangedId = Main.layoutManager.connect('monitors-changed', () => {
            if (this._enabled)
                this._rebuild();
        });

        this._rebuild();
    }

    disable() {
        this._renderSeq++;
        for (const proc of this._procs)
            proc.force_exit();
        this._procs.clear();

        if (this._monitorsChangedId) {
            Main.layoutManager.disconnect(this._monitorsChangedId);
            this._monitorsChangedId = 0;
        }
        this._clearOverlays();
        if (this._indicator) {
            this._indicator.destroy();
            this._indicator = null;
        }
        this._presetItems = null;
    }

    _syncPresetOrnaments() {
        if (!this._presetItems)
            return;
        for (const [id, item] of this._presetItems) {
            item.setOrnament(id === this._preset
                ? PopupMenu.Ornament.DOT
                : PopupMenu.Ornament.NONE);
        }
    }

    _applyVisibility() {
        for (const actor of this._overlays)
            actor.visible = this._enabled;
    }

    _clearOverlays() {
        for (const actor of this._overlays) {
            Main.layoutManager.removeChrome(actor);
            actor.destroy();
        }
        this._overlays = [];
    }

    _rebuild() {
        const bin = findBinary();
        const seq = ++this._renderSeq;
        for (const proc of this._procs)
            proc.force_exit();
        this._procs.clear();

        if (!bin) {
            console.warn('[mnpaper] mnpaper binary not found in PATH or ~/.local/bin/mnpaper');
            return;
        }

        const monitors = Main.layoutManager.monitors;
        const pending = [];

        for (let i = 0; i < monitors.length; i++) {
            const mon = monitors[i];
            const w = mon.width;
            const h = mon.height;
            if (w <= 0 || h <= 0)
                continue;

            const rt = GLib.get_user_runtime_dir();
            const outPath = GLib.build_filenamev([rt, `mnpaper-gnome-${seq}-${i}.bgra`]);
            const argv = [bin, '--dump-rgba', outPath, String(w), String(h), '--preset', this._preset];

            pending.push(new Promise((resolve) => {
                let proc;
                try {
                    proc = Gio.Subprocess.new(argv, Gio.SubprocessFlags.NONE);
                } catch (e) {
                    console.warn(`[mnpaper] failed to spawn ${bin}: ${e}`);
                    resolve(null);
                    return;
                }
                this._procs.add(proc);
                proc.wait_async(null, (p, res) => {
                    this._procs.delete(p);
                    try {
                        p.wait_finish(res);
                    } catch (e) {
                        GLib.unlink(outPath);
                        resolve(null);
                        return;
                    }
                    if (!p.get_successful() || seq !== this._renderSeq) {
                        GLib.unlink(outPath);
                        resolve(null);
                        return;
                    }
                    let bytes;
                    try {
                        const file = Gio.File.new_for_path(outPath);
                        const [ok, data] = file.load_contents(null);
                        GLib.unlink(outPath);
                        if (!ok || data.length !== w * h * 4) {
                            console.warn(`[mnpaper] unexpected buffer (ok=${ok}, len=${data?.length}, want=${w * h * 4})`);
                            resolve(null);
                            return;
                        }
                        bytes = data;
                    } catch (e) {
                        GLib.unlink(outPath);
                        console.warn(`[mnpaper] failed reading rendered buffer: ${e}`);
                        resolve(null);
                        return;
                    }
                    const img = St.ImageContent?.new_with_preferred_size
                        ? St.ImageContent.new_with_preferred_size(w, h)
                        : new Clutter.Image();
                    const stageCtx = global.stage?.context ?? global.stage?.get_context?.();
                    const coglCtx = stageCtx?.get_backend?.()?.get_cogl_context?.() ?? null;
                    const gbytes = GLib.Bytes.new(bytes);
                    let setOk = true;
                    try {
                        const res = (img.set_bytes.length >= 6 && coglCtx)
                            ? img.set_bytes(coglCtx, gbytes, Cogl.PixelFormat.BGRA_8888_PRE, w, h, w * 4)
                            : img.set_bytes(gbytes, Cogl.PixelFormat.BGRA_8888_PRE, w, h, w * 4);
                        if (res === false) {
                            console.warn(`[mnpaper] set_bytes returned false (arity=${img.set_bytes.length}, hasCtx=${Boolean(coglCtx)})`);
                            setOk = false;
                        }
                    } catch (e) {
                        console.warn(`[mnpaper] set_bytes failed (arity=${img.set_bytes.length}, hasCtx=${Boolean(coglCtx)}): ${e}`);
                        setOk = false;
                    }
                    if (!setOk) {
                        resolve(null);
                        return;
                    }
                    const actor = new St.Widget({
                        reactive: false,
                        can_focus: false,
                        x: mon.x,
                        y: mon.y,
                        width: w,
                        height: h,
                        content: img,
                        visible: this._enabled,
                    });
                    Shell.util_set_hidden_from_pick(actor, true);
                    resolve(actor);
                });
            }));
        }

        Promise.all(pending).then((actors) => {
            if (seq !== this._renderSeq || !this._indicator) {
                for (const a of actors) {
                    if (a)
                        a.destroy();
                }
                return;
            }
            this._clearOverlays();
            for (const actor of actors) {
                if (!actor)
                    continue;
                Main.layoutManager.addChrome(actor, {
                    affectsInputRegion: false,
                    trackFullscreen: true,
                });
                this._overlays.push(actor);
                console.log(`[mnpaper] overlay active ${actor.width}x${actor.height} preset=${this._preset}`);
            }
        }).catch((e) => {
            console.warn(`[mnpaper] rebuild failed: ${e}`);
        });
    }
}

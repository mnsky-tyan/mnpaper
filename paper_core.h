/* paper_core.h - the portable core of mnPaper (shared by Windows, Linux, macOS).
 *
 * Single-include header: #include it once per translation unit.
 * Everything here runs without a display, a compositor or a GUI: the noise
 * hash, the value noise and fbm, the parameter table and the per-pixel
 * generator, plus SETTINGS with its defaults, clamp table, --set grammar,
 * config file serialization/parsing/migration and CompositeOver.
 *
 * Pixel format contract: PaperPixel writes 4 bytes per pixel in memory
 * order B,G,R,A, PREMULTIPLIED (each colour channel is already scaled by
 * alpha).  That matches top-down 32bpp Windows DIBs, wl_shm ARGB8888 on
 * little-endian Linux, and CoreGraphics premultiplied-first 32-bit little
 * on macOS, so the same bytes upload unmodified on all three platforms.
 */
#ifndef MNPAPER_PAPER_CORE_H
#define MNPAPER_PAPER_CORE_H

#include <limits.h>
#include <math.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#ifdef _WIN32
#define paper_strcasecmp  _stricmp
#define paper_strncasecmp _strnicmp
#else
#include <strings.h>
#define paper_strcasecmp  strcasecmp
#define paper_strncasecmp strncasecmp
#endif

#define MODE_PAPER 0
#define MODE_EINK  1

#define TB_NOT_COVER 0  /* do not cover the taskbar / Dock / panel */
#define TB_COVER     1  /* paper covers the taskbar / Dock / panel */

typedef struct {
    int master;
    int mode;
    int intensity;
    int warmth;
    int grain;
    int fibre;
    int blotch;
    int shades;
    int contrast;
    int dither;
    int autostart;
    int share;     /* 1 = the texture is visible in screenshots / screen shares */
    int tbmode;    /* how the veil meets the taskbar/panel/Dock (see TB_* above) */
    int autoupd;   /* 1 = look for a new version about once a day */
    int cfgver;    /* config schema version (used by Wayland/macOS text configs) */
    int panelgap;  /* Wayland/macOS: logical pixels left uncovered at bottom */
} SETTINGS;

static inline SETTINGS PaperDefaultSettings(void) {
    SETTINGS s;
    memset(&s, 0, sizeof s);
    s.master = 1; s.mode = MODE_PAPER; s.intensity = 30;
    s.warmth = 45; s.grain = 4; s.fibre = 40; s.blotch = 30;
    s.shades = 4; s.contrast = 50; s.dither = 75;
    s.autostart = 0; s.share = 0; s.tbmode = TB_NOT_COVER;
    s.autoupd = 1; s.cfgver = 2; s.panelgap = 0;
    return s;
}

/* Strict key=value parser: case-insensitive key, digits-only value fitting
 * an int.  Returns 1 on success, 0 on unknown key or malformed/overflow value.
 * Out-of-range values are accepted and clamped by ClampSettingsOf. */
static int SetKeyValue(SETTINGS *s, const char *arg) {
    const char *eq = strchr(arg, '=');
    char key[64];
    int v;
    const char *p;
    if (!eq || eq - arg >= 64) return 0;
    memcpy(key, arg, (size_t)(eq - arg));
    key[eq - arg] = 0;
    p = eq + 1;
    if (!*p) return 0;
    for (; *p; p++)
        if (*p < '0' || *p > '9') return 0;
    {
        unsigned long n = strtoul(eq + 1, NULL, 10);
        if (n > (unsigned long)INT_MAX) return 0;
        v = (int)n;
    }
    if (!paper_strcasecmp(key, "intensity")) s->intensity = v;
    else if (!paper_strcasecmp(key, "warmth")) s->warmth = v;
    else if (!paper_strcasecmp(key, "grain")) s->grain = v;
    else if (!paper_strcasecmp(key, "fibre")) s->fibre = v;
    else if (!paper_strcasecmp(key, "blotch")) s->blotch = v;
    else if (!paper_strcasecmp(key, "shades")) s->shades = v;
    else if (!paper_strcasecmp(key, "contrast")) s->contrast = v;
    else if (!paper_strcasecmp(key, "dither")) s->dither = v;
    else if (!paper_strcasecmp(key, "mode")) s->mode = v ? MODE_EINK : MODE_PAPER;
    else if (!paper_strcasecmp(key, "autostart")) s->autostart = v ? 1 : 0;
    else if (!paper_strcasecmp(key, "share")) s->share = v ? 1 : 0;
    else if (!paper_strcasecmp(key, "tbmode")) s->tbmode = v ? TB_COVER : TB_NOT_COVER;
    else if (!paper_strcasecmp(key, "panelgap")) s->panelgap = v;
    else if (!paper_strcasecmp(key, "cfgver")) s->cfgver = v;
    else if (!paper_strcasecmp(key, "autoupd")) s->autoupd = v ? 1 : 0;
    else if (!paper_strcasecmp(key, "master")) s->master = v ? 1 : 0;
    else return 0;
    return 1;
}

static void ClampSettingsOf(SETTINGS *s) {
    struct { int *v; int lo, hi; } f[] = {
        { &s->master,    0,   1 }, { &s->mode,      0,   1 },
        { &s->intensity, 0,  40 }, { &s->warmth,    0, 100 },
        { &s->grain,     2,  12 }, { &s->fibre,     0, 100 },
        { &s->blotch,    0, 100 }, { &s->shades,    2,  16 },
        { &s->contrast,  0, 100 }, { &s->dither,    0, 100 },
        { &s->autostart, 0,   1 }, { &s->share,     0,   1 },
        { &s->tbmode,    0, TB_COVER }, { &s->autoupd, 0, 1 },
        { &s->panelgap,  0, 512 }, { &s->cfgver,    0,   2 },
    };
    int i;
    for (i = 0; i < (int)(sizeof(f) / sizeof(f[0])); i++) {
        if (*f[i].v < f[i].lo) *f[i].v = f[i].lo;
        if (*f[i].v > f[i].hi) *f[i].v = f[i].hi;
    }
}

/* Writes the canonical text config body (all 15 persisted keys).
 * Returns 0 on success, -1 on write error. */
static inline int ConfigFormat(const SETTINGS *s, FILE *f) {
    if (fprintf(f,
            "# mnpaper settings (same keys as the Windows registry values;\n"
            "# autostart is not stored here - the autostart .desktop file is the\n"
            "# truth, exactly as the Windows Run key is)\n"
            "master=%d\nmode=%d\nintensity=%d\nwarmth=%d\ngrain=%d\n"
            "fibre=%d\nblotch=%d\nshades=%d\ncontrast=%d\ndither=%d\n"
            "share=%d\ntbmode=%d\nautoupd=%d\npanelgap=%d\ncfgver=%d\n",
            s->master, s->mode, s->intensity, s->warmth, s->grain,
            s->fibre, s->blotch, s->shades, s->contrast, s->dither,
            s->share, s->tbmode, s->autoupd, s->panelgap, s->cfgver) < 0)
        return -1;
    return 0;
}

/* Applies one line of settings.conf.  Strips trailing CR/LF.
 * Returns 1 when a key was set, 0 for blank/comment, -1 when refused. */
static inline int ConfigParseLine(SETTINGS *s, char *line, int *stamped) {
    char *nl = line + strlen(line);
    while (nl > line && (nl[-1] == '\n' || nl[-1] == '\r')) *--nl = 0;
    if (line[0] == '#' || line[0] == 0) return 0;
    if (!paper_strncasecmp(line, "cfgver=", 7)) *stamped = 1;
    return SetKeyValue(s, line) ? 1 : -1;
}

/* One-shot migration from pre-v2 panelgap default (96 -> 0).
 * Returns 1 when panelgap was migrated. */
static inline int MigrateSettings(SETTINGS *s, int file_had_cfgver) {
    s->cfgver = 2;
    if (file_had_cfgver || s->panelgap != 96) return 0;
    s->panelgap = 0;
    return 1;
}

/* For ports without screen capture (Wayland, macOS): clamp mode back to paper.
 * Returns 1 when representable. */
static inline int NormalizeMode(SETTINGS *s) {
    if (s->mode != MODE_EINK) return 1;
    s->mode = MODE_PAPER;
    return 0;
}

/* --------------------------------------------------------------- presets --- */

typedef struct {
    const char *id;
    const char *label;
    int intensity, warmth, grain, fibre, blotch;
} PAPERPRESET;

#define PAPER_PRESET_COUNT 6

static inline const PAPERPRESET *PaperPresetAt(int idx) {
    static const PAPERPRESET presets[PAPER_PRESET_COUNT] = {
        { "subtle",    "Subtle Matte",   12, 35, 4, 30, 15 },
        { "wove",      "Crisp Wove",     20, 45, 3, 55, 20 },
        { "warm",      "Warm Book",      24, 70, 4, 40, 25 },
        { "newsprint", "Cool Newsprint", 22, 15, 5, 45, 35 },
        { "parchment", "Aged Parchment", 32, 90, 6, 50, 55 },
        { "dark",      "Soft Dark",      10, 20, 3, 25, 10 },
    };
    if (idx < 0 || idx >= PAPER_PRESET_COUNT) return NULL;
    return &presets[idx];
}

static inline const PAPERPRESET *PaperFindPreset(const char *id) {
    int i;
    if (!id || !*id) return NULL;
    for (i = 0; i < PAPER_PRESET_COUNT; i++) {
        const PAPERPRESET *p = PaperPresetAt(i);
        if (!paper_strcasecmp(p->id, id)) return p;
    }
    return NULL;
}

static inline void PaperApplyPreset(SETTINGS *s, const PAPERPRESET *p) {
    if (!s || !p) return;
    s->intensity = p->intensity;
    s->warmth    = p->warmth;
    s->grain     = p->grain;
    s->fibre     = p->fibre;
    s->blotch    = p->blotch;
}

static inline int PaperMatchPreset(const SETTINGS *s) {
    int i;
    if (!s) return -1;
    for (i = 0; i < PAPER_PRESET_COUNT; i++) {
        const PAPERPRESET *p = PaperPresetAt(i);
        if (s->intensity == p->intensity && s->warmth == p->warmth &&
            s->grain == p->grain && s->fibre == p->fibre &&
            s->blotch == p->blotch)
            return i;
    }
    return -1;
}

/* ------------------------------------------------------------ the paper --- */

static unsigned lh(int x, int y, int seed) {
    unsigned h = (unsigned)x * 73856093u ^ (unsigned)y * 19349663u ^
                 (unsigned)seed * 83492791u;
    h = (h ^ (h >> 15)) * 2246822519u;
    h ^= h >> 13;
    h *= 3266489917u;
    h ^= h >> 16;
    return h;
}
static const float R32 = 2.3283064365386963e-10f;

static float vnoise(float x, float y, int p, int seed) {
    int x0 = (int)floorf(x), y0 = (int)floorf(y);
    float fx = x - (float)x0, fy = y - (float)y0, v00, v10, v01, v11, a, b;
    int mask = p - 1;
    int xa, ya, xb, yb;
    fx = fx * fx * (3.f - 2.f * fx);
    fy = fy * fy * (3.f - 2.f * fy);
    /* p is always a power of two (from NextPow2, doubled per octave), so
     * masking wraps negative coordinates identically to ((x0 % p) + p) % p. */
    xa = x0 & mask; ya = y0 & mask;
    xb = (xa + 1) & mask; yb = (ya + 1) & mask;
    v00 = lh(xa, ya, seed) * R32; v10 = lh(xb, ya, seed) * R32;
    v01 = lh(xa, yb, seed) * R32; v11 = lh(xb, yb, seed) * R32;
    a = v00 + (v10 - v00) * fx;
    b = v01 + (v11 - v01) * fx;
    return a + (b - a) * fy;
}

static float fbm(float x, float y, int p) {
    float sum = 0.f, amp = 0.5f, tot = 0.f;
    int i;
    for (i = 0; i < 4; i++) {
        sum += amp * vnoise(x, y, p, i * 101 + 7);
        tot += amp;
        amp *= 0.5f;
        x *= 2.03f; y *= 2.01f; p *= 2;
    }
    return sum / tot;
}

static int NextPow2(int v) {
    int p = 1;
    while (p < v) p <<= 1;
    return p;
}

typedef struct {
    SETTINGS s;
    int pg, pf, pm, wr, wg_r, wb_r, dr, dg, db, bias, spread;
    int fspread, bspread;      /* fibre/blotch own alpha-modulation gain */
    float fs;                  /* coordinate scale: 1 full, ratio when scaled */
} PAPERPARAMS;

/* Single-field distribution scale (~1/(3 sigma), measured 2026-10-27). */
#define PAPER_MAG_SCALE 2.3f

static PAPERPARAMS PaperParams(int w, float fs, const SETTINGS *sp) {
    PAPERPARAMS p;
    int wb;
    int tw = sp->warmth * 2 - 100;          /* -100 cool .. +100 warm */
    int cool = tw < 0 ? -tw : 0;
    int warm = tw > 0 ? tw : 0;
    p.s = *sp;
    p.fs = fs > 0.f ? fs : 1.f;
    if (p.s.grain < 1) p.s.grain = 1;
    p.pg = NextPow2(w / p.s.grain + 2);
    p.pf = NextPow2(w / 2 + 2);
    p.pm = NextPow2(w / 90 + 2);
    wb = warm * 44 / 100;
    p.wr = 244 - cool * 55 / 100;
    p.wg_r = 238 + cool / 25 - warm / 7;
    p.wb_r = 222 + cool / 5 - wb;
    if (p.wb_r > 255) p.wb_r = 255;
    p.dr = 145 + warm / 8 - cool * 40 / 100;
    p.dg = 133 + warm / 10 - cool / 8;
    p.db = 108 - wb + cool / 2;
    p.bias = sp->intensity / 4;             /* 0..10 */
    p.spread = sp->intensity * 6 / 5;       /* 0..48 */
    p.fspread = (int)(p.spread * 1.3f * sp->fibre / 100.f);
    p.bspread = (int)(p.spread * 1.2f * sp->blotch / 100.f);
    return p;
}

typedef struct {
    int mask, ya, yb, seed;
    float fy, amp;
} PAPERROW;

static inline void PaperRowPrepare(PAPERROW oct[4], float y, int p) {
    float amp = 0.5f;
    int i;
    for (i = 0; i < 4; i++) {
        int y0 = (int)floorf(y);
        float fy = y - (float)y0;
        int mask = p - 1;
        oct[i].mask = mask;
        oct[i].ya = y0 & mask;
        oct[i].yb = (oct[i].ya + 1) & mask;
        oct[i].fy = fy * fy * (3.f - 2.f * fy);
        oct[i].seed = i * 101 + 7;
        oct[i].amp = amp;
        amp *= 0.5f;
        y *= 2.01f;
        p *= 2;
    }
}

static inline float PaperFbmRow(float x, const PAPERROW oct[4]) {
    float sum = 0.f;
    int i;
    for (i = 0; i < 4; i++) {
        int x0 = (int)floorf(x);
        float fx = x - (float)x0;
        int mask = oct[i].mask, xa = x0 & mask, xb = (xa + 1) & mask;
        int ya = oct[i].ya, yb = oct[i].yb, seed = oct[i].seed;
        float v00 = lh(xa, ya, seed) * R32, v10 = lh(xb, ya, seed) * R32;
        float v01 = lh(xa, yb, seed) * R32, v11 = lh(xb, yb, seed) * R32;
        float s = fx * fx * (3.f - 2.f * fx);
        float a = v00 + (v10 - v00) * s;
        float b = v01 + (v11 - v01) * s;
        sum += oct[i].amp * (a + (b - a) * oct[i].fy);
        x *= 2.03f;
    }
    return sum / 0.9375f; /* 0.5 + 0.25 + 0.125 + 0.0625 */
}

static inline void PaperWritePixel(unsigned char *out, float grain, float fibre,
                                   float macro, const PAPERPARAMS *p) {
    float d = (grain - 0.5f) * 2.f;
    float mag = d < 0 ? -d : d;
    float magN = mag * PAPER_MAG_SCALE;
    float fibN = fabsf(fibre - 0.5f) * 2.f * PAPER_MAG_SCALE;
    float macN = fabsf(macro - 0.5f) * 2.f * PAPER_MAG_SCALE;
    float a;
    int ai, cr, cg, cb;
    if (magN > 1.f) magN = 1.f;
    if (fibN > 1.f) fibN = 1.f;
    if (macN > 1.f) macN = 1.f;
    a = (float)p->bias + magN * (float)p->spread
      + fibN * (float)p->fspread + macN * (float)p->bspread;
    ai = (int)(a + 0.5f);
    cr = d >= 0 ? p->wr : p->dr;
    cg = d >= 0 ? p->wg_r : p->dg;
    cb = d >= 0 ? p->wb_r : p->db;
    if (ai < 0) ai = 0;
    if (ai > 255) ai = 255;
    out[0] = (unsigned char)(cb * ai / 255);
    out[1] = (unsigned char)(cg * ai / 255);
    out[2] = (unsigned char)(cr * ai / 255);
    out[3] = (unsigned char)ai;
}

static inline void PaperPixel(unsigned char *out, int x, int y, const PAPERPARAMS *p) {
    float u = (float)x / p->fs, v = (float)y / p->fs;
    float grain = fbm(u / (float)p->s.grain, v / (float)p->s.grain, p->pg);
    float fibre = fbm(u / 2.f, v / 12.f, p->pf);
    float macro = fbm(u / 90.f, v / 70.f, p->pm);
    PaperWritePixel(out, grain, fibre, macro, p);
}

/* Portable row-wise cancellation hook (avoids requiring C11 <stdatomic.h> on MSVC). */
typedef struct {
    volatile int stop;
    int (*check)(void *ctx);
    void *ctx;
} PAPERCANCEL;

static int PaperCancelledOf(const PAPERCANCEL *c) {
    if (!c) return 0;
    if (c->stop) return 1;
    if (c->check && c->check(c->ctx)) return 1;
    return 0;
}

static int BuildPaperFull(unsigned char *px, int w, int h, float fs,
                          const SETTINGS *sp, const PAPERCANCEL *cancel) {
    float step = fs > 0.f ? fs : 1.f;
    PAPERPARAMS p = PaperParams((int)((float)w / step + 0.5f), step, sp);
    int x, y;
    for (y = 0; y < h; y++) {
        float v = (float)y / p.fs;
        PAPERROW rg[4], rf[4], rm[4];
        unsigned char *row = px + 4 * ((size_t)y * (size_t)w);
        if (PaperCancelledOf(cancel)) return 0;
        PaperRowPrepare(rg, v / (float)p.s.grain, p.pg);
        PaperRowPrepare(rf, v / 12.f, p.pf);
        PaperRowPrepare(rm, v / 70.f, p.pm);
        for (x = 0; x < w; x++) {
            float u = (float)x / p.fs;
            float grain = PaperFbmRow(u / (float)p.s.grain, rg);
            float fibre = PaperFbmRow(u / 2.f, rf);
            float macro = PaperFbmRow(u / 90.f, rm);
            PaperWritePixel(row + 4 * (size_t)x, grain, fibre, macro, &p);
        }
    }
    return 1;
}

/* Composite a premultiplied BGRA buffer over a flat grey background, in place. */
static void CompositeOver(unsigned char *px, int w, int h, int bg) {
    size_t i, n = (size_t)w * (size_t)h;
    for (i = 0; i < n; i++) {
        unsigned char *p = px + 4 * i;
        int a = p[3];
        p[0] = (unsigned char)(p[0] + bg * (255 - a) / 255);
        p[1] = (unsigned char)(p[1] + bg * (255 - a) / 255);
        p[2] = (unsigned char)(p[2] + bg * (255 - a) / 255);
        p[3] = 255;
    }
}

#endif /* MNPAPER_PAPER_CORE_H */

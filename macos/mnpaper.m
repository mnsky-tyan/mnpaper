/* mnpaper.m - native macOS (AppKit) port of mnPaper.
 *
 * Reuses ../paper_core.h verbatim (same noise, parameters, premultiplied BGRA
 * output, settings parser/migration and CompositeOver as Windows and Linux).
 * Renders one borderless click-through NSWindow per NSScreen backed by a
 * CoreGraphics CGImage (kCGBitmapByteOrder32Little | kCGImageAlphaPremultipliedFirst).
 *
 * Key macOS capabilities:
 *   - NSApplicationActivationPolicyAccessory (menu bar icon, no Dock icon).
 *   - Native capture exclusion via NSWindowSharingNone (share=0) vs
 *     NSWindowSharingReadOnly (share=1).
 *   - Same CLI and unix-socket IPC contract as the Linux port.
 *   - E-ink mode requires ScreenCaptureKit + Screen Recording TCC permission,
 *     so --eink is refused loudly just like on Wayland.
 */

#import <Cocoa/Cocoa.h>
#import <Carbon/Carbon.h>
#import <CoreGraphics/CoreGraphics.h>
#import <QuartzCore/QuartzCore.h>
#include <mach-o/dyld.h>

#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <poll.h>
#include <signal.h>
#include <stdarg.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>

#include "../paper_core.h"
#include "../version.h"
#include "../linux/icon_tables.h"

#define APP_VERSION MNVER_STR "-macos"
#define MAX_SETS  64
#define STAGE_MAX 96

/* ------------------------------------------------------------------ log --- */

static FILE *paper_log_file;

static void PAPERLOG(const char *fmt, ...) {
    va_list ap;
    char buf[512], ts[16];
    time_t t = time(NULL);
    struct tm tm;
    if (localtime_r(&t, &tm))
        strftime(ts, sizeof ts, "%H:%M:%S", &tm);
    else
        snprintf(ts, sizeof ts, "--:--:--");
    va_start(ap, fmt);
    vsnprintf(buf, sizeof buf, fmt, ap);
    va_end(ap);
    fprintf(stderr, "%s %s\n", ts, buf);
    if (paper_log_file) {
        fprintf(paper_log_file, "%s %s\n", ts, buf);
        fflush(paper_log_file);
    }
}
#define L PAPERLOG

static double NowMs(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (double)ts.tv_sec * 1000.0 + (double)ts.tv_nsec / 1e6;
}

/* ------------------------------------------------------------- settings --- */

static SETTINGS g_s;
static atomic_int g_settings_gen = 1;
static atomic_int g_stopping = 0;
static int g_cfg_existed;

static const char *ConfigDir(void) {
    static char dir[512];
    const char *xdg = getenv("XDG_CONFIG_HOME");
    if (xdg && *xdg) {
        snprintf(dir, sizeof dir, "%s/mnpaper", xdg);
        return dir;
    }
    const char *home = getenv("HOME");
    if (!home || !*home) return NULL;
    snprintf(dir, sizeof dir, "%s/Library/Application Support/mnPaper", home);
    return dir;
}

static const char *ConfigPath(void) {
    static char path[600];
    const char *dir = ConfigDir();
    if (!dir) return NULL;
    snprintf(path, sizeof path, "%s/settings.conf", dir);
    return path;
}

static int MkdirP(const char *dir, mode_t mode) {
    char tmp[600];
    size_t len;
    char *p;
    if (!dir || !*dir) return -1;
    len = strlen(dir);
    if (len >= sizeof tmp) return -1;
    memcpy(tmp, dir, len + 1);
    while (len > 1 && tmp[len - 1] == '/') tmp[--len] = 0;
    for (p = tmp + 1; *p; p++) {
        if (*p == '/') {
            *p = 0;
            if (mkdir(tmp, mode) && errno != EEXIST) return -1;
            *p = '/';
        }
    }
    if (mkdir(tmp, mode) && errno != EEXIST) return -1;
    return 0;
}

static int ConfigWrite(const SETTINGS *s) {
    const char *dir = ConfigDir(), *path = ConfigPath();
    char tmp[700];
    FILE *f;
    if (!dir || !path) return 0;
    if (MkdirP(dir, 0755) != 0) return 0;
    snprintf(tmp, sizeof tmp, "%s/settings.conf.tmp.%d", dir, (int)getpid());
    f = fopen(tmp, "w");
    if (!f) return 0;
    if (ConfigFormat(s, f) < 0) { fclose(f); unlink(tmp); return 0; }
    if (fflush(f) || fsync(fileno(f)) || fclose(f) || rename(tmp, path)) {
        unlink(tmp);
        return 0;
    }
    return 1;
}

static void LoadSettings(void) {
    FILE *f;
    char *line = NULL;
    size_t cap = 0;
    ssize_t n;
    int loaded = 0, stamped = 0, migrated;
    const char *path;
    g_s = PaperDefaultSettings();
    g_cfg_existed = 0;
    path = ConfigPath();
    if (!path) return;
    f = fopen(path, "r");
    if (!f) return;
    g_cfg_existed = 1;
    while ((n = getline(&line, &cap, f)) > 0) {
        int r = ConfigParseLine(&g_s, line, &stamped);
        if (r < 0) L("config: ignoring unknown or malformed line: %s", line);
        else if (r > 0) loaded++;
    }
    free(line);
    fclose(f);
    migrated = MigrateSettings(&g_s, stamped);
    ClampSettingsOf(&g_s);
    NormalizeMode(&g_s);
    if ((migrated || !stamped) && !ConfigWrite(&g_s))
        L("warning: could not persist settings to %s", path);
    if (loaded) L("config: loaded %d keys from %s", loaded, path);
}

/* ------------------------------------------------------------- dump path --- */

static int DumpBmp(const char *path, const unsigned char *bgra, int w, int h) {
    int stride = ((w * 3 + 3) / 4) * 4;
    unsigned char *row = calloc(1, (size_t)stride);
    FILE *f = fopen(path, "wb");
    unsigned char hdr[54];
    uint32_t filesize = 54u + (uint32_t)stride * (uint32_t)h;
    int x, y, ok = 1;
    if (!row || !f) { free(row); if (f) fclose(f); return 0; }
    memset(hdr, 0, sizeof hdr);
    hdr[0] = 'B'; hdr[1] = 'M';
    hdr[2] = (unsigned char)(filesize);       hdr[3] = (unsigned char)(filesize >> 8);
    hdr[4] = (unsigned char)(filesize >> 16); hdr[5] = (unsigned char)(filesize >> 24);
    hdr[10] = 54; hdr[14] = 40;
    hdr[18] = (unsigned char)(w);       hdr[19] = (unsigned char)(w >> 8);
    hdr[20] = (unsigned char)(w >> 16); hdr[21] = (unsigned char)(w >> 24);
    hdr[22] = (unsigned char)(h);       hdr[23] = (unsigned char)(h >> 8);
    hdr[24] = (unsigned char)(h >> 16); hdr[25] = (unsigned char)(h >> 24);
    hdr[26] = 1; hdr[28] = 24;
    if (fwrite(hdr, 1, sizeof hdr, f) != sizeof hdr) ok = 0;
    for (y = h - 1; ok && y >= 0; y--) {
        for (x = 0; x < w; x++) {
            const unsigned char *s = bgra + 4 * ((size_t)y * (size_t)w + (size_t)x);
            row[x * 3 + 0] = s[0];
            row[x * 3 + 1] = s[1];
            row[x * 3 + 2] = s[2];
        }
        if (fwrite(row, 1, (size_t)stride, f) != (size_t)stride) ok = 0;
    }
    if (fclose(f)) ok = 0;
    free(row);
    return ok;
}

static int DumpRgba(const char *path, const unsigned char *bgra, int w, int h) {
    size_t total = (size_t)w * (size_t)h * 4u;
    FILE *f = fopen(path, "wb");
    int ok = 1;
    if (!f) return 0;
    if (fwrite(bgra, 1, total, f) != total) ok = 0;
    if (fclose(f)) ok = 0;
    return ok;
}

static const char *MacExePath(void) {
    static char resolved[PATH_MAX];
    static int known;
    if (!known) {
        char raw[PATH_MAX];
        uint32_t sz = sizeof raw;
        if (_NSGetExecutablePath(raw, &sz) != 0) return NULL;
        if (!realpath(raw, resolved)) snprintf(resolved, sizeof resolved, "%s", raw);
        known = 1;
    }
    return access(resolved, F_OK) == 0 ? resolved : NULL;
}

static const char *AutostartPath(void) {
    static char path[640];
    const char *xdg = getenv("XDG_CONFIG_HOME");
    const char *home = getenv("HOME");
    if (xdg && *xdg) return NULL; /* keep tests/CI isolated from ~/Library/LaunchAgents */
    if (!home || !*home) return NULL;
    snprintf(path, sizeof path, "%s/Library/LaunchAgents/com.mnsky.mnpaper.plist", home);
    return path;
}

static int AutostartMatchesExe(const char *path, const char *exe) {
    FILE *f = fopen(path, "r");
    char buf[4096], needle[PATH_MAX + 32];
    size_t n;
    if (!f || !exe) { if (f) fclose(f); return 0; }
    n = fread(buf, 1, sizeof buf - 1, f);
    fclose(f);
    buf[n] = 0;
    snprintf(needle, sizeof needle, "<string>%s</string>", exe);
    return strstr(buf, "com.mnsky.mnpaper") != NULL && strstr(buf, needle) != NULL;
}

static void SyncAutostartFromDisk(SETTINGS *s) {
    const char *p = AutostartPath();
    const char *exe = MacExePath();
    s->autostart = (p && exe && AutostartMatchesExe(p, exe)) ? 1 : 0;
}

static void ApplyAutostart(int on) {
    const char *p = AutostartPath();
    const char *exe = MacExePath();
    const char *home = getenv("HOME");
    char dir[600], tmp[700];
    if (!p || !exe || !home) return;
    if (!on) {
        if (AutostartMatchesExe(p, exe)) unlink(p);
        return;
    }
    if (AutostartMatchesExe(p, exe)) return;
    snprintf(dir, sizeof dir, "%s/Library/LaunchAgents", home);
    if (MkdirP(dir, 0755) != 0) return;
    snprintf(tmp, sizeof tmp, "%s.tmp.%d", p, (int)getpid());
    FILE *f = fopen(tmp, "w");
    if (!f) return;
    int ok = fprintf(f,
        "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"
        "<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">\n"
        "<plist version=\"1.0\"><dict>\n"
        "  <key>Label</key><string>com.mnsky.mnpaper</string>\n"
        "  <key>ProgramArguments</key><array><string>%s</string></array>\n"
        "  <key>RunAtLoad</key><true/>\n"
        "  <key>KeepAlive</key><false/>\n"
        "</dict></plist>\n", exe) > 0;
    if (!ok || fflush(f) || fsync(fileno(f)) || fclose(f) || rename(tmp, p)) {
        unlink(tmp);
        L("warning: could not write LaunchAgent %s", p);
    }
}

static int ParseStrictInt(const char *s, int *out) {
    char *end = NULL;
    long v;
    if (!s || !*s) return 0;
    errno = 0;
    v = strtol(s, &end, 10);
    if (errno || end == s || *end != '\0' || v < INT_MIN || v > INT_MAX) return 0;
    *out = (int)v;
    return 1;
}

/* ----------------------------------------------------------- IPC helpers --- */

#define CMD_TOGGLE 1
#define CMD_ON     2
#define CMD_OFF    3
#define CMD_PAPER  4
#define CMD_EINK   5
#define CMD_QUIT   6
#define CMD_STATUS 98

static const struct { const char *flag, *proto; int cmd; } CMD_TABLE[] = {
    { "--toggle", "toggle", CMD_TOGGLE },
    { "--on",     "on",     CMD_ON     },
    { "--off",    "off",    CMD_OFF    },
    { "--paper",  "paper",  CMD_PAPER  },
    { "--eink",   "eink",   CMD_EINK   },
    { "--quit",   "quit",   CMD_QUIT   },
    { "--status", "status", CMD_STATUS },
};
#define CMD_TABLE_N ((int)(sizeof CMD_TABLE / sizeof CMD_TABLE[0]))

static int CheckPrivateDir(const char *dir, int create) {
    struct stat st;
    if (create && mkdir(dir, 0700) && errno != EEXIST) return 0;
    if (lstat(dir, &st) != 0) return 0;
    if (!S_ISDIR(st.st_mode)) return 0;
    if (st.st_uid != getuid()) return 0;
    if ((st.st_mode & 0077) != 0) return 0;
    return 1;
}

static const char *SockPathCreate(int create) {
    static char path[104];
    const char *rt = getenv("XDG_RUNTIME_DIR");
    int n;
    if (rt && *rt) {
        n = snprintf(path, sizeof path, "%s/mnpaper.sock", rt);
    } else {
        char dir[80];
        n = snprintf(dir, sizeof dir, "/tmp/mnpaper-%lu", (unsigned long)getuid());
        if (n <= 0 || (size_t)n >= sizeof dir) return NULL;
        if (!CheckPrivateDir(dir, create)) return NULL;
        n = snprintf(path, sizeof path, "%s/mnpaper.sock", dir);
    }
    if (n <= 0 || (size_t)n >= sizeof path) return NULL;
    return path;
}

static const char *SockPath(void) {
    return SockPathCreate(0);
}

static int SockStart(void) {
    struct sockaddr_un addr;
    const char *path = SockPathCreate(1);
    mode_t old_mask;
    int fd, br;
    if (!path) { L("command socket path unavailable or unsafe"); return -1; }
    fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) return -1;
    fcntl(fd, F_SETFD, FD_CLOEXEC);
    fcntl(fd, F_SETFL, fcntl(fd, F_GETFL, 0) | O_NONBLOCK);
    memset(&addr, 0, sizeof addr);
    addr.sun_family = AF_UNIX;
    snprintf(addr.sun_path, sizeof addr.sun_path, "%s", path);
    old_mask = umask(0077);
    br = bind(fd, (struct sockaddr *)&addr, sizeof addr);
    umask(old_mask);
    if (br) {
        if (errno != EADDRINUSE) { close(fd); return -1; }
        int c = socket(AF_UNIX, SOCK_STREAM, 0);
        int alive = 0;
        if (c >= 0) {
            alive = (connect(c, (struct sockaddr *)&addr, sizeof addr) == 0);
            close(c);
        }
        if (alive) { close(fd); return -2; }
        unlink(path);
        old_mask = umask(0077);
        br = bind(fd, (struct sockaddr *)&addr, sizeof addr);
        umask(old_mask);
        if (br) { close(fd); return -2; }
    }
    chmod(path, 0600);
    if (listen(fd, 4)) { close(fd); return -1; }
    return fd;
}

static int SendToRunning(int argc, char **argv, char **sets, int nsets) {
    struct sockaddr_un addr;
    const char *path = SockPath();
    char req[MAX_SETS * (STAGE_MAX + 6) + 64];
    size_t len = 0;
    int fd, i, k, dropped = 0;
    if (!path) return 2;
    fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) return 2;
    fcntl(fd, F_SETFD, FD_CLOEXEC);
    memset(&addr, 0, sizeof addr);
    addr.sun_family = AF_UNIX;
    snprintf(addr.sun_path, sizeof addr.sun_path, "%s", path);
    if (connect(fd, (struct sockaddr *)&addr, sizeof addr)) {
        close(fd);
        return 2;
    }
    for (k = 0; k < nsets; k++) {
        int n = snprintf(req + len, sizeof req - len, "set %s\n", sets[k]);
        if (n > 0 && (size_t)n < sizeof req - len) len += (size_t)n;
        else dropped++;
    }
    if (nsets) {
        if (sizeof req - len > 6) {
            memcpy(req + len, "apply\n", 6);
            len += 6;
        } else {
            dropped++;
        }
    }
    for (i = 1; i < argc; i++) {
        for (k = 0; k < CMD_TABLE_N; k++) {
            if (!strcmp(argv[i], CMD_TABLE[k].flag)) {
                int n = snprintf(req + len, sizeof req - len, "%s\n", CMD_TABLE[k].proto);
                if (n > 0 && (size_t)n < sizeof req - len) len += (size_t)n;
                else dropped++;
                break;
            }
        }
    }
    if (dropped) { close(fd); return 3; }
    if (len) {
        size_t sent = 0;
        while (sent < len) {
            ssize_t w = write(fd, req + sent, len - sent);
            if (w > 0) { sent += (size_t)w; continue; }
            if (w < 0 && errno == EINTR) continue;
            break;
        }
        shutdown(fd, SHUT_WR);
        for (;;) {
            struct pollfd pf = { fd, POLLIN, 0 };
            char rbuf[512];
            int pr = poll(&pf, 1, 5000);
            if (pr < 0 && errno == EINTR) continue;
            if (pr <= 0) break;
            ssize_t r = read(fd, rbuf, sizeof rbuf);
            if (r <= 0) break;
            fwrite(rbuf, 1, (size_t)r, stdout);
            fflush(stdout);
        }
    }
    close(fd);
    return 0;
}

static void FdSend(int fd, const char *fmt, ...) {
    char buf[1024];
    va_list ap;
    int n;
    va_start(ap, fmt);
    n = vsnprintf(buf, sizeof buf, fmt, ap);
    va_end(ap);
    if (n <= 0) return;
    if ((size_t)n >= sizeof buf) {
        n = (int)sizeof buf - 1;
        buf[n - 1] = '\n';
    }
    size_t sent = 0, total = (size_t)n;
    int waited = 0;
    while (sent < total) {
        ssize_t w = write(fd, buf + sent, total - sent);
        if (w > 0) { sent += (size_t)w; continue; }
        if (w < 0 && errno == EINTR) continue;
        if (w < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) && waited < 500) {
            struct pollfd pf = { fd, POLLOUT, 0 };
            if (poll(&pf, 1, 50) >= 0) { waited += 50; continue; }
        }
        break;
    }
}

/* ----------------------------------------------------------- AppKit app --- */

struct MAC_CANCEL_CTX { int want_gen; };
static int MacCancelCheck(void *ctx) {
    const struct MAC_CANCEL_CTX *mc = (const struct MAC_CANCEL_CTX *)ctx;
    if (atomic_load_explicit(&g_stopping, memory_order_relaxed)) return 1;
    if (atomic_load_explicit(&g_settings_gen, memory_order_relaxed) != mc->want_gen) return 1;
    return 0;
}

@interface MnOverlay : NSObject
@property (nonatomic, strong) NSWindow *window;
@property (nonatomic, assign) int bw;
@property (nonatomic, assign) int bh;
@property (nonatomic, assign) float fs;
@property (nonatomic, assign) int bakedGen;
@property (nonatomic, assign) int queuedGen;
@property (nonatomic, copy) NSString *name;
@property (nonatomic, assign) CGFloat logicalW;
@property (nonatomic, assign) CGFloat logicalH;
@property (nonatomic, assign) CGFloat backingScale;
@end

@implementation MnOverlay
@end

static NSImage *MakeBrandStatusIcon(void) {
    NSImage *img = [[NSImage alloc] initWithSize:NSMakeSize(18, 18)];
    for (int i = 0; i < ICON_SIZES_N; i++) {
        int s = ICON_SIZES[i].w;
        if (s != 16 && s != 32 && s != 48 && s != 64) continue;
        size_t len = (size_t)s * (size_t)s * 4u;
        NSBitmapImageRep *rep = [[NSBitmapImageRep alloc]
            initWithBitmapDataPlanes:NULL
                          pixelsWide:s
                          pixelsHigh:s
                       bitsPerSample:8
                     samplesPerPixel:4
                            hasAlpha:YES
                            isPlanar:NO
                      colorSpaceName:NSDeviceRGBColorSpace
                        bitmapFormat:NSBitmapFormatAlphaFirst
                         bytesPerRow:s * 4
                        bitsPerPixel:32];
        if (!rep) continue;
        memcpy([rep bitmapData], ICON_SIZES[i].argb, len);
        [rep setSize:NSMakeSize(18, 18)];
        [img addRepresentation:rep];
    }
    [img setTemplate:NO];
    return img;
}

static const int STRENGTH_STEPS[4] = { 10, 20, 30, 40 };
static const char *STRENGTH_NAMES[4] = { "Subtle (10)", "Soft (20)", "Medium (30)", "Strong (40)" };
static const int WARMTH_STEPS[4] = { 10, 45, 75, 95 };
static const char *WARMTH_NAMES[4] = { "Cool (10)", "Neutral (45)", "Warm (75)", "Aged (95)" };
static const int GRAIN_STEPS[10] = { 2, 3, 4, 5, 6, 7, 8, 9, 10, 12 };
static const int TENS_STEPS[10] = { 0, 10, 20, 30, 40, 50, 60, 70, 80, 100 };

@interface MnPaperApp : NSObject <NSApplicationDelegate>
@property (nonatomic, strong) NSMutableArray<MnOverlay *> *overlays;
@property (nonatomic, strong) dispatch_queue_t bakeQueue;
@property (nonatomic, strong) NSStatusItem *statusItem;
@property (nonatomic, strong) NSMenuItem *showItem;
@property (nonatomic, strong) NSMenuItem *presetMenu;
@property (nonatomic, strong) NSMenuItem *tuneMenu;
@property (nonatomic, strong) NSMenuItem *shareItem;
@property (nonatomic, strong) NSMenuItem *coverItem;
@property (nonatomic, strong) NSMenuItem *autostartItem;
@property (nonatomic, assign) int sockFd;
@property (nonatomic, strong) dispatch_source_t sockSrc;
@property (nonatomic, strong) dispatch_source_t termSrc;
@property (nonatomic, strong) dispatch_source_t intSrc;
@end

@implementation MnPaperApp {
    int _lastTex[5];
    EventHotKeyRef _hotKeyRef;
    EventHandlerRef _hotKeyHandler;
}

- (NSRect)frameForScreen:(NSScreen *)screen {
    NSRect r = (g_s.tbmode == TB_COVER) ? screen.frame : screen.visibleFrame;
    if (g_s.tbmode == TB_NOT_COVER && g_s.panelgap > 0) {
        CGFloat gap = (CGFloat)g_s.panelgap;
        if (gap >= r.size.height) gap = r.size.height - 1;
        r.origin.y += gap;
        r.size.height -= gap;
    }
    return r;
}

- (void)rebuildOverlays {
    for (MnOverlay *ov in self.overlays) {
        [ov.window orderOut:nil];
        [ov.window close];
    }
    [self.overlays removeAllObjects];

    NSArray<NSScreen *> *screens = [NSScreen screens];
    for (NSScreen *sc in screens) {
        NSRect fr = [self frameForScreen:sc];
        if (fr.size.width < 1 || fr.size.height < 1) continue;
        CGFloat scale = sc.backingScaleFactor > 0 ? sc.backingScaleFactor : 1.0;
        int bw = (int)llround(fr.size.width * scale);
        int bh = (int)llround(fr.size.height * scale);
        if (bw <= 0 || bh <= 0) continue;

        NSWindow *w = [[NSWindow alloc]
            initWithContentRect:fr
                      styleMask:NSWindowStyleMaskBorderless
                        backing:NSBackingStoreBuffered
                          defer:NO];
        [w setOpaque:NO];
        [w setBackgroundColor:[NSColor clearColor]];
        [w setHasShadow:NO];
        [w setIgnoresMouseEvents:YES];
        [w setReleasedWhenClosed:NO];
        [w setLevel:NSStatusWindowLevel + 1];
        [w setCollectionBehavior:(NSWindowCollectionBehaviorCanJoinAllSpaces |
                                  NSWindowCollectionBehaviorStationary |
                                  NSWindowCollectionBehaviorIgnoresCycle |
                                  NSWindowCollectionBehaviorFullScreenAuxiliary)];
        [w setSharingType:(g_s.share ? NSWindowSharingReadOnly : NSWindowSharingNone)];
        NSView *cv = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, fr.size.width, fr.size.height)];
        cv.wantsLayer = YES;
        cv.layer.contentsGravity = kCAGravityResize;
        cv.layer.opaque = NO;
        [w setContentView:cv];

        MnOverlay *ov = [MnOverlay new];
        ov.window = w;
        ov.bw = bw;
        ov.bh = bh;
        ov.logicalW = fr.size.width;
        ov.logicalH = fr.size.height;
        ov.backingScale = scale;
        ov.fs = (float)bw / (float)fr.size.width;
        ov.bakedGen = 0;
        ov.queuedGen = 0;
        ov.name = sc.localizedName ?: @"display";
        [self.overlays addObject:ov];

        if (g_s.master) [w orderFrontRegardless];
        else [w orderOut:nil];
    }
    [self queueAllBakes];
}

- (void)applyWindowState {
    NSArray<NSScreen *> *screens = [NSScreen screens];
    if (screens.count != self.overlays.count) {
        [self rebuildOverlays];
        return;
    }
    for (NSUInteger i = 0; i < self.overlays.count; i++) {
        MnOverlay *ov = self.overlays[i];
        NSScreen *sc = screens[i];
        NSRect fr = [self frameForScreen:sc];
        CGFloat scale = sc.backingScaleFactor > 0 ? sc.backingScaleFactor : 1.0;
        int bw = (int)llround(fr.size.width * scale);
        int bh = (int)llround(fr.size.height * scale);
        if (bw != ov.bw || bh != ov.bh || !NSEqualRects(fr, ov.window.frame)) {
            [self rebuildOverlays];
            return;
        }
        NSWindowSharingType wantShare = g_s.share ? NSWindowSharingReadOnly : NSWindowSharingNone;
        if (ov.window.sharingType != wantShare)
            [ov.window setSharingType:wantShare];
        if (g_s.master) [ov.window orderFrontRegardless];
        else [ov.window orderOut:nil];
    }
}

- (void)queueAllBakes {
    int gen = atomic_load_explicit(&g_settings_gen, memory_order_relaxed);
    SETTINGS snap = g_s;
    for (NSUInteger i = 0; i < self.overlays.count; i++) {
        MnOverlay *ov = self.overlays[i];
        if (ov.bakedGen == gen || ov.queuedGen == gen) continue;
        ov.queuedGen = gen;
        int bw = ov.bw, bh = ov.bh;
        float fs = ov.fs;
        CGFloat scale = ov.backingScale;
        NSUInteger idx = i;
        __weak MnOverlay *weakOv = ov;
        dispatch_async(self.bakeQueue, ^{
            if (atomic_load_explicit(&g_stopping, memory_order_relaxed)) return;
            if (atomic_load_explicit(&g_settings_gen, memory_order_relaxed) != gen) return;
            size_t bytes = (size_t)bw * (size_t)bh * 4u;
            NSMutableData *buf = [NSMutableData dataWithLength:bytes];
            if (!buf) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    MnOverlay *cur = weakOv;
                    if (cur && cur.queuedGen == gen) cur.queuedGen = 0;
                });
                return;
            }
            struct MAC_CANCEL_CTX mctx = { gen };
            PAPERCANCEL cancel = { 0, MacCancelCheck, &mctx };
            double t0 = NowMs();
            if (!BuildPaperFull((unsigned char *)buf.mutableBytes, bw, bh, fs, &snap, &cancel)) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    MnOverlay *cur = weakOv;
                    if (cur && cur.queuedGen == gen) cur.queuedGen = 0;
                });
                return;
            }
            double ms = NowMs() - t0;
            dispatch_async(dispatch_get_main_queue(), ^{
                MnOverlay *cur = weakOv;
                if (!cur) return;
                if (cur.bw != bw || cur.bh != bh || cur.fs != fs) return;
                if (atomic_load_explicit(&g_settings_gen, memory_order_relaxed) != gen) return;
                CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
                CGDataProviderRef prov = CGDataProviderCreateWithCFData((__bridge CFDataRef)buf);
                CGBitmapInfo bi = (CGBitmapInfo)(kCGBitmapByteOrder32Little | kCGImageAlphaPremultipliedFirst);
                CGImageRef img = CGImageCreate((size_t)bw, (size_t)bh, 8, 32,
                                               (size_t)bw * 4u, cs, bi, prov,
                                               NULL, false, kCGRenderingIntentDefault);
                if (img) {
                    [CATransaction begin];
                    [CATransaction setDisableActions:YES];
                    cur.window.contentView.layer.contentsScale = scale;
                    cur.window.contentView.layer.contents = (__bridge id)img;
                    [CATransaction commit];
                    CGImageRelease(img);
                    cur.bakedGen = gen;
                    cur.queuedGen = 0;
                    L("output %lu: baked %dx%d in %.0f ms%s",
                      (unsigned long)idx, bw, bh, ms,
                      g_s.master ? "" : " (hidden, armed)");
                } else if (cur.queuedGen == gen) {
                    cur.queuedGen = 0;
                }
                if (prov) CGDataProviderRelease(prov);
                if (cs) CGColorSpaceRelease(cs);
            });
        });
    }
}

- (void)refreshMenu {
    int activePreset = PaperMatchPreset(&g_s);
    self.showItem.state = g_s.master ? NSControlStateValueOn : NSControlStateValueOff;
    self.shareItem.state = g_s.share ? NSControlStateValueOn : NSControlStateValueOff;
    self.coverItem.state = (g_s.tbmode == TB_COVER) ? NSControlStateValueOn : NSControlStateValueOff;
    self.autostartItem.state = g_s.autostart ? NSControlStateValueOn : NSControlStateValueOff;
    for (NSMenuItem *it in self.presetMenu.submenu.itemArray)
        it.state = (it.tag == activePreset) ? NSControlStateValueOn : NSControlStateValueOff;
    for (NSMenuItem *top in self.tuneMenu.submenu.itemArray) {
        if (!top.submenu) continue;
        int cur = -1;
        switch (top.tag) {
        case 1: cur = g_s.intensity; break;
        case 2: cur = g_s.warmth; break;
        case 3: cur = g_s.grain; break;
        case 4: cur = g_s.fibre; break;
        case 5: cur = g_s.blotch; break;
        default: break;
        }
        for (NSMenuItem *it in top.submenu.itemArray)
            it.state = (it.tag == cur) ? NSControlStateValueOn : NSControlStateValueOff;
    }
}

- (int)requestMode:(int)mode {
    g_s.mode = mode;
    if (NormalizeMode(&g_s)) return 1;
    L("e-ink mode is not implemented on macOS yet (staying in paper mode)");
    return 0;
}

- (void)applySettingsSave:(int)save {
    ClampSettingsOf(&g_s);
    [self requestMode:g_s.mode];
    int tex[5] = { g_s.intensity, g_s.warmth, g_s.grain, g_s.fibre, g_s.blotch };
    if (memcmp(tex, _lastTex, sizeof tex) != 0) {
        memcpy(_lastTex, tex, sizeof tex);
        int gen = atomic_fetch_add_explicit(&g_settings_gen, 1, memory_order_release) + 1;
        L("settings: gen %d (intensity %d warmth %d grain %d fibre %d blotch %d)",
          gen, g_s.intensity, g_s.warmth, g_s.grain, g_s.fibre, g_s.blotch);
    }
    [self applyWindowState];
    [self queueAllBakes];
    ApplyAutostart(g_s.autostart);
    SyncAutostartFromDisk(&g_s);
    [self refreshMenu];
    if (save && !ConfigWrite(&g_s))
        L("warning: could not write settings to %s", ConfigPath() ?: "(unset)");
}

- (void)setMaster:(int)on source:(const char *)src {
    on = on ? 1 : 0;
    if (g_s.master == on) return;
    L("master: %d -> %d (%s)", g_s.master, on, src);
    g_s.master = on;
    [self applySettingsSave:1];
}

- (void)onToggleShow:(id)sender { (void)sender; [self setMaster:!g_s.master source:"menu"]; }
- (void)onPickPreset:(NSMenuItem *)it {
    const PAPERPRESET *p = PaperPresetAt((int)it.tag);
    if (!p) return;
    PaperApplyPreset(&g_s, p);
    [self applySettingsSave:1];
}
- (void)onToggleShare:(id)sender { (void)sender; g_s.share = !g_s.share; [self applySettingsSave:1]; }
- (void)onToggleCover:(id)sender { (void)sender; g_s.tbmode = (g_s.tbmode == TB_COVER) ? TB_NOT_COVER : TB_COVER; [self applySettingsSave:1]; }
- (void)onToggleAutostart:(id)sender { (void)sender; g_s.autostart = !g_s.autostart; [self applySettingsSave:1]; }
- (void)onPickIntensity:(NSMenuItem *)it { g_s.intensity = (int)it.tag; [self applySettingsSave:1]; }
- (void)onPickWarmth:(NSMenuItem *)it    { g_s.warmth = (int)it.tag; [self applySettingsSave:1]; }
- (void)onPickGrain:(NSMenuItem *)it     { g_s.grain = (int)it.tag; [self applySettingsSave:1]; }
- (void)onPickFibre:(NSMenuItem *)it     { g_s.fibre = (int)it.tag; [self applySettingsSave:1]; }
- (void)onPickBlotch:(NSMenuItem *)it    { g_s.blotch = (int)it.tag; [self applySettingsSave:1]; }
- (void)onEditConfig:(id)sender {
    (void)sender;
    const char *p = ConfigPath();
    if (!p) return;
    if (access(p, F_OK) != 0 && !ConfigWrite(&g_s)) return;
    [[NSWorkspace sharedWorkspace] openURL:[NSURL fileURLWithPath:[NSString stringWithUTF8String:p]]];
}
- (void)onQuit:(id)sender {
    (void)sender;
    [NSApp terminate:nil];
}

- (NSMenuItem *)makeSubmenu:(NSString *)title tag:(NSInteger)tag
                     labels:(const char *const *)labels values:(const int *)vals
                      count:(int)count action:(SEL)sel {
    NSMenuItem *root = [[NSMenuItem alloc] initWithTitle:title action:nil keyEquivalent:@""];
    root.tag = tag;
    NSMenu *sub = [[NSMenu alloc] initWithTitle:title];
    for (int i = 0; i < count; i++) {
        NSString *lbl = labels ? [NSString stringWithUTF8String:labels[i]]
                               : [NSString stringWithFormat:@"%d", vals[i]];
        NSMenuItem *it = [[NSMenuItem alloc] initWithTitle:lbl action:sel keyEquivalent:@""];
        it.target = self;
        it.tag = vals[i];
        [sub addItem:it];
    }
    root.submenu = sub;
    return root;
}

- (void)setupStatusItem {
    self.statusItem = [[NSStatusBar systemStatusBar] statusItemWithLength:NSVariableStatusItemLength];
    self.statusItem.button.image = MakeBrandStatusIcon();
    self.statusItem.button.toolTip = @"mnPaper";

    NSMenu *menu = [[NSMenu alloc] initWithTitle:@"mnPaper"];
    self.showItem = [[NSMenuItem alloc] initWithTitle:@"Show paper" action:@selector(onToggleShow:) keyEquivalent:@""];
    self.showItem.target = self;
    [menu addItem:self.showItem];
    self.presetMenu = [[NSMenuItem alloc] initWithTitle:@"Presets" action:nil keyEquivalent:@""];
    NSMenu *psub = [[NSMenu alloc] initWithTitle:@"Presets"];
    for (int i = 0; i < PAPER_PRESET_COUNT; i++) {
        const PAPERPRESET *p = PaperPresetAt(i);
        NSMenuItem *it = [[NSMenuItem alloc] initWithTitle:[NSString stringWithUTF8String:p->label]
                                                    action:@selector(onPickPreset:)
                                             keyEquivalent:@""];
        it.target = self;
        it.tag = i;
        [psub addItem:it];
    }
    self.presetMenu.submenu = psub;
    [menu addItem:self.presetMenu];
    self.tuneMenu = [[NSMenuItem alloc] initWithTitle:@"Tune" action:nil keyEquivalent:@""];
    NSMenu *tsub = [[NSMenu alloc] initWithTitle:@"Tune"];
    [tsub addItem:[self makeSubmenu:@"Strength" tag:1 labels:STRENGTH_NAMES values:STRENGTH_STEPS count:4 action:@selector(onPickIntensity:)]];
    [tsub addItem:[self makeSubmenu:@"Warmth" tag:2 labels:WARMTH_NAMES values:WARMTH_STEPS count:4 action:@selector(onPickWarmth:)]];
    [tsub addItem:[self makeSubmenu:@"Grain" tag:3 labels:NULL values:GRAIN_STEPS count:10 action:@selector(onPickGrain:)]];
    [tsub addItem:[self makeSubmenu:@"Fibre" tag:4 labels:NULL values:TENS_STEPS count:10 action:@selector(onPickFibre:)]];
    [tsub addItem:[self makeSubmenu:@"Blotch" tag:5 labels:NULL values:TENS_STEPS count:10 action:@selector(onPickBlotch:)]];
    self.tuneMenu.submenu = tsub;
    [menu addItem:self.tuneMenu];
    [menu addItem:[NSMenuItem separatorItem]];
    self.coverItem = [[NSMenuItem alloc] initWithTitle:@"Cover menu bar and Dock" action:@selector(onToggleCover:) keyEquivalent:@""];
    self.coverItem.target = self;
    [menu addItem:self.coverItem];
    self.shareItem = [[NSMenuItem alloc] initWithTitle:@"Visible in screenshots" action:@selector(onToggleShare:) keyEquivalent:@""];
    self.shareItem.target = self;
    [menu addItem:self.shareItem];
    self.autostartItem = [[NSMenuItem alloc] initWithTitle:@"Start at login" action:@selector(onToggleAutostart:) keyEquivalent:@""];
    self.autostartItem.target = self;
    [menu addItem:self.autostartItem];
    NSMenuItem *edit = [[NSMenuItem alloc] initWithTitle:@"Edit settings file..." action:@selector(onEditConfig:) keyEquivalent:@""];
    edit.target = self;
    [menu addItem:edit];
    [menu addItem:[NSMenuItem separatorItem]];
    NSMenuItem *quit = [[NSMenuItem alloc] initWithTitle:@"Quit" action:@selector(onQuit:) keyEquivalent:@"q"];
    quit.target = self;
    [menu addItem:quit];

    self.statusItem.menu = menu;
    [self refreshMenu];
}

- (void)handleIpcClient:(int)cfd {
    char buf[4096], staged[MAX_SETS][STAGE_MAX];
    size_t len = 0;
    int sets = 0;
    fcntl(cfd, F_SETFL, fcntl(cfd, F_GETFL, 0) & ~O_NONBLOCK);
    struct timeval tv = { 1, 0 };
    setsockopt(cfd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof tv);
    setsockopt(cfd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof tv);
    for (;;) {
        if (len >= sizeof buf - 1) { FdSend(cfd, "err overflow\n"); break; }
        ssize_t n = read(cfd, buf + len, sizeof buf - 1 - len);
        if (n <= 0) break;
        len += (size_t)n;
        buf[len] = 0;
        char *p = buf, *end = buf + len, *nl;
        while ((nl = memchr(p, '\n', (size_t)(end - p)))) {
            if (memchr(p, '\0', (size_t)(nl - p))) {
                FdSend(cfd, "err bad-byte\n");
                p = nl + 1;
                continue;
            }
            *nl = 0;
            char *line = p;
            p = nl + 1;
            char *le = line + strlen(line);
            while (le > line && (le[-1] == '\r' || le[-1] == ' ' || le[-1] == '\t')) *--le = 0;
            while (*line == ' ' || *line == '\t') line++;
            L("ipc: %s", line);
            if (!strcmp(line, "status")) {
                FdSend(cfd, "version %s\nmaster %d\nmode paper\n", APP_VERSION, g_s.master);
                FdSend(cfd, "intensity %d\nwarmth %d\ngrain %d\nfibre %d\nblotch %d\n",
                       g_s.intensity, g_s.warmth, g_s.grain, g_s.fibre, g_s.blotch);
                FdSend(cfd, "share %d\ntbmode %d\nautostart %d\nautoupd %d\npanelgap %d\n",
                       g_s.share, g_s.tbmode, g_s.autostart, g_s.autoupd, g_s.panelgap);
                for (NSUInteger i = 0; i < self.overlays.count; i++) {
                    MnOverlay *ov = self.overlays[i];
                    FdSend(cfd, "output %s %dx%d scale %.2f baked_gen %d\n",
                           ov.name.UTF8String ?: "display", ov.bw, ov.bh, (double)ov.backingScale, ov.bakedGen);
                }
                FdSend(cfd, "outputs %lu\n.\n", (unsigned long)self.overlays.count);
            } else if (!strcmp(line, "quit")) {
                FdSend(cfd, "ok quit\n");
                close(cfd);
                [NSApp terminate:nil];
                return;
            } else if (!strcmp(line, "toggle")) {
                [self setMaster:!g_s.master source:"ipc toggle"];
                FdSend(cfd, "ok master %d\n", g_s.master);
            } else if (!strcmp(line, "on")) {
                [self setMaster:1 source:"ipc on"];
                FdSend(cfd, "ok master %d\n", g_s.master);
            } else if (!strcmp(line, "off")) {
                [self setMaster:0 source:"ipc off"];
                FdSend(cfd, "ok master %d\n", g_s.master);
            } else if (!strcmp(line, "paper")) {
                g_s.mode = MODE_PAPER;
                [self setMaster:1 source:"ipc paper"];
                FdSend(cfd, "ok mode paper\n");
            } else if (!strcmp(line, "eink")) {
                [self requestMode:MODE_EINK];
                FdSend(cfd, "err eink-not-implemented-on-macos\n");
            } else if (!strncmp(line, "set ", 4)) {
                const char *kv = line + 4;
                SETTINGS probe = g_s;
                if (sets >= MAX_SETS) { FdSend(cfd, "err too-many-sets\n"); continue; }
                if (strlen(kv) >= STAGE_MAX || !SetKeyValue(&probe, kv)) {
                    FdSend(cfd, "err bad-set %s\n", kv);
                    continue;
                }
                memcpy(staged[sets], kv, strlen(kv) + 1);
                sets++;
            } else if (!strcmp(line, "apply")) {
                if (sets) {
                    for (int k = 0; k < sets; k++) SetKeyValue(&g_s, staged[k]);
                    [self applySettingsSave:1];
                    FdSend(cfd, "ok applied %d\n", sets);
                } else {
                    FdSend(cfd, "ok nothing-to-apply\n");
                }
                sets = 0;
            } else {
                FdSend(cfd, "err unknown %s\n", line);
            }
        }
        len = (size_t)(end - p);
        memmove(buf, p, len);
        buf[len] = 0;
    }
    close(cfd);
}

- (void)setupIpcAndSignals {
    self.sockFd = SockStart();
    if (self.sockFd == -2) {
        L("another mnpaper instance is already serving %s", SockPath() ?: "(unset)");
        exit(2);
    }
    if (self.sockFd >= 0) {
        int sfd = self.sockFd;
        self.sockSrc = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, (uintptr_t)sfd, 0, dispatch_get_main_queue());
        dispatch_source_set_event_handler(self.sockSrc, ^{
            for (;;) {
                int cfd = accept(sfd, NULL, NULL);
                if (cfd < 0) break;
                fcntl(cfd, F_SETFD, FD_CLOEXEC);
                [self handleIpcClient:cfd];
            }
        });
        dispatch_resume(self.sockSrc);
    }
    signal(SIGTERM, SIG_IGN);
    signal(SIGINT, SIG_IGN);
    self.termSrc = dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL, SIGTERM, 0, dispatch_get_main_queue());
    dispatch_source_set_event_handler(self.termSrc, ^{ [NSApp terminate:nil]; });
    dispatch_resume(self.termSrc);
    self.intSrc = dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL, SIGINT, 0, dispatch_get_main_queue());
    dispatch_source_set_event_handler(self.intSrc, ^{ [NSApp terminate:nil]; });
    dispatch_resume(self.intSrc);
}

- (void)onScreensChanged:(NSNotification *)note {
    (void)note;
    L("display parameters changed - rebuilding overlays");
    [self rebuildOverlays];
}

static OSStatus HotKeyCallback(EventHandlerCallRef next, EventRef ev, void *ud) {
    (void)next; (void)ev;
    MnPaperApp *app = (__bridge MnPaperApp *)ud;
    if (app) [app setMaster:!g_s.master source:"hotkey"];
    return noErr;
}

- (void)setupHotKey {
    EventTypeSpec spec = { kEventClassKeyboard, kEventHotKeyPressed };
    if (InstallApplicationEventHandler(HotKeyCallback, 1, &spec,
                                       (__bridge void *)self, &_hotKeyHandler) != noErr) {
        L("hotkey: could not install event handler");
        return;
    }
    EventHotKeyID hkid = { 'MNPR', 1 };
    OSStatus st = RegisterEventHotKey(35 /* kVK_ANSI_P */,
                                      controlKey | optionKey,
                                      hkid,
                                      GetApplicationEventTarget(),
                                      0,
                                      &_hotKeyRef);
    if (st != noErr)
        L("hotkey: Ctrl+Option+P unavailable (status %d)", (int)st);
}

- (void)applicationDidFinishLaunching:(NSNotification *)note {
    (void)note;
    self.overlays = [NSMutableArray array];
    self.bakeQueue = dispatch_queue_create("com.mnsky.mnpaper.bake", DISPATCH_QUEUE_SERIAL);
    [self setupIpcAndSignals];
    [self setupStatusItem];
    [self setupHotKey];
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(onScreensChanged:)
                                                 name:NSApplicationDidChangeScreenParametersNotification
                                               object:nil];
    {
        int initTex[5] = { g_s.intensity, g_s.warmth, g_s.grain, g_s.fibre, g_s.blotch };
        memcpy(_lastTex, initTex, sizeof initTex);
    }
    [self rebuildOverlays];
    if (!g_cfg_existed) ConfigWrite(&g_s);
    L("mnpaper %s ready: master=%d share=%d tbmode=%d outputs=%lu",
      APP_VERSION, g_s.master, g_s.share, g_s.tbmode, (unsigned long)self.overlays.count);
}

- (void)applicationWillTerminate:(NSNotification *)note {
    (void)note;
    atomic_store_explicit(&g_stopping, 1, memory_order_relaxed);
    if (_hotKeyRef) { UnregisterEventHotKey(_hotKeyRef); _hotKeyRef = NULL; }
    if (_hotKeyHandler) { RemoveEventHandler(_hotKeyHandler); _hotKeyHandler = NULL; }
    if (self.sockSrc) dispatch_source_cancel(self.sockSrc);
    if (self.sockFd >= 0) close(self.sockFd);
    const char *p = SockPath();
    if (p) unlink(p);
    for (MnOverlay *ov in self.overlays) {
        [ov.window orderOut:nil];
        [ov.window close];
    }
    if (paper_log_file) fclose(paper_log_file);
}

@end

static void Usage(void) {
    fprintf(stderr,
        "mnpaper %s - a paper texture over your whole screen (macOS)\n\n"
        "  mnpaper                 run the overlay (menu bar app, no Dock icon)\n"
        "  mnpaper --on|--off|--toggle\n"
        "  mnpaper --paper|--eink  e-ink is refused on macOS for now\n"
        "  mnpaper --set k=v ...   intensity|warmth|grain|fibre|blotch|share|tbmode|...\n"
        "  mnpaper --preset NAME   subtle|wove|warm|newsprint|parchment|dark\n"
        "  mnpaper --status\n"
        "  mnpaper --quit\n"
        "  mnpaper --version\n"
        "  mnpaper --dump-tex out.bmp W H [bg]   headless texture render\n"
        "  mnpaper --dump-rgba out.bgra W H      raw premultiplied BGRA render\n"
        "  mnpaper --log FILE\n",
        APP_VERSION);
}

int main(int argc, char **argv) {
    @autoreleasepool {
        int cmd = 0, set_seen = 0, bare_set = 0, set_extra = 0, nsets = 0;
        const char *set_extra_first = NULL;
        char *sets[MAX_SETS];
        char dump_tex[512] = "";
        char dump_rgba[512] = "";
        int dump_w = 960, dump_h = 600, dump_bg = 235;
        static char preset_kv[5][32];

        for (int i = 1; i < argc; i++) {
            if (!strcmp(argv[i], "--log") && i + 1 < argc) {
                int fd = open(argv[++i], O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0600);
                if (fd >= 0) {
                    paper_log_file = fdopen(fd, "a");
                    if (!paper_log_file) close(fd);
                }
                L("=== mnpaper (macos) start ===");
            } else if (!strcmp(argv[i], "--version")) {
                printf("%s\n", APP_VERSION);
                return 0;
            } else if (!strcmp(argv[i], "--help") || !strcmp(argv[i], "-h")) {
                Usage();
                return 0;
            } else if (!strcmp(argv[i], "--dump-tex")) {
                if (i + 3 >= argc) { Usage(); return 2; }
                int dn = snprintf(dump_tex, sizeof dump_tex, "%s", argv[++i]);
                if (dn <= 0 || (size_t)dn >= sizeof dump_tex) {
                    L("--dump-tex output path too long");
                    return 2;
                }
                const char *ws = argv[++i], *hs = argv[++i];
                const char *bs = (i + 1 < argc && argv[i + 1][0] != '-') ? argv[++i] : NULL;
                if (!ParseStrictInt(ws, &dump_w) || !ParseStrictInt(hs, &dump_h) ||
                    (bs && !ParseStrictInt(bs, &dump_bg))) {
                    L("--dump-tex size/bg must be integers");
                    return 2;
                }
            } else if (!strcmp(argv[i], "--dump-rgba")) {
                if (i + 3 >= argc) { Usage(); return 2; }
                int dn = snprintf(dump_rgba, sizeof dump_rgba, "%s", argv[++i]);
                if (dn <= 0 || (size_t)dn >= sizeof dump_rgba) {
                    L("--dump-rgba output path too long");
                    return 2;
                }
                const char *ws = argv[++i], *hs = argv[++i];
                if (!ParseStrictInt(ws, &dump_w) || !ParseStrictInt(hs, &dump_h)) {
                    L("--dump-rgba size must be integers");
                    return 2;
                }
            } else if (!strcmp(argv[i], "--preset")) {
                const PAPERPRESET *p;
                if (i + 1 >= argc) {
                    L("--preset needs a name (subtle|wove|warm|newsprint|parchment|dark)");
                    return 2;
                }
                p = PaperFindPreset(argv[++i]);
                if (!p) {
                    L("--preset refused: unknown preset '%s'", argv[i]);
                    return 2;
                }
                if (nsets + 5 > MAX_SETS) {
                    L("--preset refused: --set batch full (max %d)", MAX_SETS);
                    return 2;
                }
                snprintf(preset_kv[0], sizeof preset_kv[0], "intensity=%d", p->intensity);
                snprintf(preset_kv[1], sizeof preset_kv[1], "warmth=%d", p->warmth);
                snprintf(preset_kv[2], sizeof preset_kv[2], "grain=%d", p->grain);
                snprintf(preset_kv[3], sizeof preset_kv[3], "fibre=%d", p->fibre);
                snprintf(preset_kv[4], sizeof preset_kv[4], "blotch=%d", p->blotch);
                for (int pk = 0; pk < 5; pk++) sets[nsets++] = preset_kv[pk];
            } else if (!strcmp(argv[i], "--set")) {
                set_seen = 1;
                if (i + 1 >= argc || argv[i + 1][0] == '-') bare_set = 1;
                while (i + 1 < argc && argv[i + 1][0] != '-' && nsets < MAX_SETS)
                    sets[nsets++] = argv[++i];
                while (i + 1 < argc && argv[i + 1][0] != '-') {
                    if (!set_extra) set_extra_first = argv[i + 1];
                    set_extra++;
                    i++;
                }
            } else {
                int mapped = 0;
                for (int k = 0; k < CMD_TABLE_N; k++) {
                    if (!strcmp(argv[i], CMD_TABLE[k].flag)) {
                        cmd = CMD_TABLE[k].cmd;
                        mapped = 1;
                        break;
                    }
                }
                if (!mapped) L("ignoring unknown argument: %s", argv[i]);
            }
        }

        if (set_seen && (!nsets || bare_set)) {
            L("--set needs at least one key=value pair");
            return 2;
        }
        {
            SETTINGS probe = PaperDefaultSettings();
            for (int k = 0; k < nsets; k++) {
                if (strlen(sets[k]) >= STAGE_MAX) {
                    L("--set refused: %s is %d characters (the maximum is %d)",
                      sets[k], (int)strlen(sets[k]), STAGE_MAX - 1);
                    return 2;
                }
                if (!SetKeyValue(&probe, sets[k])) {
                    L("--set refused: %s is not a key=value pair", sets[k]);
                    return 2;
                }
            }
            if (set_extra) {
                L("--set refused: more than %d key=value pairs (first ignored: %s)",
                  MAX_SETS, set_extra_first);
                return 2;
            }
        }

        if (dump_tex[0] || dump_rgba[0]) {
            LoadSettings();
            for (int k = 0; k < nsets; k++) SetKeyValue(&g_s, sets[k]);
            ClampSettingsOf(&g_s);
            NormalizeMode(&g_s);
            if (dump_w <= 0 || dump_h <= 0 || dump_w > 16384 || dump_h > 16384 ||
                (dump_tex[0] && (dump_bg < 0 || dump_bg > 255))) {
                L("dump size/bg out of range");
                return 2;
            }
            unsigned char *px = malloc((size_t)dump_w * (size_t)dump_h * 4u);
            if (!px) return 2;
            BuildPaperFull(px, dump_w, dump_h, 1.f, &g_s, NULL);
            if (dump_rgba[0]) {
                int ok = DumpRgba(dump_rgba, px, dump_w, dump_h);
                free(px);
                if (!ok) { L("dump-rgba write failed: %s", dump_rgba); return 1; }
                L("dump-rgba: %s (%dx%d, premul BGRA)", dump_rgba, dump_w, dump_h);
                return 0;
            }
            CompositeOver(px, dump_w, dump_h, dump_bg);
            int ok = DumpBmp(dump_tex, px, dump_w, dump_h);
            free(px);
            if (!ok) { L("dump write failed: %s", dump_tex); return 1; }
            L("dump: %s (%dx%d, bg %d, mode paper)", dump_tex, dump_w, dump_h, dump_bg);
            return 0;
        }

        if (cmd || nsets) {
            int rc = SendToRunning(argc, argv, sets, nsets);
            if (rc == 0) return 0;
            if (rc == 3) return 2;
            if (cmd && cmd != CMD_ON && cmd != CMD_PAPER) {
                L("no running mnpaper instance");
                return 2;
            }
        }

        LoadSettings();
        SyncAutostartFromDisk(&g_s);
        for (int k = 0; k < nsets; k++) SetKeyValue(&g_s, sets[k]);
        ClampSettingsOf(&g_s);
        NormalizeMode(&g_s);
        if (cmd == CMD_ON || cmd == CMD_PAPER) g_s.master = 1;

        signal(SIGPIPE, SIG_IGN);
        NSApplication *app = [NSApplication sharedApplication];
        [app setActivationPolicy:NSApplicationActivationPolicyAccessory];
        MnPaperApp *del = [MnPaperApp new];
        app.delegate = del;
        [app run];
        return 0;
    }
}

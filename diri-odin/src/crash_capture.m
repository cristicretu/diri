// Crash and hang capture (crash_reports.odin turns what this writes into reports).
//
// A crash writes one small text file into <data dir>/crashes: the signal, the location Odin's
// runtime printed for a failed check, an uncaught exception's name, and return addresses for every
// thread with the load address and UUID of the images they fall in. No memory contents, no
// messages, no paths. Then the previous handler (or the default action) runs, so macOS still makes
// its own crash report. A main thread that makes no progress for several seconds writes the same
// kind of file with the main thread's stack, once per hang.
//
// In the signal handler only system calls, Mach traps and preallocated memory are used: no malloc,
// no locks, no Objective-C. Nothing here runs, wakes or writes while the app is idle.

#import <Foundation/Foundation.h>
#include <dispatch/dispatch.h>
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <mach-o/dyld.h>
#include <mach-o/dyld_images.h>
#include <mach-o/loader.h>
#include <mach/mach.h>
#include <mach/mach_time.h>
#include <mach/mach_vm.h>
#include <pthread.h>
#include <pthread/introspection.h>
#include <signal.h>
#include <stdatomic.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <sys/sysctl.h>
#include <sys/time.h>
#include <sys/uio.h>
#include <unistd.h>

#define CR_HEAD 48          // innermost frames kept per stack
#define CR_TAIL 16          // outermost frames kept when a stack is deeper (recursion)
#define CR_THREADS 64       // threads recorded, the crashed one first
#define CR_OTHER_FRAMES 24  // frames per thread that did not crash
#define CR_IMAGES 1536
#define CR_ALTSTACK (80 * 1024) // an unusual size, so ours can be told from another library's
#define CR_MAX_HANGS 5      // per process

typedef struct {
    uintptr_t pc, fp, lr, sp;
} CrRegs;

typedef struct {
    uintptr_t base, end;
    const uint8_t *uuid;
    const char *path;
    const uint8_t *unwind, *eh; // __unwind_info and __eh_frame, looked up on first use
    uint32_t unwind_size, eh_size;
    bool used, looked;
} CrImage;

typedef struct {
    uintptr_t head[CR_HEAD], tail[CR_TAIL];
    uint32_t total;      // frames seen; more than CR_HEAD + CR_TAIL means the middle was left out
} CrStack;

// One writer per producer, so a crash during a hang report never shares its buffers.
typedef struct {
    int fd;
    int n;
    char buf[4096];
    CrImage images[CR_IMAGES];
    int image_count;
    CrStack stack;
} CrWriter;

static CrWriter g_cr_crash, g_cr_hang;

static char g_cr_dir[1024];
static char g_cr_kind[16];
static char g_cr_version[64], g_cr_build[64];
static char g_cr_exe_dir[1024]; // <app>/Contents, to tell our own frameworks from injected ones
static int g_cr_pid;
static int64_t g_cr_start_ms;
static const struct dyld_all_image_infos *g_cr_dyld;
static _Atomic int g_cr_screen = 0;
static _Atomic bool g_cr_armed, g_cr_off;
static _Atomic(uintptr_t) g_cr_crashing; // the thread writing a crash report

static const int CR_SIGNALS[] = {SIGILL, SIGTRAP, SIGABRT, SIGFPE, SIGBUS, SIGSEGV, SIGSYS};
#define CR_SIGNAL_COUNT (sizeof(CR_SIGNALS) / sizeof(CR_SIGNALS[0]))
static struct sigaction g_cr_prev[CR_SIGNAL_COUNT];

// ── The location of a failed Odin check ──────────────────────────────────────
// A failed assertion, bounds check or type assertion prints "<file>(<line>:<col>) <what>..." to
// stderr piece by piece and traps. `write` is defined here so every write(2) in this executable
// passes by; only the file's name, the line and which check it was are kept, never the message.

static struct {
    _Atomic(uintptr_t) thread;
    int state; // 0 none, 1 file, 2 reading the line, 3 past it, 4 reason known
    int line;
    const char *reason;
    char file[64];
} g_cr_loc;

static const struct { const char *text; const char *name; } CR_REASONS[] = {
    {"runtime assertion", "assertion"},
    {"unsatisfied ensure", "ensure"},
    {"panic", "panic"},
    {"not yet implemented", "unimplemented"},
    {"Bounds check failed", "bounds_check"},
    {"Invalid slice indices", "slice_bounds"},
    {" Index ", "bounds_check"},
    {" Invalid slice indices ", "slice_bounds"},
    {" Invalid dynamic array indices ", "slice_bounds"},
    {" Matrix indices [", "matrix_bounds"},
    {" Invalid type assertion from ", "type_assertion"},
    {"type assertion", "type_assertion"},
};

static void cr_note_stderr(const char *p, size_t n) {
    uintptr_t self = (uintptr_t)pthread_self();
    if (n > 5 && n < 1024 && memcmp(p + n - 5, ".odin", 5) == 0) {
        size_t from = n;
        while (from > 0 && p[from - 1] != '/' && p[from - 1] != ' ' && p[from - 1] != '\n') from--;
        size_t len = n - from;
        if (len >= sizeof(g_cr_loc.file)) return;
        g_cr_loc.state = 0;
        memcpy(g_cr_loc.file, p + from, len);
        g_cr_loc.file[len] = 0;
        g_cr_loc.line = 0;
        g_cr_loc.reason = NULL;
        atomic_store(&g_cr_loc.thread, self);
        g_cr_loc.state = 1;
        return;
    }
    if (g_cr_loc.state == 0 || g_cr_loc.state == 4 || atomic_load(&g_cr_loc.thread) != self) return;
    if (g_cr_loc.state == 1) {
        g_cr_loc.state = (n == 1 && p[0] == '(') ? 2 : 0;
        return;
    }
    if (g_cr_loc.state == 2) {
        for (size_t i = 0; i < n; i++) {
            if (p[i] < '0' || p[i] > '9') {
                g_cr_loc.state = (p[i] == ':' || p[i] == ')') ? 3 : 0;
                return;
            }
            if (g_cr_loc.line < 100000000) g_cr_loc.line = g_cr_loc.line * 10 + (p[i] - '0');
        }
        return;
    }
    for (size_t i = 0; i < sizeof(CR_REASONS) / sizeof(CR_REASONS[0]); i++) {
        size_t len = strlen(CR_REASONS[i].text);
        if (n == len && memcmp(p, CR_REASONS[i].text, len) == 0) {
            g_cr_loc.reason = CR_REASONS[i].name;
            g_cr_loc.state = 4;
            return;
        }
    }
}

ssize_t write(int fd, const void *buf, size_t n) {
    if (fd == STDERR_FILENO && buf) cr_note_stderr((const char *)buf, n);
    struct iovec v = {(void *)(uintptr_t)buf, n};
    return writev(fd, &v, 1);
}

// ── Writer (system calls only) ───────────────────────────────────────────────

static void cr_raw_write(int fd, const char *p, size_t n) {
    while (n > 0) {
        struct iovec v = {(void *)(uintptr_t)p, n};
        ssize_t w = writev(fd, &v, 1);
        if (w < 0) {
            if (errno == EINTR) continue;
            return;
        }
        p += w;
        n -= (size_t)w;
    }
}

static void cr_flush(CrWriter *w) {
    if (w->n > 0) cr_raw_write(w->fd, w->buf, (size_t)w->n);
    w->n = 0;
}

static void cr_c(CrWriter *w, char c) {
    if (w->n == (int)sizeof(w->buf)) cr_flush(w);
    w->buf[w->n++] = c;
}

static void cr_s(CrWriter *w, const char *s) {
    for (; *s; s++) cr_c(w, *s == '\n' || *s == '\r' ? ' ' : *s);
}

static void cr_hex(CrWriter *w, uint64_t v) {
    char t[16];
    int n = 0;
    do {
        t[n++] = "0123456789abcdef"[v & 15];
        v >>= 4;
    } while (v);
    while (n > 0) cr_c(w, t[--n]);
}

static int cr_fmt_dec(char *out, int64_t v) {
    char t[24];
    int n = 0, o = 0;
    uint64_t u = v < 0 ? (uint64_t)(-(v + 1)) + 1 : (uint64_t)v;
    if (v < 0) out[o++] = '-';
    do {
        t[n++] = (char)('0' + u % 10);
        u /= 10;
    } while (u);
    while (n > 0) out[o++] = t[--n];
    out[o] = 0;
    return o;
}

static void cr_dec(CrWriter *w, int64_t v) {
    char t[24];
    cr_fmt_dec(t, v);
    cr_s(w, t);
}

static void cr_kv(CrWriter *w, const char *k, const char *v) {
    cr_s(w, k);
    cr_c(w, ' ');
    cr_s(w, v);
    cr_c(w, '\n');
}

static void cr_kv_dec(CrWriter *w, const char *k, int64_t v) {
    char t[24];
    cr_fmt_dec(t, v);
    cr_kv(w, k, t);
}

static int64_t cr_now_ms(void) {
    struct timeval tv;
    gettimeofday(&tv, NULL);
    return (int64_t)tv.tv_sec * 1000 + tv.tv_usec / 1000;
}

// ── Images ───────────────────────────────────────────────────────────────────

static void cr_add_image(CrWriter *w, const struct mach_header *mh, const char *path) {
    if (!mh || mh->magic != MH_MAGIC_64 || w->image_count >= CR_IMAGES) return;
    const struct mach_header_64 *h = (const struct mach_header_64 *)mh;
    const uint8_t *p = (const uint8_t *)(h + 1), *end = p + h->sizeofcmds;
    CrImage im = {.base = (uintptr_t)h, .path = path};
    for (uint32_t i = 0; i < h->ncmds && p + sizeof(struct load_command) <= end; i++) {
        const struct load_command *lc = (const struct load_command *)p;
        if (lc->cmdsize < sizeof(*lc)) break;
        if (lc->cmd == LC_SEGMENT_64) {
            const struct segment_command_64 *sg = (const struct segment_command_64 *)p;
            if (strcmp(sg->segname, "__TEXT") == 0) im.end = im.base + (uintptr_t)sg->vmsize;
        } else if (lc->cmd == LC_UUID) {
            im.uuid = ((const struct uuid_command *)p)->uuid;
        }
        p += lc->cmdsize;
    }
    if (im.end > im.base) w->images[w->image_count++] = im;
}

// dyld's own list, read without its lock: the crash may be inside dyld.
static void cr_load_images(CrWriter *w) {
    w->image_count = 0;
    const struct dyld_all_image_infos *d = g_cr_dyld;
    if (!d) return;
    const struct dyld_image_info *list = d->infoArray;
    uint32_t n = d->infoArrayCount;
    if (list) {
        for (uint32_t i = 0; i < n; i++) cr_add_image(w, list[i].imageLoadAddress, list[i].imageFilePath);
    }
    cr_add_image(w, d->dyldImageLoadAddress, "/usr/lib/dyld");
}

static CrImage *cr_image_of(CrWriter *w, uintptr_t addr) {
    for (int i = 0; i < w->image_count; i++) {
        if (addr >= w->images[i].base && addr < w->images[i].end) return &w->images[i];
    }
    return NULL;
}

// System libraries and what ships in the app are named; anything else loaded into the process
// (an input method, a window manager's helper) is only "other".
static const char *cr_image_name(const char *path) {
    if (!path) return "other";
    const char *base = strrchr(path, '/');
    base = base ? base + 1 : path;
    if (strncmp(path, "/System/", 8) == 0 || strncmp(path, "/usr/lib/", 9) == 0) return base;
    size_t n = strlen(g_cr_exe_dir);
    if (n > 0 && strncmp(path, g_cr_exe_dir, n) == 0) return base;
    return "other";
}

static void cr_write_image(CrWriter *w, const CrImage *im, const char *name) {
    cr_s(w, "image ");
    cr_hex(w, im->base);
    cr_c(w, ' ');
    cr_hex(w, im->end - im->base);
    cr_c(w, ' ');
    for (int i = 0; i < 16; i++) {
        if (i == 4 || i == 6 || i == 8 || i == 10) cr_c(w, '-');
        uint8_t b = im->uuid ? im->uuid[i] : 0;
        cr_c(w, "0123456789ABCDEF"[b >> 4]);
        cr_c(w, "0123456789ABCDEF"[b & 15]);
    }
    cr_c(w, ' ');
    cr_s(w, name);
    cr_c(w, '\n');
}

// ── Stacks ───────────────────────────────────────────────────────────────────

static inline uintptr_t cr_strip(uintptr_t a) {
#if defined(__arm64__)
    return a & 0x00007fffffffffffULL; // pointer authentication bits
#else
    return a;
#endif
}

// End of the readable region holding `addr`, or 0.
static uintptr_t cr_region_end(uintptr_t addr) {
    mach_vm_address_t a = addr;
    mach_vm_size_t size = 0;
    vm_region_basic_info_data_64_t info;
    mach_msg_type_number_t count = VM_REGION_BASIC_INFO_COUNT_64;
    mach_port_t obj = MACH_PORT_NULL;
    if (mach_vm_region(mach_task_self(), &a, &size, VM_REGION_BASIC_INFO_64, (vm_region_info_t)&info, &count, &obj) != KERN_SUCCESS) return 0;
    if (a > addr || !(info.protection & VM_PROT_READ)) return 0;
    return (uintptr_t)(a + size);
}

static void cr_push(CrStack *s, uintptr_t pc) {
    if (s->total < CR_HEAD) s->head[s->total] = pc;
    else s->tail[(s->total - CR_HEAD) % CR_TAIL] = pc;
    s->total++;
}

// Reads 8 bytes of a stack. `end` caches the end of the region the last read was in.
static bool cr_read(uintptr_t at, uintptr_t *end, uintptr_t *out) {
    if (at < 4096 || (at & 7) != 0) return false;
    if (*end == 0 || at + 8 > *end || at + 64 * 1024 * 1024 < *end) {
        *end = cr_region_end(at);
        if (*end == 0 || at + 8 > *end) return false;
    }
    *out = *(const uintptr_t *)at;
    return true;
}

#if defined(__arm64__)
// Odin's code keeps no frame pointer, so following the saved ones skips every Odin caller. The
// linker's unwind tables say how each function's frame is laid out, as macOS's own reports use.

static void cr_find_unwind(CrImage *im) {
    im->looked = true;
    const struct mach_header_64 *h = (const struct mach_header_64 *)im->base;
    const uint8_t *p = (const uint8_t *)(h + 1);
    for (uint32_t i = 0; i < h->ncmds; i++) {
        const struct segment_command_64 *sg = (const struct segment_command_64 *)p;
        if (sg->cmd == LC_SEGMENT_64 && strcmp(sg->segname, "__TEXT") == 0) {
            const struct section_64 *sc = (const struct section_64 *)(sg + 1);
            for (uint32_t k = 0; k < sg->nsects; k++) {
                const uint8_t *at = (const uint8_t *)(im->base + (uintptr_t)(sc[k].addr - sg->vmaddr));
                if (strncmp(sc[k].sectname, "__unwind_info", 16) == 0) {
                    im->unwind = at;
                    im->unwind_size = (uint32_t)sc[k].size;
                } else if (strncmp(sc[k].sectname, "__eh_frame", 16) == 0) {
                    im->eh = at;
                    im->eh_size = (uint32_t)sc[k].size;
                }
            }
            return;
        }
        p += sg->cmdsize;
    }
}

static uint32_t cr_u32(const uint8_t *p) { uint32_t v; memcpy(&v, p, 4); return v; }
static uint16_t cr_u16(const uint8_t *p) { uint16_t v; memcpy(&v, p, 2); return v; }

// The compact unwind encoding of the function holding `pc`; 0 when the table has none.
static uint32_t cr_encoding(const CrImage *im, uintptr_t pc) {
    const uint8_t *u = im->unwind;
    uint32_t size = im->unwind_size;
    if (!u || size < 28 || cr_u32(u) != 1) return 0;
    uint32_t off = (uint32_t)(pc - im->base);
    uint32_t commons = cr_u32(u + 4), ncommon = cr_u32(u + 8), index = cr_u32(u + 20), nindex = cr_u32(u + 24);
    if (nindex < 2 || index > size || (uint64_t)nindex * 12 > size - index) return 0;
    uint32_t lo = 0, hi = nindex - 1; // the last entry only marks the end
    while (hi - lo > 1) {
        uint32_t mid = (lo + hi) / 2;
        if (cr_u32(u + index + mid * 12) <= off) lo = mid;
        else hi = mid;
    }
    uint32_t first = cr_u32(u + index + lo * 12), page = cr_u32(u + index + lo * 12 + 4);
    if (off < first || page == 0 || page + 12 > size) return 0;
    const uint8_t *pg = u + page;
    uint32_t kind = cr_u32(pg), entries = cr_u16(pg + 4), n = cr_u16(pg + 6);
    uint32_t width = kind == 2 ? 8 : 4;
    if ((kind != 2 && kind != 3) || n == 0 || (uint64_t)page + entries + (uint64_t)n * width > size) return 0;
    const uint8_t *e = pg + entries;
    lo = 0;
    hi = n;
    while (hi - lo > 1) {
        uint32_t mid = (lo + hi) / 2;
        uint32_t fn = kind == 2 ? cr_u32(e + mid * 8) : first + (cr_u32(e + mid * 4) & 0xffffff);
        if (fn <= off) lo = mid;
        else hi = mid;
    }
    if (kind == 2) return cr_u32(e + lo * 8 + 4);
    uint32_t which = cr_u32(e + lo * 4) >> 24;
    if (which < ncommon) return commons + which * 4 + 4 <= size ? cr_u32(u + commons + which * 4) : 0;
    uint32_t encs = cr_u16(pg + 8), nenc = cr_u16(pg + 10);
    which -= ncommon;
    return which < nenc && page + encs + which * 4 + 4 <= size ? cr_u32(pg + encs + which * 4) : 0;
}

static uint64_t cr_uleb(const uint8_t **p, const uint8_t *end) {
    uint64_t v = 0;
    for (int shift = 0; *p < end; shift += 7) {
        uint8_t b = *(*p)++;
        if (shift < 64) v |= (uint64_t)(b & 127) << shift;
        if (!(b & 128)) break;
    }
    return v;
}

static int64_t cr_sleb(const uint8_t **p, const uint8_t *end) {
    int64_t v = 0;
    int shift = 0;
    while (*p < end) {
        uint8_t b = *(*p)++;
        if (shift < 64) v |= (int64_t)((uint64_t)(b & 127) << shift);
        shift += 7;
        if (!(b & 128)) {
            if (shift < 64 && (b & 64)) v |= (int64_t)(~0ULL << shift);
            break;
        }
    }
    return v;
}

// Where the caller's frame starts (register + offset) and where x29 and x30 were saved from there.
typedef struct {
    int cfa_reg;
    int64_t cfa_off;
    int64_t off[2];
    bool saved[2];
} CrRow;

static bool cr_cfi_run(const uint8_t *p, const uint8_t *end, uintptr_t loc, uintptr_t pc, uint64_t code, int64_t data, const CrRow *init, CrRow *row) {
    CrRow kept[4];
    int nkept = 0;
    while (p < end) {
        uint8_t op = *p++;
        uint64_t reg, delta = 0;
        if ((op & 0xc0) == 0x40) {
            delta = (uint64_t)(op & 63);
        } else if ((op & 0xc0) == 0x80 || op == 0x05 || op == 0x11) {
            reg = (op & 0xc0) == 0x80 ? (uint64_t)(op & 63) : cr_uleb(&p, end);
            int64_t o = op == 0x11 ? cr_sleb(&p, end) : (int64_t)cr_uleb(&p, end);
            if (reg == 29 || reg == 30) {
                row->off[reg - 29] = o * data;
                row->saved[reg - 29] = true;
            }
            continue;
        } else if ((op & 0xc0) == 0xc0 || op == 0x06) {
            reg = (op & 0xc0) == 0xc0 ? (uint64_t)(op & 63) : cr_uleb(&p, end);
            if (reg == 29 || reg == 30) {
                row->off[reg - 29] = init->off[reg - 29];
                row->saved[reg - 29] = init->saved[reg - 29];
            }
            continue;
        } else {
            switch (op) {
            case 0x00: case 0x2d: continue;
            case 0x02: if (p + 1 > end) return false; delta = *p; p += 1; break;
            case 0x03: if (p + 2 > end) return false; delta = cr_u16(p); p += 2; break;
            case 0x04: if (p + 4 > end) return false; delta = cr_u32(p); p += 4; break;
            case 0x07: case 0x08:
                reg = cr_uleb(&p, end);
                if (reg == 29 || reg == 30) row->saved[reg - 29] = false;
                continue;
            case 0x0a: if (nkept == 4) return false; kept[nkept++] = *row; continue;
            case 0x0b: if (nkept == 0) return false; *row = kept[--nkept]; continue;
            case 0x0c: row->cfa_reg = (int)cr_uleb(&p, end); row->cfa_off = (int64_t)cr_uleb(&p, end); continue;
            case 0x0d: row->cfa_reg = (int)cr_uleb(&p, end); continue;
            case 0x0e: row->cfa_off = (int64_t)cr_uleb(&p, end); continue;
            case 0x12: row->cfa_reg = (int)cr_uleb(&p, end); row->cfa_off = cr_sleb(&p, end) * data; continue;
            case 0x13: row->cfa_off = cr_sleb(&p, end) * data; continue;
            case 0x2e: (void)cr_uleb(&p, end); continue;
            default: return false; // an expression: not used by what this reads
            }
        }
        loc += (uintptr_t)(delta * code);
        if (loc > pc) return true; // the rest describes later instructions
    }
    return true;
}

// The frame layout at `pc` from the DWARF entry at `at` in __eh_frame.
static bool cr_cfi(const CrImage *im, uint32_t at, uintptr_t pc, CrRow *row) {
    if (!im->eh || at + 16 > im->eh_size) return false;
    const uint8_t *fde = im->eh + at, *limit = im->eh + im->eh_size;
    uint32_t len = cr_u32(fde), back = cr_u32(fde + 4);
    if (len < 12 || len > (uint32_t)(limit - fde) - 4 || back == 0 || back > at + 4) return false;
    const uint8_t *fend = fde + 4 + len, *cie = fde + 4 - back;
    uint32_t clen = cr_u32(cie);
    if (clen < 12 || clen > (uint32_t)(limit - cie) - 4 || cr_u32(cie + 4) != 0) return false;
    const uint8_t *cend = cie + 4 + clen, *p = cie + 9;
    const char *aug = (const char *)p;
    while (p < cend && *p) p++;
    p++;
    uint64_t code = cr_uleb(&p, cend);
    int64_t data = cr_sleb(&p, cend);
    (void)cr_uleb(&p, cend); // return address register
    uint8_t enc = 0;
    if (aug[0] == 'z') {
        uint64_t alen = cr_uleb(&p, cend);
        if (alen > (uint64_t)(cend - p)) return false;
        const uint8_t *q = p, *qend = p + alen;
        for (const char *c = aug + 1; *c && q < qend; c++) {
            if (*c == 'R') enc = *q++;
            else if (*c == 'L') q++;
            else if (*c == 'P') {
                uint8_t pe = *q++;
                q += (pe & 15) == 0 || (pe & 7) == 4 ? 8 : 4;
            }
        }
        p = qend;
    }
    const uint8_t *q = fde + 8;
    uintptr_t start, range;
    if (enc == 0x10) {
        int64_t v;
        if (q + 16 > fend) return false;
        memcpy(&v, q, 8);
        start = (uintptr_t)q + (uintptr_t)v;
        memcpy(&range, q + 8, 8);
        q += 16;
    } else if (enc == 0x1b) {
        start = (uintptr_t)q + (uintptr_t)(int64_t)(int32_t)cr_u32(q);
        range = cr_u32(q + 4);
        q += 8;
    } else {
        return false;
    }
    if (pc < start || pc >= start + range) return false;
    if (aug[0] == 'z') {
        uint64_t alen = cr_uleb(&q, fend);
        if (alen > (uint64_t)(fend - q)) return false;
        q += alen;
    }
    CrRow init = {.cfa_reg = 31};
    if (!cr_cfi_run(p, cend, 0, UINTPTR_MAX, code, data, &init, &init)) return false;
    *row = init;
    return cr_cfi_run(q, fend, start, pc, code, data, &init, row);
}

// One frame outwards. `inner` is the frame the thread stopped in, whose return address may still
// be in the link register.
static bool cr_step(CrWriter *w, CrRegs *r, bool inner, uintptr_t *end) {
    uintptr_t probe = inner || r->pc == 0 ? r->pc : r->pc - 1;
    CrImage *im = cr_image_of(w, probe);
    if (im && !im->looked) cr_find_unwind(im);
    uint32_t enc = im ? cr_encoding(im, probe) : 0, mode = enc & 0x0f000000;
    CrRow row;
    if (mode == 0x03000000 && cr_cfi(im, enc & 0xffffff, probe, &row) && (row.cfa_reg == 31 || row.cfa_reg == 29)) {
        uintptr_t cfa = (row.cfa_reg == 31 ? r->sp : r->fp) + (uintptr_t)row.cfa_off;
        uintptr_t ret = r->lr, fp = r->fp;
        if (row.saved[1] ? !cr_read(cfa + (uintptr_t)row.off[1], end, &ret) : !inner) return false;
        if (row.saved[0] && !cr_read(cfa + (uintptr_t)row.off[0], end, &fp)) return false;
        if (cfa < r->sp || (cfa == r->sp && !inner)) return false;
        *r = (CrRegs){cr_strip(ret), fp, 0, cfa};
        return true;
    }
    if (inner && mode != 0x04000000) { // a leaf, or a jump to nowhere: the caller is in the link register
        *r = (CrRegs){cr_strip(r->lr), r->fp, 0, r->sp + (mode == 0x02000000 ? ((enc >> 12) & 0xfff) * 16 : 0)};
        return true;
    }
    uintptr_t next, ret;
    if (r->fp < r->sp || !cr_read(r->fp, end, &next) || !cr_read(r->fp + 8, end, &ret)) return false;
    *r = (CrRegs){cr_strip(ret), next, 0, r->fp + 16};
    return true;
}
#else
static bool cr_step(CrWriter *w, CrRegs *r, bool inner, uintptr_t *end) {
    (void)w; (void)inner;
    uintptr_t next, ret;
    if (r->fp < r->sp || !cr_read(r->fp, end, &next) || !cr_read(r->fp + 8, end, &ret)) return false;
    *r = (CrRegs){ret, next, 0, r->fp + 16};
    return true;
}
#endif

static void cr_walk(CrWriter *w, CrStack *s, CrRegs r) {
    s->total = 0;
    r.pc = cr_strip(r.pc);
    cr_push(s, r.pc);
    uintptr_t end = 0;
    for (int i = 0; i < 500000; i++) { // what an 8 MB stack can hold
        if (!cr_step(w, &r, i == 0, &end) || r.pc < 4096) break;
        cr_push(s, r.pc);
    }
}

static bool cr_thread_regs(thread_t t, CrRegs *r) {
#if defined(__arm64__)
    arm_thread_state64_t st;
    mach_msg_type_number_t n = ARM_THREAD_STATE64_COUNT;
    if (thread_get_state(t, ARM_THREAD_STATE64, (thread_state_t)&st, &n) != KERN_SUCCESS) return false;
    *r = (CrRegs){(uintptr_t)arm_thread_state64_get_pc(st), (uintptr_t)arm_thread_state64_get_fp(st), (uintptr_t)arm_thread_state64_get_lr(st), (uintptr_t)arm_thread_state64_get_sp(st)};
#else
    x86_thread_state64_t st;
    mach_msg_type_number_t n = x86_THREAD_STATE64_COUNT;
    if (thread_get_state(t, x86_THREAD_STATE64, (thread_state_t)&st, &n) != KERN_SUCCESS) return false;
    *r = (CrRegs){st.__rip, st.__rbp, 0, st.__rsp};
#endif
    return true;
}

static CrRegs cr_context_regs(void *uctx) {
    ucontext_t *uc = (ucontext_t *)uctx;
    CrRegs r = {0};
    if (!uc || !uc->uc_mcontext) return r;
#if defined(__arm64__)
    r.pc = (uintptr_t)arm_thread_state64_get_pc(uc->uc_mcontext->__ss);
    r.fp = (uintptr_t)arm_thread_state64_get_fp(uc->uc_mcontext->__ss);
    r.lr = (uintptr_t)arm_thread_state64_get_lr(uc->uc_mcontext->__ss);
    r.sp = (uintptr_t)arm_thread_state64_get_sp(uc->uc_mcontext->__ss);
#else
    r.pc = uc->uc_mcontext->__ss.__rip;
    r.fp = uc->uc_mcontext->__ss.__rbp;
    r.sp = uc->uc_mcontext->__ss.__rsp;
#endif
    return r;
}

// "f" frames innermost first, "skip" the frames left out of a deep stack.
static void cr_frame(CrWriter *w, char tag, uintptr_t pc, bool ret) {
    CrImage *im = cr_image_of(w, ret && pc > 0 ? pc - 1 : pc);
    if (im) im->used = true;
    cr_c(w, tag);
    cr_c(w, ' ');
    cr_hex(w, pc);
    cr_c(w, '\n');
}

static void cr_write_stack(CrWriter *w, const CrStack *s, uint32_t max) {
    uint32_t head = s->total < CR_HEAD ? s->total : CR_HEAD;
    if (head > max) head = max;
    for (uint32_t i = 0; i < head; i++) {
        cr_frame(w, 'f', s->head[i], i > 0);
    }
    if (s->total <= CR_HEAD || max <= CR_HEAD) return;
    uint32_t rest = s->total - CR_HEAD, tail = rest < CR_TAIL ? rest : CR_TAIL;
    if (rest > tail) {
        cr_s(w, "skip ");
        cr_dec(w, rest - tail);
        cr_c(w, '\n');
    }
    for (uint32_t i = 0; i < tail; i++) cr_frame(w, 'f', s->tail[(rest - tail + i) % CR_TAIL], true);
}

// ── Report ───────────────────────────────────────────────────────────────────

static bool cr_open(CrWriter *w, const char *what, int64_t now) {
    char path[sizeof(g_cr_dir) + 64];
    size_t n = strlen(g_cr_dir);
    memcpy(path, g_cr_dir, n);
    path[n++] = '/';
    n += (size_t)cr_fmt_dec(path + n, now);
    path[n++] = '-';
    n += (size_t)cr_fmt_dec(path + n, g_cr_pid);
    memcpy(path + n, ".crash", 7);
    mkdir(g_cr_dir, 0700); // created by the first report, so a Mac that never crashes has no folder
    w->fd = open(path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0600);
    if (w->fd < 0) return false;
    w->n = 0;
    cr_load_images(w);
    cr_kv(w, "diri-crash", "1");
    cr_kv(w, "what", what);
    cr_kv(w, "kind", g_cr_kind);
    cr_kv_dec(w, "pid", g_cr_pid);
    cr_kv_dec(w, "time", now);
    cr_kv_dec(w, "start", g_cr_start_ms);
    cr_kv(w, "version", g_cr_version);
    cr_kv(w, "build", g_cr_build);
    char os[64];
    size_t len = sizeof(os) - 1;
    memset(os, 0, sizeof(os));
    if (sysctlbyname("kern.osproductversion", os, &len, NULL, 0) == 0) cr_kv(w, "os", os);
#if defined(__arm64__)
    cr_kv(w, "arch", "aarch64");
#else
    cr_kv(w, "arch", "x86_64");
#endif
    cr_kv_dec(w, "screen", atomic_load(&g_cr_screen));
    if (w->image_count > 0) {
        w->images[0].used = false;
        cr_write_image(w, &w->images[0], "diri-odin"); // first, in case the rest never gets written
    }
    return true;
}

static void cr_close(CrWriter *w) {
    for (int i = 1; i < w->image_count; i++) {
        if (w->images[i].used) cr_write_image(w, &w->images[i], cr_image_name(w->images[i].path));
    }
    cr_s(w, "end\n");
    cr_flush(w);
    close(w->fd);
}

// ── Uncaught Objective-C exceptions ──────────────────────────────────────────
// The last exception thrown, kept only as its class-like name and where it was thrown from. Used
// when the process then dies because of it; its reason may quote user data and is never kept.

static struct {
    _Atomic(uintptr_t) thread;
    _Atomic bool uncaught;
    char name[80];
    int count;
    uintptr_t frames[CR_HEAD];
} g_cr_exc;

typedef id (*CrPreprocessor)(id);
extern CrPreprocessor objc_setExceptionPreprocessor(CrPreprocessor fn);
static CrPreprocessor g_cr_exc_prev;
static NSUncaughtExceptionHandler *g_cr_uncaught_prev;

static id cr_exception_thrown(id e);

static void cr_note_exception(NSException *e, bool uncaught) {
    if (![e isKindOfClass:[NSException class]]) return;
    atomic_store(&g_cr_exc.thread, 0);
    const char *nm = e.name.UTF8String;
    size_t n = 0;
    for (; nm && nm[n] && n < sizeof(g_cr_exc.name) - 1; n++) {
        char c = nm[n];
        bool ok = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_' || c == '.';
        if (!ok) break;
        g_cr_exc.name[n] = c;
    }
    g_cr_exc.name[n] = 0;
    int k = 0;
    uintptr_t hook = (uintptr_t)(void *)cr_exception_thrown;
    for (NSNumber *a in e.callStackReturnAddresses) {
        if (k == CR_HEAD) break;
        uintptr_t pc = cr_strip((uintptr_t)a.unsignedLongLongValue);
        if (pc > hook && pc < hook + 256) k = 0; // start outside this file's own hook
        else g_cr_exc.frames[k++] = pc;
    }
    g_cr_exc.count = k;
    if (uncaught) atomic_store(&g_cr_exc.uncaught, true);
    atomic_store(&g_cr_exc.thread, (uintptr_t)pthread_self());
}

static id cr_exception_thrown(id e) {
    id out = g_cr_exc_prev ? g_cr_exc_prev(e) : e; // CoreFoundation fills in the call stack
    if (!atomic_load(&g_cr_exc.uncaught)) cr_note_exception(out, false);
    return out;
}

static void cr_uncaught_exception(NSException *e) {
    cr_note_exception(e, true);
    if (g_cr_uncaught_prev) g_cr_uncaught_prev(e);
}

// ── Crash ────────────────────────────────────────────────────────────────────

static bool cr_is_fault(int sig) {
    return sig == SIGSEGV || sig == SIGBUS || sig == SIGILL || sig == SIGFPE || sig == SIGTRAP;
}

// A fault signal that was sent (kill -SEGV) instead of raised by an instruction. macOS fills in
// siginfo the same way for both, but a sent one finds the thread inside a system call.
static bool cr_was_sent(int sig, void *uctx) {
    if (!cr_is_fault(sig)) return true;
#if defined(__arm64__)
    const ucontext_t *uc = (const ucontext_t *)uctx;
    return uc && uc->uc_mcontext && (uc->uc_mcontext->__es.__esr >> 26) == 0x15; // SVC
#else
    (void)uctx;
    return false;
#endif
}

static void cr_write_crash(int sig, siginfo_t *si, void *uctx) {
    CrWriter *w = &g_cr_crash;
    int64_t now = cr_now_ms();
    if (!cr_open(w, "crash", now)) return;
    uintptr_t self = (uintptr_t)pthread_self();
    cr_kv_dec(w, "signal", sig);
    cr_kv_dec(w, "code", si ? si->si_code : 0);
    if (sig == SIGSEGV || sig == SIGBUS) { // only whether it was a null pointer: the address means nothing elsewhere
        uintptr_t a = si ? (uintptr_t)si->si_addr : 0;
        if (a < 65536) {
            cr_s(w, "near_null ");
            cr_hex(w, a);
            cr_c(w, '\n');
        }
    }
    if (g_cr_loc.state >= 3 && g_cr_loc.line > 0 && atomic_load(&g_cr_loc.thread) == self && (sig == SIGTRAP || sig == SIGILL)) {
        cr_s(w, "loc ");
        cr_s(w, g_cr_loc.file);
        cr_c(w, ':');
        cr_dec(w, g_cr_loc.line);
        cr_c(w, ' ');
        cr_s(w, g_cr_loc.reason ? g_cr_loc.reason : "check");
        cr_c(w, '\n');
    }
    CrRegs regs = cr_context_regs(uctx);
    cr_walk(w, &w->stack, regs);
    // An exception AppKit gives up on traps inside AppKit; every other uncaught one aborts after
    // the uncaught handler ran.
    if (atomic_load(&g_cr_exc.thread) == self && g_cr_exc.name[0]) {
        CrImage *im = cr_image_of(w, cr_strip(regs.pc));
        bool appkit = im && im->path && strstr(im->path, "/AppKit.framework/") != NULL;
        if ((atomic_load(&g_cr_exc.uncaught) && sig == SIGABRT) || (appkit && (sig == SIGTRAP || sig == SIGILL))) {
            cr_kv(w, "exception", g_cr_exc.name);
            for (int i = 0; i < g_cr_exc.count; i++) cr_frame(w, 'x', g_cr_exc.frames[i], true);
        }
    }
    cr_kv(w, "thread", pthread_main_np() ? "crashed main" : "crashed");
    cr_write_stack(w, &w->stack, CR_HEAD + CR_TAIL);
    cr_flush(w);

    thread_act_array_t threads = NULL;
    mach_msg_type_number_t n = 0;
    if (task_threads(mach_task_self(), &threads, &n) == KERN_SUCCESS) {
        thread_t me = mach_thread_self();
        uint32_t listed = 1;
        for (mach_msg_type_number_t i = 0; i < n; i++) {
            if (threads[i] == me) continue;
            if (listed++ >= CR_THREADS) break;
            if (thread_suspend(threads[i]) != KERN_SUCCESS) continue;
            CrRegs r;
            bool ok = cr_thread_regs(threads[i], &r);
            if (ok) cr_walk(w, &w->stack, r);
            thread_resume(threads[i]);
            if (!ok) continue;
            cr_kv(w, "thread", i == 0 ? "main" : "other");
            cr_write_stack(w, &w->stack, CR_OTHER_FRAMES);
        }
        cr_kv_dec(w, "threads", (int64_t)n);
    }
    cr_close(w);
}

static void cr_on_signal(int sig, siginfo_t *si, void *uctx) {
    int saved = errno;
    uintptr_t self = (uintptr_t)pthread_self(), none = 0;
    // Our own fault or abort, not a signal another process sent, and not a child between fork and
    // exec. (si_pid only means something for a sent signal: after a fault it is some earlier one's.)
    bool sent = cr_was_sent(sig, uctx);
    bool ours = getpid() == g_cr_pid && (!sent || (!cr_is_fault(sig) && si && si->si_pid == g_cr_pid));
    if (ours && !atomic_load(&g_cr_off)) {
        if (atomic_compare_exchange_strong(&g_cr_crashing, &none, self)) {
            cr_write_crash(sig, si, uctx);
            atomic_store(&g_cr_off, true);
        } else if (none != self) {
            // Another thread is already reporting its crash; the process ends when it is done.
            for (int i = 0; i < 500 && !atomic_load(&g_cr_off); i++) usleep(10000);
        }
    }
    for (size_t i = 0; i < CR_SIGNAL_COUNT; i++) {
        if (CR_SIGNALS[i] != sig) continue;
        struct sigaction prev = g_cr_prev[i];
        if (sent && cr_is_fault(sig) && !(prev.sa_flags & SA_SIGINFO) && prev.sa_handler != SIG_DFL && prev.sa_handler != SIG_IGN) {
            prev.sa_handler(sig); // it expects the fault to happen again, which a sent signal doesn't
            prev.sa_handler = SIG_DFL;
        }
        sigaction(sig, &prev, NULL);
    }
    errno = saved;
    // A fault happens again when the handler returns, so macOS's report has the real stack.
    // Anything sent (abort, kill) is raised again.
    if (!cr_is_fault(sig) || sent) raise(sig);
}

// Signal handlers need a stack of their own or a stack overflow ends the process without one.
// (Pages are only touched by a crash.)
static void cr_altstack_on(void) {
    stack_t cur;
    if (sigaltstack(NULL, &cur) != 0 || !(cur.ss_flags & SS_DISABLE)) return;
    void *p = mmap(NULL, CR_ALTSTACK, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    if (p == MAP_FAILED) return;
    stack_t st = {.ss_sp = p, .ss_size = CR_ALTSTACK, .ss_flags = 0};
    if (sigaltstack(&st, NULL) != 0) munmap(p, CR_ALTSTACK);
}

static void cr_altstack_off(void) {
    stack_t cur;
    if (sigaltstack(NULL, &cur) != 0 || (cur.ss_flags & SS_DISABLE) || cur.ss_size != CR_ALTSTACK) return;
    stack_t off = {.ss_flags = SS_DISABLE, .ss_size = CR_ALTSTACK};
    if (sigaltstack(&off, NULL) == 0) munmap(cur.ss_sp, CR_ALTSTACK);
}

static pthread_introspection_hook_t g_cr_thread_prev;

static void cr_thread_hook(unsigned int event, pthread_t thread, void *addr, size_t size) {
    if (event == PTHREAD_INTROSPECTION_THREAD_START) cr_altstack_on();
    if (g_cr_thread_prev) g_cr_thread_prev(event, thread, addr, size);
    if (event == PTHREAD_INTROSPECTION_THREAD_TERMINATE) cr_altstack_off();
}

// Puts the handlers on top of whatever is installed and remembers it, so it still runs after.
void diri_crash_arm_signals(void) {
    if (!atomic_load(&g_cr_armed)) return;
    for (size_t i = 0; i < CR_SIGNAL_COUNT; i++) {
        struct sigaction cur;
        if (sigaction(CR_SIGNALS[i], NULL, &cur) != 0) continue;
        if ((cur.sa_flags & SA_SIGINFO) && cur.sa_sigaction == cr_on_signal) continue;
        g_cr_prev[i] = cur;
        struct sigaction sa;
        memset(&sa, 0, sizeof(sa));
        sa.sa_sigaction = cr_on_signal;
        sigfillset(&sa.sa_mask);
        sa.sa_flags = SA_SIGINFO | SA_ONSTACK;
        sigaction(CR_SIGNALS[i], &sa, NULL);
    }
}

static void cr_bundle_string(CFStringRef key, char *out, size_t cap) {
    out[0] = 0;
    CFBundleRef b = CFBundleGetMainBundle();
    CFTypeRef v = b ? CFBundleGetValueForInfoDictionaryKey(b, key) : NULL;
    if (v && CFGetTypeID(v) == CFStringGetTypeID()) CFStringGetCString((CFStringRef)v, out, (CFIndex)cap, kCFStringEncodingUTF8);
}

// Arms capture for this process. `dir` is where reports go; nothing is created until a crash.
void diri_crash_arm(const char *dir, const char *kind) {
    if (!dir || strlen(dir) >= sizeof(g_cr_dir) || atomic_load(&g_cr_armed)) return;
    strlcpy(g_cr_dir, dir, sizeof(g_cr_dir));
    strlcpy(g_cr_kind, kind, sizeof(g_cr_kind));
    cr_bundle_string(CFSTR("CFBundleShortVersionString"), g_cr_version, sizeof(g_cr_version));
    cr_bundle_string(kCFBundleVersionKey, g_cr_build, sizeof(g_cr_build));
    uint32_t cap = sizeof(g_cr_exe_dir);
    if (_NSGetExecutablePath(g_cr_exe_dir, &cap) == 0) {
        char *s = strstr(g_cr_exe_dir, "/Contents/MacOS/");
        if (s) s[strlen("/Contents/")] = 0;
        else g_cr_exe_dir[0] = 0;
    } else g_cr_exe_dir[0] = 0;
    g_cr_pid = getpid();
    g_cr_start_ms = cr_now_ms();
    struct task_dyld_info di;
    mach_msg_type_number_t n = TASK_DYLD_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_DYLD_INFO, (task_info_t)&di, &n) == KERN_SUCCESS) {
        g_cr_dyld = (const struct dyld_all_image_infos *)(uintptr_t)di.all_image_info_addr;
    }
    atomic_store(&g_cr_armed, true);
    cr_altstack_on();
    g_cr_thread_prev = pthread_introspection_hook_install(cr_thread_hook);
    diri_crash_arm_signals();
    g_cr_exc_prev = objc_setExceptionPreprocessor(cr_exception_thrown);
    g_cr_uncaught_prev = NSGetUncaughtExceptionHandler();
    NSSetUncaughtExceptionHandler(cr_uncaught_exception);
}

// What is on screen, as one of crash_reports.odin's Crash_Screen values.
void diri_crash_set_screen(int32_t screen) {
    atomic_store_explicit(&g_cr_screen, screen, memory_order_relaxed);
}

// ── Hangs ────────────────────────────────────────────────────────────────────
// The main run loop counts its own progress. While it is asleep the watching thread is asleep too,
// on a semaphore with no timeout; the loop's next wake starts it, it looks twice a few seconds
// apart, and it goes back to sleep once the loop has.

static _Atomic uint64_t g_cr_progress;
static _Atomic bool g_cr_loop_idle = true, g_cr_parked;
static dispatch_semaphore_t g_cr_wake;
static thread_t g_cr_main;
static _Atomic uint32_t g_cr_watch_wakes; // for the idle test
static double g_cr_slice_s = 2.0;

uint32_t diri_crash_watch_wakes(void) { return atomic_load(&g_cr_watch_wakes); }

static void cr_loop_activity(CFRunLoopObserverRef o, CFRunLoopActivity a, void *info) {
    (void)o; (void)info;
    atomic_fetch_add_explicit(&g_cr_progress, 1, memory_order_relaxed);
    if (a == kCFRunLoopBeforeWaiting) {
        atomic_store(&g_cr_loop_idle, true);
        return;
    }
    if (atomic_load_explicit(&g_cr_loop_idle, memory_order_relaxed)) atomic_store(&g_cr_loop_idle, false);
    if (atomic_load_explicit(&g_cr_parked, memory_order_relaxed) && atomic_exchange(&g_cr_parked, false)) dispatch_semaphore_signal(g_cr_wake);
}

static void cr_write_hang(uint64_t progress, double seconds) {
    CrWriter *w = &g_cr_hang;
    cr_load_images(w);
    if (thread_suspend(g_cr_main) != KERN_SUCCESS) return;
    CrRegs r;
    bool ok = cr_thread_regs(g_cr_main, &r);
    if (ok) cr_walk(w, &w->stack, r);
    thread_resume(g_cr_main);
    if (!ok || atomic_load(&g_cr_progress) != progress || atomic_load(&g_cr_loop_idle)) return; // it moved on
    if (atomic_load(&g_cr_off) || atomic_load(&g_cr_crashing) || !cr_open(w, "hang", cr_now_ms())) return;
    cr_kv_dec(w, "hang_ms", (int64_t)(seconds * 1000));
    cr_kv(w, "thread", "hung main");
    cr_write_stack(w, &w->stack, CR_HEAD + CR_TAIL);
    cr_close(w);
}

static void *cr_watch(void *arg) {
    (void)arg;
    pthread_setname_np("diri.hangwatch");
    mach_timebase_info_data_t tb;
    mach_timebase_info(&tb);
    int written = 0;
    while (written < CR_MAX_HANGS) {
        // Park until the run loop wakes up.
        atomic_store(&g_cr_parked, true);
        if (atomic_load(&g_cr_loop_idle) || !atomic_exchange(&g_cr_parked, false)) {
            dispatch_semaphore_wait(g_cr_wake, DISPATCH_TIME_FOREVER);
        }
        atomic_fetch_add(&g_cr_watch_wakes, 1);
        uint64_t seen = atomic_load(&g_cr_progress), reported = 0;
        int still = 0;
        while (!atomic_load(&g_cr_loop_idle)) {
            uint64_t t0 = mach_absolute_time(); // stands still while the Mac sleeps
            usleep((useconds_t)(g_cr_slice_s * 1e6));
            atomic_fetch_add(&g_cr_watch_wakes, 1);
            double took = (double)(mach_absolute_time() - t0) * tb.numer / tb.denom / 1e9;
            uint64_t now = atomic_load(&g_cr_progress);
            // A slice that ran long means this whole process was stopped, not that the loop is stuck.
            if (now != seen || took > g_cr_slice_s * 1.5) {
                seen = now;
                still = 0;
                continue;
            }
            if (++still < 2 || reported == seen) continue;
            reported = seen;
            cr_write_hang(seen, g_cr_slice_s * still);
            if (++written >= CR_MAX_HANGS) break;
        }
    }
    return NULL;
}

// Watches the main run loop. Call on the main thread, once.
void diri_crash_watch_main(double slice_s) {
    if (!atomic_load(&g_cr_armed) || g_cr_wake) return;
    if (slice_s > 0) g_cr_slice_s = slice_s;
    g_cr_main = mach_thread_self();
    g_cr_wake = dispatch_semaphore_create(0);
    CFRunLoopObserverRef o = CFRunLoopObserverCreate(NULL,
        kCFRunLoopEntry | kCFRunLoopBeforeTimers | kCFRunLoopBeforeWaiting | kCFRunLoopAfterWaiting | kCFRunLoopExit,
        true, 0, cr_loop_activity, NULL);
    CFRunLoopAddObserver(CFRunLoopGetMain(), o, kCFRunLoopCommonModes);
    CFRelease(o);
    pthread_t th;
    pthread_attr_t at;
    pthread_attr_init(&at);
    pthread_attr_setdetachstate(&at, PTHREAD_CREATE_DETACHED);
    pthread_attr_setstacksize(&at, 128 * 1024);
    pthread_create(&th, &at, cr_watch, NULL);
    pthread_attr_destroy(&at);
}

// ── On the next launch ───────────────────────────────────────────────────────

// Names a system frame from the library itself when the same build of it is loaded here:
// "symbol+12" into out. 0 when it isn't (after a macOS update) or the symbol is not public.
int32_t diri_crash_system_symbol(const char *uuid, const char *image, uint64_t offset, char *out, int32_t cap) {
    uint32_t n = _dyld_image_count();
    for (uint32_t i = 0; i < n; i++) {
        const char *path = _dyld_get_image_name(i);
        const char *base = path ? strrchr(path, '/') : NULL;
        if (!base || strcmp(base + 1, image) != 0) continue;
        const struct mach_header_64 *h = (const struct mach_header_64 *)_dyld_get_image_header(i);
        const uint8_t *p = (const uint8_t *)(h + 1);
        char have[40] = "";
        for (uint32_t c = 0; c < h->ncmds; c++) {
            const struct load_command *lc = (const struct load_command *)p;
            if (lc->cmd == LC_UUID) {
                const uint8_t *u = ((const struct uuid_command *)p)->uuid;
                snprintf(have, sizeof(have), "%02X%02X%02X%02X-%02X%02X-%02X%02X-%02X%02X-%02X%02X%02X%02X%02X%02X",
                    u[0], u[1], u[2], u[3], u[4], u[5], u[6], u[7], u[8], u[9], u[10], u[11], u[12], u[13], u[14], u[15]);
            }
            p += lc->cmdsize;
        }
        if (strcmp(have, uuid) != 0) return 0;
        Dl_info info;
        uintptr_t addr = (uintptr_t)h + (uintptr_t)offset;
        if (!dladdr((const void *)(addr - 1), &info) || !info.dli_sname || info.dli_fbase != (const void *)h) return 0;
        if (strcmp(info.dli_sname, "<redacted>") == 0) return 0;
        int w = snprintf(out, (size_t)cap, "%.90s+%lu", info.dli_sname, (unsigned long)(addr - (uintptr_t)info.dli_saddr));
        return w > 0 && w < cap ? w : 0;
    }
    return 0;
}

// Held while reports are being sent, so two running copies of the app never send the same one.
int32_t diri_crash_lock(const char *path) {
    return open(path, O_RDWR | O_CREAT | O_EXLOCK | O_NONBLOCK | O_CLOEXEC, 0600);
}

// ── Deliberate failures for the end-to-end test (crash_reports.odin, --crash-test) ───────────

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Winfinite-recursion"
__attribute__((noinline)) static int cr_test_recurse(volatile char *p, int n) {
    volatile char big[512];
    big[0] = (char)n;
    if (p) big[1] = p[0];
    return cr_test_recurse(big, n + 1) + big[1];
}
#pragma clang diagnostic pop

static void *cr_test_null_thread(void *arg) {
    (void)arg;
    volatile int *p = NULL;
    *p = 7;
    return NULL;
}

static void *cr_test_overflow_thread(void *arg) {
    (void)arg;
    return (void *)(intptr_t)cr_test_recurse(NULL, 0);
}

void diri_crash_test(const char *how) {
    if (strcmp(how, "overflow") == 0) {
        (void)cr_test_recurse(NULL, 0);
    } else if (strcmp(how, "abort") == 0) {
        abort();
    } else if (strcmp(how, "event-exception") == 0) { // as if thrown while handling an event
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
        id app = [NSClassFromString(@"NSApplication") performSelector:@selector(sharedApplication)];
        [[NSRunLoop mainRunLoop] performBlock:^{
            @try {
                [NSException raise:NSInvalidArgumentException format:@"secret text that must never be recorded"];
            } @catch (NSException *e) {
                [NSClassFromString(@"NSApplication") performSelector:NSSelectorFromString(@"_crashOnException:") withObject:e];
                [app performSelector:NSSelectorFromString(@"reportException:") withObject:e];
            }
        }];
#pragma clang diagnostic pop
    } else if (strcmp(how, "exception") == 0) {
        [NSException raise:NSInvalidArgumentException format:@"secret text that must never be recorded"];
        __asm__ volatile(""); // not a tail call: this frame stays on the stack
    } else if (strcmp(how, "thread") == 0 || strcmp(how, "thread-overflow") == 0) {
        pthread_t th;
        pthread_create(&th, NULL, strcmp(how, "thread") == 0 ? cr_test_null_thread : cr_test_overflow_thread, NULL);
        pthread_join(th, NULL);
    } else if (strcmp(how, "quit") == 0) {
        [[NSClassFromString(@"NSApplication") performSelector:@selector(sharedApplication)] performSelector:@selector(terminate:) withObject:nil];
    } else if (strcmp(how, "queue") == 0) {
        dispatch_async(dispatch_get_global_queue(0, 0), ^{ cr_test_null_thread(NULL); });
        sleep(10);
    }
}

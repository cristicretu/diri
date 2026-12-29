// Crash and hang capture on Linux: crash_capture.m's file, line for line (crash_reports.odin reads both).
//
// A crash writes one small text file into <data dir>/crashes: the signal, where a failed Odin check is,
// and return addresses for every thread with the load address and build id of the files they fall in. No
// memory contents, no messages, no paths. Then the handler that was there before (or the default action)
// runs, so the system still makes its core dump. A window that makes no progress for several seconds
// writes the same kind of file with the main thread's stack, once per hang.
//
// In the signal handler only system calls and preallocated memory are used: no malloc, no locks, no
// stdio. Nothing here runs, wakes or writes while the app is idle.

#define _GNU_SOURCE
#include "plat.h"

#include <dlfcn.h>
#include <elf.h>
#include <errno.h>
#include <fcntl.h>
#include <link.h>
#include <pthread.h>
#include <semaphore.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/file.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <time.h>
#include <ucontext.h>
#include <unistd.h>

#define CR_HEAD 48          // innermost frames kept per stack
#define CR_TAIL 16          // outermost frames kept when a stack is deeper (recursion)
#define CR_THREADS 64       // threads recorded, the crashed one first
#define CR_OTHER_FRAMES 24  // frames per thread that did not crash
#define CR_IMAGES 512
#define CR_ALTSTACK (96 * 1024) // an unusual size, so ours can be told from another library's
#define CR_MAX_HANGS 5      // per process
#define CR_ASK (SIGRTMAX - 5) // asks a thread for its own stack

// DWARF's numbers for the registers a frame is found by.
#if defined(__x86_64__)
#define CR_REGS 17
#define CR_SP 7
#define CR_FP 6
#define CR_RA 16
#elif defined(__aarch64__)
#define CR_REGS 32
#define CR_SP 31
#define CR_FP 29
#define CR_RA 30
#else
#error "crash capture: no unwinder for this processor"
#endif

typedef struct {
    uintptr_t pc, r[CR_REGS];
    uint32_t have; // a bit a register: known at this frame
} CrRegs;

typedef struct {
    uintptr_t base, end;
    const uint8_t *id; // its build id, id_n bytes
    uint32_t id_n;
    const uint8_t *hdr; // .eh_frame_hdr
    size_t hdr_n;
    bool exec, used, system;
    char name[64];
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
    int image_count, own; // own: the app's executable, or -1
    int mem;              // /proc/self/mem: a read of a bad address fails instead of faulting
    uintptr_t page_at;
    uint8_t page[4096];
    CrStack stack;
} CrWriter;

static CrWriter g_cr_crash, g_cr_hang;

static char g_cr_dir[1024];
static char g_cr_kind[16];
static char g_cr_version[64], g_cr_build[64], g_cr_os[64];
static char g_cr_exe_dir[1024]; // where the app's files are, to tell its own libraries from injected ones
static int g_cr_pid;
static int64_t g_cr_start_ms;
static _Atomic int g_cr_screen;
static _Atomic bool g_cr_armed, g_cr_off;
static _Atomic int g_cr_crashing; // the thread writing a crash report

static const int CR_SIGNALS[] = {SIGILL, SIGTRAP, SIGABRT, SIGFPE, SIGBUS, SIGSEGV, SIGSYS};
#define CR_SIGNAL_COUNT (sizeof(CR_SIGNALS) / sizeof(CR_SIGNALS[0]))
static struct sigaction g_cr_prev[CR_SIGNAL_COUNT];

static int cr_tid(void) { return (int)syscall(SYS_gettid); }

// ── Writer (system calls only) ───────────────────────────────────────────────

static void cr_flush(CrWriter *w) {
    const char *p = w->buf;
    size_t n = (size_t)w->n;
    while (n > 0) {
        ssize_t k = write(w->fd, p, n);
        if (k < 0 && errno == EINTR) continue;
        if (k <= 0) break;
        p += k;
        n -= (size_t)k;
    }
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
    struct timespec t;
    clock_gettime(CLOCK_REALTIME, &t);
    return (int64_t)t.tv_sec * 1000 + t.tv_nsec / 1000000;
}

static void cr_sleep_ms(int ms) {
    struct timespec t = {ms / 1000, (long)(ms % 1000) * 1000000L};
    while (nanosleep(&t, &t) != 0 && errno == EINTR) {}
}

// ── Images ───────────────────────────────────────────────────────────────────

// What the file's own headers say, from its first page in memory.
static void cr_image_headers(CrImage *im) {
    const ElfW(Ehdr) *h = (const ElfW(Ehdr) *)im->base;
    if (memcmp(h->e_ident, ELFMAG, SELFMAG) != 0 || h->e_phentsize != sizeof(ElfW(Phdr)) || h->e_phoff + (size_t)h->e_phnum * sizeof(ElfW(Phdr)) > 4096) return;
    const ElfW(Phdr) *ph = (const ElfW(Phdr) *)(im->base + h->e_phoff);
    uintptr_t bias = im->base;
    for (int i = 0; i < h->e_phnum; i++) {
        if (ph[i].p_type != PT_LOAD) continue;
        bias = im->base - (ph[i].p_vaddr & ~(uintptr_t)4095);
        break;
    }
    for (int i = 0; i < h->e_phnum; i++) {
        uintptr_t at = bias + ph[i].p_vaddr;
        if (at < im->base || at + ph[i].p_memsz > im->end) continue;
        if (ph[i].p_type == PT_GNU_EH_FRAME) {
            im->hdr = (const uint8_t *)at;
            im->hdr_n = ph[i].p_memsz;
        } else if (ph[i].p_type == PT_NOTE && !im->id) {
            const uint8_t *p = (const uint8_t *)at, *end = p + ph[i].p_memsz;
            while (p + sizeof(ElfW(Nhdr)) <= end) {
                const ElfW(Nhdr) *n = (const ElfW(Nhdr) *)p;
                const uint8_t *name = p + sizeof *n, *desc = name + ((n->n_namesz + 3u) & ~3u);
                if (desc + n->n_descsz > end) break;
                if (n->n_type == NT_GNU_BUILD_ID && n->n_namesz == 4 && memcmp(name, "GNU", 4) == 0) {
                    im->id = desc;
                    im->id_n = n->n_descsz;
                    break;
                }
                p = desc + ((n->n_descsz + 3u) & ~3u);
            }
        }
    }
}

// System libraries and what ships with the app are named; anything else loaded into the process is
// only "other".
static bool cr_known_path(const char *p, size_t n) {
    static const char *const DIRS[] = {"/usr/", "/lib/", "/lib64/", "/nix/store/", "/gnu/store/", "[vdso]"};
    size_t k = strlen(g_cr_exe_dir);
    if (k > 0 && n > k && memcmp(p, g_cr_exe_dir, k) == 0) return true;
    if (n >= 11 && memcmp(p, "/usr/local/", 11) == 0) return false; // what the person installed
    for (size_t i = 0; i < sizeof DIRS / sizeof DIRS[0]; i++) {
        k = strlen(DIRS[i]);
        if (n >= k && memcmp(p, DIRS[i], k) == 0) return true;
    }
    return false;
}

// One line of /proc/self/maps: "start-end perms offset dev inode   path". A file's mappings follow one
// another, the first at offset 0 with its headers.
static void cr_map_line(CrWriter *w, const char *p, const char *end) {
    uint64_t v[3] = {0};
    const char *perms = NULL;
    for (int i = 0; i < 3; i++) {
        for (; p < end; p++) {
            char c = *p;
            int d = c >= '0' && c <= '9' ? c - '0' : c >= 'a' && c <= 'f' ? c - 'a' + 10 : -1;
            if (d < 0) break;
            v[i] = v[i] << 4 | (uint64_t)d;
        }
        p++;
        if (i == 1) { perms = p; p += 5; }
    }
    if (p >= end || perms + 4 > end) return;
    for (int i = 0; i < 2; i++) { // dev, inode
        while (p < end && *p != ' ') p++;
        while (p < end && *p == ' ') p++;
    }
    size_t n = p < end ? (size_t)(end - p) : 0;
    bool vdso = n == 6 && memcmp(p, "[vdso]", 6) == 0;
    if (n == 0 || (p[0] != '/' && !vdso)) return;
    const char *base = p;
    for (const char *q = p; q < end; q++) if (*q == '/') base = q + 1;
    char name[64];
    size_t k = (size_t)(end - base);
    if (k >= sizeof name) k = sizeof name - 1;
    memcpy(name, base, k);
    name[k] = 0;
    CrImage *last = w->image_count > 0 ? &w->images[w->image_count - 1] : NULL;
    if (v[2] == 0 || vdso) {
        // A file mapped twice at offset 0 in a row (read, then executable) is one image.
        if (last && last->end == v[0] && strcmp(last->name, name) == 0 && !vdso) { last->end = v[1]; last->exec |= perms[2] == 'x'; return; }
        if (last && !last->exec) w->image_count--; // data, a font, a locale: no code in it
        if (w->image_count >= CR_IMAGES || perms[0] != 'r') return;
        CrImage *im = &w->images[w->image_count++];
        memset(im, 0, sizeof *im);
        im->base = v[0];
        im->end = v[1];
        im->exec = perms[2] == 'x';
        im->system = cr_known_path(p, n);
        memcpy(im->name, name, k + 1);
    } else if (last && strcmp(last->name, name) == 0) {
        last->end = v[1];
        last->exec |= perms[2] == 'x';
    }
}

static void cr_load_images(CrWriter *w) {
    w->image_count = 0;
    w->own = -1;
    w->page_at = 0;
    w->mem = open("/proc/self/mem", O_RDONLY | O_CLOEXEC);
    int fd = open("/proc/self/maps", O_RDONLY | O_CLOEXEC);
    if (fd < 0) return;
    char *buf = (char *)w->page; // not in use yet
    size_t have = 0;
    for (;;) {
        ssize_t got = read(fd, buf + have, sizeof w->page - have);
        if (got < 0 && errno == EINTR) continue;
        if (got <= 0) break;
        have += (size_t)got;
        size_t from = 0;
        for (size_t i = 0; i < have; i++) {
            if (buf[i] != '\n') continue;
            cr_map_line(w, buf + from, buf + i);
            from = i + 1;
        }
        if (from == 0) have = 0; // longer than any path: not one of ours
        else { memmove(buf, buf + from, have - from); have -= from; }
    }
    close(fd);
    if (w->image_count > 0 && !w->images[w->image_count - 1].exec) w->image_count--;
    uintptr_t self = (uintptr_t)&cr_load_images;
    for (int i = 0; i < w->image_count; i++) {
        cr_image_headers(&w->images[i]);
        if (self >= w->images[i].base && self < w->images[i].end) w->own = i;
    }
}

static CrImage *cr_image_of(CrWriter *w, uintptr_t addr) {
    for (int i = 0; i < w->image_count; i++) {
        if (addr >= w->images[i].base && addr < w->images[i].end) return &w->images[i];
    }
    return NULL;
}

// The build id's first 16 bytes, written as the UUID of a Mac's image is. symbolicate.py and
// diri_crash_system_symbol read it the same way.
static void cr_uuid(char out[37], const uint8_t *id, uint32_t n) {
    char *o = out;
    for (uint32_t i = 0; i < 16; i++) {
        if (i == 4 || i == 6 || i == 8 || i == 10) *o++ = '-';
        uint8_t b = id && i < n ? id[i] : 0;
        *o++ = "0123456789ABCDEF"[b >> 4];
        *o++ = "0123456789ABCDEF"[b & 15];
    }
    *o = 0;
}

static void cr_write_image(CrWriter *w, const CrImage *im, const char *name) {
    char uuid[37];
    cr_uuid(uuid, im->id, im->id_n);
    cr_s(w, "image ");
    cr_hex(w, im->base);
    cr_c(w, ' ');
    cr_hex(w, im->end - im->base);
    cr_c(w, ' ');
    cr_s(w, uuid);
    cr_c(w, ' ');
    cr_s(w, name);
    cr_c(w, '\n');
}

// ── Stacks ───────────────────────────────────────────────────────────────────

static inline uintptr_t cr_strip(uintptr_t a) {
#if defined(__aarch64__)
    return a & 0x0000ffffffffffffULL; // pointer authentication bits
#else
    return a;
#endif
}

static void cr_push(CrStack *s, uintptr_t pc) {
    if (s->total < CR_HEAD) s->head[s->total] = pc;
    else s->tail[(s->total - CR_HEAD) % CR_TAIL] = pc;
    s->total++;
}

static bool cr_bytes(CrWriter *w, uintptr_t at, void *out, size_t n) {
    if (at < 4096 || w->mem < 0) return false;
    uint8_t *o = out;
    while (n > 0) {
        uintptr_t page = at & ~(uintptr_t)4095;
        if (page != w->page_at) {
            w->page_at = 0;
            if (pread(w->mem, w->page, 4096, (off_t)page) != 4096) return false;
            w->page_at = page;
        }
        size_t k = 4096 - (at - page);
        if (k > n) k = n;
        memcpy(o, w->page + (at - page), k);
        o += k;
        at += k;
        n -= k;
    }
    return true;
}
static bool cr_read(CrWriter *w, uintptr_t at, uintptr_t *out) { return (at & 7) == 0 && cr_bytes(w, at, out, 8); }

static uint32_t cr_u32(const uint8_t *p) { uint32_t v; memcpy(&v, p, 4); return v; }
static uint16_t cr_u16(const uint8_t *p) { uint16_t v; memcpy(&v, p, 2); return v; }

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

// Where the caller's frame starts (register + offset) and where each register was saved from there.
enum { CR_SAME, CR_AT, CR_LOST }; // unchanged; saved at the frame's start + off; not known
typedef struct {
    int cfa_reg;
    int64_t cfa_off;
    int32_t off[CR_REGS];
    uint8_t how[CR_REGS];
} CrRow;

static bool cr_cfi_run(const uint8_t *p, const uint8_t *end, uintptr_t loc, uintptr_t pc, uint64_t code, int64_t data, const CrRow *init, CrRow *row) {
    CrRow kept[4];
    int nkept = 0;
    while (p < end) {
        uint8_t op = *p++, hi = op & 0xc0;
        uint64_t reg, delta = 0;
        if (hi == 0x40) {
            delta = (uint64_t)(op & 63);
        } else if (hi == 0x80 || op == 0x05 || op == 0x11) {
            reg = hi == 0x80 ? (uint64_t)(op & 63) : cr_uleb(&p, end);
            int64_t o = op == 0x11 ? cr_sleb(&p, end) : (int64_t)cr_uleb(&p, end);
            if (reg < CR_REGS) { row->off[reg] = (int32_t)(o * data); row->how[reg] = CR_AT; }
            continue;
        } else if (hi == 0xc0 || op == 0x06) {
            reg = hi == 0xc0 ? (uint64_t)(op & 63) : cr_uleb(&p, end);
            if (reg < CR_REGS) { row->off[reg] = init->off[reg]; row->how[reg] = init->how[reg]; }
            continue;
        } else {
            switch (op) {
            case 0x00: case 0x2d: continue;
            case 0x02: if (p + 1 > end) return false; delta = *p; p += 1; break;
            case 0x03: if (p + 2 > end) return false; delta = cr_u16(p); p += 2; break;
            case 0x04: if (p + 4 > end) return false; delta = cr_u32(p); p += 4; break;
            case 0x07: case 0x08:
                reg = cr_uleb(&p, end);
                if (reg < CR_REGS) row->how[reg] = op == 0x07 ? CR_LOST : CR_SAME;
                continue;
            case 0x0a: if (nkept == 4) return false; kept[nkept++] = *row; continue;
            case 0x0b: if (nkept == 0) return false; *row = kept[--nkept]; continue;
            case 0x0c: row->cfa_reg = (int)cr_uleb(&p, end); row->cfa_off = (int64_t)cr_uleb(&p, end); continue;
            case 0x0d: row->cfa_reg = (int)cr_uleb(&p, end); continue;
            case 0x0e: row->cfa_off = (int64_t)cr_uleb(&p, end); continue;
            case 0x12: row->cfa_reg = (int)cr_uleb(&p, end); row->cfa_off = cr_sleb(&p, end) * data; continue;
            case 0x13: row->cfa_off = cr_sleb(&p, end) * data; continue;
            case 0x2e: (void)cr_uleb(&p, end); continue;
            default: return false; // an expression (the linker's stubs): the stack is searched instead
            }
        }
        loc += (uintptr_t)(delta * code);
        if (loc > pc) return true; // the rest describes later instructions
    }
    return true;
}

// The entry for the function holding `pc`, from the table the linker sorted (.eh_frame_hdr), and where
// that function starts. NULL: none.
static const uint8_t *cr_entry(const CrImage *im, uintptr_t pc, uintptr_t *start) {
    const uint8_t *hd = im->hdr;
    // Version 1, a 32-bit count, and pairs of 32-bit offsets from the table's start: what linkers write.
    if (!hd || im->hdr_n < 12 || hd[0] != 1 || hd[1] != 0x1b || hd[2] != 0x03 || hd[3] != 0x3b) return NULL;
    uint32_t count = cr_u32(hd + 8);
    if (count == 0 || 12 + (uint64_t)count * 8 > im->hdr_n) return NULL;
    int64_t off = (int64_t)(pc - (uintptr_t)hd);
    uint32_t lo = 0, hi = count;
    while (hi - lo > 1) {
        uint32_t mid = (lo + hi) / 2;
        if ((int32_t)cr_u32(hd + 12 + mid * 8) <= off) lo = mid;
        else hi = mid;
    }
    const uint8_t *fde = hd + (int32_t)cr_u32(hd + 12 + lo * 8 + 4);
    *start = (uintptr_t)hd + (uintptr_t)(int64_t)(int32_t)cr_u32(hd + 12 + lo * 8);
    return *start <= pc && (uintptr_t)fde >= im->base && (uintptr_t)fde + 16 <= im->end ? fde : NULL;
}

// The frame layout at `pc`.
static bool cr_cfi(const CrImage *im, uintptr_t pc, CrRow *row) {
    uintptr_t from;
    const uint8_t *fde = cr_entry(im, pc, &from), *first = (const uint8_t *)im->base, *limit = (const uint8_t *)im->end;
    if (!fde) return false;
    uint32_t len = cr_u32(fde), back = cr_u32(fde + 4);
    if (len < 12 || len > (size_t)(limit - fde) - 4 || back == 0 || back > (size_t)(fde + 4 - first)) return false;
    const uint8_t *fend = fde + 4 + len, *cie = fde + 4 - back;
    uint32_t clen = cr_u32(cie);
    if (clen < 9 || clen > (size_t)(limit - cie) - 4 || cr_u32(cie + 4) != 0) return false;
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
    if (enc != 0x1b) return false; // 32 bits from here: the only kind these compilers write
    const uint8_t *q = fde + 8;
    uintptr_t start = (uintptr_t)q + (uintptr_t)(int64_t)(int32_t)cr_u32(q), range = cr_u32(q + 4);
    q += 8;
    if (pc < start || pc >= start + range) return false;
    if (aug[0] == 'z') {
        uint64_t alen = cr_uleb(&q, fend);
        if (alen > (uint64_t)(fend - q)) return false;
        q += alen;
    }
    CrRow init = {.cfa_reg = CR_SP};
    if (!cr_cfi_run(p, cend, 0, UINTPTR_MAX, code, data, &init, &init)) return false;
    *row = init;
    return cr_cfi_run(q, fend, start, pc, code, data, &init, row);
}

// Whether `pc` comes right after a call.
static bool cr_after_call(CrWriter *w, uintptr_t pc) {
    CrImage *im = cr_image_of(w, pc);
    if (!im || !im->exec || !im->hdr) return false;
#if defined(__aarch64__)
    uint32_t op;
    return (pc & 3) == 0 && cr_bytes(w, pc - 4, &op, 4) && ((op & 0xfc000000) == 0x94000000 || (op & 0xfffffc1f) == 0xd63f0000);
#else
    uint8_t b[7];
    if (pc < im->base + 7 || !cr_bytes(w, pc - 7, b, 7)) return false;
    if (b[2] == 0xe8) return true;                       // call rel32
    if (b[1] == 0xff && b[2] == 0x15) return true;       // call [rip + disp32]
    if (b[5] == 0xff && (b[6] & 0x38) == 0x10) return true; // call r, call [r]
    if (b[4] == 0xff && (b[5] & 0x38) == 0x10) return true; // call [r + disp8], call [r + r]
    if (b[3] == 0xff && (b[4] & 0x38) == 0x10) return true; // call [r + r + disp8]
    if (b[1] == 0xff && (b[2] & 0x38) == 0x10) return true; // call [r + disp32]
    return b[0] == 0xff && (b[1] & 0x38) == 0x10;        // call [r + r + disp32]
#endif
}

// Code no table describes, a jump to nowhere, or a register that isn't known: the nearest return
// address up the stack.
static bool cr_scan(CrWriter *w, CrRegs *r, bool inner) {
#if defined(__aarch64__)
    if (inner && (r->have & 1u << CR_RA) && cr_after_call(w, cr_strip(r->r[CR_RA]))) {
        r->pc = cr_strip(r->r[CR_RA]);
        r->have &= ~(1u << CR_RA);
        return true;
    }
#else
    (void)inner;
#endif
    uintptr_t at = (r->r[CR_SP] + 7) & ~(uintptr_t)7;
    for (int i = 0; i < 1024; i++, at += 8) {
        uintptr_t v;
        if (!cr_read(w, at, &v)) return false;
        v = cr_strip(v);
        if (!cr_after_call(w, v)) continue;
        uintptr_t fp = r->r[CR_FP];
        bool keep = (r->have & 1u << CR_FP) && fp > at; // still an outer frame's
        r->pc = v;
        r->r[CR_SP] = at + 8;
        r->have = 1u << CR_SP | (keep ? 1u << CR_FP : 0);
        return true;
    }
    return false;
}

// One frame outwards. `inner` is the frame the thread stopped in.
static bool cr_step(CrWriter *w, CrRegs *r, bool inner) {
    uintptr_t probe = inner || r->pc == 0 ? r->pc : r->pc - 1;
    CrImage *im = cr_image_of(w, probe);
    CrRow row;
    if (!im || !cr_cfi(im, probe, &row) || row.cfa_reg < 0 || row.cfa_reg >= CR_REGS || !(r->have & 1u << row.cfa_reg)) return cr_scan(w, r, inner);
    uintptr_t cfa = r->r[row.cfa_reg] + (uintptr_t)row.cfa_off;
    if (cfa < r->r[CR_SP] || (cfa == r->r[CR_SP] && !inner)) return cr_scan(w, r, inner);
    CrRegs up = *r;
    for (int i = 0; i < CR_REGS; i++) {
        if (row.how[i] == CR_SAME) continue;
        up.have &= ~(1u << i);
        if (row.how[i] == CR_AT && cr_read(w, cfa + (uintptr_t)(int64_t)row.off[i], &up.r[i])) up.have |= 1u << i;
    }
    if (row.how[CR_RA] == CR_LOST) return false; // a thread's first function says there is no caller
    if (row.how[CR_RA] == CR_SAME && !inner) return cr_scan(w, r, inner);
    if (!(up.have & 1u << CR_RA)) return cr_scan(w, r, inner);
    up.pc = cr_strip(up.r[CR_RA]);
    up.have &= ~(1u << CR_RA);
    up.r[CR_SP] = cfa;
    up.have |= 1u << CR_SP;
    *r = up;
    return true;
}

static void cr_walk(CrWriter *w, CrStack *s, CrRegs r) {
    s->total = 0;
    r.pc = cr_strip(r.pc);
    cr_push(s, r.pc);
    for (int i = 0; i < 500000; i++) { // what an 8 MB stack can hold
        if (!cr_step(w, &r, i == 0) || r.pc < 4096) break;
        cr_push(s, r.pc);
    }
}

static CrRegs cr_context_regs(const void *uctx) {
    const ucontext_t *uc = uctx;
    CrRegs r = {.have = ~0u};
#if defined(__x86_64__)
    static const int AT[16] = {REG_RAX, REG_RDX, REG_RCX, REG_RBX, REG_RSI, REG_RDI, REG_RBP, REG_RSP, REG_R8, REG_R9, REG_R10, REG_R11, REG_R12, REG_R13, REG_R14, REG_R15};
    for (int i = 0; i < 16; i++) r.r[i] = (uintptr_t)uc->uc_mcontext.gregs[AT[i]];
    r.pc = (uintptr_t)uc->uc_mcontext.gregs[REG_RIP];
    r.have &= ~(1u << CR_RA);
#else
    for (int i = 0; i < 31; i++) r.r[i] = (uintptr_t)uc->uc_mcontext.regs[i];
    r.r[CR_SP] = (uintptr_t)uc->uc_mcontext.sp;
    r.pc = (uintptr_t)uc->uc_mcontext.pc;
#endif
    return r;
}

// A thread asleep in the kernel, without disturbing it: only where it is and its stack are known.
static bool cr_asleep_regs(int tid, CrRegs *r) {
    char path[64] = "/proc/self/task/";
    size_t n = strlen(path);
    n += (size_t)cr_fmt_dec(path + n, tid);
    memcpy(path + n, "/syscall", 9);
    int fd = open(path, O_RDONLY | O_CLOEXEC);
    if (fd < 0) return false;
    char t[256];
    ssize_t got = read(fd, t, sizeof t);
    close(fd);
    if (got <= 0 || t[0] == 'r') return false; // "running"
    uint64_t v[2] = {0}; // the line's last two words: sp, pc
    int k = 1;
    ssize_t i = got;
    while (i > 0 && (t[i - 1] == '\n' || t[i - 1] == ' ')) i--;
    for (; k >= 0; k--) {
        ssize_t from = i;
        while (from > 0 && t[from - 1] != ' ') from--;
        for (ssize_t j = from; j < i; j++) {
            char c = t[j];
            int d = c >= '0' && c <= '9' ? c - '0' : c >= 'a' && c <= 'f' ? c - 'a' + 10 : -1;
            if (d < 0) { v[k] = 0; continue; } // the x of 0x
            v[k] = v[k] << 4 | (uint64_t)d;
        }
        i = from;
        while (i > 0 && t[i - 1] == ' ') i--;
    }
    if (v[0] < 4096 || v[1] < 4096) return false;
    *r = (CrRegs){.pc = (uintptr_t)v[1], .have = 1u << CR_SP};
    r->r[CR_SP] = (uintptr_t)v[0];
    return true;
}

// A running thread walks its own stack, as it would have moved on by the time another had.
static _Atomic(CrWriter *) g_cr_asked;
static _Atomic int g_cr_asked_tid;
static _Atomic bool g_cr_answered;

static void cr_on_ask(int sig, siginfo_t *si, void *uctx) {
    (void)sig;
    int saved = errno;
    if (si && si->si_pid == g_cr_pid && atomic_load(&g_cr_asked_tid) == cr_tid()) {
        atomic_store(&g_cr_asked_tid, 0); // late, and nobody waits any more: it stays 0
        CrWriter *w = atomic_exchange(&g_cr_asked, NULL);
        if (w) {
            cr_walk(w, &w->stack, cr_context_regs(uctx));
            atomic_store(&g_cr_answered, true);
        }
    }
    errno = saved;
}

static bool cr_walk_thread(CrWriter *w, int tid) {
    CrRegs r;
    if (cr_asleep_regs(tid, &r)) {
        cr_walk(w, &w->stack, r);
        return true;
    }
    atomic_store(&g_cr_answered, false);
    atomic_store(&g_cr_asked, w);
    atomic_store(&g_cr_asked_tid, tid);
    if (syscall(SYS_tgkill, g_cr_pid, tid, CR_ASK) == 0) {
        for (int i = 0; i < 50 && !atomic_load(&g_cr_answered); i++) cr_sleep_ms(2);
    }
    if (atomic_load(&g_cr_answered)) return true;
    if (atomic_exchange(&g_cr_asked, NULL)) return false; // never got to it
    for (int i = 0; i < 500 && !atomic_load(&g_cr_answered); i++) cr_sleep_ms(2); // it is walking now
    return atomic_load(&g_cr_answered);
}

// "f" frames innermost first, "skip" the frames left out of a deep stack.
static void cr_frame(CrWriter *w, uintptr_t pc, bool ret) {
    CrImage *im = cr_image_of(w, ret && pc > 0 ? pc - 1 : pc);
    if (im) im->used = true;
    cr_s(w, "f ");
    cr_hex(w, pc);
    cr_c(w, '\n');
}

static void cr_write_stack(CrWriter *w, const CrStack *s, uint32_t max) {
    uint32_t head = s->total < CR_HEAD ? s->total : CR_HEAD;
    if (head > max) head = max;
    for (uint32_t i = 0; i < head; i++) cr_frame(w, s->head[i], i > 0);
    if (s->total <= CR_HEAD || max <= CR_HEAD) return;
    uint32_t rest = s->total - CR_HEAD, tail = rest < CR_TAIL ? rest : CR_TAIL;
    if (rest > tail) {
        cr_s(w, "skip ");
        cr_dec(w, rest - tail);
        cr_c(w, '\n');
    }
    for (uint32_t i = 0; i < tail; i++) cr_frame(w, s->tail[(rest - tail + i) % CR_TAIL], true);
}

// ── The location of a failed Odin check ──────────────────────────────────────
// A failed assertion, bounds check or type assertion prints "<file>(<line>:<col>) <what>..." and traps.
// Odin writes that with a system call of its own on Linux, so nothing sees it pass. What it printed is a
// {file, line, column, procedure}: a bounds check has just made one in its own frame; an assertion was
// given the address of a constant one, which the code before its call says. Only the file's name and the
// line are kept, and which check it was; never the message. When neither is there, the report goes
// without: the frames say where it was too.

typedef struct { uintptr_t file, file_n; int32_t line, column; uintptr_t proc, proc_n; } CrLoc;

static bool cr_loc_at(CrWriter *w, uintptr_t at, CrLoc *loc, char name[64]) {
    char tail[64];
    if (!cr_bytes(w, at, loc, sizeof *loc)) return false;
    if (loc->line < 1 || loc->line > 1000000 || loc->column < 0 || loc->column > 100000 || loc->file_n < 6 || loc->file_n > 1024 || loc->proc_n > 512) return false;
    if (!cr_image_of(w, loc->file)) return false;
    size_t k = loc->file_n < sizeof tail - 1 ? loc->file_n : sizeof tail - 1;
    if (!cr_bytes(w, loc->file + loc->file_n - k, tail, k)) return false;
    if (memcmp(tail + k - 5, ".odin", 5) != 0) return false;
    size_t from = k;
    while (from > 0 && tail[from - 1] != '/') from--;
    memcpy(name, tail + from, k - from);
    name[k - from] = 0;
    return true;
}

static const struct { const char *text, *name; } CR_REASONS[] = {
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

static const char *cr_reason_at(CrWriter *w, uintptr_t text) {
    char t[33] = {0};
    if (text < 4096 || !cr_image_of(w, text) || !cr_bytes(w, text, t, 32)) return NULL;
    for (size_t i = 0; i < sizeof CR_REASONS / sizeof CR_REASONS[0]; i++) {
        if (strcmp(t, CR_REASONS[i].text) == 0) return CR_REASONS[i].name;
    }
    return NULL;
}

// The constant whose address a call was given as its fifth argument, from its function's code before where
// it returns.
static uintptr_t cr_fifth_argument(CrWriter *w, uintptr_t ret) {
    CrImage *im = cr_image_of(w, ret - 1);
    uintptr_t from;
    if (!im || !cr_entry(im, ret - 1, &from)) return 0;
#if defined(__aarch64__)
    uint32_t op[12];
    if (!cr_bytes(w, ret - sizeof op, op, sizeof op)) return 0;
    for (int i = 11; i >= 0 && ret - sizeof op + (uintptr_t)i * 4 >= from; i--) {
        if ((op[i] & 0xffc0001f) != 0x91000004) continue; // add x4, xN, #low
        uint32_t n = op[i] >> 5 & 31, low = op[i] >> 10 & 0xfff;
        for (int k = i - 1; k >= 0; k--) {
            if ((op[k] & 0x9f00001f) != (0x90000000 | n)) continue; // adrp xN, page
            int64_t page = (int64_t)((uint64_t)((op[k] >> 5 & 0x7ffff) << 2 | (op[k] >> 29 & 3)) << 43) >> 31;
            return ((ret - sizeof op + (uintptr_t)k * 4) & ~(uintptr_t)4095) + (uintptr_t)page + low;
        }
    }
#else
    uint8_t c[48];
    if (!cr_bytes(w, ret - sizeof c, c, sizeof c)) return 0;
    for (int i = (int)sizeof c - 7; i >= 0 && ret - sizeof c + (uintptr_t)i >= from; i--) {
        if (c[i] != 0x4c || c[i + 1] != 0x8d || c[i + 2] != 0x05) continue; // lea r8, [rip + offset]
        return ret - sizeof c + (uintptr_t)i + 7 + (uintptr_t)(int64_t)(int32_t)cr_u32(c + i + 3);
    }
#endif
    return 0;
}

static void cr_write_location(CrWriter *w, const CrRegs *r) {
    CrImage *im = cr_image_of(w, r->pc);
    if (!im || w->own < 0 || im != &w->images[w->own]) return; // the trap is always in our own code
    // The check's own frames: it is at most three calls deep in the runtime.
    enum { DEEP = 3 };
    CrRegs up = *r;
    uintptr_t ret[DEEP] = {0}, sp = r->r[CR_SP] & ~(uintptr_t)7, end = sp;
    for (int i = 0; i < DEEP && cr_step(w, &up, i == 0); i++) {
        ret[i] = up.pc;
        end = up.r[CR_SP];
    }
    if (end > sp + 4096) end = sp + 4096;
    CrLoc loc;
    char name[64];
    bool found = false;
    for (uintptr_t at = sp; at < end && !found; at += 8) found = cr_loc_at(w, at, &loc, name);
    for (int i = 0; i < DEEP && !found; i++) {
        uintptr_t at = ret[i] ? cr_fifth_argument(w, ret[i]) : 0;
        found = at && cr_loc_at(w, at, &loc, name);
    }
    const char *reason = NULL;
#if defined(__aarch64__)
    static const uint8_t KEPT[] = {19, 20, 21, 22, 23, 24, 25, 26, 27, 28};
#else
    static const uint8_t KEPT[] = {3, 6, 12, 13, 14, 15};
#endif
    for (size_t i = 0; i < sizeof KEPT && !reason; i++) reason = cr_reason_at(w, r->r[KEPT[i]]); // what it was printing
    for (uintptr_t at = sp, v; at < end && !(found && reason); at += 8) { // or, built without optimizing, both from its frame
        if (!cr_read(w, at, &v)) break;
        if (!reason) reason = cr_reason_at(w, v);
        if (!found && (v & 7) == 0) found = cr_loc_at(w, v, &loc, name);
    }
    if (!found) return;
    cr_s(w, "loc ");
    cr_s(w, name);
    cr_c(w, ':');
    cr_dec(w, loc.line);
    cr_c(w, ' ');
    cr_s(w, reason ? reason : "check");
    cr_c(w, '\n');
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
    mkdir(g_cr_dir, 0700); // created by the first report, so a computer that never crashes has no folder
    w->fd = open(path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0600);
    if (w->fd < 0) return false;
    w->n = 0;
    cr_kv(w, "diri-crash", "1");
    cr_kv(w, "what", what);
    cr_kv(w, "kind", g_cr_kind);
    cr_kv_dec(w, "pid", g_cr_pid);
    cr_kv_dec(w, "time", now);
    cr_kv_dec(w, "start", g_cr_start_ms);
    cr_kv(w, "version", g_cr_version);
    cr_kv(w, "build", g_cr_build);
    if (g_cr_os[0]) cr_kv(w, "os", g_cr_os);
#if defined(__aarch64__)
    cr_kv(w, "arch", "aarch64");
#else
    cr_kv(w, "arch", "x86_64");
#endif
    cr_kv_dec(w, "screen", atomic_load(&g_cr_screen));
    if (w->own >= 0) cr_write_image(w, &w->images[w->own], "diri-odin"); // first, in case the rest never gets written
    return true;
}

static void cr_close(CrWriter *w) {
    for (int i = 0; i < w->image_count; i++) {
        if (i != w->own && w->images[i].used) cr_write_image(w, &w->images[i], w->images[i].system ? w->images[i].name : "other");
    }
    cr_s(w, "end\n");
    cr_flush(w);
    close(w->fd);
    if (w->mem >= 0) close(w->mem);
}

// ── Crash ────────────────────────────────────────────────────────────────────

static bool cr_is_fault(int sig) { return sig == SIGSEGV || sig == SIGBUS || sig == SIGILL || sig == SIGFPE; }

static int cr_signal_number(int sig) { // the report's numbers are the Mac's (crash_reports.odin, symbolicate.py)
    return sig == SIGBUS ? 10 : sig == SIGSYS ? 12 : sig;
}

static void cr_write_threads(CrWriter *w, int me) {
    int fd = open("/proc/self/task", O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    if (fd < 0) return;
    static char dents[4096];
    int64_t count = 0;
    int listed = 1;
    for (;;) {
        long got = syscall(SYS_getdents64, fd, dents, sizeof dents);
        if (got <= 0) break;
        for (long at = 0; at < got;) {
            unsigned short size;
            memcpy(&size, dents + at + 16, 2); // struct linux_dirent64: ino, off, reclen, type, name
            const char *name = dents + at + 19;
            at += size;
            int tid = 0;
            for (; *name >= '0' && *name <= '9'; name++) tid = tid * 10 + (*name - '0');
            if (tid == 0) continue;
            count++;
            if (tid == me || listed >= CR_THREADS) continue;
            listed++;
            if (!cr_walk_thread(w, tid)) continue;
            cr_kv(w, "thread", tid == g_cr_pid ? "main" : "other");
            cr_write_stack(w, &w->stack, CR_OTHER_FRAMES);
        }
    }
    close(fd);
    cr_kv_dec(w, "threads", count);
}

static void cr_write_crash(int sig, siginfo_t *si, void *uctx) {
    CrWriter *w = &g_cr_crash;
    cr_load_images(w);
    if (!cr_open(w, "crash", cr_now_ms())) return;
    int me = cr_tid();
    cr_kv_dec(w, "signal", cr_signal_number(sig));
    cr_kv_dec(w, "code", si->si_code);
    // Only whether it was a null pointer: the address means nothing elsewhere. (An address no pointer can
    // have comes with SI_KERNEL and none.)
    if ((sig == SIGSEGV || sig == SIGBUS) && si->si_code != SI_KERNEL && (uintptr_t)si->si_addr < 65536) {
        cr_s(w, "near_null ");
        cr_hex(w, (uintptr_t)si->si_addr);
        cr_c(w, '\n');
    }
    CrRegs regs = cr_context_regs(uctx);
    if (sig == SIGILL || sig == SIGTRAP) cr_write_location(w, &regs);
    cr_walk(w, &w->stack, regs);
    cr_kv(w, "thread", me == g_cr_pid ? "crashed main" : "crashed");
    cr_write_stack(w, &w->stack, CR_HEAD + CR_TAIL);
    cr_flush(w);
    cr_write_threads(w, me);
    cr_close(w);
}

static void cr_on_signal(int sig, siginfo_t *si, void *uctx) {
    int saved = errno, self = cr_tid(), none = 0;
    // Our own fault or abort, not a signal another process sent, and not a child between fork and exec.
    bool sent = si->si_code <= 0;
    bool ours = getpid() == g_cr_pid && (!sent || si->si_pid == g_cr_pid);
    if (ours && !atomic_load(&g_cr_off)) {
        if (atomic_compare_exchange_strong(&g_cr_crashing, &none, self)) {
            cr_write_crash(sig, si, uctx);
            atomic_store(&g_cr_off, true);
        } else if (none != self) {
            // Another thread is already reporting its crash; the process ends when it is done.
            for (int i = 0; i < 500 && !atomic_load(&g_cr_off); i++) cr_sleep_ms(10);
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
    // A fault happens again when the handler returns, so a core dump has the real stack. Anything sent
    // (abort, kill) is raised again.
    if (!cr_is_fault(sig) || sent) raise(sig);
}

// Signal handlers need a stack of their own or a stack overflow ends the process without one.
// (Pages are only touched by a crash.)
static void *cr_altstack_on(void) {
    stack_t cur;
    if (!atomic_load(&g_cr_armed) || sigaltstack(NULL, &cur) != 0 || !(cur.ss_flags & SS_DISABLE)) return NULL;
    void *p = mmap(NULL, CR_ALTSTACK, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS | MAP_NORESERVE, -1, 0);
    if (p == MAP_FAILED) return NULL;
    stack_t st = {.ss_sp = p, .ss_size = CR_ALTSTACK, .ss_flags = 0};
    if (sigaltstack(&st, NULL) == 0) return p;
    munmap(p, CR_ALTSTACK);
    return NULL;
}

static void cr_altstack_off(void *p) {
    stack_t cur;
    if (!p) return;
    if (sigaltstack(NULL, &cur) == 0 && cur.ss_sp == p) {
        stack_t off = {.ss_flags = SS_DISABLE, .ss_size = CR_ALTSTACK};
        if (sigaltstack(&off, NULL) != 0) return;
    }
    munmap(p, CR_ALTSTACK);
}

// Every thread the app starts gets one: build_linux.sh links with --wrap=pthread_create.
typedef struct { void *(*fn)(void *); void *arg; } CrStart;
int __real_pthread_create(pthread_t *t, const pthread_attr_t *a, void *(*fn)(void *), void *arg);

static void *cr_thread_main(void *p) {
    CrStart s = *(CrStart *)p;
    free(p);
    void *alt = cr_altstack_on(), *out;
    pthread_cleanup_push(cr_altstack_off, alt);
    out = s.fn(s.arg);
    pthread_cleanup_pop(1);
    return out;
}

int __wrap_pthread_create(pthread_t *t, const pthread_attr_t *a, void *(*fn)(void *), void *arg) {
    CrStart *s = atomic_load(&g_cr_armed) ? malloc(sizeof *s) : NULL;
    if (!s) return __real_pthread_create(t, a, fn, arg);
    *s = (CrStart){fn, arg};
    int r = __real_pthread_create(t, a, cr_thread_main, s);
    if (r != 0) free(s);
    return r;
}

// Puts the handlers on top of whatever is installed and remembers it, so it still runs after.
void diri_crash_arm_signals(void) {
    if (!atomic_load(&g_cr_armed)) return;
    for (size_t i = 0; i < CR_SIGNAL_COUNT; i++) {
        struct sigaction cur;
        if (sigaction(CR_SIGNALS[i], NULL, &cur) != 0) continue;
        if ((cur.sa_flags & SA_SIGINFO) && cur.sa_sigaction == cr_on_signal) continue;
        g_cr_prev[i] = cur;
        struct sigaction sa = {.sa_flags = SA_SIGINFO | SA_ONSTACK};
        sa.sa_sigaction = cr_on_signal;
        sigfillset(&sa.sa_mask);
        sigaction(CR_SIGNALS[i], &sa, NULL);
    }
}

// os-release's "<ID> <VERSION_ID>", as Diri 1.0 reported it ("ubuntu 26.04", "arch").
static void cr_read_os(void) {
    FILE *f = fopen("/etc/os-release", "re");
    if (!f) f = fopen("/usr/lib/os-release", "re");
    if (!f) return;
    char line[256], id[28] = "", ver[28] = "";
    while (fgets(line, sizeof line, f)) {
        char *out = strncmp(line, "ID=", 3) == 0 ? id : strncmp(line, "VERSION_ID=", 11) == 0 ? ver : NULL;
        size_t n = 0;
        for (const char *p = strchr(line, '=') + 1; out && *p && n < sizeof id - 1; p++) {
            if ((*p >= 'a' && *p <= 'z') || (*p >= 'A' && *p <= 'Z') || (*p >= '0' && *p <= '9') || *p == '.' || *p == '-' || *p == '_') out[n++] = *p;
        }
        if (out) out[n] = 0;
    }
    fclose(f);
    if (id[0]) snprintf(g_cr_os, sizeof g_cr_os, "%s%s%s", id, ver[0] ? " " : "", ver);
}

// Arms capture for this process. `dir` is where reports go; nothing is created until a crash.
void diri_crash_arm(const char *dir, const char *kind) {
    if (!dir || strlen(dir) >= sizeof(g_cr_dir) || atomic_load(&g_cr_armed)) return;
    strcpy(g_cr_dir, dir);
    snprintf(g_cr_kind, sizeof g_cr_kind, "%s", kind);
    diri_os_app_version(g_cr_version, sizeof g_cr_version);
    diri_os_app_build(g_cr_build, sizeof g_cr_build);
    cr_read_os();
    ssize_t n = readlink("/proc/self/exe", g_cr_exe_dir, sizeof g_cr_exe_dir - 1);
    g_cr_exe_dir[n > 0 ? n : 0] = 0;
    char *slash = strrchr(g_cr_exe_dir, '/');
    if (slash) slash[1] = 0;
    g_cr_pid = getpid();
    g_cr_start_ms = cr_now_ms();
    atomic_store(&g_cr_armed, true);
    (void)cr_altstack_on(); // the main thread's, for good
    struct sigaction ask = {.sa_flags = SA_SIGINFO | SA_ONSTACK | SA_RESTART};
    ask.sa_sigaction = cr_on_ask;
    sigfillset(&ask.sa_mask);
    sigaction(CR_ASK, &ask, NULL);
    diri_crash_arm_signals();
}

// What is on screen, as one of crash_reports.odin's Crash_Screen values.
void diri_crash_set_screen(int32_t screen) { atomic_store_explicit(&g_cr_screen, screen, memory_order_relaxed); }

// ── Hangs ────────────────────────────────────────────────────────────────────
// The window's loop counts its own progress. While it is asleep the watching thread is asleep too, on a
// semaphore with no timeout; the loop's next wake starts it, it looks twice a few seconds apart, and it
// goes back to sleep once the loop has.

static _Atomic uint64_t g_cr_progress;
static _Atomic bool g_cr_loop_idle = true, g_cr_parked;
static sem_t g_cr_wake;
static bool g_cr_watching;
static _Atomic uint32_t g_cr_watch_wakes; // for the idle test
static double g_cr_slice_s = 2.0;

uint32_t diri_crash_watch_wakes(void) { return atomic_load(&g_cr_watch_wakes); }

// plat_linux.c: the loop is about to sleep, or is up again.
void plat_crash_loop(bool idle) {
    if (!g_cr_watching) return;
    atomic_fetch_add_explicit(&g_cr_progress, 1, memory_order_relaxed);
    atomic_store(&g_cr_loop_idle, idle);
    if (!idle && atomic_load_explicit(&g_cr_parked, memory_order_relaxed) && atomic_exchange(&g_cr_parked, false)) sem_post(&g_cr_wake);
}

static void cr_write_hang(uint64_t progress, double seconds) {
    CrWriter *w = &g_cr_hang;
    cr_load_images(w);
    bool ok = cr_walk_thread(w, g_cr_pid);
    // It may have moved on, or be crashing.
    ok = ok && atomic_load(&g_cr_progress) == progress && !atomic_load(&g_cr_loop_idle) && !atomic_load(&g_cr_off) && !atomic_load(&g_cr_crashing);
    if (!ok || !cr_open(w, "hang", cr_now_ms())) {
        if (w->mem >= 0) close(w->mem);
        return;
    }
    cr_kv_dec(w, "hang_ms", (int64_t)(seconds * 1000));
    cr_kv(w, "thread", "hung main");
    cr_write_stack(w, &w->stack, CR_HEAD + CR_TAIL);
    cr_close(w);
}

static double cr_mono_s(void) { // stands still while the computer sleeps
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return (double)t.tv_sec + (double)t.tv_nsec / 1e9;
}

static void *cr_watch(void *arg) {
    (void)arg;
    pthread_setname_np(pthread_self(), "diri.hangwatch");
    int written = 0;
    while (written < CR_MAX_HANGS) {
        // Park until the loop wakes up.
        atomic_store(&g_cr_parked, true);
        if (atomic_load(&g_cr_loop_idle) || !atomic_exchange(&g_cr_parked, false)) {
            while (sem_wait(&g_cr_wake) != 0 && errno == EINTR) {}
        }
        atomic_fetch_add(&g_cr_watch_wakes, 1);
        uint64_t seen = atomic_load(&g_cr_progress), reported = 0;
        int still = 0;
        while (!atomic_load(&g_cr_loop_idle)) {
            double t0 = cr_mono_s();
            cr_sleep_ms((int)(g_cr_slice_s * 1000));
            atomic_fetch_add(&g_cr_watch_wakes, 1);
            double took = cr_mono_s() - t0;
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

// Watches the window's loop. Call on the main thread, once.
void diri_crash_watch_main(double slice_s) {
    if (!atomic_load(&g_cr_armed) || g_cr_watching) return;
    if (slice_s > 0) g_cr_slice_s = slice_s;
    sem_init(&g_cr_wake, 0, 0);
    pthread_t th;
    pthread_attr_t at;
    pthread_attr_init(&at);
    pthread_attr_setdetachstate(&at, PTHREAD_CREATE_DETACHED);
    pthread_attr_setstacksize(&at, 1024 * 1024); // the app's thread-local variables come out of it, and pages count only once used
    g_cr_watching = pthread_create(&th, &at, cr_watch, NULL) == 0;
    pthread_attr_destroy(&at);
}

// ── On the next launch ───────────────────────────────────────────────────────

typedef struct {
    const char *uuid;
    uint64_t offset;
    char *out;
    int32_t cap, n;
} CrLookup;

static int cr_lookup(struct dl_phdr_info *info, size_t size, void *ctx) {
    (void)size;
    CrLookup *l = ctx;
    uintptr_t base = 0, end = 0;
    bool first = true;
    for (int i = 0; i < info->dlpi_phnum; i++) {
        const ElfW(Phdr) *p = &info->dlpi_phdr[i];
        if (p->p_type != PT_LOAD) continue;
        if (first) base = info->dlpi_addr + (p->p_vaddr & ~(uintptr_t)4095);
        first = false;
        end = info->dlpi_addr + p->p_vaddr + p->p_memsz;
    }
    if (first || l->offset == 0 || l->offset > end - base) return 0;
    CrImage im = {.base = base, .end = end};
    char have[37];
    cr_image_headers(&im);
    if (!im.id) return 0;
    cr_uuid(have, im.id, im.id_n);
    if (strcmp(have, l->uuid) != 0) return 0;
    Dl_info d;
    ElfW(Sym) *sym = NULL;
    uintptr_t at = base + (uintptr_t)l->offset;
    if (dladdr1((void *)(at - 1), &d, (void **)&sym, RTLD_DL_SYMENT) == 0 || !d.dli_sname || !sym) return 1;
    uintptr_t from = (uintptr_t)d.dli_saddr;
    if (at - 1 >= from + sym->st_size) return 1; // past the nearest public name: a private function
    int n = snprintf(l->out, (size_t)l->cap, "%.90s+%lu", d.dli_sname, (unsigned long)(at - from));
    l->n = n > 0 && n < l->cap ? n : 0;
    return 1;
}

// Names a system frame from the library itself when the same build of it is loaded here: "symbol+12"
// into out. 0 when it isn't (after an update) or the symbol is not public.
int32_t diri_crash_system_symbol(const char *uuid, const char *image, uint64_t offset, char *out, int32_t cap) {
    (void)image; // a library is loaded by its short name and mapped by its long one: the id tells
    CrLookup l = {uuid, offset, out, cap, 0};
    dl_iterate_phdr(cr_lookup, &l);
    return l.n;
}

// Held while reports are being sent, so two running copies of the app never send the same one.
int32_t diri_crash_lock(const char *path) {
    int fd = open(path, O_RDWR | O_CREAT | O_CLOEXEC, 0600);
    if (fd >= 0 && flock(fd, LOCK_EX | LOCK_NB) == 0) return fd;
    if (fd >= 0) close(fd);
    return -1;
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
    volatile int *volatile p = NULL;
    *p = 7;
    return NULL;
}
static void cr_test_null_job(void *ctx) { cr_test_null_thread(ctx); }
static void cr_test_done(void *ctx) { (void)ctx; }

static void *cr_test_overflow_thread(void *arg) {
    (void)arg;
    return (void *)(intptr_t)cr_test_recurse(NULL, 0);
}

static void *cr_test_busy_thread(void *arg) {
    for (;;) atomic_fetch_add((_Atomic int *)arg, 1);
    return NULL;
}

void diri_crash_test(const char *how) {
    static _Atomic int spun;
    pthread_t th;
    if (strcmp(how, "overflow") == 0) {
        (void)cr_test_recurse(NULL, 0);
    } else if (strcmp(how, "abort") == 0) {
        abort();
    } else if (strcmp(how, "nowhere") == 0) { // a call through a null pointer: no code to read a table for
        void (*volatile fn)(void) = NULL;
        fn();
        __asm__ volatile(""); // not a tail call: this frame stays on the stack
    } else if (strcmp(how, "busy") == 0) { // beside a thread that never sleeps
        pthread_create(&th, NULL, cr_test_busy_thread, &spun);
        while (atomic_load(&spun) < 1000) {}
        cr_test_null_thread(NULL);
    } else if (strcmp(how, "thread") == 0 || strcmp(how, "thread-overflow") == 0) {
        pthread_create(&th, NULL, strcmp(how, "thread") == 0 ? cr_test_null_thread : cr_test_overflow_thread, NULL);
        pthread_join(th, NULL);
    } else if (strcmp(how, "quit") == 0) {
        plat_quit();
    } else if (strcmp(how, "queue") == 0) {
        diri_os_dispatch_async_bg(cr_test_null_job, cr_test_done, NULL);
        sleep(10);
    }
}

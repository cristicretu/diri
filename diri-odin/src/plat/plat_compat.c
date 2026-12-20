// The few system calls the shared Odin code makes that Linux has under another name or not at all.

#define _GNU_SOURCE
#include "plat.h"
#include "plat_thread.h"

#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/eventfd.h>
#include <sys/inotify.h>
#include <sys/mman.h>
#include <sys/resource.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <sys/time.h>
#include <termios.h>
#include <time.h>
#include <unistd.h>

__attribute__((constructor)) static void no_sigpipe(void) { signal(SIGPIPE, SIG_IGN); } // macOS asks each socket not to raise it

int pthread_main_np(void) { return (pid_t)syscall(SYS_gettid) == getpid(); }
int proc_pidinfo(int pid, int flavor, uint64_t arg, void *buf, int size) { (void)pid; (void)flavor; (void)arg; (void)buf; (void)size; return 0; }
int proc_pidfdinfo(int pid, int fd, int flavor, void *buf, int size) { (void)pid; (void)fd; (void)flavor; (void)buf; (void)size; return 0; }
char *devname(dev_t dev, mode_t type) { (void)dev; (void)type; return NULL; }

int sysctlbyname(const char *name, void *old, size_t *old_len, void *new_val, size_t new_len) {
    (void)new_val; (void)new_len;
    if (strcmp(name, "kern.boottime") != 0 || !old || !old_len || *old_len < sizeof(int64_t)) { errno = ENOENT; return -1; }
    FILE *f = fopen("/proc/stat", "r");
    char line[256];
    long long at = 0;
    while (f && fgets(line, sizeof line, f)) if (sscanf(line, "btime %lld", &at) == 1) break;
    if (f) fclose(f);
    memset(old, 0, *old_len);
    memcpy(old, &at, sizeof(int64_t));
    return at ? 0 : -1;
}

void *diri_vm_alloc(size_t n) { void *p = mmap(NULL, n, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0); return p == MAP_FAILED ? NULL : p; }
void diri_vm_free(void *p, size_t n) { if (p) munmap(p, n); }

int32_t diri_os_probe_path(const char *path) {
    struct stat st;
    if (!path || !path[0] || stat(path, &st) != 0) return -1;
    if (access(path, R_OK) != 0) return -2;
    return S_ISDIR(st.st_mode) ? 2 : 1;
}

int32_t diri_os_device_name(char *out, int32_t cap) {
    char host[256] = {0};
    if (!out || cap <= 1 || gethostname(host, sizeof host - 1) != 0) return 0;
    return (int32_t)snprintf(out, (size_t)cap, "%.*s", cap - 1, host);
}

int64_t diri_os_local_day_start_unix(void) {
    time_t now = time(NULL);
    struct tm t;
    localtime_r(&now, &t);
    t.tm_hour = t.tm_min = t.tm_sec = 0;
    t.tm_isdst = -1;
    return (int64_t)mktime(&t);
}

void diri_os_proc_usage(double *cpu_ms, uint64_t *idle, uint64_t *interrupt) {
    struct rusage r;
    if (getrusage(RUSAGE_SELF, &r) != 0) return;
    if (cpu_ms) *cpu_ms = (double)(r.ru_utime.tv_sec + r.ru_stime.tv_sec) * 1000 + (double)(r.ru_utime.tv_usec + r.ru_stime.tv_usec) / 1000;
    if (idle) *idle = (uint64_t)r.ru_nvcsw;
    if (interrupt) *interrupt = 0;
}

// ── Processes ────────────────────────────────────────────────────────────────

int32_t diri_pty_fg_pgid(int32_t fd) { return (int32_t)tcgetpgrp(fd); }

int32_t diri_proc_children(int32_t ppid, void *buf, int32_t size) { // pids; returns how many, as proc_listchildpids does
    int32_t count = 0, cap = size / 4, *out = buf;
    if (ppid <= 0 || !out || cap <= 0) return 0;
    char task_dir[64];
    snprintf(task_dir, sizeof task_dir, "/proc/%d/task", ppid);
    DIR *dir = opendir(task_dir);
    if (!dir) return 0;
    struct dirent *de;
    while (count < cap && (de = readdir(dir)) != NULL) {
        if (de->d_name[0] < '0' || de->d_name[0] > '9') continue;
        char path[128];
        if ((size_t)snprintf(path, sizeof path, "/proc/%d/task/%s/children", ppid, de->d_name) >= sizeof path) continue;
        int fd = open(path, O_RDONLY | O_CLOEXEC);
        if (fd < 0) continue;
        char text[8192];
        size_t total = 0;
        while (total + 1 < sizeof text) {
            ssize_t n = read(fd, text + total, sizeof text - 1 - total);
            if (n <= 0) break;
            total += (size_t)n;
        }
        close(fd);
        text[total] = 0;
        for (char *p = text; *p && count < cap;) {
            char *end;
            long v = strtol(p, &end, 10);
            if (end == p) break;
            p = end;
            while (*p == ' ' || *p == '\t' || *p == '\n') p++;
            if (v <= 1) continue;
            int32_t pid = (int32_t)v;
            int dup = 0;
            for (int32_t i = 0; i < count; i++) {
                if (out[i] == pid) { dup = 1; break; }
            }
            if (!dup) out[count++] = pid;
        }
    }
    closedir(dir);
    return count;
}

int32_t diri_proc_args(int32_t pid, uint8_t *out, int32_t cap) {
    char path[64];
    snprintf(path, sizeof path, "/proc/%d/cmdline", pid);
    int fd = open(path, O_RDONLY | O_CLOEXEC);
    if (fd < 0) return 0;
    ssize_t n = read(fd, out, (size_t)cap);
    close(fd);
    return n > 0 ? (int32_t)n : 0;
}

// ── A process that ends or a file that grows (dup_resume.odin) ───────────────

typedef struct { int stop, proc, file; int32_t *fired; pthread_t thread; } EndWatch;

static void *end_watch_main(void *arg) {
    EndWatch *w = arg;
    struct pollfd p[3] = {{w->stop, POLLIN, 0}, {w->proc, POLLIN, 0}, {w->file, POLLIN, 0}};
    for (;;) {
        if (poll(p, 3, -1) < 0 && errno != EINTR) break;
        if (p[0].revents) break;
        if (p[1].revents) {
            p[1].fd = -1;
            __atomic_fetch_or(w->fired, 1, __ATOMIC_SEQ_CST);
            diri_os_request_render();
        }
        if (p[2].revents) {
            char drain[4096];
            while (read(w->file, drain, sizeof drain) > 0) {}
            if (!(__atomic_fetch_or(w->fired, 2, __ATOMIC_SEQ_CST) & 2)) diri_os_request_render();
        }
    }
    return NULL;
}

int64_t diri_os_end_watch_start(int32_t pid, const char *path, int32_t *fired) {
    EndWatch *w = calloc(1, sizeof *w);
    w->fired = fired;
    w->proc = pid > 0 ? (int)syscall(SYS_pidfd_open, pid, 0) : -1;
    w->file = path ? inotify_init1(IN_CLOEXEC | IN_NONBLOCK) : -1;
    if (w->file >= 0 && inotify_add_watch(w->file, path, IN_MODIFY | IN_DELETE_SELF | IN_MOVE_SELF) < 0) { close(w->file); w->file = -1; }
    w->stop = eventfd(0, EFD_CLOEXEC);
    if ((w->proc < 0 && w->file < 0) || pthread_create(&w->thread, NULL, end_watch_main, w) != 0) {
        diri_fd_close(w->proc);
        diri_fd_close(w->file);
        diri_fd_close(w->stop);
        free(w);
        return 0;
    }
    return (int64_t)(intptr_t)w;
}

void diri_os_end_watch_stop(int64_t watch) {
    EndWatch *w = (EndWatch *)(intptr_t)watch;
    if (!w) return;
    uint64_t one = 1;
    (void)!write(w->stop, &one, sizeof one);
    pthread_join(w->thread, NULL); // it is done with `fired`
    diri_fd_close(w->proc);
    diri_fd_close(w->file);
    diri_fd_close(w->stop);
    free(w);
}

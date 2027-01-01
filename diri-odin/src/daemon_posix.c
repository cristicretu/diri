#ifdef __APPLE__
#include <libproc.h>
#include <mach/mach_time.h>
#include <mach-o/dyld.h>
#include <notify.h>
#include <sys/sysctl.h>
#include <util.h>
#else
#define _GNU_SOURCE
#include <dirent.h>
#include <elf.h>
#include <link.h>
#include <linux/netlink.h>
#include <linux/rtnetlink.h>
#include <pty.h>
#include <sys/syscall.h>
#endif
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <locale.h>
#include <ifaddrs.h>
#include <net/if.h>
#include <arpa/inet.h>
#include <netdb.h>
#include <netinet/in.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/file.h>
#include <sys/ioctl.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/statvfs.h>
#ifdef __APPLE__
#include <sys/mount.h>
#else
#include <sys/vfs.h>
#include <linux/magic.h>
#endif
#include <sys/time.h>
#include <sys/types.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <netinet/in.h>
#include <termios.h>
#include <time.h>
#include <unistd.h>

static struct termios g_saved_termios;
static bool g_raw_active = false;
static uint32_t g_atomic_nonce = 1;

void diri_posix_ignore_sigpipe(void) {
    signal(SIGPIPE, SIG_IGN);
}

int32_t diri_posix_mkdir_0700(const char *path) {
    if (!path || !path[0]) return -1;
    if (mkdir(path, 0700) == 0) return 0;
    if (errno == EEXIST) {
        chmod(path, 0700);
        return 0;
    }
    return -1;
}

int32_t diri_exe_path(char *out_buf, int32_t cap) {
    if (!out_buf || cap <= 1) return 0;
#ifdef __APPLE__
    uint32_t size = (uint32_t)cap;
    if (_NSGetExecutablePath(out_buf, &size) != 0) {
        return 0;
    }
#else
    ssize_t got = readlink("/proc/self/exe", out_buf, (size_t)cap - 1);
    if (got <= 0) return 0;
    out_buf[got] = 0;
    // A build replaced by an update while this one runs: the path still names the new file.
    char *gone = strstr(out_buf, " (deleted)");
    if (gone && !gone[10]) *gone = 0;
#endif
    char resolved[4096];
    if (realpath(out_buf, resolved) != NULL) {
        size_t n = strlen(resolved);
        if ((int32_t)n >= cap) n = (size_t)(cap - 1);
        memcpy(out_buf, resolved, n);
        out_buf[n] = '\0';
        return (int32_t)n;
    }
    return (int32_t)strlen(out_buf);
}

static void set_nonblock_nosigpipe(int fd) {
    int flags = fcntl(fd, F_GETFL, 0);
    if (flags >= 0) fcntl(fd, F_SETFL, flags | O_NONBLOCK);
#ifdef SO_NOSIGPIPE // elsewhere the process ignores SIGPIPE
    int one = 1;
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
#endif
    fcntl(fd, F_SETFD, FD_CLOEXEC);
}

int32_t diri_uds_connect(const char *path) {
    if (!path || strlen(path) >= 100) return -1;
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) return -1;

    struct sockaddr_un addr;
    memset(&addr, 0, sizeof(addr));
    addr.sun_family = AF_UNIX;
    strncpy(addr.sun_path, path, sizeof(addr.sun_path) - 1);

    if (connect(fd, (struct sockaddr *)&addr, sizeof(addr)) != 0) {
        close(fd);
        return -1;
    }
    set_nonblock_nosigpipe(fd);
    return fd;
}

int32_t diri_uds_listen(const char *path) {
    if (!path || strlen(path) >= 100) return -1;

    // Check if an existing daemon is already alive on this socket.
    int probe = diri_uds_connect(path);
    if (probe >= 0) {
        close(probe);
        return -2; // Already running!
    }
    unlink(path);

    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) return -1;
    // At once, not after listen(): macOS has no SOCK_CLOEXEC, and a child another thread forks
    // meanwhile (core:os's process_start closes nothing) keeps the socket listening after we
    // close it, so whoever probes it still finds a daemon there.
    fcntl(fd, F_SETFD, FD_CLOEXEC);

    struct sockaddr_un addr;
    memset(&addr, 0, sizeof(addr));
    addr.sun_family = AF_UNIX;
    strncpy(addr.sun_path, path, sizeof(addr.sun_path) - 1);

    umask(0077);
    if (bind(fd, (struct sockaddr *)&addr, sizeof(addr)) != 0) {
        close(fd);
        return -1;
    }
    chmod(path, 0600);
    if (listen(fd, 16) != 0) {
        close(fd);
        unlink(path);
        return -1;
    }
    set_nonblock_nosigpipe(fd);
    return fd;
}

int32_t diri_uds_accept(int32_t listen_fd) {
    if (listen_fd < 0) return -1;
    int fd = accept(listen_fd, NULL, NULL);
    if (fd < 0) return -1;
    set_nonblock_nosigpipe(fd);
    return fd;
}

void diri_fd_close(int32_t fd) {
    if (fd >= 0) close(fd);
}

// The process's stdin (0), stdout (1) or stderr (2) as a descriptor the fd calls take. daemon_win32.c differs.
int32_t diri_stdio_fd(int32_t which) { return which >= 0 && which <= 2 ? which : -1; }

// Returns >0 bytes read, 0 if EAGAIN/would-block, -1 on EOF or fatal error.
int32_t diri_fd_read_nonblock(int32_t fd, uint8_t *buf, int32_t cap) {
    if (fd < 0 || !buf || cap <= 0) return -1;
    ssize_t n = read(fd, buf, (size_t)cap);
    if (n > 0) return (int32_t)n;
    if (n == 0) return -1; // EOF
    if (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR) return 0;
    return -1;
}

// ── Streaming PTY reads ──────────────────────────────────────────────────────
// A macOS PTY master hands over ~1 KiB per read and its writer sleeps until that read. A thread
// sleeping in read() is woken straight by the writer; one sleeping in poll() takes an extra round
// trip per kilobyte (100 MB cat: 0.65-0.70 s blocking vs 0.79-0.82 s poll+read on an M-series Mac,
// see docs/bench.md). diri_fd_read_stream blocks in read() for at most `wait_ms`: a guard thread,
// started on first use and asleep in pthread_cond_wait whenever no read is armed (no idle
// wakeups), interrupts an overdue read with SIGURG (no-op handler, no SA_RESTART).

static pthread_mutex_t g_rs_mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t g_rs_cv = PTHREAD_COND_INITIALIZER;
static bool g_rs_started, g_rs_armed, g_rs_waiting_idle;
static volatile sig_atomic_t g_rs_fired;
static pthread_t g_rs_target;
static struct timespec g_rs_deadline;

static void rs_urg(int sig) {
    (void)sig;
    g_rs_fired = 1;
}

static bool rs_before(const struct timespec *a, const struct timespec *b) {
    return a->tv_sec < b->tv_sec || (a->tv_sec == b->tv_sec && a->tv_nsec < b->tv_nsec);
}

static void rs_add_ms(struct timespec *ts, long ms) {
    ts->tv_nsec += ms * 1000000L;
    while (ts->tv_nsec >= 1000000000L) {
        ts->tv_sec += 1;
        ts->tv_nsec -= 1000000000L;
    }
}

static void *rs_guard(void *arg) {
    (void)arg;
    pthread_mutex_lock(&g_rs_mu);
    for (;;) {
        if (!g_rs_armed) {
            g_rs_waiting_idle = true;
            pthread_cond_wait(&g_rs_cv, &g_rs_mu);
            g_rs_waiting_idle = false;
            continue;
        }
        struct timespec now;
        clock_gettime(CLOCK_REALTIME, &now);
        if (!rs_before(&now, &g_rs_deadline)) {
            // Keep g_rs_armed true until diri_fd_read_stream exits read(): if this SIGURG lands
            // right before read() enters the kernel, retrying 1 ms later guarantees EINTR instead
            // of leaving dt_loop permanently blocked on /dev/ptmx.
            pthread_kill(g_rs_target, SIGURG);
            g_rs_deadline = now;
            rs_add_ms(&g_rs_deadline, 1);
            struct timespec dl = g_rs_deadline;
            pthread_cond_timedwait(&g_rs_cv, &g_rs_mu, &dl);
            continue;
        }
        struct timespec dl = g_rs_deadline;
        pthread_cond_timedwait(&g_rs_cv, &g_rs_mu, &dl);
    }
    return NULL;
}

// fd must be in blocking mode (diri_fd_set_blocking). >0 bytes, 0 nothing within wait_ms (or
// would block), -1 EOF / error.
int32_t diri_fd_read_stream(int32_t fd, uint8_t *buf, int32_t cap, int32_t wait_ms) {
    if (fd < 0 || !buf || cap <= 0) return -1;
    pthread_mutex_lock(&g_rs_mu);
    if (!g_rs_started) {
        struct sigaction sa;
        memset(&sa, 0, sizeof sa);
        sa.sa_handler = rs_urg; // no SA_RESTART: the read returns EINTR
        sigemptyset(&sa.sa_mask);
        sigaction(SIGURG, &sa, NULL);
        pthread_t th;
        pthread_attr_t at;
        pthread_attr_init(&at);
        pthread_attr_setdetachstate(&at, PTHREAD_CREATE_DETACHED);
        if (pthread_create(&th, &at, rs_guard, NULL) != 0) {
            pthread_attr_destroy(&at);
            pthread_mutex_unlock(&g_rs_mu);
            return 0; // caller goes back to poll + nonblocking reads
        }
        pthread_attr_destroy(&at);
        g_rs_started = true;
    }
    clock_gettime(CLOCK_REALTIME, &g_rs_deadline);
    rs_add_ms(&g_rs_deadline, wait_ms > 0 ? (long)wait_ms : 1L);
    g_rs_target = pthread_self();
    g_rs_fired = 0;
    g_rs_armed = true;
    if (g_rs_waiting_idle) pthread_cond_signal(&g_rs_cv);
    pthread_mutex_unlock(&g_rs_mu);
    bool did_read = false;
    ssize_t n = 0;
    int e = EINTR;
    if (!g_rs_fired) {
        did_read = true;
        n = read(fd, buf, (size_t)cap);
        e = errno;
    }
    pthread_mutex_lock(&g_rs_mu);
    g_rs_armed = false;
    pthread_mutex_unlock(&g_rs_mu);
    if (!did_read) return 0;
    if (n > 0) return (int32_t)n;
    if (n == 0) return -1;
    if (e == EINTR || e == EAGAIN || e == EWOULDBLOCK) return 0;
    return -1;
}

// The fd diri_fd_set_blocking last made blocking (one streaming terminal at a time, set and
// written from the same thread): diri_fd_write_all writes to it nonblocking, so a reply to a
// terminal query can never block on a program that doesn't read its input.
static _Thread_local int32_t g_blocking_fd = -1;

static void fd_nonblock(int32_t fd, bool on) {
    int fl = fcntl(fd, F_GETFL);
    if (fl >= 0) fcntl(fd, F_SETFL, on ? (fl | O_NONBLOCK) : (fl & ~O_NONBLOCK));
}

void diri_fd_set_blocking(int32_t fd, int32_t blocking) {
    if (fd < 0) return;
    fd_nonblock(fd, !blocking);
    if (blocking) g_blocking_fd = fd;
    else if (g_blocking_fd == fd) g_blocking_fd = -1;
}

// Writes full buffer to non-blocking fd with bounded poll retries (500ms budget).
// Returns 0 on success, -1 on broken pipe / timeout.
int32_t diri_fd_write_all(int32_t fd, const uint8_t *buf, int32_t len) {
    if (fd < 0 || (!buf && len > 0)) return -1;
    if (fd == g_blocking_fd) {
        fd_nonblock(fd, true);
        g_blocking_fd = -1;
        int32_t r = diri_fd_write_all(fd, buf, len);
        fd_nonblock(fd, false);
        g_blocking_fd = fd;
        return r;
    }
    int32_t written = 0;
    int retries = 0;
    while (written < len) {
        ssize_t n = write(fd, buf + written, (size_t)(len - written));
        if (n > 0) {
            written += (int32_t)n;
            retries = 0;
            continue;
        }
        if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR)) {
            if (retries++ > 50) return -1;
            struct pollfd pfd = { .fd = fd, .events = POLLOUT };
            poll(&pfd, 1, 10);
            continue;
        }
        return -1;
    }
    return 0;
}

// Polls array of fds for readability. Writes ready mask (1 = readable/hup/err) to out_ready.
int32_t diri_fd_poll(const int32_t *fds, int32_t count, int32_t timeout_ms, uint8_t *out_ready) {
    if (count <= 0) {
        if (timeout_ms > 0) usleep((useconds_t)timeout_ms * 1000);
        return 0;
    }
    if (count > 128) count = 128;
    struct pollfd pfds[128];
    for (int32_t i = 0; i < count; i++) {
        pfds[i].fd = fds[i];
        pfds[i].events = POLLIN;
        pfds[i].revents = 0;
        if (out_ready) out_ready[i] = 0;
    }
    int r = poll(pfds, (nfds_t)count, timeout_ms);
    if (r > 0 && out_ready) {
        for (int32_t i = 0; i < count; i++) {
            if (pfds[i].revents & (POLLIN | POLLHUP | POLLERR | POLLNVAL)) {
                out_ready[i] = 1;
            }
        }
    }
    return r;
}

// fork() for a child that will exec. Until then the child still has this process's signal handlers:
// a SIGTERM sent right after the start (a tab closed at once) ran our handler in the child, was
// used up there, and the program lived on with nobody owning it. Signals wait until the child has
// the default handlers, so one sent early ends it. Ignored signals aren't passed on either.
static pid_t fork_for_exec(void) {
    sigset_t all, old;
    sigfillset(&all);
    pthread_sigmask(SIG_SETMASK, &all, &old);
    pid_t pid = fork();
    if (pid == 0) {
        for (int s = 1; s < NSIG; s++) signal(s, SIG_DFL);
        sigset_t none;
        sigemptyset(&none);
        pthread_sigmask(SIG_SETMASK, &none, NULL);
        return 0;
    }
    int e = errno;
    pthread_sigmask(SIG_SETMASK, &old, NULL);
    errno = e;
    return pid;
}

// Closes every descriptor above stderr in a freshly forked child. A descriptor another thread
// created between its open and its FD_CLOEXEC (pipes, PTY masters, sockets) is otherwise inherited
// by the child for its whole life, and a pipe or PTY then never reports EOF to its reader.
// The old loop stopped at fd 63, so anything above that leaked into every agent.
static void close_inherited_fds(void) {
#ifdef SYS_close_range
    if (syscall(SYS_close_range, 3, ~0U, 0) == 0) return;
#endif
    int top = getdtablesize();
    if (top < 64) top = 64;
    if (top > 65536) top = 65536;
    for (int fd = 3; fd < top; fd++) close(fd);
}

// Spawns a detached double-forked daemon running
// `<exe> --daemon [--sock <sock> --state <state>] [--started-by <who>]` (exe NULL/empty = self).
// Returns 0 if spawned, -1 on error.
int32_t diri_spawn_detached_daemon(const char *exe_override, const char *log_path, const char *sock_path, const char *state_path, const char *started_by) {
    char exe[4096];
    if (exe_override && exe_override[0]) {
        size_t n = strlen(exe_override);
        if (n >= sizeof(exe)) return -1;
        memcpy(exe, exe_override, n + 1);
    } else if (diri_exe_path(exe, (int32_t)sizeof(exe)) <= 0) return -1;

    pid_t pid = fork();
    if (pid < 0) return -1;
    if (pid > 0) {
        // Reap intermediate child immediately.
        int st = 0;
        waitpid(pid, &st, 0);
        return 0;
    }

    // First child: create new session and fork grandchild so daemon is reparented to launchd/init
    // and can NEVER be killed when the GUI exits!
    setsid();
    signal(SIGHUP, SIG_IGN);

    pid_t pid2 = fork();
    if (pid2 < 0) _exit(1);
    if (pid2 > 0) _exit(0);

    // Grandchild (the actual detached daemon):
    int devnull = open("/dev/null", O_RDONLY);
    if (devnull >= 0) {
        dup2(devnull, STDIN_FILENO);
        close(devnull);
    }
    int logfd = -1;
    if (log_path && log_path[0]) {
        logfd = open(log_path, O_WRONLY | O_CREAT | O_APPEND, 0600);
    }
    if (logfd < 0) logfd = open("/dev/null", O_WRONLY);
    if (logfd >= 0) {
        dup2(logfd, STDOUT_FILENO);
        dup2(logfd, STDERR_FILENO);
        close(logfd);
    }

    close_inherited_fds();

    const char *argv[12];
    int argc = 0;
    argv[argc++] = exe;
    argv[argc++] = "--daemon";
    if (sock_path && sock_path[0]) {
        argv[argc++] = "--sock";
        argv[argc++] = sock_path;
    }
    if (state_path && state_path[0]) {
        argv[argc++] = "--state";
        argv[argc++] = state_path;
    }
    if (started_by && started_by[0]) {
        argv[argc++] = "--started-by";
        argv[argc++] = started_by;
    }
    argv[argc] = NULL;

    execv(exe, (char *const *)argv);
    _exit(127);
}

// Only a launch with an explicitly reviewed project needs this handshake.
// Report chdir before publishing the pid or any pipes to the turn machinery.
static pid_t fork_in_project(const char *cwd) {
    int ready[2];
    if (!cwd || !cwd[0] || pipe(ready) != 0) return -1;
    pid_t pid = fork_for_exec();
    if (pid == 0) {
        close(ready[0]);
        char ok = chdir(cwd) == 0;
        ssize_t n;
        do { n = write(ready[1], &ok, 1); } while (n < 0 && errno == EINTR);
        close(ready[1]);
        if (n != 1 || !ok) _exit(126);
        return 0;
    }
    close(ready[1]);
    char ok = 0;
    if (pid > 0) {
        ssize_t n;
        do { n = read(ready[0], &ok, 1); } while (n < 0 && errno == EINTR);
        if (n != 1 || !ok) {
            while (waitpid(pid, NULL, 0) < 0 && errno == EINTR) {}
            pid = -1;
        }
    }
    close(ready[0]);
    return pid;
}

// Direct argv exec (NEVER shell concatenation!). Runs child in its own process group.
// Captures non-blocking stdout and stderr pipes separately so stderr never corrupts JSONL stdout.
static int32_t proc_spawn_impl(
    const char *const *argv,
    const char *cwd,
    int32_t *out_pid,
    int32_t *out_stdin_fd,
    int32_t *out_stdout_fd,
    int32_t *out_stderr_fd,
    bool require_cwd
) {
    if (!argv || !argv[0]) return -1;
    int in_pipe[2] = {-1, -1};
    int out_pipe[2] = {-1, -1};
    int err_pipe[2] = {-1, -1};
    if (out_stdin_fd && pipe(in_pipe) != 0) return -1;
    if (pipe(out_pipe) != 0) {
        if (in_pipe[0] >= 0) { close(in_pipe[0]); close(in_pipe[1]); }
        return -1;
    }
    if (pipe(err_pipe) != 0) {
        if (in_pipe[0] >= 0) { close(in_pipe[0]); close(in_pipe[1]); }
        close(out_pipe[0]);
        close(out_pipe[1]);
        return -1;
    }

    pid_t pid = require_cwd ? fork_in_project(cwd) : fork_for_exec();
    if (pid < 0) {
        if (in_pipe[0] >= 0) { close(in_pipe[0]); close(in_pipe[1]); }
        close(out_pipe[0]); close(out_pipe[1]);
        close(err_pipe[0]); close(err_pipe[1]);
        return -1;
    }
    if (pid == 0) {
        // Child: own process group so stop kills full subtree cleanly.
        setsid();

        if (in_pipe[0] >= 0) {
            // Interactive stdin (Claude stream-json control protocol answers).
            dup2(in_pipe[0], STDIN_FILENO);
            close(in_pipe[0]); close(in_pipe[1]);
        } else {
            int devnull = open("/dev/null", O_RDONLY);
            if (devnull >= 0) {
                dup2(devnull, STDIN_FILENO);
                close(devnull);
            }
        }
        dup2(out_pipe[1], STDOUT_FILENO);
        dup2(err_pipe[1], STDERR_FILENO);
        close(out_pipe[0]); close(out_pipe[1]);
        close(err_pipe[0]); close(err_pipe[1]);
        close_inherited_fds();

        if (!require_cwd && cwd && cwd[0]) (void)chdir(cwd); // historical fallback for other callers

        // Ensure standard Homebrew/user CLI paths are searchable in PATH even if GUI launched from Finder!
        const char *cur_path = getenv("PATH");
        char new_path[4096];
        const char *home = getenv("HOME");
        if (!home) home = "";
        snprintf(new_path, sizeof(new_path), "%s/.local/bin:%s/.bun/bin:%s/.nvm/current/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:%s",
                 home, home, home, cur_path ? cur_path : "");
        setenv("PATH", new_path, 1);

        // Skip Claude Code's background update/telemetry startup probes on headless turns (~220 ms faster first token).
        const char *bin_arg = argv[0];
        if (bin_arg && strcmp(bin_arg, "/usr/bin/env") == 0) {
            for (int ai = 1; argv[ai]; ai++) {
                if (strchr(argv[ai], '=') == NULL) {
                    bin_arg = argv[ai];
                    // /bin/sh -c <script> diri-wait-path <file> <dir> <agent>: waits for the
                    // login-shell PATH (cli_argv_wait_login_path in shell_env.odin).
                    if (strcmp(argv[ai], "/bin/sh") == 0) {
                        int k = 1;
                        while (k <= 6 && argv[ai + k]) k++;
                        if (k == 7 && strcmp(argv[ai + 3], "diri-wait-path") == 0) bin_arg = argv[ai + 6];
                    }
                    break;
                }
            }
        }
        if (bin_arg) {
            const char *base = strrchr(bin_arg, '/');
            base = base ? base + 1 : bin_arg;
            if (strcmp(base, "claude") == 0) {
                if (!getenv("CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC")) {
                    setenv("CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC", "1", 0);
                }
                if (!getenv("DISABLE_AUTOUPDATER")) {
                    setenv("DISABLE_AUTOUPDATER", "1", 0);
                }
            }
        }

        execvp(argv[0], (char *const *)argv);
        fprintf(stderr, "execvp(%s) failed: %s\n", argv[0], strerror(errno));
        _exit(127);
    }

    // Parent
    close(out_pipe[1]);
    close(err_pipe[1]);
    if (in_pipe[0] >= 0) {
        close(in_pipe[0]);
        int fi = fcntl(in_pipe[1], F_GETFL, 0);
        if (fi >= 0) fcntl(in_pipe[1], F_SETFL, fi | O_NONBLOCK);
        fcntl(in_pipe[1], F_SETFD, FD_CLOEXEC);
        if (out_stdin_fd) *out_stdin_fd = in_pipe[1];
    }

    int f1 = fcntl(out_pipe[0], F_GETFL, 0);
    if (f1 >= 0) fcntl(out_pipe[0], F_SETFL, f1 | O_NONBLOCK);
    fcntl(out_pipe[0], F_SETFD, FD_CLOEXEC);

    int f2 = fcntl(err_pipe[0], F_GETFL, 0);
    if (f2 >= 0) fcntl(err_pipe[0], F_SETFL, f2 | O_NONBLOCK);
    fcntl(err_pipe[0], F_SETFD, FD_CLOEXEC);

    if (out_pid) *out_pid = (int32_t)pid;
    if (out_stdout_fd) *out_stdout_fd = out_pipe[0];
    if (out_stderr_fd) *out_stderr_fd = err_pipe[0];
    return 0;
}

int32_t diri_proc_spawn_argv(
    const char *const *argv,
    const char *cwd,
    int32_t *out_pid,
    int32_t *out_stdout_fd,
    int32_t *out_stderr_fd
) {
    return proc_spawn_impl(argv, cwd, out_pid, NULL, out_stdout_fd, out_stderr_fd, false);
}

// Same as diri_proc_spawn_argv, plus a non-blocking write end of the child's stdin.
int32_t diri_proc_spawn_argv_stdin(
    const char *const *argv,
    const char *cwd,
    int32_t *out_pid,
    int32_t *out_stdin_fd,
    int32_t *out_stdout_fd,
    int32_t *out_stderr_fd
) {
    return proc_spawn_impl(argv, cwd, out_pid, out_stdin_fd, out_stdout_fd, out_stderr_fd, false);
}

int32_t diri_proc_spawn_in_project(const char *const *argv, const char *cwd,
                                   int32_t *pid, int32_t *in_fd, int32_t *out_fd, int32_t *err_fd) {
    return proc_spawn_impl(argv, cwd, pid, in_fd, out_fd, err_fd, true);
}

// Whether any child has exited and waits to be reaped (none is reaped here). macOS looks through all
// of a process's children for each waitpid, so asking about N agents one by one costs N squared.
int32_t diri_proc_any_exited(void) {
    siginfo_t si;
    memset(&si, 0, sizeof si);
    if (waitid(P_ALL, 0, &si, WEXITED | WNOHANG | WNOWAIT) != 0) return errno == ECHILD ? 0 : 1;
    return si.si_pid != 0;
}

// Returns 0 if still running, 1 if exited (out_exit_code populated), -1 on error.
int32_t diri_proc_wait_nonblock(int32_t pid, int32_t *out_exit_code) {
    if (pid <= 0) return -1;
    int status = 0;
    pid_t r = waitpid((pid_t)pid, &status, WNOHANG);
    if (r == 0) return 0;
    if (r < 0) return -1;
    if (out_exit_code) {
        if (WIFEXITED(status)) *out_exit_code = WEXITSTATUS(status);
        else if (WIFSIGNALED(status)) *out_exit_code = 128 + WTERMSIG(status);
        else *out_exit_code = 1;
    }
    return 1;
}

void diri_proc_kill_group(int32_t pid) {
    if (pid <= 0) return;
    kill(-(pid_t)pid, SIGTERM);
    kill((pid_t)pid, SIGTERM);
}

// Sends SIGTERM to a single local process only when it is owned by the current user,
// strictly refusing PID <= 1 and Diri's own PID. Returns 1 on success, 0 otherwise.
int32_t diri_proc_stop_owned(int32_t pid) {
    if (pid <= 1) return 0;
    pid_t self = getpid();
    if ((pid_t)pid == self) return 0;
    uid_t my_uid = getuid();
#ifdef __APPLE__
    struct proc_bsdinfo info;
    memset(&info, 0, sizeof(info));
    int got = proc_pidinfo((int)pid, PROC_PIDTBSDINFO, 0, &info, (int)sizeof(info));
    if (got != (int)sizeof(info)) return 0;
    if (info.pbi_uid != my_uid) return 0;
#else
    char pbuf[64];
    snprintf(pbuf, sizeof(pbuf), "/proc/%d", (int)pid);
    struct stat st;
    if (stat(pbuf, &st) != 0) return 0;
    if (st.st_uid != my_uid) return 0;
#endif
    return (kill((pid_t)pid, SIGTERM) == 0) ? 1 : 0;
}

// Atomic write (0600 + fsync + rename) so state.json is NEVER half-written even on power loss!
// 0, or why not: -2 when the disk has no room, -1 for anything else. `path` is untouched then.
static int32_t write_failed(int err) {
    return err == ENOSPC || err == EDQUOT ? -2 : -1;
}

int32_t diri_atomic_write_file(const char *path, const uint8_t *data, int32_t len) {
    if (!path || !path[0]) return -1;
    char tmp[4096];
    uint32_t nonce = g_atomic_nonce++;
    snprintf(tmp, sizeof(tmp), "%s.tmp.%d.%u", path, (int)getpid(), nonce);

    int fd = open(tmp, O_WRONLY | O_CREAT | O_TRUNC, 0600);
    if (fd < 0) return write_failed(errno);

    int err = 0;
    for (int32_t written = 0; !err && written < len;) {
        ssize_t n = write(fd, data + written, (size_t)(len - written));
        if (n > 0) written += (int32_t)n;
        else if (n == 0) err = ENOSPC;
        else if (errno != EINTR) err = errno;
    }
    // Some disks only find out here that the data has nowhere to go. Other errors: a filesystem
    // that can't fsync at all.
    if (!err && fsync(fd) != 0 && (errno == ENOSPC || errno == EDQUOT || errno == EIO)) err = errno;
    if (close(fd) != 0 && !err && errno != EINTR) err = errno;
    if (!err && rename(tmp, path) != 0) err = errno;
    if (!err) return 0;
    unlink(tmp);
    return write_failed(err);
}

// Parent-project discovery must not descend onto a network filesystem.
// Filesystem type is queried only by a background discovery/preview job.
bool diri_changes_local_dir(const char *path) {
    struct statfs fs;
    if (statfs(path, &fs) != 0) return false;
#ifdef __APPLE__
    return (fs.f_flags & MNT_LOCAL) != 0;
#else
    switch ((unsigned long)fs.f_type) {
    case NFS_SUPER_MAGIC:
    case 0xff534d42: // CIFS
    case 0xfe534d42: // SMB2
    case 0x9fa0:     // PROC_SUPER_MAGIC
    case 0x65735546: // FUSE, including SSHFS
    case 0x73757245: // CODA
    case 0x5346414f: // AFS
        return false;
    default:
        return true;
    }
#endif
}

// Bytes free next to `path`, or -1 when that can't be known.
int64_t diri_file_room(const char *path) {
    char dir[4096];
    if (!path || snprintf(dir, sizeof(dir), "%s", path) >= (int)sizeof(dir)) return -1;
    char *slash = strrchr(dir, '/');
    if (slash) *slash = 0;
    struct statvfs v;
    if (statvfs(slash ? (dir[0] ? dir : "/") : ".", &v) != 0) return -1;
    return (int64_t)v.f_bavail * (int64_t)v.f_frsize;
}

// ── Records at the end of a file (thread_journal.odin) ───────────────────────
//
// A write the disk cut short leaves a piece of a record. Left there, the next record would continue
// its line and both would be lost: the piece is taken back, or ended before the next record.

static _Atomic uint64_t g_torn[16]; // by fd; past 1024 the piece is only taken back

void diri_append_torn(int32_t fd, int32_t on) {
    if (fd < 0 || fd >= 1024) return;
    uint64_t bit = 1ULL << (fd % 64);
    if (on) g_torn[fd / 64] |= bit; else g_torn[fd / 64] &= ~bit;
}

// `data` ends with its newline. 0, -2 when the disk has no room, -1 for anything else.
static int32_t append_record(int32_t fd, const uint8_t *data, int32_t len);

// The app and the daemon both append. The lock keeps one from taking back a cut piece while the
// other writes after it. Given up after a few ms: a frozen process must not freeze the other.
int32_t diri_append_record(int32_t fd, const uint8_t *data, int32_t len) {
    if (fd < 0) return -1;
    int locked = 0;
    for (int i = 0; i < 50 && !(locked = flock(fd, LOCK_EX | LOCK_NB) == 0) && errno == EWOULDBLOCK; i++) usleep(100);
    int32_t rc = append_record(fd, data, len);
    if (locked) flock(fd, LOCK_UN);
    return rc;
}

static int32_t append_record(int32_t fd, const uint8_t *data, int32_t len) {
    if (fd < 1024 && (g_torn[fd / 64] >> (fd % 64) & 1)) {
        ssize_t n;
        do n = write(fd, "\n", 1); while (n < 0 && errno == EINTR);
        if (n != 1) return n < 0 ? write_failed(errno) : -2;
        diri_append_torn(fd, 0);
    }
    int32_t at = 0;
    while (at < len) {
        ssize_t n = write(fd, data + at, (size_t)(len - at));
        if (n > 0) { at += (int32_t)n; continue; }
        int err = n == 0 ? ENOSPC : errno;
        if (err == EINTR) continue;
        if (at > 0) {
            // Only when the piece is still the end of the file: the app and the daemon both append.
            struct stat st;
            off_t end = lseek(fd, 0, SEEK_CUR);
            if (end < at || fstat(fd, &st) != 0 || st.st_size != end || ftruncate(fd, end - at) != 0) diri_append_torn(fd, 1);
        }
        return write_failed(err);
    }
    return 0;
}

void diri_unlink_file(const char *path) {
    if (path && path[0]) unlink(path);
}

// diri_atomic_write_file, and the file it replaces stays as <path>.prev (a hard link: no copy).
// A power cut can leave the newest save empty or zeroed even after fsync (the drive's cache);
// the previous one was flushed long before, so store_open can fall back to it.
void diri_file_keep_prev(const char *path) {
    if (!path || !path[0]) return;
    char prev[4096];
    if (snprintf(prev, sizeof(prev), "%s.prev", path) >= (int)sizeof(prev)) return;
    struct stat st;
    // Only a file worth keeping: one that a crash already emptied would replace a good .prev.
    if (lstat(path, &st) != 0 || !S_ISREG(st.st_mode) || st.st_size == 0) return;
    // Linked first and moved into place: a full disk must not cost the one that is there.
    char next[4096];
    if (snprintf(next, sizeof(next), "%s.next", prev) >= (int)sizeof(next)) return;
    unlink(next);
    if (link(path, next) != 0) return;
    (void)rename(next, prev);
    unlink(next); // still there when both were the same file already
}

int32_t diri_atomic_write_file_keep_prev(const char *path, const uint8_t *data, int32_t len) {
    diri_file_keep_prev(path);
    return diri_atomic_write_file(path, data, len);
}

// One daemon per socket (daemon.odin: daemon_run). Takes an exclusive flock on `path`, waiting
// up to wait_ms. The kernel drops it however the holder ends (SIGKILL, crash, power cut), so a
// stale lock can't exist. Close-on-exec: agents must never inherit it. Returns the fd holding it,
// -1 when another process holds it, -2 when locking isn't possible here (start without it).
int32_t diri_lock_file_wait(const char *path, int32_t wait_ms) {
    if (!path || !path[0]) return -2;
    int fd = open(path, O_RDWR | O_CREAT | O_CLOEXEC, 0600);
    if (fd < 0) return -2;
    for (int32_t waited = 0;; waited += 50) {
        if (flock(fd, LOCK_EX | LOCK_NB) == 0) return fd;
        if (errno != EWOULDBLOCK && errno != EINTR) {
            close(fd);
            return -2;
        }
        if (waited >= wait_ms) break;
        usleep(50 * 1000);
    }
    close(fd);
    return -1;
}

// Non-blocking exclusive lock on a regular owner-only file (O_CLOEXEC, O_NOFOLLOW).
// Returns fd >= 0 on success, -1 if currently held, -2 on filesystem/symlink/permission error.
int32_t diri_lock_file_try(const char *path) {
    if (!path || !path[0]) return -2;
    int fd = open(path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0600);
    if (fd < 0) return -2;
    struct stat st;
    if (fstat(fd, &st) != 0 || !S_ISREG(st.st_mode)) {
        close(fd);
        return -2;
    }
    (void)fchmod(fd, 0600);
    if (flock(fd, LOCK_EX | LOCK_NB) == 0) return fd;
    int err = errno;
    close(fd);
    if (err == EWOULDBLOCK || err == EAGAIN || err == EINTR) return -1;
    return -2;
}

void diri_lock_file_release(int32_t fd) {
    if (fd < 0) return;
    (void)flock(fd, LOCK_UN);
    close(fd);
}

// Whether this machine has a way out to the internet. Asks the routing table, over IPv4 and IPv6,
// and sends nothing: connecting a UDP socket only picks a route.
int32_t diri_net_route(void) {
    struct sockaddr_in a4 = {.sin_family = AF_INET, .sin_port = htons(443)};
    struct sockaddr_in6 a6 = {.sin6_family = AF_INET6, .sin6_port = htons(443)};
    inet_pton(AF_INET, "1.1.1.1", &a4.sin_addr);
    inet_pton(AF_INET6, "2606:4700:4700::1111", &a6.sin6_addr);
    const struct { const struct sockaddr *to; socklen_t len; } ways[] = {{(struct sockaddr *)&a4, sizeof a4}, {(struct sockaddr *)&a6, sizeof a6}};
    for (int i = 0; i < 2; i++) {
        int fd = socket(ways[i].to->sa_family, SOCK_DGRAM, 0);
        if (fd < 0) continue;
        int ok = connect(fd, ways[i].to, ways[i].len) == 0;
        close(fd);
        if (ok) return 1;
    }
    return 0;
}

// A non-blocking descriptor that is readable once this machine's network has changed, -1 when there is
// none (remote_look.odin). Nothing runs while it doesn't: macOS says it through notifyd, Linux through netlink.
int32_t diri_net_watch(void) {
    int fd = -1;
#ifdef __APPLE__
    int token = 0;
    if (notify_register_file_descriptor("com.apple.system.config.network_change", &fd, 0, &token) != NOTIFY_STATUS_OK) return -1;
#else
    fd = socket(AF_NETLINK, SOCK_RAW | SOCK_CLOEXEC, NETLINK_ROUTE);
    if (fd < 0) return -1;
    struct sockaddr_nl a = {.nl_family = AF_NETLINK, .nl_groups = RTMGRP_IPV4_IFADDR | RTMGRP_IPV6_IFADDR};
    if (bind(fd, (struct sockaddr *)&a, sizeof a) != 0) { close(fd); return -1; }
#endif
    fcntl(fd, F_SETFD, FD_CLOEXEC);
    fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK);
    return fd;
}

static uint64_t net_mark(uint64_t h, const void *data, size_t n) { // FNV-1a
    for (size_t i = 0; i < n; i++) h = (h ^ ((const uint8_t *)data)[i]) * 1099511628211ULL;
    return h;
}

// One number for each address this machine can be reached at from another: not its own loopback, and
// not the link-local ones an interface gives itself with no network there. Returns how many.
int32_t diri_net_addrs(uint64_t *out, int32_t cap) {
    struct ifaddrs *list = NULL;
    if (getifaddrs(&list) != 0) return 0;
    int32_t n = 0;
    for (struct ifaddrs *i = list; i && n < cap; i = i->ifa_next) {
        if (!i->ifa_addr || !(i->ifa_flags & IFF_UP) || (i->ifa_flags & IFF_LOOPBACK)) continue;
        uint64_t h = net_mark(14695981039346656037ULL, i->ifa_name, strlen(i->ifa_name));
        if (i->ifa_addr->sa_family == AF_INET) {
            struct in_addr a = ((struct sockaddr_in *)(void *)i->ifa_addr)->sin_addr;
            if (a.s_addr == 0 || (ntohl(a.s_addr) >> 16) == 0xa9fe) continue; // 169.254.x.x
            out[n++] = net_mark(h, &a, sizeof a);
        } else if (i->ifa_addr->sa_family == AF_INET6) {
            struct in6_addr a = ((struct sockaddr_in6 *)(void *)i->ifa_addr)->sin6_addr;
            if (IN6_IS_ADDR_LINKLOCAL(&a) || IN6_IS_ADDR_UNSPECIFIED(&a)) continue;
            out[n++] = net_mark(h, &a, sizeof a);
        }
    }
    freeifaddrs(list);
    return n;
}

// 0 = the machine is up but nobody woke it: a Mac asleep on a desk wakes for a moment many times a
// night. 1 = somebody did, or there is no telling.
int32_t diri_person_awake(void) {
#ifdef __APPLE__
    uint64_t on = 0, off = 0;
    size_t n = sizeof on;
    if (sysctlbyname("kern.useractive_abs_time", &on, &n, NULL, 0) != 0) return 1;
    n = sizeof off;
    if (sysctlbyname("kern.userinactive_abs_time", &off, &n, NULL, 0) != 0) return 1;
    return on >= off;
#else
    return 1;
#endif
}

// Milliseconds the machine has been awake: stops while it sleeps (daemon_watchdog.odin).
int64_t diri_awake_ms(void) {
#ifdef __APPLE__
    return (int64_t)(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1000000ULL);
#else
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts); // Linux: excludes suspend
    return (int64_t)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
#endif
}

// When `pid` started, in microseconds since the epoch, or 0 when it isn't running (or isn't ours).
// With the pid it names one process: a pid can be reused, its start time can't.
int64_t diri_proc_start_us(int32_t pid) {
    if (pid <= 1) return 0;
#ifdef __APPLE__
    struct proc_bsdinfo info;
    memset(&info, 0, sizeof(info));
    if (proc_pidinfo((int)pid, PROC_PIDTBSDINFO, 0, &info, (int)sizeof(info)) != (int)sizeof(info)) return 0;
    if (info.pbi_uid != getuid()) return 0;
    return (int64_t)info.pbi_start_tvsec * 1000000 + (int64_t)info.pbi_start_tvusec;
#else
    char path[64];
    snprintf(path, sizeof(path), "/proc/%d/stat", (int)pid);
    struct stat st;
    if (stat(path, &st) != 0 || st.st_uid != getuid()) return 0;
    FILE *f = fopen(path, "r");
    if (!f) return 0;
    char buf[1024];
    size_t n = fread(buf, 1, sizeof(buf) - 1, f);
    fclose(f);
    buf[n] = 0;
    char *p = strrchr(buf, ')'); // comm may hold spaces and parens
    if (!p) return 0;
    // Field 22 (starttime, clock ticks since boot); p is at the end of field 2.
    unsigned long long start = 0;
    int field = 2;
    for (char *q = p + 1; *q && field < 22; q++) {
        if (*q == ' ') {
            field++;
            if (field == 22) start = strtoull(q + 1, NULL, 10);
        }
    }
    long hz = sysconf(_SC_CLK_TCK);
    if (start == 0 || hz <= 0) return 0;
    return (int64_t)(start * 1000000ULL / (unsigned long long)hz) + 1; // since boot: same pid + start = same process
#endif
}

// SIGKILL to a process group, then the process itself.
void diri_proc_kill_group_hard(int32_t pid) {
    if (pid <= 1) return;
    kill(-(pid_t)pid, SIGKILL);
    kill((pid_t)pid, SIGKILL);
}

int64_t diri_now_unix(void) {
    return (int64_t)time(NULL);
}

void diri_sleep_ms(int32_t ms) {
    if (ms > 0) usleep((useconds_t)ms * 1000);
}

// ── Native TUI Terminal Helpers ──────────────────────────────────────────────

int32_t diri_term_raw_enter(void) {
    if (!isatty(STDIN_FILENO)) return -1;
    if (tcgetattr(STDIN_FILENO, &g_saved_termios) != 0) return -1;
    struct termios raw = g_saved_termios;
    raw.c_iflag &= ~(tcflag_t)(BRKINT | ICRNL | INPCK | ISTRIP | IXON);
    raw.c_oflag &= ~(tcflag_t)(OPOST);
    raw.c_cflag |= (tcflag_t)(CS8);
    raw.c_lflag &= ~(tcflag_t)(ECHO | ICANON | IEXTEN | ISIG);
    raw.c_cc[VMIN] = 0;
    raw.c_cc[VTIME] = 0;
    if (tcsetattr(STDIN_FILENO, TCSAFLUSH, &raw) != 0) return -1;
    int flags = fcntl(STDIN_FILENO, F_GETFL, 0);
    if (flags >= 0) fcntl(STDIN_FILENO, F_SETFL, flags | O_NONBLOCK);
    g_raw_active = true;
    return 0;
}

void diri_term_raw_exit(void) {
    if (!g_raw_active) return;
    int flags = fcntl(STDIN_FILENO, F_GETFL, 0);
    if (flags >= 0) fcntl(STDIN_FILENO, F_SETFL, flags & ~O_NONBLOCK);
    tcsetattr(STDIN_FILENO, TCSAFLUSH, &g_saved_termios);
    g_raw_active = false;
}

void diri_term_size(int32_t *out_cols, int32_t *out_rows) {
    struct winsize ws;
    if (ioctl(STDOUT_FILENO, TIOCGWINSZ, &ws) == 0 && ws.ws_col > 0 && ws.ws_row > 0) {
        if (out_cols) *out_cols = (int32_t)ws.ws_col;
        if (out_rows) *out_rows = (int32_t)ws.ws_row;
    } else {
        if (out_cols) *out_cols = 100;
        if (out_rows) *out_rows = 32;
    }
}

// The character set a terminal's programs get when nothing else names one. An app opened from the
// Dock or Finder has no LANG, LC_ALL or LC_CTYPE, so a shell started from it runs in the "C" locale:
// zsh shows a typed "é" as <00e9>, ls prints "caf?.txt". Terminal.app and iTerm fill one in; so do we,
// but only the character set (LC_CTYPE), never the language, and only when none of the three is set.
// Chosen in the parent, before fork: newlocale may allocate. NULL = leave the environment alone.
static const char *pty_fallback_ctype(void) {
    const char *keys[] = {"LC_ALL", "LC_CTYPE", "LANG"};
    for (int i = 0; i < 3; i++) {
        const char *v = getenv(keys[i]);
        if (v && v[0]) return NULL;
    }
#if defined(__APPLE__)
    return "en_US.UTF-8"; // always installed; plain "UTF-8" breaks on Linux hosts reached over ssh (SendEnv LC_*)
#else
    static const char *names[] = {"C.UTF-8", "en_US.UTF-8"};
    for (int i = 0; i < 2; i++) {
        locale_t l = newlocale(LC_CTYPE_MASK, names[i], (locale_t)0);
        if (l) {
            freelocale(l);
            return names[i];
        }
    }
    return NULL; // none installed: setting one would only make every program warn about it
#endif
}

// ── Native macOS Interactive PTY Spawner (for TUI Agents & Shells!) ──────────
// Direct argv exec (NEVER shell concatenation!), proper setsid/TIOCSCTTY,
// xterm-256color + truecolor + CLAUDE_CODE_NO_FLICKER=1!
int32_t diri_pty_spawn(
    const char *const *argv,
    const char *cwd,
    int32_t cols,
    int32_t rows,
    int32_t *out_pid,
    int32_t *out_master_fd
) {
    if (!argv || !argv[0]) return -1;
    struct winsize ws;
    memset(&ws, 0, sizeof(ws));
    ws.ws_col = (unsigned short)(cols > 10 ? cols : 80);
    ws.ws_row = (unsigned short)(rows > 4 ? rows : 24);

    const char *ctype = pty_fallback_ctype();
    int master_fd = -1, slave_fd = -1;
    if (openpty(&master_fd, &slave_fd, NULL, NULL, &ws) != 0) {
        return -1;
    }

    pid_t pid = fork_for_exec();
    if (pid < 0) {
        close(master_fd);
        close(slave_fd);
        return -1;
    }

    if (pid == 0) {
        close(master_fd);
        setsid();
        ioctl(slave_fd, TIOCSCTTY, 0);
        dup2(slave_fd, STDIN_FILENO);
        dup2(slave_fd, STDOUT_FILENO);
        dup2(slave_fd, STDERR_FILENO);
        if (slave_fd > 2) close(slave_fd);
        close_inherited_fds();

        if (cwd && cwd[0]) {
            (void)chdir(cwd);
        }
        setenv("TERM", "xterm-256color", 1);
        setenv("COLORTERM", "truecolor", 1);
        setenv("TERM_PROGRAM", "Diri", 1);
        setenv("CLAUDE_CODE_NO_FLICKER", "1", 1);
        if (ctype) setenv("LC_CTYPE", ctype, 1);
        // Ensure Homebrew / user local bins are always in PATH for claude/codex/pi/agy/opencode
        const char *cur_path = getenv("PATH");
        char new_path[4096];
        const char *home = getenv("HOME");
        snprintf(new_path, sizeof(new_path), "%s/.local/bin:/opt/homebrew/bin:/usr/local/bin:%s",
                 home ? home : "", cur_path ? cur_path : "/usr/bin:/bin");
        setenv("PATH", new_path, 1);

        execvp(argv[0], (char *const *)argv);
        _exit(127);
    }

    close(slave_fd);
    int flags = fcntl(master_fd, F_GETFL, 0);
    if (flags >= 0) fcntl(master_fd, F_SETFL, flags | O_NONBLOCK);
    fcntl(master_fd, F_SETFD, FD_CLOEXEC);

    if (out_pid) *out_pid = (int32_t)pid;
    if (out_master_fd) *out_master_fd = master_fd;
    return 0;
}

int32_t diri_pty_resize(int32_t master_fd, int32_t cols, int32_t rows) {
    if (master_fd < 0 || cols < 4 || rows < 2) return -1;
    struct winsize ws;
    memset(&ws, 0, sizeof(ws));
    ws.ws_col = (unsigned short)cols;
    ws.ws_row = (unsigned short)rows;
    return ioctl(master_fd, TIOCSWINSZ, &ws);
}

// Inspects the live foreground process group running inside the PTY for real-time TUI agent recognition!
int32_t diri_pty_fg_process_name(int32_t master_fd, char *out_buf, int32_t cap) {
    if (master_fd < 0 || !out_buf || cap < 2) return 0;
    pid_t fg = tcgetpgrp(master_fd);
    if (fg <= 0) return 0;
    char name[256];
    memset(name, 0, sizeof(name));
#ifdef __APPLE__
    int n = proc_name((int)fg, name, (uint32_t)sizeof(name));
    if (n <= 0) return 0;
    // Also check full executable path when process name is a generic runtime like node/python/bun
    if (strcmp(name, "node") == 0 || strcmp(name, "bun") == 0 || strcmp(name, "python3") == 0) {
        char pathbuf[PROC_PIDPATHINFO_MAXSIZE];
        if (proc_pidpath((int)fg, pathbuf, sizeof(pathbuf)) > 0) {
            const char *base = strrchr(pathbuf, '/');
            if (base && base[1]) {
                strncpy(name, base + 1, sizeof(name) - 1);
            }
        }
    }
#else
    char path[64];
    snprintf(path, sizeof(path), "/proc/%d/comm", (int)fg);
    int fd = open(path, O_RDONLY | O_CLOEXEC);
    if (fd < 0) return 0;
    ssize_t n = read(fd, name, sizeof(name) - 1);
    close(fd);
    if (n <= 0) return 0;
    if (name[n - 1] == '\n') name[n - 1] = 0;
#endif
    size_t len = strlen(name);
    if ((int32_t)len >= cap) len = (size_t)(cap - 1);
    memcpy(out_buf, name, len);
    out_buf[len] = '\0';
    return (int32_t)len;
}

// Owner-only (0600) append-mode file for perf logs. Returns fd or -1.
int32_t diri_open_append_0600(const char *path) {
    if (!path) return -1;
    int fd = open(path, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0600);
    return fd < 0 ? -1 : (int32_t)fd;
}

// Local wall clock: out[0..6] = year, month, day, hour, minute, second, millisecond.
void diri_local_time(int32_t *out) {
    if (!out) return;
    struct timeval tv;
    gettimeofday(&tv, NULL);
    struct tm lt;
    time_t secs = tv.tv_sec;
    localtime_r(&secs, &lt);
    out[0] = lt.tm_year + 1900; out[1] = lt.tm_mon + 1; out[2] = lt.tm_mday;
    out[3] = lt.tm_hour; out[4] = lt.tm_min; out[5] = lt.tm_sec; out[6] = (int32_t)(tv.tv_usec / 1000);
}

// ── Daemon upgrade handoff (daemon_handoff.odin) ─────────────────────────────

#ifdef __APPLE__
#include <mach-o/loader.h>

// fork() runs libnotify's handler in the child. If another thread was inside libnotify's one-time
// setup at that moment (the first localtime() does it), the child inherits it half done and macOS
// kills it ("os_once_t is corrupt") before it can exec: an agent "stopped before it answered", a
// terminal that ends at once. So do that setup while the process still has one thread.
__attribute__((constructor)) static void notify_setup_before_threads(void) {
    (void)notify_is_valid_token(-1);
}

// LC_UUID of the running main executable as 32 hex chars. The linker writes a fresh one per link,
// so it identifies a build without any build-time stamping. Returns length or 0.
int32_t diri_build_uuid(char *out, int32_t cap) {
    if (!out || cap < 33) return 0;
    const struct mach_header_64 *h = (const struct mach_header_64 *)_dyld_get_image_header(0);
    if (!h || h->magic != MH_MAGIC_64) return 0;
    const uint8_t *p = (const uint8_t *)(h + 1);
    for (uint32_t i = 0; i < h->ncmds; i++) {
        const struct load_command *lc = (const struct load_command *)p;
        if (lc->cmd == LC_UUID) {
            const struct uuid_command *u = (const struct uuid_command *)p;
            static const char hex[] = "0123456789abcdef";
            for (int k = 0; k < 16; k++) {
                out[k * 2] = hex[u->uuid[k] >> 4];
                out[k * 2 + 1] = hex[u->uuid[k] & 15];
            }
            out[32] = '\0';
            return 32;
        }
        p += lc->cmdsize;
    }
    return 0;
}
#else
// The GNU build id of the running executable as hex, cut to 32 characters. The linker derives it
// from the contents (-Wl,--build-id), so it identifies a build like LC_UUID does on macOS.
static int build_id_seen(struct dl_phdr_info *info, size_t size, void *ctx) {
    (void)size;
    char *out = ctx;
    for (int i = 0; i < info->dlpi_phnum; i++) {
        if (info->dlpi_phdr[i].p_type != PT_NOTE) continue;
        const char *p = (const char *)(info->dlpi_addr + info->dlpi_phdr[i].p_vaddr), *end = p + info->dlpi_phdr[i].p_memsz;
        while (p + sizeof(ElfW(Nhdr)) < end) {
            const ElfW(Nhdr) *n = (const ElfW(Nhdr) *)(const void *)p;
            const char *name = p + sizeof(*n);
            const uint8_t *id = (const uint8_t *)name + ((n->n_namesz + 3u) & ~3u);
            if (n->n_type == NT_GNU_BUILD_ID && n->n_namesz == 4 && memcmp(name, "GNU", 4) == 0 && n->n_descsz >= 16) {
                for (int k = 0; k < 16; k++) snprintf(out + k * 2, 3, "%02x", id[k]);
                return 1;
            }
            p = (const char *)id + ((n->n_descsz + 3u) & ~3u);
        }
    }
    return 1; // the first object is the executable
}
int32_t diri_build_uuid(char *out, int32_t cap) {
    if (!out || cap < 33) return 0;
    out[0] = 0;
    dl_iterate_phdr(build_id_seen, out);
    return (int32_t)strlen(out);
}
#endif

// on != 0 sets FD_CLOEXEC, 0 clears it (so the descriptor survives the upgrade exec).
int32_t diri_fd_set_cloexec(int32_t fd, int32_t on) {
    if (fd < 0) return -1;
    int fl = fcntl(fd, F_GETFD, 0);
    if (fl < 0) return -1;
    fl = on ? (fl | FD_CLOEXEC) : (fl & ~FD_CLOEXEC);
    return fcntl(fd, F_SETFD, fl) == 0 ? 0 : -1;
}

int32_t diri_fd_valid(int32_t fd) {
    return fd >= 0 && fcntl(fd, F_GETFD, 0) >= 0 ? 1 : 0;
}

int32_t diri_path_executable(const char *path) {
    return path && path[0] && access(path, X_OK) == 0 ? 1 : 0;
}

// Replaces this process image. Only returns on failure (errno).
int32_t diri_exec_argv(const char *path, const char *const *argv) {
    if (!path || !argv) return EINVAL;
    execv(path, (char *const *)argv);
    return errno ? errno : -1;
}

int32_t diri_getpid(void) {
    return (int32_t)getpid();
}

// 1 if pid exists (signal 0), else 0.
int32_t diri_pid_alive(int32_t pid) {
    if (pid <= 0) return 0;
    return kill((pid_t)pid, 0) == 0 || errno == EPERM ? 1 : 0;
}

// ── Daemon life log (daemon_life.odin) ───────────────────────────────────────
// Every daemon log line starts with a local timestamp. The exit line for a fatal signal is written
// from the signal handler, so the timestamp is pure arithmetic on a UTC offset taken at start.

static int64_t g_dlife_tz_off = 0;          // seconds east of UTC
static char g_dlife_marker[1024];           // daemon.life; removed when an exit is logged
static char g_dlife_prefix[64];             // " diri daemon[<pid>]: "

static int dlife_put_num(char *b, int64_t v, int width) {
    for (int i = width - 1; i >= 0; i--) { b[i] = (char)('0' + (v % 10)); v /= 10; }
    return width;
}

// "YYYY-MM-DD HH:MM:SS.mmm" (23 bytes) for a UTC time in ms, shifted by `off` seconds.
static int dlife_fmt(char *b, int64_t ms, int64_t off) {
    int64_t s = ms / 1000 + off, msr = ms % 1000;
    int64_t days = s / 86400, sod = s % 86400;
    if (sod < 0) { sod += 86400; days -= 1; }
    // civil_from_days (H. Hinnant)
    int64_t z = days + 719468;
    int64_t era = (z >= 0 ? z : z - 146096) / 146097;
    int64_t doe = z - era * 146097;
    int64_t yoe = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365;
    int64_t y = yoe + era * 400;
    int64_t doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    int64_t mp = (5 * doy + 2) / 153;
    int64_t d = doy - (153 * mp + 2) / 5 + 1;
    int64_t m = mp < 10 ? mp + 3 : mp - 9;
    if (m <= 2) y += 1;
    int n = 0;
    n += dlife_put_num(b + n, y, 4); b[n++] = '-';
    n += dlife_put_num(b + n, m, 2); b[n++] = '-';
    n += dlife_put_num(b + n, d, 2); b[n++] = ' ';
    n += dlife_put_num(b + n, sod / 3600, 2); b[n++] = ':';
    n += dlife_put_num(b + n, (sod / 60) % 60, 2); b[n++] = ':';
    n += dlife_put_num(b + n, sod % 60, 2); b[n++] = '.';
    n += dlife_put_num(b + n, msr, 3);
    return n;
}

static int64_t dlife_now_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_REALTIME, &ts);
    return (int64_t)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
}

static int64_t dlife_local_off(void) {
    time_t now = time(NULL);
    struct tm lt;
    if (!localtime_r(&now, &lt)) return 0;
    return (int64_t)lt.tm_gmtoff;
}

// Local timestamp of now into buf (cap >= 24). Returns its length. Not for signal handlers.
int32_t diri_log_timestamp(char *buf, int32_t cap) {
    if (cap < 24) return 0;
    return dlife_fmt(buf, dlife_now_ms(), dlife_local_off());
}

// Formats a given unix time (seconds) as local time; for tests and the "started" field.
int32_t diri_log_format_time(int64_t unix_s, int64_t off_s, char *buf, int32_t cap) {
    if (cap < 24) return 0;
    return dlife_fmt(buf, unix_s * 1000, off_s);
}

static const char *dlife_sig_text(int sig) {
    switch (sig) {
    case SIGHUP:  return "signal 1 (SIGHUP, hangup)";
    case SIGINT:  return "signal 2 (SIGINT, interrupt)";
    case SIGQUIT: return "signal 3 (SIGQUIT)";
    case SIGILL:  return "signal 4 (SIGILL), crashed";
    case SIGTRAP: return "signal 5 (SIGTRAP), crashed (panic or assertion)";
    case SIGABRT: return "signal 6 (SIGABRT), crashed (abort)";
    case SIGFPE:  return "signal 8 (SIGFPE), crashed";
#ifdef __APPLE__
    case SIGBUS:  return "signal 10 (SIGBUS), crashed";
    case SIGSYS:  return "signal 12 (SIGSYS), crashed";
#else
    case SIGBUS:  return "signal 7 (SIGBUS), crashed";
    case SIGSYS:  return "signal 31 (SIGSYS), crashed";
#endif
    case SIGSEGV: return "signal 11 (SIGSEGV), crashed";
    case SIGXCPU: return "signal 24 (SIGXCPU, CPU limit)";
    case SIGXFSZ: return "signal 25 (SIGXFSZ, file size limit)";
    default:      return "signal";
    }
}

static void dlife_on_signal(int sig) {
    int saved = errno;
    char line[256];
    int n = dlife_fmt(line, dlife_now_ms(), g_dlife_tz_off);
    const char *parts[3] = {g_dlife_prefix, "exit: ", dlife_sig_text(sig)};
    for (int i = 0; i < 3; i++) {
        for (const char *p = parts[i]; *p && n < (int)sizeof(line) - 2; p++) line[n++] = *p;
    }
    line[n++] = '\n';
    ssize_t w = write(STDERR_FILENO, line, (size_t)n);
    (void)w;
    if (g_dlife_marker[0]) unlink(g_dlife_marker);
    signal(sig, SIG_DFL);
    errno = saved;
    // A fault re-executes the faulting instruction once the handler returns (so the crash report
    // keeps the real stack); anything else is raised again with the default action.
    if (sig != SIGSEGV && sig != SIGBUS && sig != SIGILL && sig != SIGFPE && sig != SIGTRAP) raise(sig);
}

// Arms the exit log: fatal signals write one timestamped "exit:" line and remove `marker`.
// Signals that are currently ignored (a detached daemon ignores SIGHUP) stay ignored. SIGTERM is
// left to the daemon's loop (dterm_daemon.odin), which saves and then logs its own exit.
void diri_daemon_life_arm(const char *marker_path, int32_t pid) {
    g_dlife_tz_off = dlife_local_off();
    snprintf(g_dlife_prefix, sizeof(g_dlife_prefix), " diri daemon[%d]: ", (int)pid);
    g_dlife_marker[0] = 0;
    if (marker_path && strlen(marker_path) < sizeof(g_dlife_marker)) strcpy(g_dlife_marker, marker_path);
    const int sigs[] = {SIGHUP, SIGINT, SIGQUIT, SIGILL, SIGTRAP, SIGABRT, SIGFPE, SIGBUS, SIGSEGV, SIGSYS, SIGXCPU, SIGXFSZ};
    for (size_t i = 0; i < sizeof(sigs) / sizeof(sigs[0]); i++) {
        struct sigaction cur;
        if (sigaction(sigs[i], NULL, &cur) == 0 && cur.sa_handler == SIG_IGN) continue;
        struct sigaction sa;
        memset(&sa, 0, sizeof(sa));
        sa.sa_handler = dlife_on_signal;
        sigemptyset(&sa.sa_mask);
        sa.sa_flags = SA_RESETHAND | SA_ONSTACK; // a stack overflow leaves no room on the thread's own
        sigaction(sigs[i], &sa, NULL);
    }
}

// ── Waking a host (remote_wake.odin) ─────────────────────────────────────────

static int udp_socket(int family) {
    int fd = socket(family, SOCK_DGRAM, 0);
    if (fd >= 0) fcntl(fd, F_SETFD, FD_CLOEXEC);
    return fd;
}

int32_t diri_udp_broadcast(const uint8_t *data, int32_t n, int32_t port) {
    if (!data || n <= 0 || port <= 0 || port > 65535) return 0;
    struct ifaddrs *list = NULL;
    if (getifaddrs(&list) != 0) return 0;
    int32_t sent = 0;
    for (struct ifaddrs *i = list; i; i = i->ifa_next) {
        if (!i->ifa_addr || i->ifa_addr->sa_family != AF_INET || !i->ifa_broadaddr || i->ifa_broadaddr->sa_family != AF_INET) continue;
        if (!(i->ifa_flags & IFF_UP) || !(i->ifa_flags & IFF_BROADCAST) || (i->ifa_flags & IFF_LOOPBACK)) continue;
        struct sockaddr_in from, to;
        memcpy(&from, i->ifa_addr, sizeof from);
        memcpy(&to, i->ifa_broadaddr, sizeof to);
        if (to.sin_addr.s_addr == 0) continue;
        int fd = udp_socket(AF_INET);
        if (fd < 0) break;
        int on = 1;
        setsockopt(fd, SOL_SOCKET, SO_BROADCAST, &on, sizeof on);
        from.sin_port = 0;
        to.sin_port = htons((uint16_t)port);
        // From this network's own address, so it leaves by this network whatever the default route is.
        if (bind(fd, (struct sockaddr *)&from, sizeof from) == 0 &&
            sendto(fd, data, (size_t)n, 0, (struct sockaddr *)&to, sizeof to) == n) sent++;
        close(fd);
    }
    freeifaddrs(list);
    return sent;
}

int32_t diri_host_ip4(const char *host, char *out, int32_t cap) {
    if (!host || !host[0] || !out || cap <= 1) return 0;
    struct in_addr direct;
    if (inet_pton(AF_INET, host, &direct) == 1) {
        const char *s = inet_ntop(AF_INET, &direct, out, (socklen_t)cap);
        return s ? (int32_t)strlen(s) : 0;
    }
    struct addrinfo want = {.ai_family = AF_INET, .ai_socktype = SOCK_STREAM}, *found = NULL;
    if (getaddrinfo(host, NULL, &want, &found) != 0) return 0;
    const char *s = inet_ntop(AF_INET, &((struct sockaddr_in *)(void *)found->ai_addr)->sin_addr, out, (socklen_t)cap);
    freeaddrinfo(found);
    return s ? (int32_t)strlen(s) : 0;
}

int32_t diri_udp_send(const char *host, int32_t port, const uint8_t *data, int32_t n) {
    if (!host || !host[0] || !data || n <= 0 || port <= 0 || port > 65535) return -2;
    // Fast path for numeric IPv4 / IPv6 literals: avoids getaddrinfo/mDNS resolver overhead.
    struct in_addr v4;
    if (inet_pton(AF_INET, host, &v4) == 1) {
        int s = udp_socket(AF_INET);
        if (s == -1) return -2;
        int on = 1;
        setsockopt(s, SOL_SOCKET, SO_BROADCAST, (const void *)&on, sizeof on);
        struct sockaddr_in to = {.sin_family = AF_INET, .sin_port = htons((uint16_t)port), .sin_addr = v4};
        int32_t r = sendto(s, (const void *)data, (size_t)n, 0, (struct sockaddr *)&to, sizeof to) == n ? 0 : -2;
        close(s);
        return r;
    }
    struct in6_addr v6;
    if (inet_pton(AF_INET6, host, &v6) == 1) {
        int s = udp_socket(AF_INET6);
        if (s == -1) return -2;
        struct sockaddr_in6 to = {.sin6_family = AF_INET6, .sin6_port = htons((uint16_t)port), .sin6_addr = v6};
        int32_t r = sendto(s, (const void *)data, (size_t)n, 0, (struct sockaddr *)&to, sizeof to) == n ? 0 : -2;
        close(s);
        return r;
    }
    char service[8];
    snprintf(service, sizeof service, "%d", port);
    struct addrinfo want = {.ai_family = AF_UNSPEC, .ai_socktype = SOCK_DGRAM}, *found = NULL;
    if (getaddrinfo(host, service, &want, &found) != 0) return -1;
    int32_t r = -2;
    int s4 = -1, s6 = -1;
    for (struct addrinfo *a = found; a; a = a->ai_next) { // every address: which one answers can't be known
        int s = -1;
        if (a->ai_family == AF_INET) {
            if (s4 < 0) {
                s4 = udp_socket(AF_INET);
                int on = 1; // the address may be a network's broadcast address
                if (s4 >= 0) setsockopt(s4, SOL_SOCKET, SO_BROADCAST, (const void *)&on, sizeof on);
            }
            s = s4;
        } else if (a->ai_family == AF_INET6) {
            if (s6 < 0) s6 = udp_socket(AF_INET6);
            s = s6;
        } else {
            s = udp_socket(a->ai_family);
        }
        if (s == -1) continue;
        if (sendto(s, (const void *)data, (size_t)n, 0, a->ai_addr, a->ai_addrlen) == n) r = 0;
        if (s != s4 && s != s6) close(s);
    }
    if (s4 >= 0) close(s4);
    if (s6 >= 0) close(s6);
    freeaddrinfo(found);
    return r;
}

// ── Per-session process tree resource sampler (proc_resources.odin) ──────────

#ifdef __APPLE__
static uint64_t proc_mach_to_ns(uint64_t ticks) {
    static mach_timebase_info_data_t tb = {0, 0};
    if (tb.denom == 0) mach_timebase_info(&tb);
    if (tb.denom == 0) return ticks;
    __uint128_t v = (__uint128_t)ticks * (__uint128_t)tb.numer;
    return (uint64_t)(v / (__uint128_t)tb.denom);
}

static bool proc_sample_one_apple(pid_t pid, uint64_t *out_rss, uint64_t *out_cpu_ns) {
    uint64_t rss = 0;
    uint64_t cpu_ns = 0;
    bool ok = false;
    struct rusage_info_v4 ri;
    if (proc_pid_rusage(pid, RUSAGE_INFO_V4, (rusage_info_t *)&ri) == 0) {
        ok = true;
        if (ri.ri_phys_footprint > 0) rss = (uint64_t)ri.ri_phys_footprint;
    }
    struct proc_taskinfo ti;
    if (proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &ti, (int)sizeof(ti)) == (int)sizeof(ti)) {
        ok = true;
        if (rss == 0) rss = (uint64_t)ti.pti_resident_size;
        cpu_ns = proc_mach_to_ns((uint64_t)ti.pti_total_user + (uint64_t)ti.pti_total_system);
    }
    if (out_rss) *out_rss = rss;
    if (out_cpu_ns) *out_cpu_ns = cpu_ns;
    return ok;
}
#endif

typedef struct {
    pid_t pid;
    pid_t ppid;
#ifndef __APPLE__
    uint64_t rss_bytes;
    uint64_t cpu_ns;
#endif
} DiriTreeProcNode;

int32_t diri_proc_tree_sample(
    const int32_t *root_pids,
    int32_t count,
    uint64_t *out_rss_bytes,
    uint64_t *out_cpu_ns,
    int32_t *out_proc_count
) {
    if (!root_pids || count <= 0) return 0;
    for (int32_t i = 0; i < count; i++) {
        if (out_rss_bytes) out_rss_bytes[i] = 0;
        if (out_cpu_ns) out_cpu_ns[i] = 0;
        if (out_proc_count) out_proc_count[i] = 0;
    }

    uid_t my_uid = getuid();
#ifdef __APPLE__
    int bytes = proc_listpids(PROC_ALL_PIDS, 0, NULL, 0);
    if (bytes <= 0) {
        int32_t alive = 0;
        for (int32_t r = 0; r < count; r++) {
            if (root_pids[r] <= 1) continue;
            uint64_t rss = 0, cpu = 0;
            if (proc_sample_one_apple((pid_t)root_pids[r], &rss, &cpu)) {
                if (out_rss_bytes) out_rss_bytes[r] = rss;
                if (out_cpu_ns) out_cpu_ns[r] = cpu;
                if (out_proc_count) out_proc_count[r] = 1;
                alive++;
            }
        }
        return alive;
    }
    int cap = (bytes / (int)sizeof(pid_t)) + 64;
    pid_t *pids = (pid_t *)calloc((size_t)cap, sizeof(pid_t));
    if (!pids) return 0;
    int got = proc_listpids(PROC_ALL_PIDS, 0, pids, cap * (int)sizeof(pid_t));
    int npids = got > 0 ? (got / (int)sizeof(pid_t)) : 0;

    DiriTreeProcNode *nodes = (DiriTreeProcNode *)calloc((size_t)(npids > 0 ? npids : 1), sizeof(DiriTreeProcNode));
    uint8_t *visited = (uint8_t *)calloc((size_t)(npids > 0 ? npids : 1), sizeof(uint8_t));
    pid_t *queue = (pid_t *)calloc((size_t)(npids > 0 ? npids + 1 : 2), sizeof(pid_t));
    if (!nodes || !visited || !queue) {
        free(pids); free(nodes); free(visited); free(queue);
        return 0;
    }

    int nn = 0;
    for (int i = 0; i < npids; i++) {
        pid_t p = pids[i];
        if (p <= 1) continue;
        struct proc_bsdinfo bi;
        if (proc_pidinfo(p, PROC_PIDTBSDINFO, 0, &bi, (int)sizeof(bi)) != (int)sizeof(bi)) continue;
        if (bi.pbi_uid != my_uid) continue;
        nodes[nn].pid = p;
        nodes[nn].ppid = (pid_t)bi.pbi_ppid;
        nn++;
    }

    int32_t alive_roots = 0;
    for (int32_t r = 0; r < count; r++) {
        pid_t root = (pid_t)root_pids[r];
        if (root <= 1) continue;
        memset(visited, 0, (size_t)nn);
        int qh = 0, qt = 0;
        queue[qt++] = root;
        for (int i = 0; i < nn; i++) {
            if (nodes[i].pid == root) { visited[i] = 1; break; }
        }
        uint64_t sum_rss = 0, sum_cpu = 0;
        int32_t nprocs = 0;
        while (qh < qt) {
            pid_t cur = queue[qh++];
            uint64_t rss = 0, cpu = 0;
            if (proc_sample_one_apple(cur, &rss, &cpu)) {
                sum_rss += rss;
                sum_cpu += cpu;
                nprocs++;
            }
            for (int i = 0; i < nn; i++) {
                if (!visited[i] && nodes[i].ppid == cur && qt < npids + 1) {
                    visited[i] = 1;
                    queue[qt++] = nodes[i].pid;
                }
            }
        }
        if (out_rss_bytes) out_rss_bytes[r] = sum_rss;
        if (out_cpu_ns) out_cpu_ns[r] = sum_cpu;
        if (out_proc_count) out_proc_count[r] = nprocs;
        if (nprocs > 0) alive_roots++;
    }

    free(pids);
    free(nodes);
    free(visited);
    free(queue);
    return alive_roots;
#else
    DIR *dir = opendir("/proc");
    if (!dir) return 0;
    long clk_tck = sysconf(_SC_CLK_TCK);
    if (clk_tck <= 0) clk_tck = 100;
    long page_size = sysconf(_SC_PAGESIZE);
    if (page_size <= 0) page_size = 4096;

    int cap = 256;
    int nn = 0;
    DiriTreeProcNode *nodes = (DiriTreeProcNode *)calloc((size_t)cap, sizeof(DiriTreeProcNode));
    if (!nodes) { closedir(dir); return 0; }

    struct dirent *ent;
    while ((ent = readdir(dir)) != NULL) {
        if (ent->d_name[0] < '0' || ent->d_name[0] > '9') continue;
        char *endp = NULL;
        long pid_l = strtol(ent->d_name, &endp, 10);
        if (!endp || *endp != '\0' || pid_l <= 1) continue;
        char ppath[64];
        snprintf(ppath, sizeof ppath, "/proc/%ld", pid_l);
        struct stat st;
        if (stat(ppath, &st) != 0 || st.st_uid != my_uid) continue;
        char spath[80];
        snprintf(spath, sizeof spath, "/proc/%ld/stat", pid_l);
        FILE *fp = fopen(spath, "r");
        if (!fp) continue;
        char buf[1024];
        size_t nr = fread(buf, 1, sizeof(buf) - 1, fp);
        fclose(fp);
        if (nr == 0) continue;
        buf[nr] = '\0';
        char *rp = strrchr(buf, ')');
        if (!rp || rp[1] != ' ') continue;
        // Fields after ") ": state(3) ppid(4) pgrp(5) sess(6) tty(7) tpgid(8) flags(9)
        // minflt(10) cminflt(11) majflt(12) cmajflt(13) utime(14) stime(15)
        // cutime(16) cstime(17) prio(18) nice(19) nthreads(20) itreal(21) starttime(22) vsize(23) rss(24)
        char state_c = 0;
        long ppid_l = 0, rss_pages = 0;
        unsigned long long utime = 0, stime = 0;
        unsigned long long skip_u = 0;
        long skip_l = 0;
        int matched = sscanf(rp + 2,
            "%c %ld %ld %ld %ld %ld %llu %llu %llu %llu %llu %llu %llu %ld %ld %ld %ld %ld %ld %llu %llu %ld",
            &state_c, &ppid_l, &skip_l, &skip_l, &skip_l, &skip_l,
            &skip_u, &skip_u, &skip_u, &skip_u, &skip_u,
            &utime, &stime,
            &skip_l, &skip_l, &skip_l, &skip_l, &skip_l, &skip_l,
            &skip_u, &skip_u, &rss_pages);
        if (matched < 22) continue;
        if (nn >= cap) {
            int ncap = cap * 2;
            DiriTreeProcNode *grown = (DiriTreeProcNode *)realloc(nodes, (size_t)ncap * sizeof(DiriTreeProcNode));
            if (!grown) break;
            nodes = grown;
            cap = ncap;
        }
        nodes[nn].pid = (pid_t)pid_l;
        nodes[nn].ppid = (pid_t)ppid_l;
        nodes[nn].rss_bytes = rss_pages > 0 ? (uint64_t)rss_pages * (uint64_t)page_size : 0;
        nodes[nn].cpu_ns = ((uint64_t)(utime + stime) * 1000000000ULL) / (uint64_t)clk_tck;
        nn++;
    }
    closedir(dir);

    uint8_t *visited = (uint8_t *)calloc((size_t)(nn > 0 ? nn : 1), sizeof(uint8_t));
    int *queue = (int *)calloc((size_t)(nn > 0 ? nn + 1 : 2), sizeof(int));
    if (!visited || !queue) {
        free(nodes); free(visited); free(queue);
        return 0;
    }

    int32_t alive_roots = 0;
    for (int32_t r = 0; r < count; r++) {
        pid_t root = (pid_t)root_pids[r];
        if (root <= 1) continue;
        memset(visited, 0, (size_t)nn);
        int root_idx = -1;
        for (int i = 0; i < nn; i++) {
            if (nodes[i].pid == root) { root_idx = i; break; }
        }
        if (root_idx < 0) continue;
        int qh = 0, qt = 0;
        visited[root_idx] = 1;
        queue[qt++] = root_idx;
        uint64_t sum_rss = 0, sum_cpu = 0;
        int32_t nprocs = 0;
        while (qh < qt) {
            int idx = queue[qh++];
            sum_rss += nodes[idx].rss_bytes;
            sum_cpu += nodes[idx].cpu_ns;
            nprocs++;
            pid_t cur = nodes[idx].pid;
            for (int i = 0; i < nn; i++) {
                if (!visited[i] && nodes[i].ppid == cur && qt < nn + 1) {
                    visited[i] = 1;
                    queue[qt++] = i;
                }
            }
        }
        if (out_rss_bytes) out_rss_bytes[r] = sum_rss;
        if (out_cpu_ns) out_cpu_ns[r] = sum_cpu;
        if (out_proc_count) out_proc_count[r] = nprocs;
        if (nprocs > 0) alive_roots++;
    }
    free(nodes);
    free(visited);
    free(queue);
    return alive_roots;
#endif
}

// Non-blocking bounded TCP reachability probe for `diri doctor` (MCP URLs). Zero data sent.
int32_t diri_tcp_probe(const char *host, int32_t port, int32_t timeout_ms) {
    if (!host || !host[0] || port <= 0 || port > 65535) return 0;
    if (timeout_ms <= 0) timeout_ms = 1000;
    char svc[16];
    snprintf(svc, sizeof svc, "%d", port);
    struct addrinfo hint;
    memset(&hint, 0, sizeof hint);
    hint.ai_family = AF_UNSPEC;
    hint.ai_socktype = SOCK_STREAM;
    struct addrinfo *res = NULL;
    if (getaddrinfo(host, svc, &hint, &res) != 0 || !res) return 0;
    int32_t ok = 0;
    for (struct addrinfo *a = res; a && !ok; a = a->ai_next) {
        int s = socket(a->ai_family, a->ai_socktype, a->ai_protocol);
        if (s < 0) continue;
        set_nonblock_nosigpipe(s);
        int rc = connect(s, a->ai_addr, a->ai_addrlen);
        if (rc == 0) {
            ok = 1;
        } else if (errno == EINPROGRESS) {
            struct pollfd pfd = { .fd = s, .events = POLLOUT };
            if (poll(&pfd, 1, timeout_ms) > 0 && (pfd.revents & (POLLOUT | POLLERR | POLLHUP))) {
                int so_err = 0;
                socklen_t slen = (socklen_t)sizeof(so_err);
                if (getsockopt(s, SOL_SOCKET, SO_ERROR, &so_err, &slen) == 0 && so_err == 0) ok = 1;
            }
        }
        close(s);
    }
    freeaddrinfo(res);
    return ok;
}

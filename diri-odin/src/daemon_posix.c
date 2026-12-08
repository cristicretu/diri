#include <errno.h>
#include <fcntl.h>
#include <libproc.h>
#include <mach-o/dyld.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <sys/types.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <termios.h>
#include <time.h>
#include <unistd.h>
#include <util.h>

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
    uint32_t size = (uint32_t)cap;
    if (_NSGetExecutablePath(out_buf, &size) != 0) {
        return 0;
    }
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
    int one = 1;
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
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
static pthread_t g_rs_target;
static struct timespec g_rs_deadline;

static void rs_urg(int sig) { (void)sig; }

static bool rs_before(const struct timespec *a, const struct timespec *b) {
    return a->tv_sec < b->tv_sec || (a->tv_sec == b->tv_sec && a->tv_nsec < b->tv_nsec);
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
            pthread_kill(g_rs_target, SIGURG);
            g_rs_armed = false;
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
    g_rs_deadline.tv_nsec += (long)wait_ms * 1000000L;
    while (g_rs_deadline.tv_nsec >= 1000000000L) {
        g_rs_deadline.tv_sec += 1;
        g_rs_deadline.tv_nsec -= 1000000000L;
    }
    g_rs_target = pthread_self();
    g_rs_armed = true;
    if (g_rs_waiting_idle) pthread_cond_signal(&g_rs_cv);
    pthread_mutex_unlock(&g_rs_mu);
    ssize_t n = read(fd, buf, (size_t)cap);
    int e = errno;
    pthread_mutex_lock(&g_rs_mu);
    g_rs_armed = false;
    pthread_mutex_unlock(&g_rs_mu);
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

// Closes every descriptor above stderr in a freshly forked child. A descriptor another thread
// created between its open and its FD_CLOEXEC (pipes, PTY masters, sockets) is otherwise inherited
// by the child for its whole life, and a pipe or PTY then never reports EOF to its reader.
// The old loop stopped at fd 63, so anything above that leaked into every agent.
static void close_inherited_fds(void) {
    int top = getdtablesize();
    if (top < 64) top = 64;
    if (top > 65536) top = 65536;
    for (int fd = 3; fd < top; fd++) close(fd);
}

// Spawns a detached double-forked daemon running `<self> --daemon [--sock <sock> --state <state>]`.
// Returns 0 if spawned, -1 on error.
int32_t diri_spawn_detached_daemon(const char *log_path, const char *sock_path, const char *state_path) {
    char exe[4096];
    if (diri_exe_path(exe, (int32_t)sizeof(exe)) <= 0) return -1;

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

    const char *argv[8];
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
    argv[argc] = NULL;

    execv(exe, (char *const *)argv);
    _exit(127);
}

// Direct argv exec (NEVER shell concatenation!). Runs child in its own process group.
// Captures non-blocking stdout and stderr pipes separately so stderr never corrupts JSONL stdout.
static int32_t proc_spawn_impl(
    const char *const *argv,
    const char *cwd,
    int32_t *out_pid,
    int32_t *out_stdin_fd,
    int32_t *out_stdout_fd,
    int32_t *out_stderr_fd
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

    pid_t pid = fork();
    if (pid < 0) {
        if (in_pipe[0] >= 0) { close(in_pipe[0]); close(in_pipe[1]); }
        close(out_pipe[0]); close(out_pipe[1]);
        close(err_pipe[0]); close(err_pipe[1]);
        return -1;
    }
    if (pid == 0) {
        // Child: own process group so stop kills full subtree cleanly.
        setsid();
        signal(SIGPIPE, SIG_DFL);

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

        if (cwd && cwd[0]) {
            if (chdir(cwd) != 0) {
                // Keep inherited cwd if target directory vanished
            }
        }

        // Ensure standard Homebrew/user CLI paths are searchable in PATH even if GUI launched from Finder!
        const char *cur_path = getenv("PATH");
        char new_path[4096];
        const char *home = getenv("HOME");
        if (!home) home = "";
        snprintf(new_path, sizeof(new_path), "%s/.local/bin:%s/.bun/bin:%s/.nvm/current/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:%s",
                 home, home, home, cur_path ? cur_path : "");
        setenv("PATH", new_path, 1);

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
    return proc_spawn_impl(argv, cwd, out_pid, NULL, out_stdout_fd, out_stderr_fd);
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
    return proc_spawn_impl(argv, cwd, out_pid, out_stdin_fd, out_stdout_fd, out_stderr_fd);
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

// Atomic write (0600 + fsync + rename) so state.json is NEVER half-written even on power loss!
int32_t diri_atomic_write_file(const char *path, const uint8_t *data, int32_t len) {
    if (!path || !path[0]) return -1;
    char tmp[4096];
    uint32_t nonce = g_atomic_nonce++;
    snprintf(tmp, sizeof(tmp), "%s.tmp.%d.%u", path, (int)getpid(), nonce);

    int fd = open(tmp, O_WRONLY | O_CREAT | O_TRUNC, 0600);
    if (fd < 0) return -1;

    int32_t written = 0;
    while (written < len) {
        ssize_t n = write(fd, data + written, (size_t)(len - written));
        if (n < 0) {
            if (errno == EINTR) continue;
            close(fd);
            unlink(tmp);
            return -1;
        }
        written += (int32_t)n;
    }
    fsync(fd);
    close(fd);

    if (rename(tmp, path) != 0) {
        unlink(tmp);
        return -1;
    }
    return 0;
}

void diri_unlink_file(const char *path) {
    if (path && path[0]) unlink(path);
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
    raw.c_iflag &= ~(unsigned long)(BRKINT | ICRNL | INPCK | ISTRIP | IXON);
    raw.c_oflag &= ~(unsigned long)(OPOST);
    raw.c_cflag |= (unsigned long)(CS8);
    raw.c_lflag &= ~(unsigned long)(ECHO | ICANON | IEXTEN | ISIG);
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

    int master_fd = -1, slave_fd = -1;
    if (openpty(&master_fd, &slave_fd, NULL, NULL, &ws) != 0) {
        return -1;
    }

    pid_t pid = fork();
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

#include <mach-o/loader.h>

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

// Closes a plugin's own process (plugin_host.odin) off before any of the plugin's code runs, and ends
// it when that code holds the processor for too long.
//
//   macOS    the system sandbox with nothing allowed: no files, no network, no other processes
//   Linux    a list of the system calls the engine needs; none of them opens a file or a connection
//   Windows  no child processes, no generated code, and low integrity, so it can't change the
//            person's files. It could still read them, and use the network, if the engine
//            itself were broken into.

#if defined(_WIN32)
#undef _WIN32_WINNT
#define _WIN32_WINNT 0x0A00
#define NTDDI_VERSION 0x0A000005
#endif
#include <stdint.h>
#include <string.h>

#define EXIT_TOO_LONG 71 // PLUGIN_EXIT_TOO_LONG in plugin_proc.odin

int32_t diri_plugin_lock_down(void);
uint64_t diri_plugin_cpu_ns(void);
void diri_plugin_cpu_limit(uint32_t ms);
int32_t diri_plugin_exit_too_long(void) { return EXIT_TOO_LONG; }

#if defined(_WIN32)

#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <sddl.h>

static uint64_t cpu_100ns(void) {
    FILETIME made, ended, kernel, user;
    if (!GetProcessTimes(GetCurrentProcess(), &made, &ended, &kernel, &user)) return 0;
    return (((uint64_t)kernel.dwHighDateTime << 32) | kernel.dwLowDateTime) + (((uint64_t)user.dwHighDateTime << 32) | user.dwLowDateTime);
}

uint64_t diri_plugin_cpu_ns(void) { return cpu_100ns() * 100; }

static HANDLE g_wake;
static volatile LONG64 g_limit_at; // process time in 100 ns; 0: no limit now

static DWORD WINAPI watch(LPVOID unused) {
    (void)unused;
    for (;;) {
        LONG64 at = InterlockedCompareExchange64(&g_limit_at, 0, 0);
        if (at == 0) {
            WaitForSingleObject(g_wake, INFINITE);
            continue;
        }
        LONG64 left = at - (LONG64)cpu_100ns();
        if (left <= 0) {
            if (InterlockedCompareExchange64(&g_limit_at, 0, 0) == at) TerminateProcess(GetCurrentProcess(), EXIT_TOO_LONG);
            continue;
        }
        WaitForSingleObject(g_wake, (DWORD)(left / 10000) + 1); // one busy thread can't get there sooner
    }
    return 0;
}

void diri_plugin_cpu_limit(uint32_t ms) {
    InterlockedExchange64(&g_limit_at, ms ? (LONG64)cpu_100ns() + (LONG64)ms * 10000 : 0);
    if (ms) SetEvent(g_wake);
}

int32_t diri_plugin_lock_down(void) {
    g_wake = CreateEventW(NULL, FALSE, FALSE, NULL);
    HANDLE th = g_wake ? CreateThread(NULL, 64 * 1024, watch, NULL, 0, NULL) : NULL;
    if (!th) return 0;
    CloseHandle(th);

    PROCESS_MITIGATION_DYNAMIC_CODE_POLICY code = {0};
    code.ProhibitDynamicCode = 1;
    PROCESS_MITIGATION_CHILD_PROCESS_POLICY child = {0};
    child.NoChildProcessCreation = 1;
    PROCESS_MITIGATION_IMAGE_LOAD_POLICY image = {0};
    image.NoRemoteImages = 1;
    image.NoLowMandatoryLabelImages = 1;
    PROCESS_MITIGATION_EXTENSION_POINT_DISABLE_POLICY ext = {0};
    ext.DisableExtensionPoints = 1;
    if (!SetProcessMitigationPolicy(ProcessDynamicCodePolicy, &code, sizeof code)) return 0;
    if (!SetProcessMitigationPolicy(ProcessChildProcessPolicy, &child, sizeof child)) return 0;
    if (!SetProcessMitigationPolicy(ProcessImageLoadPolicy, &image, sizeof image)) return 0;
    if (!SetProcessMitigationPolicy(ProcessExtensionPointDisablePolicy, &ext, sizeof ext)) return 0;

    HANDLE token;
    if (!OpenProcessToken(GetCurrentProcess(), TOKEN_QUERY | TOKEN_ADJUST_DEFAULT | TOKEN_ADJUST_PRIVILEGES, &token)) return 0;
    AdjustTokenPrivileges(token, TRUE, NULL, 0, NULL, NULL);
    PSID low = NULL;
    int32_t ok = 0;
    if (ConvertStringSidToSidW(L"S-1-16-4096", &low)) {
        DWORD sid_len = GetLengthSid(low);
        if (sid_len > 0 && sid_len <= SECURITY_MAX_SID_SIZE) {
            union {
                TOKEN_MANDATORY_LABEL label;
                uint8_t bytes[sizeof(TOKEN_MANDATORY_LABEL) + SECURITY_MAX_SID_SIZE];
            } buf;
            memcpy(buf.bytes + sizeof(TOKEN_MANDATORY_LABEL), low, sid_len);
            buf.label.Label.Sid = (PSID)(buf.bytes + sizeof(TOKEN_MANDATORY_LABEL));
            buf.label.Label.Attributes = SE_GROUP_INTEGRITY;
            ok = SetTokenInformation(token, TokenIntegrityLevel, &buf.label, (DWORD)sizeof(TOKEN_MANDATORY_LABEL) + sid_len) != 0;
        }
        LocalFree(low);
    }
    CloseHandle(token);
    return ok;
}

#else

#include <errno.h>
#include <signal.h>
#include <string.h>
#include <sys/resource.h>
#include <sys/time.h>
#include <time.h>
#include <unistd.h>

uint64_t diri_plugin_cpu_ns(void) {
    struct timespec ts;
    clock_gettime(CLOCK_THREAD_CPUTIME_ID, &ts);
    return (uint64_t)ts.tv_sec * 1000000000ull + (uint64_t)ts.tv_nsec;
}

static uint64_t limit_at; // atomic: the processor time this process may have used by then, in ns; 0: no limit

static uint64_t process_cpu_ns(void) {
    struct timespec ts;
    clock_gettime(CLOCK_PROCESS_CPUTIME_ID, &ts);
    return (uint64_t)ts.tv_sec * 1000000000ull + (uint64_t)ts.tv_nsec;
}

static void signal_in(uint64_t ns) { // 0: not at all
    uint64_t us = ns ? ns / 1000 + 1 : 0;
    struct itimerval t = {{0, 0}, {(time_t)(us / 1000000), (suseconds_t)(us % 1000000)}};
    setitimer(ITIMER_PROF, &t, NULL);
}

// The signal can come early: macOS also sends it when one thread turns the timer off while another is
// being charged for its time. So what was really used decides, and the timer is set again for the rest.
static void time_is_up(int sig) {
    (void)sig;
    int err = errno;
    uint64_t at = __atomic_load_n(&limit_at, __ATOMIC_SEQ_CST);
    if (at) {
        uint64_t now = process_cpu_ns();
        if (now >= at) _exit(EXIT_TOO_LONG);
        signal_in(at - now);
    }
    errno = err;
}

// The system counts processor time, not the clock: a Mac that slept through a frame didn't take long.
void diri_plugin_cpu_limit(uint32_t ms) {
    uint64_t ns = (uint64_t)ms * 1000000ull;
    __atomic_store_n(&limit_at, ms ? process_cpu_ns() + ns : 0, __ATOMIC_SEQ_CST);
    signal_in(ns);
}

// The system's time zone, read while its file can still be opened: later it would be UTC.
static void keep_time_zone(void) {
    time_t now = time(NULL);
    struct tm t;
    tzset();
    localtime_r(&now, &t);
}

static void quiet_exit(void) {
    struct sigaction sa;
    memset(&sa, 0, sizeof sa);
    sa.sa_handler = time_is_up;
    sa.sa_flags = SA_RESTART;
    sigaction(SIGPROF, &sa, NULL);
    struct rlimit none = {0, 0};
    setrlimit(RLIMIT_CORE, &none);
}

#if defined(__APPLE__)

#include <sandbox.h>

int32_t diri_plugin_lock_down(void) {
    quiet_exit();
    keep_time_zone();
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    char *err = NULL;
    int failed = sandbox_init("(version 1)(deny default)", 0, &err);
    if (err) sandbox_free_error(err);
#pragma clang diagnostic pop
    return failed == 0;
}

#elif defined(__linux__)

#include <errno.h>
#include <linux/audit.h>
#include <linux/filter.h>
#include <linux/seccomp.h>
#include <stddef.h>
#include <sys/mman.h>
#include <sys/prctl.h>
#include <sys/syscall.h>

#if defined(__x86_64__)
#define THIS_ARCH AUDIT_ARCH_X86_64
#elif defined(__aarch64__)
#define THIS_ARCH AUDIT_ARCH_AARCH64
#endif
#ifndef SECCOMP_RET_KILL_PROCESS
#define SECCOMP_RET_KILL_PROCESS 0x80000000U
#endif
#ifndef SECCOMP_FILTER_FLAG_TSYNC
#define SECCOMP_FILTER_FLAG_TSYNC 1
#endif

#define LOAD(field) BPF_STMT(BPF_LD | BPF_W | BPF_ABS, offsetof(struct seccomp_data, field))
#define ALLOW BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_ALLOW)
#define REFUSE BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_ERRNO | EPERM)
#define CALL(nr) BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, __NR_##nr, 0, 1), ALLOW
// Memory, but never memory that can run.
#define NO_EXEC(nr) BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, __NR_##nr, 0, 4), LOAD(args[2]), \
    BPF_JUMP(BPF_JMP | BPF_JSET | BPF_K, PROT_EXEC, 0, 1), REFUSE, ALLOW

int32_t diri_plugin_lock_down(void) {
    quiet_exit();
    keep_time_zone();
#ifdef THIS_ARCH
    // Whatever Diri had open came along (posix_spawn has no "close the rest" here).
    if (syscall(436 /* close_range */, 3u, ~0u, 0u) != 0)
        for (int fd = 3; fd < 65536; fd++) close(fd);
    struct sock_filter list[] = {
        LOAD(arch),
        BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, THIS_ARCH, 1, 0),
        BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_KILL_PROCESS),
        LOAD(nr),
        CALL(read), CALL(write), CALL(close), CALL(futex), CALL(exit), CALL(exit_group),
        CALL(munmap), CALL(mremap), CALL(madvise), CALL(brk),
        CALL(clock_gettime), CALL(gettimeofday), CALL(clock_nanosleep), CALL(nanosleep), CALL(setitimer),
        CALL(rt_sigreturn), CALL(rt_sigprocmask), CALL(restart_syscall), CALL(sched_yield), CALL(getrandom), CALL(getpid), CALL(gettid),
#ifdef __NR_futex_waitv
        CALL(futex_waitv),
#endif
#ifdef __NR_rseq
        CALL(rseq),
#endif
        NO_EXEC(mmap), NO_EXEC(mprotect),
        REFUSE,
    };
    struct sock_fprog prog = {(unsigned short)(sizeof list / sizeof list[0]), list};
    prctl(PR_SET_DUMPABLE, 0);
    if (prctl(PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0) != 0) return 0;
    // TSYNC: the thread that reads the socket is under it too.
    return syscall(__NR_seccomp, SECCOMP_SET_MODE_FILTER, SECCOMP_FILTER_FLAG_TSYNC, &prog) == 0;
#else
    return 0;
#endif
}

#else
#error "no plugin sandbox for this system"
#endif
#endif

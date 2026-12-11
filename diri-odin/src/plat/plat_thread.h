// Threads, locks and signals for the Linux and Windows halves: pthreads, or the Win32 calls of the
// same shape.
#ifndef DIRI_PLAT_THREAD_H
#define DIRI_PLAT_THREAD_H

#ifdef _WIN32
#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#include <winsock2.h>
#include <windows.h>
typedef SRWLOCK plat_mutex;
typedef CONDITION_VARIABLE plat_cond;
#define PLAT_MUTEX_INIT SRWLOCK_INIT
#define PLAT_COND_INIT CONDITION_VARIABLE_INIT
static inline void plat_lock(plat_mutex *m) { AcquireSRWLockExclusive(m); }
static inline void plat_unlock(plat_mutex *m) { ReleaseSRWLockExclusive(m); }
static inline void plat_signal(plat_cond *c) { WakeConditionVariable(c); }
static inline bool plat_wait(plat_cond *c, plat_mutex *m, int32_t ms) { return SleepConditionVariableSRW(c, m, ms < 0 ? INFINITE : (DWORD)ms, 0) != 0; }
#define PLAT_THREAD_FN DWORD WINAPI
#define PLAT_THREAD_END 0
static inline bool plat_thread(LPTHREAD_START_ROUTINE fn, void *arg) {
    HANDLE h = CreateThread(NULL, 4u << 20, fn, arg, STACK_SIZE_PARAM_IS_A_RESERVATION, NULL);
    if (h) CloseHandle(h);
    return h != NULL;
}
#else
#include <pthread.h>
#include <time.h>
typedef pthread_mutex_t plat_mutex;
typedef pthread_cond_t plat_cond;
#define PLAT_MUTEX_INIT PTHREAD_MUTEX_INITIALIZER
#define PLAT_COND_INIT PTHREAD_COND_INITIALIZER
static inline void plat_lock(plat_mutex *m) { pthread_mutex_lock(m); }
static inline void plat_unlock(plat_mutex *m) { pthread_mutex_unlock(m); }
static inline void plat_signal(plat_cond *c) { pthread_cond_signal(c); }
static inline bool plat_wait(plat_cond *c, plat_mutex *m, int32_t ms) {
    if (ms < 0) { pthread_cond_wait(c, m); return true; }
    struct timespec t;
    clock_gettime(CLOCK_REALTIME, &t);
    t.tv_sec += ms / 1000;
    t.tv_nsec += (long)(ms % 1000) * 1000000L;
    if (t.tv_nsec >= 1000000000L) { t.tv_sec++; t.tv_nsec -= 1000000000L; }
    return pthread_cond_timedwait(c, m, &t) == 0;
}
#define PLAT_THREAD_FN void *
#define PLAT_THREAD_END NULL
static inline bool plat_thread(void *(*fn)(void *), void *arg) {
    pthread_attr_t a;
    pthread_t t;
    pthread_attr_init(&a);
    pthread_attr_setdetachstate(&a, PTHREAD_CREATE_DETACHED);
    pthread_attr_setstacksize(&a, 4u << 20); // reserved, not used, until a worker needs it
    int r = pthread_create(&t, &a, fn, arg);
    pthread_attr_destroy(&a);
    return r == 0;
}
#endif
#endif

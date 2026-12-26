// The damage watcher's Screen Recording check, with a fake permission: nothing is captured, no
// window opens. Compiles the shim into itself so it can reach the watcher's slots.
//
//   clang -O2 -fobjc-arc tests/damage_access_test.m build/macos_cua_{skylight,overlay,rim}.o ...
//   (tests/damage_access_test.sh does it)

#import <CoreGraphics/CoreGraphics.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <unistd.h>

static atomic_bool g_granted;
static atomic_int g_step_asks, g_queue_asks;
static bool fake_preflight(void) {
    if (pthread_main_np()) atomic_fetch_add(&g_step_asks, 1);
    else atomic_fetch_add(&g_queue_asks, 1);
    usleep(13 * 1000); // what macOS takes before the first capture
    return atomic_load(&g_granted);
}
#define CGPreflightScreenCaptureAccess fake_preflight
#include "../shims/macos_cua_shim.m"

static int g_failed;
#define CHECK(c) do { if (!(c)) { g_failed++; printf("FAIL line %d: %s\n", __LINE__, #c); } } while (0)

static void drain(void) { cua_damage_ensure_queues(); dispatch_sync(g_damage_ctrl_q, ^{}); }

// A watcher as it looks once its stream delivered a frame, without a stream.
static void live_slot(uint32_t wid) {
    pthread_mutex_lock(&g_damage_mu);
    CuaDamageSlot *s = &g_damage_slots[0];
    memset(s, 0, sizeof(*s));
    s->active = s->stream_ready = s->has_baseline = true;
    s->window_id = wid;
    s->generation = ++g_damage_next_gen;
    s->latest_digest = 1;
    s->last_activity_ms = cua_damage_now_ms();
    pthread_mutex_unlock(&g_damage_mu);
}

int main(void) {
    // Denied: the step does not wait for the answer, and no stream survives it.
    CuaDamageStats st;
    int64_t t = cua_damage_now_ms();
    (void)cua_hal_damage_warm(41);
    CHECK(cua_hal_damage_arm(41) == 0);
    CHECK(cua_hal_damage_wait(41, 0, 50) == CUA_DAMAGE_UNAVAILABLE);
    printf("denied: warm + arm + wait took %lld ms\n", (long long)(cua_damage_now_ms() - t));
    CHECK(g_step_asks == 0);
    drain();
    CHECK(!g_damage_slots[0].active);
    CHECK(!cua_hal_damage_warm(41)); // known now
    CHECK(!g_damage_slots[0].active);

    // Granted, stream running: a step asks nothing on its own thread.
    atomic_store(&g_granted, true);
    live_slot(42);
#ifdef HAS_ACCESS_CACHE
    atomic_store(&g_damage_access, 1);
    atomic_store(&g_damage_access_ms, cua_damage_now_ms());
#endif
    g_step_asks = 0;
    t = cua_damage_now_ms();
    CHECK(cua_hal_damage_warm(42));
    uint64_t tok = cua_hal_damage_arm(42);
    CHECK(tok != 0);
    CHECK(cua_hal_damage_wait(42, tok, 20) == CUA_DAMAGE_TIMEOUT);
    printf("granted: warm + arm + 20 ms wait took %lld ms\n", (long long)(cua_damage_now_ms() - t));
    CHECK(g_step_asks == 0);

#ifdef HAS_ACCESS_CACHE
    // Taken away while the stream runs: the next step finds out, its wait ends early and the
    // stream is stopped.
    atomic_store(&g_granted, false);
    atomic_store(&g_damage_access_ms, cua_damage_now_ms() - CUA_DAMAGE_ACCESS_RECHECK_MS);
    tok = cua_hal_damage_arm(42);
    t = cua_damage_now_ms();
    CHECK(cua_hal_damage_wait(42, tok, 2000) == CUA_DAMAGE_UNAVAILABLE);
    CHECK(cua_damage_now_ms() - t < 1000);
    CHECK(!g_damage_slots[0].active);
    CHECK(!cua_hal_damage_warm(42));
    CHECK(cua_hal_damage_arm(42) == 0);

    // Granted later: noticed after the re-check, without starting anything here.
    atomic_store(&g_granted, true);
    atomic_store(&g_damage_access_ms, cua_damage_now_ms() - CUA_DAMAGE_ACCESS_RECHECK_MS);
    CHECK(!cua_damage_access());
    drain();
    CHECK(cua_damage_access());

    // Shutdown drains an in-flight SCStream start -> stop handoff synchronously before returning,
    // refusing new warm/arm calls while draining so replayd cannot receive a start mid-disconnect.
    pthread_mutex_lock(&g_damage_mu);
    g_damage_inflight_starts = 1;
    pthread_mutex_unlock(&g_damage_mu);

    static atomic_bool handoff_done;
    static atomic_bool warm_rejected_while_draining;
    atomic_store(&handoff_done, false);
    atomic_store(&warm_rejected_while_draining, false);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        usleep(40 * 1000);
        // Confirm warm/arm refuse new streams while shutdown is draining.
        if (!cua_hal_damage_warm(99) && cua_hal_damage_arm(99) == 0) {
            atomic_store(&warm_rejected_while_draining, true);
        }
        // Atomic handoff: start finishes and immediately initiates stop (no transient 0).
        pthread_mutex_lock(&g_damage_mu);
        g_damage_inflight_stops += 1;
        g_damage_inflight_starts -= 1;
        pthread_cond_broadcast(&g_damage_cond);
        pthread_mutex_unlock(&g_damage_mu);

        usleep(40 * 1000);
        atomic_store(&handoff_done, true);
        pthread_mutex_lock(&g_damage_mu);
        g_damage_inflight_stops -= 1;
        pthread_cond_broadcast(&g_damage_cond);
        pthread_mutex_unlock(&g_damage_mu);
    });

    t = cua_damage_now_ms();
    cua_hal_damage_shutdown();
    int64_t drain_ms = cua_damage_now_ms() - t;
    printf("shutdown drain across start->stop handoff took %lld ms\n", (long long)drain_ms);
    CHECK(atomic_load(&handoff_done));
    CHECK(atomic_load(&warm_rejected_while_draining));
    CHECK(drain_ms >= 70);
    CHECK(g_damage_inflight_starts == 0 && g_damage_inflight_stops == 0);
    // Reusable after non-exit shutdown.
    live_slot(43);
    CHECK(cua_hal_damage_warm(43));
    cua_hal_damage_shutdown();
    CHECK(!g_damage_slots[0].active);
#endif
    CHECK(g_step_asks == 0);
    printf(g_failed ? "%d failed\n" : "ok\n", g_failed);
    return g_failed != 0;
}

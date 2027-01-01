// How loud a sound is along its length, for the player to draw (audio_player.odin). Read once for each
// file, away from the main thread, and kept for the last few. Included by the one file of each system that
// can decode sound: audio_bridge.m, plat_media.c. It gives `wave_read` and `wave_later`.
#pragma once
#include <math.h>
#include <pthread.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>

#define WAVE_N 192 // AUD_WAVE_N (audio_player.odin)
#define WAVES 64

// Loudness of every 10 ms, as it is decoded.
typedef struct {
    float *v;
    size_t n, cap;
    double sum;
    uint32_t k, per; // samples taken of this stretch, samples in one
    uint64_t total;
} Wave_In;

static bool wave_read(const char *path, Wave_In *in, double *rate); // mono 16-bit samples into wave_take
static void wave_later(const char *path, uint64_t key);             // calls wave_job on another thread
extern void diri_os_request_render(void);

static bool wave_take(Wave_In *in, const int16_t *s, size_t n) {
    in->total += n;
    for (size_t i = 0; i < n; i++) {
        in->sum += (double)s[i] * s[i];
        if (++in->k < in->per) continue;
        if (in->n == in->cap) {
            size_t cap = in->cap ? in->cap * 2 : 4096;
            float *v = realloc(in->v, cap * sizeof *v);
            if (!v) return false;
            in->v = v;
            in->cap = cap;
        }
        in->v[in->n++] = (float)(in->sum / in->k);
        in->sum = 0;
        in->k = 0;
    }
    return true;
}

typedef struct {
    uint64_t key, used;
    int32_t state; // 0: being read, 1: there, -1: no sound in it that can be read
    double ms;
    uint8_t v[WAVE_N];
} Wave;
static Wave g_waves[WAVES];
static uint64_t g_waves_used;
static pthread_mutex_t g_waves_mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_mutex_t g_waves_one = PTHREAD_MUTEX_INITIALIZER; // one file at a time

// A file written again under the same name is another sound. 0: not there.
static uint64_t wave_key(const char *path) {
    struct stat st;
    if (stat(path, &st) != 0 || !S_ISREG(st.st_mode)) return 0;
#ifdef __APPLE__
    struct timespec at = st.st_mtimespec;
#else
    struct timespec at = st.st_mtim;
#endif
    uint64_t h = 0xcbf29ce484222325ULL;
    for (const char *s = path; *s; s++) h = (h ^ (uint8_t)*s) * 0x100000001b3ULL;
    uint64_t of[3] = {(uint64_t)st.st_size, (uint64_t)at.tv_sec, (uint64_t)at.tv_nsec};
    for (int i = 0; i < 3; i++) h = (h ^ of[i] ^ h >> 29) * 0x100000001b3ULL;
    return h | 1;
}

// Which file this is: a name written again is another one. 0: there is none.
uint64_t diri_os_afile_id(const char *path) { return path && path[0] ? wave_key(path) : 0; }

// `key`: the file as it was when this was asked for. One that is being written has changed by now and was
// asked for again: that one is read, and this one is over.
static void wave_job(const char *path, uint64_t key) {
    pthread_mutex_lock(&g_waves_one);
    Wave_In in = {0};
    double rate = 0;
    bool ok = key == wave_key(path) && wave_read(path, &in, &rate) && in.total > 0 && rate > 0;
    if (ok && in.n == 0) ok = wave_take(&in, (int16_t[1]){0}, 1); // shorter than 10 ms
    uint8_t v[WAVE_N] = {0};
    if (ok && in.n > 0) {
        float level[WAVE_N], top = 0;
        for (size_t i = 0; i < WAVE_N; i++) {
            size_t a = i * in.n / WAVE_N, b = (i + 1) * in.n / WAVE_N;
            if (b <= a) b = a + 1;
            double sum = 0;
            for (size_t k = a; k < b; k++) sum += in.v[k];
            level[i] = sqrtf((float)(sum / (double)(b - a)));
            top = fmaxf(top, level[i]);
        }
        // Against its own loudest part, and quiet speech still shows. Under 1 step of 16 bits it is silence.
        if (top > 1) for (size_t i = 0; i < WAVE_N; i++) v[i] = (uint8_t)lroundf(255 * powf(level[i] / top, 0.75f));
    }
    free(in.v);
    pthread_mutex_lock(&g_waves_mu);
    for (int i = 0; i < WAVES; i++) {
        Wave *w = &g_waves[i];
        if (w->key != key || w->state != 0) continue;
        w->state = ok ? 1 : -1;
        w->ms = ok ? (double)in.total * 1000 / rate : 0;
        memcpy(w->v, v, sizeof v);
    }
    pthread_mutex_unlock(&g_waves_mu);
    pthread_mutex_unlock(&g_waves_one);
    diri_os_request_render();
}

// 1: `out` (WAVE_N levels) and the length are there. 0: it is being read. -1: there is no such file, or
// no sound in it that can be read.
int32_t diri_os_afile_wave(const char *path, uint8_t *out, double *ms) {
    if (ms) *ms = 0;
    uint64_t key = path && path[0] ? wave_key(path) : 0;
    if (!key) return -1;
    bool start = false;
    int32_t state = 0;
    pthread_mutex_lock(&g_waves_mu);
    Wave *w = NULL, *old = NULL;
    for (int i = 0; i < WAVES && !w; i++) {
        if (g_waves[i].key == key) w = &g_waves[i];
        else if ((g_waves[i].key == 0 || g_waves[i].state != 0) && (!old || g_waves[i].used < old->used)) old = &g_waves[i];
    }
    if (!w && old) {
        *old = (Wave){.key = key};
        w = old;
        start = true;
    }
    if (w) {
        w->used = ++g_waves_used;
        state = w->state;
        if (state == 1) {
            if (out) memcpy(out, w->v, WAVE_N);
            if (ms) *ms = w->ms;
        }
    }
    pthread_mutex_unlock(&g_waves_mu);
    if (start) wave_later(path, key);
    return state;
}

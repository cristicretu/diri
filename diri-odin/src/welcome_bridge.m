// Welcome to Diri (welcome*.odin): the system's Reduce Motion setting and playing the intro's
// sound and the welcome's UI sounds. The sounds are synthesized in welcome_intro.odin and
// welcome_sounds.odin; this mixes them on a single lock-free AVAudioSourceNode with per-sample
// gain smoothing, cold-start silence pre-roll, route-change recovery, and idle auto-stop.
#import <Cocoa/Cocoa.h>
#import <AVFoundation/AVFoundation.h>
#include <dlfcn.h>
#include <math.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

static void *welcome_avfoundation_handle(void) {
    static void *h = NULL;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        h = dlopen("/System/Library/Frameworks/AVFoundation.framework/AVFoundation", RTLD_LAZY | RTLD_GLOBAL);
        (void)dlopen("/System/Library/Frameworks/AVFAudio.framework/AVFAudio", RTLD_LAZY | RTLD_GLOBAL);
    });
    return h;
}

static NSString *welcome_av_cfg_change_name(void) {
    void *h = welcome_avfoundation_handle();
    if (h) {
        NSString * const *sym = (NSString * const *)dlsym(RTLD_DEFAULT, "AVAudioEngineConfigurationChangeNotification");
        if (sym && *sym) return *sym;
    }
    return @"AVAudioEngineConfigurationChangeNotification";
}

void diri_os_request_render(void);
bool diri_os_alerts_live(void);

// Read every frame (working marks), so it is kept and refreshed when the setting changes; the change
// also asks for a frame, since a window whose marks run in Core Animation draws none on its own.
bool diri_os_reduce_motion(void) {
    static bool on;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSWorkspace *ws = [NSWorkspace sharedWorkspace];
        on = ws.accessibilityDisplayShouldReduceMotion;
        [ws.notificationCenter addObserverForName:NSWorkspaceAccessibilityDisplayOptionsDidChangeNotification
                                           object:nil
                                            queue:[NSOperationQueue mainQueue]
                                       usingBlock:^(NSNotification *n) {
            (void)n;
            on = [[NSWorkspace sharedWorkspace] accessibilityDisplayShouldReduceMotion];
            diri_os_request_render();
        }];
    });
    return on;
}

// Unified lock-free welcome mixer: slots 0..1 for the intro (so a new start can crossfade out a
// prior one cleanly), slots 2..9 for overlapping UI SFX. All volume changes, mutes, and stops ramp
// smoothly per-sample on the audio thread so Core Audio never sees a hard step or zipper crackle.
enum {
    WL_INTRO_SLOTS = 2,
    WL_SFX_SLOTS   = 8,
    WL_VOICES      = WL_INTRO_SLOTS + WL_SFX_SLOTS,
};

enum {
    WL_V_FREE    = 0,
    WL_V_PLAYING = 1,
    WL_V_DONE    = 2,
};

typedef struct {
    _Atomic int   state;
    _Atomic bool  stop_req;
    _Atomic float target_gain;
    float        *l;
    float        *r;
    int           frames;
    int           pos;
    float         cur_gain;
    uint64_t      seq;
} WlVoice;

static WlVoice            g_wl_voices[WL_VOICES];
static _Atomic int        g_wl_preroll;
static _Atomic bool       g_wl_any_active;
static uint64_t           g_wl_seq;
static uint64_t           g_wl_gen;
static AVAudioEngine     *g_wl_engine;
static AVAudioSourceNode *g_wl_src;
static AVAudioFormat     *g_wl_fmt;
static id                 g_wl_cfg_observer;

static inline float wl_clamp01(float v) {
    if (!isfinite(v) || v < 0.0f) return 0.0f;
    if (v > 1.0f) return 1.0f;
    return v;
}

// Transparent below 0.90, smooth tanh knee above 0.90 so overlapping chimes never hard-clip.
static inline float wl_soft_limit(float x) {
    float ax = fabsf(x);
    if (ax <= 0.90f) return x;
    float excess = (ax - 0.90f) / 0.10f;
    float limited = 0.90f + 0.09f * tanhf(excess);
    return x < 0.0f ? -limited : limited;
}

static void wl_reclaim_done_voices(void) {
    for (int i = 0; i < WL_VOICES; i++) {
        WlVoice *v = &g_wl_voices[i];
        if (atomic_load_explicit(&v->state, memory_order_acquire) == WL_V_DONE) {
            free(v->l);
            free(v->r);
            v->l = NULL;
            v->r = NULL;
            v->frames = 0;
            v->pos = 0;
            atomic_store_explicit(&v->state, WL_V_FREE, memory_order_release);
        }
    }
}

static void wl_force_clear_all_voices(void) {
    // Only call when the audio render thread is guaranteed stopped (or in offline tests).
    for (int i = 0; i < WL_VOICES; i++) {
        WlVoice *v = &g_wl_voices[i];
        free(v->l);
        free(v->r);
        v->l = NULL;
        v->r = NULL;
        v->frames = 0;
        v->pos = 0;
        v->cur_gain = 0.0f;
        v->seq = 0;
        atomic_store_explicit(&v->stop_req, false, memory_order_relaxed);
        atomic_store_explicit(&v->target_gain, 0.0f, memory_order_relaxed);
        atomic_store_explicit(&v->state, WL_V_FREE, memory_order_release);
    }
    atomic_store_explicit(&g_wl_preroll, 0, memory_order_release);
    atomic_store_explicit(&g_wl_any_active, false, memory_order_release);
}

static void wl_engine_reset(void) {
    @try {
        if (g_wl_cfg_observer) {
            [[NSNotificationCenter defaultCenter] removeObserver:g_wl_cfg_observer];
            g_wl_cfg_observer = nil;
        }
        if (g_wl_engine) {
            [g_wl_engine stop];
        }
    } @catch (NSException *ex) {
        (void)ex;
    }
    g_wl_src = nil;
    g_wl_engine = nil;
    g_wl_fmt = nil;
    wl_force_clear_all_voices();
}

// Real-time audio mixer callback: zero locks, zero allocations, zero ObjC calls.
// Returns true if any non-zero sample was written into out_l / out_r.
static bool wl_mix_render(float *out_l, float *out_r, int frames, double rate) {
    if (frames <= 0) return false;
    memset(out_l, 0, (size_t)frames * sizeof(float));
    memset(out_r, 0, (size_t)frames * sizeof(float));

    int offset = 0;
    int pre = atomic_load_explicit(&g_wl_preroll, memory_order_acquire);
    if (pre > 0) {
        int consume = pre < frames ? pre : frames;
        atomic_store_explicit(&g_wl_preroll, pre - consume, memory_order_release);
        offset = consume;
        if (offset >= frames) {
            return false;
        }
    }

    float r = rate > 1000.0 ? (float)rate : 48000.0f;
    float ramp_step = 1.0f / (0.020f * r); // 20 ms full-scale slew: click- and zipper-free
    bool wrote_audio = false;
    bool any_still_playing = false;

    for (int i = 0; i < WL_VOICES; i++) {
        WlVoice *v = &g_wl_voices[i];
        if (atomic_load_explicit(&v->state, memory_order_acquire) != WL_V_PLAYING) continue;

        bool stopping = atomic_load_explicit(&v->stop_req, memory_order_acquire);
        float target = stopping ? 0.0f : atomic_load_explicit(&v->target_gain, memory_order_relaxed);
        float g = v->cur_gain;
        int pos = v->pos;
        int vframes = v->frames;
        const float *vl = v->l;
        const float *vr = v->r;
        bool finished = false;

        for (int k = offset; k < frames; k++) {
            if (pos >= vframes) {
                finished = true;
                break;
            }
            if (g < target) {
                g += ramp_step;
                if (g > target) g = target;
            } else if (g > target) {
                g -= ramp_step;
                if (g < target) g = target;
            }
            if (stopping && g <= 0.0f) {
                finished = true;
                break;
            }
            if (g > 0.0f) {
                out_l[k] += vl[pos] * g;
                out_r[k] += vr[pos] * g;
                wrote_audio = true;
            }
            pos++;
        }

        v->cur_gain = g;
        v->pos = pos;
        if (finished || pos >= vframes) {
            atomic_store_explicit(&v->state, WL_V_DONE, memory_order_release);
        } else {
            any_still_playing = true;
        }
    }

    if (wrote_audio) {
        for (int k = offset; k < frames; k++) {
            out_l[k] = wl_soft_limit(out_l[k]);
            out_r[k] = wl_soft_limit(out_r[k]);
        }
    }

    atomic_store_explicit(&g_wl_any_active, any_still_playing, memory_order_release);
    return wrote_audio;
}

static bool wl_voice_enqueue(const float *samples, int frames, float volume, bool is_intro) {
    if (!samples || frames <= 0) return false;
    wl_reclaim_done_voices();

    int start = is_intro ? 0 : WL_INTRO_SLOTS;
    int end   = is_intro ? WL_INTRO_SLOTS : WL_VOICES;

    if (is_intro) {
        // Smoothly fade out any already-playing intro voice rather than hard-cutting it.
        for (int i = start; i < end; i++) {
            if (atomic_load_explicit(&g_wl_voices[i].state, memory_order_acquire) == WL_V_PLAYING) {
                atomic_store_explicit(&g_wl_voices[i].stop_req, true, memory_order_release);
            }
        }
    }

    int slot = -1;
    for (int i = start; i < end; i++) {
        if (atomic_load_explicit(&g_wl_voices[i].state, memory_order_acquire) == WL_V_FREE) {
            slot = i;
            break;
        }
    }
    if (slot < 0) {
        // Every slot in this bank is busy: ask the oldest one to fade out cleanly and drop this
        // extra trigger rather than racing the audio thread on a live buffer.
        int oldest = start;
        for (int i = start + 1; i < end; i++) {
            if (g_wl_voices[i].seq < g_wl_voices[oldest].seq) oldest = i;
        }
        atomic_store_explicit(&g_wl_voices[oldest].stop_req, true, memory_order_release);
        return false;
    }

    float *l = (float *)malloc((size_t)frames * sizeof(float));
    float *r = (float *)malloc((size_t)frames * sizeof(float));
    if (!l || !r) {
        free(l);
        free(r);
        return false;
    }
    for (int i = 0; i < frames; i++) {
        float sl = samples[i * 2];
        float sr = samples[i * 2 + 1];
        l[i] = isfinite(sl) ? sl : 0.0f;
        r[i] = isfinite(sr) ? sr : 0.0f;
    }

    float vol = wl_clamp01(volume);
    WlVoice *v = &g_wl_voices[slot];
    v->l = l;
    v->r = r;
    v->frames = frames;
    v->pos = 0;
    v->cur_gain = vol;
    v->seq = ++g_wl_seq;
    atomic_store_explicit(&v->stop_req, false, memory_order_relaxed);
    atomic_store_explicit(&v->target_gain, vol, memory_order_relaxed);
    atomic_store_explicit(&g_wl_any_active, true, memory_order_release);
    atomic_store_explicit(&v->state, WL_V_PLAYING, memory_order_release);
    return true;
}

static void wl_schedule_idle_stop(uint64_t my_gen, double delay_sec) {
    if (delay_sec < 0.25) delay_sec = 0.25;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay_sec * (double)NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (g_wl_gen != my_gen || !g_wl_engine) return;
        if (atomic_load_explicit(&g_wl_any_active, memory_order_acquire) ||
            atomic_load_explicit(&g_wl_preroll, memory_order_acquire) > 0) {
            wl_schedule_idle_stop(my_gen, 0.5);
            return;
        }
        @try {
            [g_wl_engine stop];
        } @catch (NSException *ex) {
            (void)ex;
            wl_engine_reset();
            return;
        }
        wl_reclaim_done_voices();
    });
}

static bool wl_ensure_engine_running(double rate) {
    if (rate <= 1000.0 || !welcome_avfoundation_handle()) return false;
    Class cls_fmt = NSClassFromString(@"AVAudioFormat");
    Class cls_eng = NSClassFromString(@"AVAudioEngine");
    Class cls_src = NSClassFromString(@"AVAudioSourceNode");
    if (!cls_fmt || !cls_eng || !cls_src) return false;

    @try {
        if (g_wl_engine && (!g_wl_fmt || g_wl_fmt.sampleRate != rate)) {
            wl_engine_reset();
        }
        if (!g_wl_engine) {
            AVAudioEngine *eng = [[cls_eng alloc] init];
            AVAudioFormat *hw = [eng.outputNode outputFormatForBus:0];
            if (!hw || hw.sampleRate <= 0.0 || hw.channelCount == 0) {
                return false;
            }
            AVAudioFormat *fmt = [[cls_fmt alloc] initStandardFormatWithSampleRate:rate channels:2];
            if (!fmt) return false;
            double cap_rate = rate;
            AVAudioSourceNode *src = [[cls_src alloc] initWithFormat:fmt
                renderBlock:^OSStatus(BOOL *isSilence,
                                      const AudioTimeStamp *timestamp,
                                      AVAudioFrameCount frameCount,
                                      AudioBufferList *outputData) {
                    (void)timestamp;
                    if (!outputData || outputData->mNumberBuffers == 0) {
                        *isSilence = YES;
                        return noErr;
                    }
                    if (outputData->mNumberBuffers >= 2 &&
                        outputData->mBuffers[0].mData &&
                        outputData->mBuffers[1].mData) {
                        float *ol = (float *)outputData->mBuffers[0].mData;
                        float *or_ = (float *)outputData->mBuffers[1].mData;
                        bool wrote = wl_mix_render(ol, or_, (int)frameCount, cap_rate);
                        *isSilence = wrote ? NO : YES;
                    } else {
                        for (UInt32 b = 0; b < outputData->mNumberBuffers; b++) {
                            if (outputData->mBuffers[b].mData) {
                                memset(outputData->mBuffers[b].mData, 0, outputData->mBuffers[b].mDataByteSize);
                            }
                        }
                        *isSilence = YES;
                    }
                    return noErr;
                }];
            if (!src) return false;

            [eng attachNode:src];
            [eng connect:src to:eng.mainMixerNode format:fmt];
            eng.mainMixerNode.outputVolume = 1.0f;

            g_wl_engine = eng;
            g_wl_src = src;
            g_wl_fmt = fmt;
            g_wl_cfg_observer = [[NSNotificationCenter defaultCenter]
                addObserverForName:welcome_av_cfg_change_name()
                            object:eng
                             queue:[NSOperationQueue mainQueue]
                        usingBlock:^(NSNotification *n) {
                            (void)n;
                            if (g_wl_engine == eng) wl_engine_reset();
                        }];
        }
        if (!g_wl_engine.isRunning) {
            // 25 ms silence pre-roll lets Core Audio HAL / Bluetooth / mixer SRC settle cleanly
            // before sample 0 of any sound reaches the speakers.
            atomic_store_explicit(&g_wl_preroll, (int)(0.025 * rate), memory_order_release);
            [g_wl_engine prepare];
            NSError *err = nil;
            if (![g_wl_engine startAndReturnError:&err]) {
                wl_engine_reset();
                return false;
            }
        }
        return true;
    } @catch (NSException *ex) {
        (void)ex;
        wl_engine_reset();
        return false;
    }
}

// `samples` is interleaved stereo float32. Copied, so the caller may free it afterwards.
bool diri_os_audio_play(const float *samples, int frames, double rate, float volume) {
    if (!samples || frames <= 0 || rate <= 1000.0) return false;
    if (!wl_ensure_engine_running(rate)) return false;
    if (!wl_voice_enqueue(samples, frames, volume, true)) return false;
    uint64_t my_gen = ++g_wl_gen;
    wl_schedule_idle_stop(my_gen, (double)frames / rate + 1.5);
    return true;
}

void diri_os_audio_set_volume(float volume) {
    float vol = wl_clamp01(volume);
    for (int i = 0; i < WL_INTRO_SLOTS; i++) {
        WlVoice *v = &g_wl_voices[i];
        if (atomic_load_explicit(&v->state, memory_order_acquire) == WL_V_PLAYING &&
            !atomic_load_explicit(&v->stop_req, memory_order_acquire)) {
            atomic_store_explicit(&v->target_gain, vol, memory_order_relaxed);
        }
    }
}

void diri_os_audio_stop(void) {
    bool stopped_any = false;
    for (int i = 0; i < WL_INTRO_SLOTS; i++) {
        WlVoice *v = &g_wl_voices[i];
        if (atomic_load_explicit(&v->state, memory_order_acquire) == WL_V_PLAYING) {
            atomic_store_explicit(&v->stop_req, true, memory_order_release);
            stopped_any = true;
        }
    }
    if (stopped_any && g_wl_engine) {
        uint64_t my_gen = ++g_wl_gen;
        wl_schedule_idle_stop(my_gen, 0.5);
    }
}

bool diri_os_sfx_play(const float *samples, int frames, double rate, float volume) {
    if (!samples || frames <= 0 || rate <= 1000.0) return false;
    if (!wl_ensure_engine_running(rate)) return false;
    if (!wl_voice_enqueue(samples, frames, volume, false)) return false;
    uint64_t my_gen = ++g_wl_gen;
    wl_schedule_idle_stop(my_gen, (double)frames / rate + 1.5);
    return true;
}

// Offline test seams (welcome_audio_tests.odin): exercise the exact mixer/ramping/stop code
// without opening macOS audio hardware.
void diri_os_wl_audio_test_reset(void) {
    wl_force_clear_all_voices();
}

bool diri_os_wl_audio_test_enqueue(const float *samples, int frames, float volume, bool is_intro, int preroll_frames) {
    if (preroll_frames >= 0) {
        atomic_store_explicit(&g_wl_preroll, preroll_frames, memory_order_release);
    }
    return wl_voice_enqueue(samples, frames, volume, is_intro);
}

bool diri_os_wl_audio_test_render(float *out_l, float *out_r, int frames, double rate) {
    return wl_mix_render(out_l, out_r, frames, rate);
}

// Synthesized agent notification alerts (notify_synth.odin): scales by macOS System Alert
// Volume, handles audio-route changes (e.g. AirPods), and stops AVAudioEngine 1.5s after the
// last chime finishes so Core Audio never holds Bluetooth/media channels awake between alerts.
// All AVAudioEngine / CoreAudio work runs on a private serial queue so starting hardware (which
// can block seconds in AudioSession smart-routing XPC) never stalls the main UI thread.
static AVAudioEngine *g_alert_engine;
static AVAudioPlayerNode *g_alert_players[2];
static AVAudioFormat *g_alert_fmt;
static id g_alert_cfg_observer;
static int g_alert_next;
static uint64_t g_alert_gen;

static dispatch_queue_t diri_alert_audio_queue(void) {
    static dispatch_queue_t q;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        dispatch_queue_attr_t attr = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INITIATED, 0);
        q = dispatch_queue_create("diri.alert-audio", attr);
    });
    return q;
}

static void diri_alert_audio_reset(void) {
    @try {
        if (g_alert_cfg_observer) {
            [[NSNotificationCenter defaultCenter] removeObserver:g_alert_cfg_observer];
            g_alert_cfg_observer = nil;
        }
        for (int i = 0; i < 2; i++) {
            if (g_alert_players[i]) [g_alert_players[i] stop];
            g_alert_players[i] = nil;
        }
        if (g_alert_engine) [g_alert_engine stop];
    } @catch (NSException *ex) {
        (void)ex;
    }
    g_alert_cfg_observer = nil;
    g_alert_players[0] = nil;
    g_alert_players[1] = nil;
    g_alert_engine = nil;
    g_alert_fmt = nil;
}

static float diri_os_system_alert_volume(void) {
    NSDictionary *glob = [[NSUserDefaults standardUserDefaults] persistentDomainForName:NSGlobalDomain];
    id v = glob[@"com.apple.sound.beep.volume"];
    if (![v respondsToSelector:@selector(floatValue)]) return 1.0f;
    float f = [v floatValue];
    if (f < 0.0f) return 0.0f;
    if (f > 1.0f) return 1.0f;
    return f;
}

static void diri_alert_audio_play_on_queue(NSData *pcm, int32_t frames, double rate, float volume) {
    if (!welcome_avfoundation_handle()) return;
    Class cls_fmt = NSClassFromString(@"AVAudioFormat");
    Class cls_buf = NSClassFromString(@"AVAudioPCMBuffer");
    Class cls_eng = NSClassFromString(@"AVAudioEngine");
    Class cls_ply = NSClassFromString(@"AVAudioPlayerNode");
    if (!cls_fmt || !cls_buf || !cls_eng || !cls_ply) return;
    float gain = volume * diri_os_system_alert_volume();
    if (gain <= 0.001f) return;

    // AVAudioEngine / AVAudioPlayerNode throw ObjC NSExceptions (e.g. when CoreAudio stops the
    // engine mid-call on an audio route change); on a background GCD queue an uncaught exception
    // aborts the process with SIGABRT. Catch and reset the engine instead.
    @try {
        if (g_alert_engine && (!g_alert_fmt || g_alert_fmt.sampleRate != rate)) {
            diri_alert_audio_reset();
        }
        if (!g_alert_engine) {
            g_alert_fmt = [[cls_fmt alloc] initStandardFormatWithSampleRate:rate channels:2];
            g_alert_engine = [[cls_eng alloc] init];
            for (int i = 0; i < 2; i++) {
                g_alert_players[i] = [[cls_ply alloc] init];
                [g_alert_engine attachNode:g_alert_players[i]];
                [g_alert_engine connect:g_alert_players[i] to:g_alert_engine.mainMixerNode format:g_alert_fmt];
            }
            AVAudioEngine *eng = g_alert_engine;
            g_alert_cfg_observer = [[NSNotificationCenter defaultCenter]
                addObserverForName:welcome_av_cfg_change_name()
                            object:eng
                             queue:nil
                        usingBlock:^(NSNotification *n) {
                            (void)n;
                            dispatch_async(diri_alert_audio_queue(), ^{
                                if (g_alert_engine == eng) diri_alert_audio_reset();
                            });
                        }];
        }
        if (!g_alert_engine.isRunning) {
            NSError *err = nil;
            if (![g_alert_engine startAndReturnError:&err]) {
                diri_alert_audio_reset();
                return;
            }
        }

        AVAudioPCMBuffer *buf = [[cls_buf alloc] initWithPCMFormat:g_alert_fmt frameCapacity:(AVAudioFrameCount)frames];
        if (!buf) return;
        buf.frameLength = (AVAudioFrameCount)frames;
        const float *samples = (const float *)pcm.bytes;
        float *l = buf.floatChannelData[0];
        float *r = buf.floatChannelData[1];
        for (int32_t i = 0; i < frames; i++) {
            l[i] = samples[i * 2];
            r[i] = samples[i * 2 + 1];
        }

        AVAudioPlayerNode *p = g_alert_players[g_alert_next];
        g_alert_next = (g_alert_next + 1) % 2;
        [p stop];
        p.volume = gain;

        if (!g_alert_engine || !g_alert_engine.isRunning) {
            NSError *err = nil;
            if (!g_alert_engine || ![g_alert_engine startAndReturnError:&err] || !g_alert_engine.isRunning) {
                diri_alert_audio_reset();
                return;
            }
        }

        uint64_t my_gen = ++g_alert_gen;
        dispatch_queue_t q = diri_alert_audio_queue();
        [p scheduleBuffer:buf
            completionCallbackType:AVAudioPlayerNodeCompletionDataPlayedBack
                 completionHandler:^(AVAudioPlayerNodeCompletionCallbackType type) {
                     (void)type;
                     dispatch_async(q, ^{
                         if (g_alert_gen != my_gen) return;
                         dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)), q, ^{
                             if (g_alert_engine && g_alert_gen == my_gen) {
                                 @try {
                                     [g_alert_engine stop];
                                 } @catch (NSException *ex) {
                                     (void)ex;
                                     diri_alert_audio_reset();
                                 }
                             }
                         });
                     });
                 }];
        [p play];
    } @catch (NSException *ex) {
        (void)ex;
        diri_alert_audio_reset();
    }
}

bool diri_os_alert_pcm_play(const float *samples, int32_t frames, double rate, float volume) {
    if (!diri_os_alerts_live() || !samples || frames <= 0 || volume <= 0.0f) return false;
    NSData *pcm = [NSData dataWithBytes:samples length:(NSUInteger)frames * 2 * sizeof(float)];
    if (!pcm) return false;
    dispatch_async(diri_alert_audio_queue(), ^{
        diri_alert_audio_play_on_queue(pcm, frames, rate, volume);
    });
    return true;
}

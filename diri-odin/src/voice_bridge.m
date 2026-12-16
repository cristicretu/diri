// Native macOS Voice Bridge (AVSpeechSynthesizer TTS + SFSpeechRecognizer / AVAudioEngine STT).
//
// Zero external dependencies beyond macOS system frameworks:
//   -framework Speech -framework AVFoundation
//
// Design:
// - Text-to-Speech: shared `AVSpeechSynthesizer` with instant stop/interrupt,
//   highest-quality system voice selection (Premium > Enhanced > Default,
//   skipping novelty & Personal Voice), and zero-latency sentence-by-sentence
//   queueing (`diri_os_tts_speak` replaces active speech; `diri_os_tts_enqueue`
//   appends streaming sentences seamlessly).
// - Speech-to-Text: live `AVAudioEngine` microphone tap + `SFSpeechRecognizer`
//   (on-device recognition preferred whenever available, macOS 13+ punctuation),
//   lock-free `_Atomic float` smoothed RMS audio level (`0.0 .. 1.0`) for a
//   60/120Hz composer waveform pill, and defensive permission/error handling
//   that never crashes when permissions are denied or no microphone is attached.

#import <Foundation/Foundation.h>
#import <AVFoundation/AVFoundation.h>
#import <Speech/Speech.h>
#import <os/lock.h>
#include <dlfcn.h>
#include <math.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <string.h>

// Lazy-loaded AVFoundation + Speech so neither framework loads at app/daemon launch.
static bool voice_ensure_av(void) {
    static bool ok = false;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        void *h1 = dlopen("/System/Library/Frameworks/AVFoundation.framework/AVFoundation", RTLD_LAZY | RTLD_GLOBAL);
        (void)dlopen("/System/Library/Frameworks/AVFAudio.framework/AVFAudio", RTLD_LAZY | RTLD_GLOBAL);
        ok = (h1 != NULL) && (NSClassFromString(@"AVSpeechSynthesizer") != Nil);
    });
    return ok;
}

static bool voice_ensure_speech(void) {
    static bool ok = false;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        bool av = voice_ensure_av();
        void *h2 = dlopen("/System/Library/Frameworks/Speech.framework/Speech", RTLD_LAZY | RTLD_GLOBAL);
        ok = av && (h2 != NULL) && (NSClassFromString(@"SFSpeechRecognizer") != Nil);
    });
    return ok;
}

static NSString *voice_media_type_audio(void) {
    if (voice_ensure_av()) {
        NSString * const *sym = (NSString * const *)dlsym(RTLD_DEFAULT, "AVMediaTypeAudio");
        if (sym && *sym) return *sym;
    }
    return @"soun";
}

static float voice_rate_const(const char *sym_name, float fallback) {
    if (voice_ensure_av()) {
        const float *sym = (const float *)dlsym(RTLD_DEFAULT, sym_name);
        if (sym) return *sym;
    }
    return fallback;
}

// ── Shared State ─────────────────────────────────────────────────────────────

@interface DiriVoiceTTSDelegate : NSObject <AVSpeechSynthesizerDelegate>
@end

static os_unfair_lock g_voice_lock = OS_UNFAIR_LOCK_INIT;

// TTS state
static AVSpeechSynthesizer *g_tts_synth = nil;
static DiriVoiceTTSDelegate *g_tts_delegate = nil;
static _Atomic bool g_tts_speaking = false;
static _Atomic int32_t g_tts_pending_count = 0;

// Neural PCM TTS playback (Pocket TTS via AVAudioEngine, independent of alert SFX)
static AVAudioEngine *g_tts_pcm_engine = nil;
static AVAudioPlayerNode *g_tts_pcm_player = nil;
static AVAudioFormat *g_tts_pcm_fmt = nil;
static id g_tts_pcm_cfg_observer = nil;
static _Atomic uint64_t g_tts_pcm_gen = 0;
static _Atomic int32_t g_tts_pcm_pending = 0;

// STT state
static AVAudioEngine *g_stt_engine = nil;
static SFSpeechRecognizer *g_stt_recognizer = nil;
static SFSpeechAudioBufferRecognitionRequest *g_stt_request = nil;
static SFSpeechRecognitionTask *g_stt_task = nil;
static bool g_stt_tap_installed = false;
static uint64_t g_stt_generation = 0;

static _Atomic bool g_stt_listening = false;
static _Atomic float g_stt_audio_level = 0.0f;

static NSString *g_stt_transcript = nil;
static bool g_stt_transcript_dirty = false;
static bool g_stt_transcript_is_final = false;
static NSString *g_stt_last_error = nil;

// ── Helpers ──────────────────────────────────────────────────────────────────

static int32_t copy_nsstring_utf8(NSString *str, char *out_buf, int32_t cap) {
    if (!out_buf || cap <= 1) return 0;
    out_buf[0] = '\0';
    if (!str || str.length == 0) return 0;
    const char *src = [str UTF8String];
    if (!src || src[0] == '\0') return 0;
    size_t n = strlen(src);
    if ((int32_t)n >= cap) n = (size_t)(cap - 1);
    if (n > 0) memcpy(out_buf, src, n);
    out_buf[n] = '\0';
    return (int32_t)n;
}

static void set_stt_error_locked(NSString *msg) {
    g_stt_last_error = msg ? [msg copy] : nil;
}

static void set_stt_error(NSString *msg) {
    os_unfair_lock_lock(&g_voice_lock);
    set_stt_error_locked(msg);
    os_unfair_lock_unlock(&g_voice_lock);
}

// Maps user-facing multiplier `rate` (0.5 .. 2.0, default 1.0) onto Apple's
// `AVSpeechUtterance` rate scale (`Minimum .. Default .. Maximum`).
static float map_speech_rate(float rate) {
    float def_rate = voice_rate_const("AVSpeechUtteranceDefaultSpeechRate", 0.5f);
    float min_rate = voice_rate_const("AVSpeechUtteranceMinimumSpeechRate", 0.0f);
    float max_rate = voice_rate_const("AVSpeechUtteranceMaximumSpeechRate", 1.0f);
    if (!isfinite(rate) || rate <= 0.0f) {
        return def_rate;
    }
    if (rate < 0.5f) rate = 0.5f;
    if (rate > 2.0f) rate = 2.0f;

    float mapped;
    if (rate <= 1.0f) {
        // 0.5 -> min_rate + 0.35*(def-min), 1.0 -> def_rate
        float t = (rate - 0.5f) / 0.5f;
        float floor_rate = min_rate + (def_rate - min_rate) * 0.35f;
        mapped = floor_rate + t * (def_rate - floor_rate);
    } else {
        // 1.0 -> def_rate, 2.0 -> def_rate + 0.65*(max-def)
        float t = (rate - 1.0f) / 1.0f;
        float ceil_rate = def_rate + (max_rate - def_rate) * 0.65f;
        mapped = def_rate + t * (ceil_rate - def_rate);
    }
    if (mapped < min_rate) mapped = min_rate;
    if (mapped > max_rate) mapped = max_rate;
    return mapped;
}

static NSString *base_language_code(NSString *code) {
    if (!code || code.length == 0) return @"en";
    NSRange dash = [code rangeOfString:@"-"];
    if (dash.location != NSNotFound) {
        return [[code substringToIndex:dash.location] lowercaseString];
    }
    NSRange under = [code rangeOfString:@"_"];
    if (under.location != NSNotFound) {
        return [[code substringToIndex:under.location] lowercaseString];
    }
    return [code lowercaseString];
}

// Picks the highest-quality installed voice for the active locale
// (Premium > Enhanced > Default), skipping novelty and Personal Voice.
static AVSpeechSynthesisVoice *pick_best_voice(NSString *requested_voice_id) {
    Class cls_voice = NSClassFromString(@"AVSpeechSynthesisVoice");
    if (!cls_voice) return nil;
    if (requested_voice_id && requested_voice_id.length > 0) {
        AVSpeechSynthesisVoice *exact = [(id)cls_voice voiceWithIdentifier:requested_voice_id];
        if (exact) return exact;
        // Also allow passing a BCP-47 language tag like "en-US"
        AVSpeechSynthesisVoice *by_lang = [(id)cls_voice voiceWithLanguage:requested_voice_id];
        if (by_lang) return by_lang;
    }

    NSString *preferred_lang = [[NSLocale preferredLanguages] firstObject];
    if (!preferred_lang || preferred_lang.length == 0) {
        preferred_lang = @"en-US";
    }
    NSString *target_base = base_language_code(preferred_lang);
    AVSpeechSynthesisVoice *system_default = [(id)cls_voice voiceWithLanguage:preferred_lang];
    NSString *default_id = system_default ? system_default.identifier : @"";

    NSArray<AVSpeechSynthesisVoice *> *all_voices = (NSArray<AVSpeechSynthesisVoice *> *)[(id)cls_voice speechVoices];
    AVSpeechSynthesisVoice *best = nil;
    NSInteger best_score = -1;

    for (AVSpeechSynthesisVoice *v in all_voices) {
        if (![base_language_code(v.language) isEqualToString:target_base]) {
            continue;
        }
        if (@available(macOS 14.0, *)) {
            if ((v.voiceTraits & AVSpeechSynthesisVoiceTraitIsNoveltyVoice) != 0 ||
                (v.voiceTraits & AVSpeechSynthesisVoiceTraitIsPersonalVoice) != 0) {
                continue;
            }
        }
        NSInteger score = (NSInteger)v.quality * 100;
        if ([v.identifier isEqualToString:default_id]) {
            score += 20;
        }
        if ([[v.language lowercaseString] isEqualToString:[preferred_lang lowercaseString]]) {
            score += 10;
        }
        if (score > best_score) {
            best_score = score;
            best = v;
        }
    }

    return best ? best : system_default;
}

// Splits longer paragraphs into sentence chunks so the first sentence starts
// speaking immediately while subsequent sentences queue seamlessly.
static NSArray<NSString *> *split_into_sentences(NSString *text) {
    NSMutableArray<NSString *> *out = [NSMutableArray array];
    if (!text || text.length == 0) return out;

    NSCharacterSet *ws = [NSCharacterSet whitespaceAndNewlineCharacterSet];
    NSString *trimmed = [text stringByTrimmingCharactersInSet:ws];
    if (trimmed.length == 0) return out;

    if (trimmed.length <= 140) {
        [out addObject:trimmed];
        return out;
    }

    [trimmed enumerateSubstringsInRange:NSMakeRange(0, trimmed.length)
                                options:NSStringEnumerationBySentences
                             usingBlock:^(NSString *substring, NSRange substringRange, NSRange enclosingRange, BOOL *stop) {
        (void)substringRange;
        (void)enclosingRange;
        (void)stop;
        NSString *piece = [substring stringByTrimmingCharactersInSet:ws];
        if (piece.length > 0) {
            [out addObject:piece];
        }
    }];

    if (out.count == 0) {
        [out addObject:trimmed];
    }
    return out;
}

// ── TTS Delegate ─────────────────────────────────────────────────────────────

@implementation DiriVoiceTTSDelegate

- (void)speechSynthesizer:(AVSpeechSynthesizer *)synthesizer didStartSpeechUtterance:(AVSpeechUtterance *)utterance {
    (void)synthesizer;
    (void)utterance;
    atomic_store_explicit(&g_tts_speaking, true, memory_order_release);
}

- (void)speechSynthesizer:(AVSpeechSynthesizer *)synthesizer didFinishSpeechUtterance:(AVSpeechUtterance *)utterance {
    (void)utterance;
    int32_t rem = atomic_fetch_sub_explicit(&g_tts_pending_count, 1, memory_order_acq_rel) - 1;
    if (rem <= 0) {
        atomic_store_explicit(&g_tts_pending_count, 0, memory_order_release);
        if (!synthesizer.isSpeaking) {
            atomic_store_explicit(&g_tts_speaking, false, memory_order_release);
        }
    }
}

- (void)speechSynthesizer:(AVSpeechSynthesizer *)synthesizer didCancelSpeechUtterance:(AVSpeechUtterance *)utterance {
    (void)synthesizer;
    (void)utterance;
    atomic_store_explicit(&g_tts_pending_count, 0, memory_order_release);
    atomic_store_explicit(&g_tts_speaking, false, memory_order_release);
}

@end

static void ensure_tts_synthesizer_locked(void) {
    if (!g_tts_delegate) {
        g_tts_delegate = [[DiriVoiceTTSDelegate alloc] init];
    }
    if (!g_tts_synth) {
        Class cls_synth = NSClassFromString(@"AVSpeechSynthesizer");
        if (cls_synth) {
            g_tts_synth = [[cls_synth alloc] init];
            g_tts_synth.delegate = g_tts_delegate;
        }
    }
}

static void enqueue_tts_internal(const char *utf8, float rate, const char *voice_id, bool interrupt_first) {
    if (!utf8 || utf8[0] == '\0' || !voice_ensure_av()) return;
    @autoreleasepool {
        NSString *text = [NSString stringWithUTF8String:utf8];
        if (!text || text.length == 0) return;

        NSString *vid = (voice_id && voice_id[0] != '\0') ? [NSString stringWithUTF8String:voice_id] : nil;
        NSArray<NSString *> *chunks = split_into_sentences(text);
        if (chunks.count == 0) return;

        float mapped_rate = map_speech_rate(rate);
        AVSpeechSynthesisVoice *voice = pick_best_voice(vid);

        os_unfair_lock_lock(&g_voice_lock);
        @try {
            ensure_tts_synthesizer_locked();
            if (interrupt_first && g_tts_synth.isSpeaking) {
                [g_tts_synth stopSpeakingAtBoundary:AVSpeechBoundaryImmediate];
                atomic_store_explicit(&g_tts_pending_count, 0, memory_order_release);
            }
            Class cls_utt = NSClassFromString(@"AVSpeechUtterance");
            if (!cls_utt || !g_tts_synth) { os_unfair_lock_unlock(&g_voice_lock); return; }
            for (NSString *chunk in chunks) {
                AVSpeechUtterance *utt = [(id)cls_utt speechUtteranceWithString:chunk];
                utt.rate = mapped_rate;
                utt.pitchMultiplier = 1.0f;
                utt.volume = 1.0f;
                utt.postUtteranceDelay = 0.04;
                if (voice) {
                    utt.voice = voice;
                }
                atomic_fetch_add_explicit(&g_tts_pending_count, 1, memory_order_acq_rel);
                atomic_store_explicit(&g_tts_speaking, true, memory_order_release);
                [g_tts_synth speakUtterance:utt];
            }
        } @catch (NSException *ex) {
            (void)ex;
            atomic_store_explicit(&g_tts_pending_count, 0, memory_order_release);
            atomic_store_explicit(&g_tts_speaking, false, memory_order_release);
        }
        os_unfair_lock_unlock(&g_voice_lock);
    }
}

// ── Neural PCM TTS Playback (24 kHz mono float32) ───────────────────────────

static void tts_pcm_reset_locked(void) {
    if (g_tts_pcm_cfg_observer) {
        [[NSNotificationCenter defaultCenter] removeObserver:g_tts_pcm_cfg_observer];
        g_tts_pcm_cfg_observer = nil;
    }
    if (g_tts_pcm_player) {
        @try { [g_tts_pcm_player stop]; } @catch (NSException *ex) { (void)ex; }
        g_tts_pcm_player = nil;
    }
    if (g_tts_pcm_engine) {
        @try { [g_tts_pcm_engine stop]; } @catch (NSException *ex) { (void)ex; }
        g_tts_pcm_engine = nil;
    }
    g_tts_pcm_fmt = nil;
}

static void tts_pcm_stop_locked(void) {
    atomic_fetch_add_explicit(&g_tts_pcm_gen, 1, memory_order_acq_rel);
    atomic_store_explicit(&g_tts_pcm_pending, 0, memory_order_release);
    if (g_tts_pcm_player) {
        @try { [g_tts_pcm_player stop]; } @catch (NSException *ex) { (void)ex; }
    }
}

static NSString *voice_av_cfg_change_name(void) {
    if (voice_ensure_av()) {
        NSString * const *sym = (NSString * const *)dlsym(RTLD_DEFAULT, "AVAudioEngineConfigurationChangeNotification");
        if (sym && *sym) return *sym;
    }
    return @"com.apple.coreaudio.avfaudio.engine.configurationChange";
}

bool diri_os_tts_pcm_play(const float *samples, int32_t frames, double sample_rate, bool interrupt_first) {
    if (!samples || frames <= 0 || !isfinite(sample_rate) || sample_rate < 8000.0 || sample_rate > 96000.0) {
        return false;
    }
    if (!voice_ensure_av()) return false;
    Class cls_fmt = NSClassFromString(@"AVAudioFormat");
    Class cls_buf = NSClassFromString(@"AVAudioPCMBuffer");
    Class cls_eng = NSClassFromString(@"AVAudioEngine");
    Class cls_ply = NSClassFromString(@"AVAudioPlayerNode");
    if (!cls_fmt || !cls_buf || !cls_eng || !cls_ply) return false;

    @autoreleasepool {
        os_unfair_lock_lock(&g_voice_lock);
        if (interrupt_first) {
            if (g_tts_synth && g_tts_synth.isSpeaking) {
                @try {
                    [g_tts_synth stopSpeakingAtBoundary:AVSpeechBoundaryImmediate];
                } @catch (NSException *ex) {
                    (void)ex;
                }
                atomic_store_explicit(&g_tts_pending_count, 0, memory_order_release);
                atomic_store_explicit(&g_tts_speaking, false, memory_order_release);
            }
            tts_pcm_stop_locked();
        }

        if (g_tts_pcm_engine && (!g_tts_pcm_fmt || fabs(g_tts_pcm_fmt.sampleRate - sample_rate) > 1.0)) {
            tts_pcm_reset_locked();
        }
        if (!g_tts_pcm_engine) {
            g_tts_pcm_fmt = [[cls_fmt alloc] initStandardFormatWithSampleRate:sample_rate channels:1];
            g_tts_pcm_engine = [[cls_eng alloc] init];
            g_tts_pcm_player = [[cls_ply alloc] init];
            [g_tts_pcm_engine attachNode:g_tts_pcm_player];
            [g_tts_pcm_engine connect:g_tts_pcm_player to:g_tts_pcm_engine.mainMixerNode format:g_tts_pcm_fmt];
            g_tts_pcm_cfg_observer = [[NSNotificationCenter defaultCenter]
                addObserverForName:voice_av_cfg_change_name()
                            object:g_tts_pcm_engine
                             queue:nil
                        usingBlock:^(NSNotification *n) {
                            (void)n;
                            os_unfair_lock_lock(&g_voice_lock);
                            tts_pcm_stop_locked();
                            tts_pcm_reset_locked();
                            os_unfair_lock_unlock(&g_voice_lock);
                        }];
        }

        if (!g_tts_pcm_engine.isRunning) {
            NSError *err = nil;
            if (![g_tts_pcm_engine startAndReturnError:&err]) {
                tts_pcm_reset_locked();
                os_unfair_lock_unlock(&g_voice_lock);
                return false;
            }
        }

        AVAudioPCMBuffer *buf = [[cls_buf alloc] initWithPCMFormat:g_tts_pcm_fmt frameCapacity:(AVAudioFrameCount)frames];
        if (!buf || !buf.floatChannelData || !buf.floatChannelData[0]) {
            os_unfair_lock_unlock(&g_voice_lock);
            return false;
        }
        buf.frameLength = (AVAudioFrameCount)frames;
        memcpy(buf.floatChannelData[0], samples, (size_t)frames * sizeof(float));

        uint64_t my_gen = atomic_load_explicit(&g_tts_pcm_gen, memory_order_acquire);
        atomic_fetch_add_explicit(&g_tts_pcm_pending, 1, memory_order_acq_rel);

        [g_tts_pcm_player scheduleBuffer:buf
                  completionCallbackType:AVAudioPlayerNodeCompletionDataPlayedBack
                       completionHandler:^(AVAudioPlayerNodeCompletionCallbackType type) {
                           (void)type;
                           if (atomic_load_explicit(&g_tts_pcm_gen, memory_order_acquire) != my_gen) return;
                           int32_t rem = atomic_fetch_sub_explicit(&g_tts_pcm_pending, 1, memory_order_acq_rel) - 1;
                           if (rem <= 0) {
                               atomic_store_explicit(&g_tts_pcm_pending, 0, memory_order_release);
                               dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)),
                                              dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
                                   os_unfair_lock_lock(&g_voice_lock);
                                   if (g_tts_pcm_engine &&
                                       atomic_load_explicit(&g_tts_pcm_gen, memory_order_acquire) == my_gen &&
                                       atomic_load_explicit(&g_tts_pcm_pending, memory_order_acquire) <= 0) {
                                       @try { [g_tts_pcm_engine stop]; } @catch (NSException *ex) { (void)ex; }
                                   }
                                   os_unfair_lock_unlock(&g_voice_lock);
                               });
                           }
                       }];
        if (!g_tts_pcm_player.isPlaying) {
            [g_tts_pcm_player play];
        }
        os_unfair_lock_unlock(&g_voice_lock);
        return true;
    }
}

// ── Public TTS C ABI ─────────────────────────────────────────────────────────

void diri_os_tts_speak(const char *utf8, float rate) {
    os_unfair_lock_lock(&g_voice_lock);
    tts_pcm_stop_locked();
    os_unfair_lock_unlock(&g_voice_lock);
    enqueue_tts_internal(utf8, rate, NULL, true);
}

void diri_os_tts_enqueue(const char *utf8, float rate) {
    enqueue_tts_internal(utf8, rate, NULL, false);
}

void diri_os_tts_speak_with_voice(const char *utf8, float rate, const char *voice_id) {
    os_unfair_lock_lock(&g_voice_lock);
    tts_pcm_stop_locked();
    os_unfair_lock_unlock(&g_voice_lock);
    enqueue_tts_internal(utf8, rate, voice_id, true);
}

void diri_os_tts_stop(void) {
    os_unfair_lock_lock(&g_voice_lock);
    @try {
        if (g_tts_synth) {
            [g_tts_synth stopSpeakingAtBoundary:AVSpeechBoundaryImmediate];
        }
    } @catch (NSException *ex) {
        (void)ex;
    }
    tts_pcm_stop_locked();
    atomic_store_explicit(&g_tts_pending_count, 0, memory_order_release);
    atomic_store_explicit(&g_tts_speaking, false, memory_order_release);
    os_unfair_lock_unlock(&g_voice_lock);
}

bool diri_os_tts_is_speaking(void) {
    if (atomic_load_explicit(&g_tts_pcm_pending, memory_order_acquire) > 0) {
        return true;
    }
    if (atomic_load_explicit(&g_tts_speaking, memory_order_acquire)) {
        return true;
    }
    os_unfair_lock_lock(&g_voice_lock);
    bool speaking = g_tts_synth ? (g_tts_synth.isSpeaking ? true : false) : false;
    os_unfair_lock_unlock(&g_voice_lock);
    return speaking;
}

// ── Internal STT Lifecycle ───────────────────────────────────────────────────

static void stt_teardown_locked(void) {
    if (g_stt_engine) {
        @try {
            if (g_stt_tap_installed) {
                [[g_stt_engine inputNode] removeTapOnBus:0];
                g_stt_tap_installed = false;
            }
            if (g_stt_engine.isRunning) {
                [g_stt_engine stop];
            }
        } @catch (NSException *ex) {
            (void)ex;
            g_stt_tap_installed = false;
        }
        g_stt_engine = nil;
    }
    if (g_stt_request) {
        @try {
            [g_stt_request endAudio];
        } @catch (NSException *ex) {
            (void)ex;
        }
        g_stt_request = nil;
    }
    if (g_stt_task) {
        @try {
            [g_stt_task cancel];
        } @catch (NSException *ex) {
            (void)ex;
        }
        g_stt_task = nil;
    }
    g_stt_recognizer = nil;
    atomic_store_explicit(&g_stt_listening, false, memory_order_release);
    atomic_store_explicit(&g_stt_audio_level, 0.0f, memory_order_release);
}

static SFSpeechRecognizer *pick_speech_recognizer(void) {
    Class cls_rec = NSClassFromString(@"SFSpeechRecognizer");
    if (!cls_rec) return nil;
    NSLocale *current = [NSLocale currentLocale];
    SFSpeechRecognizer *rec = [[cls_rec alloc] initWithLocale:current];
    if (rec && rec.isAvailable) {
        return rec;
    }
    NSLocale *en_us = [NSLocale localeWithLocaleIdentifier:@"en-US"];
    SFSpeechRecognizer *fallback = [[cls_rec alloc] initWithLocale:en_us];
    if (fallback && fallback.isAvailable) {
        return fallback;
    }
    return rec ? rec : fallback;
}

static float compute_normalized_rms(AVAudioPCMBuffer *buffer) {
    if (!buffer || buffer.frameLength == 0) return 0.0f;
    float * const *channels = buffer.floatChannelData;
    if (!channels || !channels[0]) return 0.0f;

    const float *samples = channels[0];
    AVAudioFrameCount frames = buffer.frameLength;
    double sum_sq = 0.0;
    for (AVAudioFrameCount i = 0; i < frames; i++) {
        double s = (double)samples[i];
        sum_sq += s * s;
    }
    double mean_sq = sum_sq / (double)frames;
    double rms = sqrt(mean_sq);
    // Convert RMS to dBFS and map [-55 dB .. -10 dB] -> [0.0 .. 1.0]
    double db = 20.0 * log10(rms > 1e-6 ? rms : 1e-6);
    double norm = (db + 55.0) / 45.0;
    if (norm < 0.0) norm = 0.0;
    if (norm > 1.0) norm = 1.0;

    // Gentle exponential smoothing for crisp 60/120Hz waveform animation
    float prev = atomic_load_explicit(&g_stt_audio_level, memory_order_relaxed);
    float target = (float)norm;
    float alpha = (target > prev) ? 0.55f : 0.25f;
    return prev + (target - prev) * alpha;
}

static bool stt_begin_capture_for_generation(uint64_t gen) {
    @autoreleasepool {
        os_unfair_lock_lock(&g_voice_lock);
        if (gen != g_stt_generation) {
            os_unfair_lock_unlock(&g_voice_lock);
            return false;
        }
        stt_teardown_locked();

        SFSpeechRecognizer *recognizer = pick_speech_recognizer();
        if (!recognizer) {
            set_stt_error_locked(@"Speech recognizer is not available for this locale.");
            os_unfair_lock_unlock(&g_voice_lock);
            return false;
        }
        if (!recognizer.isAvailable) {
            set_stt_error_locked(@"Speech recognition is currently unavailable on this Mac.");
            os_unfair_lock_unlock(&g_voice_lock);
            return false;
        }

        @try {
            Class cls_eng = NSClassFromString(@"AVAudioEngine");
            Class cls_req = NSClassFromString(@"SFSpeechAudioBufferRecognitionRequest");
            if (!cls_eng || !cls_req) {
                set_stt_error_locked(@"Speech frameworks unavailable on this Mac.");
                os_unfair_lock_unlock(&g_voice_lock);
                return false;
            }
            AVAudioEngine *engine = [[cls_eng alloc] init];
            AVAudioInputNode *input_node = [engine inputNode];
            AVAudioFormat *format = [input_node outputFormatForBus:0];
            if (!format || format.sampleRate <= 0.0 || format.channelCount == 0) {
                set_stt_error_locked(@"No active microphone input device detected.");
                os_unfair_lock_unlock(&g_voice_lock);
                return false;
            }

            SFSpeechAudioBufferRecognitionRequest *request = [[cls_req alloc] init];
            request.shouldReportPartialResults = YES;
            if (recognizer.supportsOnDeviceRecognition) {
                request.requiresOnDeviceRecognition = YES;
            }
            if (@available(macOS 13.0, *)) {
                request.addsPunctuation = YES;
            }

            AVAudioNodeTapBlock tap_block = ^(AVAudioPCMBuffer *buffer, AVAudioTime *when) {
                (void)when;
                if (!buffer) return;
                [request appendAudioPCMBuffer:buffer];
                float level = compute_normalized_rms(buffer);
                atomic_store_explicit(&g_stt_audio_level, level, memory_order_release);
            };
#if defined(__MAC_OS_X_VERSION_MAX_ALLOWED) && __MAC_OS_X_VERSION_MAX_ALLOWED >= 270000
            if (@available(macOS 27.0, *)) {
                NSError *tap_err = nil;
                if (![input_node installTapOnBus:0
                                      bufferSize:1024
                                          format:format
                                           error:&tap_err
                                           block:tap_block]) {
                    NSString *msg = tap_err.localizedDescription.length > 0
                        ? [NSString stringWithFormat:@"Microphone tap failed: %@", tap_err.localizedDescription]
                        : @"Could not attach microphone audio tap.";
                    set_stt_error_locked(msg);
                    os_unfair_lock_unlock(&g_voice_lock);
                    return false;
                }
            } else {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
                [input_node installTapOnBus:0 bufferSize:1024 format:format block:tap_block];
#pragma clang diagnostic pop
            }
#else
            [input_node installTapOnBus:0 bufferSize:1024 format:format block:tap_block];
#endif
            g_stt_tap_installed = true;

            [engine prepare];
            NSError *start_err = nil;
            BOOL started = [engine startAndReturnError:&start_err];
            if (!started) {
                [input_node removeTapOnBus:0];
                g_stt_tap_installed = false;
                NSString *msg = start_err.localizedDescription.length > 0
                    ? [NSString stringWithFormat:@"Microphone start failed: %@", start_err.localizedDescription]
                    : @"Could not start microphone audio capture.";
                set_stt_error_locked(msg);
                os_unfair_lock_unlock(&g_voice_lock);
                return false;
            }

            g_stt_engine = engine;
            g_stt_recognizer = recognizer;
            g_stt_request = request;
            g_stt_transcript = @"";
            g_stt_transcript_dirty = false;
            g_stt_transcript_is_final = false;
            set_stt_error_locked(nil);
            atomic_store_explicit(&g_stt_listening, true, memory_order_release);

            g_stt_task = [recognizer recognitionTaskWithRequest:request
                                                  resultHandler:^(SFSpeechRecognitionResult *result, NSError *error) {
                os_unfair_lock_lock(&g_voice_lock);
                if (gen != g_stt_generation) {
                    os_unfair_lock_unlock(&g_voice_lock);
                    return;
                }
                if (result) {
                    NSString *formatted = result.bestTranscription.formattedString;
                    if (formatted) {
                        g_stt_transcript = [formatted copy];
                        g_stt_transcript_dirty = true;
                        if (result.isFinal) {
                            g_stt_transcript_is_final = true;
                        }
                    }
                }
                if (error != nil || (result && result.isFinal)) {
                    if (error != nil && g_stt_transcript.length == 0) {
                        // Avoid surfacing benign cancellation errors after explicit stop
                        if (!(error.domain && [error.domain isEqualToString:@"kAFAssistantErrorDomain"] && error.code == 216)) {
                            set_stt_error_locked(error.localizedDescription ?: @"Speech recognition interrupted.");
                        }
                    }
                    if (result && result.isFinal) {
                        g_stt_transcript_is_final = true;
                        g_stt_transcript_dirty = true;
                    }
                    stt_teardown_locked();
                }
                os_unfair_lock_unlock(&g_voice_lock);
            }];

            os_unfair_lock_unlock(&g_voice_lock);
            return true;
        } @catch (NSException *ex) {
            stt_teardown_locked();
            NSString *reason = ex.reason.length > 0 ? ex.reason : @"Audio engine exception";
            set_stt_error_locked([NSString stringWithFormat:@"Dictation unavailable: %@", reason]);
            os_unfair_lock_unlock(&g_voice_lock);
            return false;
        }
    }
}

// ── Public STT C ABI ─────────────────────────────────────────────────────────

bool diri_os_stt_start(void) {
    if (!voice_ensure_speech()) {
        set_stt_error(@"Speech Recognition isn't available right now");
        return false;
    }
    @autoreleasepool {
        // Stop any agent speech immediately so the microphone never hears our own TTS.
        diri_os_tts_stop();

        Class cls_cap = NSClassFromString(@"AVCaptureDevice");
        Class cls_rec = NSClassFromString(@"SFSpeechRecognizer");
        NSString *media_audio = voice_media_type_audio();
        if (!cls_cap || !cls_rec) return false;

        AVAuthorizationStatus mic_status = [(id)cls_cap authorizationStatusForMediaType:media_audio];
        if (mic_status == AVAuthorizationStatusDenied || mic_status == AVAuthorizationStatusRestricted) {
            set_stt_error(@"Microphone access is off");
            return false;
        }

        SFSpeechRecognizerAuthorizationStatus speech_status = (SFSpeechRecognizerAuthorizationStatus)[(id)cls_rec authorizationStatus];
        if (speech_status == SFSpeechRecognizerAuthorizationStatusDenied ||
            speech_status == SFSpeechRecognizerAuthorizationStatusRestricted) {
            set_stt_error(@"Speech Recognition is off");
            return false;
        }

        os_unfair_lock_lock(&g_voice_lock);
        g_stt_generation += 1;
        uint64_t gen = g_stt_generation;
        set_stt_error_locked(nil);
        g_stt_transcript = @"";
        g_stt_transcript_dirty = false;
        g_stt_transcript_is_final = false;
        os_unfair_lock_unlock(&g_voice_lock);

        // Both already authorized -> start immediately with zero async delay!
        if (mic_status == AVAuthorizationStatusAuthorized &&
            speech_status == SFSpeechRecognizerAuthorizationStatusAuthorized) {
            return stt_begin_capture_for_generation(gen);
        }

        // Request missing authorization(s) cleanly without blocking the UI thread.
        void (^request_speech_and_start)(void) = ^{
            SFSpeechRecognizerAuthorizationStatus st = (SFSpeechRecognizerAuthorizationStatus)[(id)cls_rec authorizationStatus];
            if (st == SFSpeechRecognizerAuthorizationStatusAuthorized) {
                stt_begin_capture_for_generation(gen);
                return;
            }
            @try {
                [(id)cls_rec requestAuthorization:^(SFSpeechRecognizerAuthorizationStatus new_status) {
                    if (new_status == SFSpeechRecognizerAuthorizationStatusAuthorized) {
                        stt_begin_capture_for_generation(gen);
                    } else {
                        set_stt_error(@"Speech Recognition permission was not granted.");
                        atomic_store_explicit(&g_stt_listening, false, memory_order_release);
                    }
                }];
            } @catch (NSException *ex) {
                (void)ex;
                set_stt_error(@"Speech Recognition isn't available right now");
                atomic_store_explicit(&g_stt_listening, false, memory_order_release);
            }
        };

        if (mic_status == AVAuthorizationStatusNotDetermined) {
            @try {
                [(id)cls_cap requestAccessForMediaType:media_audio completionHandler:^(BOOL granted) {
                    if (granted) {
                        request_speech_and_start();
                    } else {
                        set_stt_error(@"Microphone access is off");
                        atomic_store_explicit(&g_stt_listening, false, memory_order_release);
                    }
                }];
            } @catch (NSException *ex) {
                (void)ex;
                set_stt_error(@"Microphone isn't available right now");
                atomic_store_explicit(&g_stt_listening, false, memory_order_release);
                return false;
            }
        } else {
            request_speech_and_start();
        }
        return true;
    }
}

void diri_os_stt_stop(void) {
    os_unfair_lock_lock(&g_voice_lock);
    g_stt_generation += 1;
    // Mark whatever partial transcript we collected so far as final for the caller.
    if (g_stt_transcript && g_stt_transcript.length > 0) {
        g_stt_transcript_is_final = true;
        g_stt_transcript_dirty = true;
    }
    stt_teardown_locked();
    os_unfair_lock_unlock(&g_voice_lock);
}

bool diri_os_stt_is_listening(void) {
    return atomic_load_explicit(&g_stt_listening, memory_order_acquire);
}

float diri_os_stt_audio_level(void) {
    if (!atomic_load_explicit(&g_stt_listening, memory_order_acquire)) {
        return 0.0f;
    }
    float lvl = atomic_load_explicit(&g_stt_audio_level, memory_order_acquire);
    if (!isfinite(lvl) || lvl < 0.0f) return 0.0f;
    if (lvl > 1.0f) return 1.0f;
    return lvl;
}

// Polls the latest partial/final transcript update.
// Returns UTF-8 byte length copied into `out_buf` when a new update arrived
// since the previous poll (or 0 if unchanged / empty). Always writes `*out_is_final`
// if non-NULL.
int32_t diri_os_stt_poll_transcript(char *out_buf, int32_t cap, bool *out_is_final) {
    if (out_is_final) *out_is_final = false;
    if (!out_buf || cap <= 1) return 0;
    out_buf[0] = '\0';

    os_unfair_lock_lock(&g_voice_lock);
    if (!g_stt_transcript_dirty) {
        os_unfair_lock_unlock(&g_voice_lock);
        return 0;
    }
    NSString *text = g_stt_transcript;
    bool is_final = g_stt_transcript_is_final;
    g_stt_transcript_dirty = false;
    os_unfair_lock_unlock(&g_voice_lock);

    if (out_is_final) *out_is_final = is_final;
    return copy_nsstring_utf8(text, out_buf, cap);
}

int32_t diri_os_stt_last_error(char *out_buf, int32_t cap) {
    if (!out_buf || cap <= 1) return 0;
    os_unfair_lock_lock(&g_voice_lock);
    NSString *err = g_stt_last_error;
    os_unfair_lock_unlock(&g_voice_lock);
    return copy_nsstring_utf8(err, out_buf, cap);
}

void diri_os_voice_permission_status(bool *out_mic_granted, bool *out_speech_granted) {
    if (!voice_ensure_speech()) {
        if (out_mic_granted) *out_mic_granted = false;
        if (out_speech_granted) *out_speech_granted = false;
        return;
    }
    @autoreleasepool {
        Class cls_cap = NSClassFromString(@"AVCaptureDevice");
        Class cls_rec = NSClassFromString(@"SFSpeechRecognizer");
        AVAuthorizationStatus mic = cls_cap ? [(id)cls_cap authorizationStatusForMediaType:voice_media_type_audio()] : AVAuthorizationStatusNotDetermined;
        SFSpeechRecognizerAuthorizationStatus speech = cls_rec ? (SFSpeechRecognizerAuthorizationStatus)[(id)cls_rec authorizationStatus] : SFSpeechRecognizerAuthorizationStatusNotDetermined;
        if (out_mic_granted) *out_mic_granted = (mic == AVAuthorizationStatusAuthorized);
        if (out_speech_granted) *out_speech_granted = (speech == SFSpeechRecognizerAuthorizationStatusAuthorized);
    }
}

// 0 = not determined, 1 = granted, 2 = denied/restricted.
void diri_os_voice_permission_states(int32_t *out_mic, int32_t *out_speech) {
    if (!voice_ensure_speech()) {
        if (out_mic) *out_mic = 0;
        if (out_speech) *out_speech = 0;
        return;
    }
    @autoreleasepool {
        Class cls_cap = NSClassFromString(@"AVCaptureDevice");
        Class cls_rec = NSClassFromString(@"SFSpeechRecognizer");
        AVAuthorizationStatus mic = cls_cap ? [(id)cls_cap authorizationStatusForMediaType:voice_media_type_audio()] : AVAuthorizationStatusNotDetermined;
        SFSpeechRecognizerAuthorizationStatus speech = cls_rec ? (SFSpeechRecognizerAuthorizationStatus)[(id)cls_rec authorizationStatus] : SFSpeechRecognizerAuthorizationStatusNotDetermined;
        int32_t m = 0;
        if (mic == AVAuthorizationStatusAuthorized) m = 1;
        else if (mic == AVAuthorizationStatusDenied || mic == AVAuthorizationStatusRestricted) m = 2;
        int32_t s = 0;
        if (speech == SFSpeechRecognizerAuthorizationStatusAuthorized) s = 1;
        else if (speech == SFSpeechRecognizerAuthorizationStatusDenied || speech == SFSpeechRecognizerAuthorizationStatusRestricted) s = 2;
        if (out_mic) *out_mic = m;
        if (out_speech) *out_speech = s;
    }
}
